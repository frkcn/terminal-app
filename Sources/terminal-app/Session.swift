import AppKit
import ApplicationServices
import CGVirtualDisplayPrivate
import CoreImage
import Foundation
import ScreenCaptureKit

/// One pane running one app window: its private display, capture and drawing, input, the
/// watchdog that keeps the window in the pane, and a clean exit.
final class Session: @unchecked Sendable {
    private let tty = TTY()
    private var target: WindowTarget
    private let opts: Options
    private let appName: String
    private let launchedByUs: Bool
    private var vd: VirtualDisplay?
    private var scDisplay: SCDisplay?
    private var shareable: SCShareableContent
    private let capture = Capture()
    private let parser = InputParser()
    private var renderer: KittyRenderer!
    private var pump: FramePump!
    private let inputQueue = DispatchQueue(label: "terminal-app.input", qos: .userInteractive)
    private var inputTap: InputTap?

    private var scale: CGFloat {
        didSet { let s = scale; inputQueue.async { self.inputScale = s } }
    }
    /// Input queue only: `scale`, for mapping the terminal's mouse reports.
    private var inputScale: CGFloat
    private let refreshRate: Int
    private var swapping = false
    private var recoveringStream = false
    private var recoveryAttempt = 0
    private var lastOddFrame: CGRect?
    private var goneTicks = 0
    private var lastRelayout = Date.distantPast
    private var pendingConfig: SCStreamConfiguration?
    private var configInFlight = false
    private var pendingSwapWork: DispatchWorkItem?
    private var closedFromPane = false
    private lazy var windowsBefore = Set(WindowTarget.windowIDs(pid: target.pid)).subtracting([target.windowID])
    private var contentRect = CGRect.zero
    /// Active SCStream sourceRect on the virtual display: normally equals `contentRect`, or expands to fit an oversized sheet.
    private var activeCaptureRect = CGRect.zero
    /// Drawn size in logical pane points (equals `contentRect.size` at 1:1, or uniform aspect-fit when a sheet exceeds pane width).
    private var activeDrawSize = CGSize.zero
    private var clampedChildWindows = Set<CGWindowID>()
    private var expectedFrame = CGRect.zero
    private var lastDisplayBounds = CGRect.zero
    private var hostWindowID: CGWindowID = 0
    private var hostPID: pid_t = 0

    private var sources: [DispatchSourceProtocol] = []
    private var wakeObservers: [NSObjectProtocol] = []
    private var shuttingDown = false
    private var relayoutPending = false
    private var captureReady = false
    private var relayoutDeferred = false
    private var framesIn = 0
    private var lastStats = Date()
    private var lastCalibMotionAt: TimeInterval = 0
    /// Input queue only: a remote client's button is down (its drags are reported as motion).
    private var remoteButtonDown = false
    /// Main thread: input came from a remote client lately (until then, frames are sent sparingly).
    private var remoteUntil: TimeInterval = 0
    private var remoteMode = false

    /// Rex re-encodes every frame for a remote client (an iPhone): at full rate and as whole
    /// frames that's more than its server keeps up with, and the picture lags seconds behind.
    private func noteRemoteInput() {
        DispatchQueue.main.async { [self] in
            remoteUntil = ProcessInfo.processInfo.systemUptime + 60
            setRemoteMode(true)
        }
    }

    private func setRemoteMode(_ on: Bool) {
        guard on != remoteMode, pump != nil else { return }
        remoteMode = on
        pump.setMinInterval(on ? 1.0 / 20 : 0)
        pump.queue.async { [self] in renderer.sparse = on }
        log("remote viewer \(on ? "active: 20 fps, dirty tiles" : "idle: full rate")")
    }
    private var watchdogTicks = 0
    /// The app created a window or sheet (Accessibility notification): check them on the next tick.
    private var childWindowsChanged = false
    private var windowObserver: AXObserver?
    private var pressAt: Date?

    private let t0 = Date()
    private func mark(_ s: String) { log(String(format: "t+%.0fms %@", Date().timeIntervalSince(t0) * 1000, s)) }

    init(
        target: WindowTarget,
        opts: Options,
        appName: String,
        launchedByUs: Bool,
        display: VirtualDisplay?,
        scDisplay: SCDisplay?,
        shareable: SCShareableContent,
        scale: Int,
        refreshRate: Int
    ) {
        self.target = target
        self.opts = opts
        self.appName = appName
        self.launchedByUs = launchedByUs
        self.vd = display
        self.scDisplay = scDisplay
        self.shareable = shareable
        self.scale = CGFloat(scale)
        self.inputScale = CGFloat(scale)
        self.refreshRate = refreshRate
    }

    func start() async throws {
        mark("start")
        guard tty.size().width > 0 else {
            throw AppError("the terminal doesn't report its size in pixels")
        }
        let hostWin = HostTerminal.window()
        hostWindowID = hostWin?.id ?? 0
        hostPID = hostWin?.pid ?? 0
        let hostName = HostTerminal.detectedKind.rawValue

        tty.enterRaw()
        tty.write("\u{1b}[?1049h\u{1b}[?25l\u{1b}[2J\u{1b}[?1003h\u{1b}[?1006h\u{1b}[?1016h\u{1b}[?1004h")
        installSignals()

        guard probeSharedMemory() else {
            throw AppError("this terminal doesn't support kitty graphics shared memory (t=s); run in Rex, Ghostty, or kitty")
        }

        renderer = KittyRenderer(tty: tty)
        pump = FramePump { [unowned self] pb in self.renderer.render(pb) }
        log("start app=\(appName) pid=\(target.pid) win=\(target.windowID) host=\(hostName) mode=\(vd != nil ? "display" : "window") fps=\(effectiveFPS) scale=\(scale)")

        tty.write("\u{1b}[H \(appName)  ·  ctrl+esc: keyboard back to \(hostName)  ·  ctrl+q: close")

        if let vd {
            if target.ax != nil { target.setPosition(offDesktopOrigin(on: vd)) }
        }
        NSRunningApplication(processIdentifier: target.pid)?.unhide()
        // A just-launched app can take seconds to answer Accessibility (a busy Mac, after login).
        let axDeadline = Date().addingTimeInterval(8)
        while target.ax == nil, Date() < axDeadline {
            usleep(50_000)
            target.refreshAX()
        }
        guard target.ax != nil else { throw AppError("\(appName)'s window can't be controlled through Accessibility") }
        mark("window ready")

        let size = tty.size()
        if let vd { lastDisplayBounds = vd.bounds }
        placeWindow(blocking: true)
        // A window opened in the background on the main screen (e.g. `open -g`) can start shelved in
        // Stage Manager; moving it to the centered pane position on the virtual display unshelves it
        // automatically without activating the app. Wait briefly for that expansion animation to finish.
        if vd != nil, target.state() == .shelved {
            target.setPosition(expectedFrame.origin)
            let deadline = Date().addingTimeInterval(0.45)
            while target.state() == .shelved, Date() < deadline { usleep(20_000) }
            placeWindow(blocking: true)
        }
        await MainActor.run {
            target.startPositionLock { [weak self] in self?.expectedFrame.origin ?? .zero }
        }
        // Wake target AppKit locally (isActive=true, isKey=true) WITHOUT stealing OS foreground focus!
        SkyLight.silentActivate(pid: target.pid, windowID: target.windowID, windowFrame: expectedFrame)
        mark("window placed")

        capture.onFrame = { [weak self] pb in
            guard let self else { return }
            if self.framesIn == 0 { self.mark("first frame") }
            self.framesIn += 1
            self.recoveryAttempt = 0
            if let t = self.pressAt {
                self.pressAt = nil
                if debugInput { log(String(format: "click -> next frame %.1fms", Date().timeIntervalSince(t) * 1000)) }
            }
            self.pump.submit(pb)
        }
        capture.onStop = { [weak self] err in
            guard let self else { return }
            log("capture interrupted: \(err) — scheduling auto-recovery")
            DispatchQueue.main.async { self.handleStreamInterruption(err) }
        }

        pump.queue.sync {
            renderer.reset(cellWidth: size.cellWidth, cellHeight: size.cellHeight, paneWidth: size.width, paneHeight: size.height)
        }

        try await startCaptureStream()
        mark("capture started")

        await MainActor.run {
            captureReady = true
            if relayoutDeferred || tty.size() != size { relayout() }
        }

        _ = windowsBefore
        Agent.register(.init(
            pid: getpid(),
            appPID: target.pid,
            app: appName,
            windowID: target.windowID,
            block: ProcessInfo.processInfo.environment["REX_BLOCK"]
        ))
        startInput()
        startWatchdog()

        let tap = InputTap(
            hostPID: hostWin?.pid ?? 0,
            hostWindow: hostWin?.id ?? 0,
            targetPID: target.pid,
            targetWindow: target.windowID,
            enableHover: !opts.noHover,
            onClose: { [weak self] in self?.shutdown(message: nil) },
            onRelease: {},
            onPress: { [weak self] in
                self?.pressAt = Date()
            }
        )
        tap.setLayout(layoutForTap())
        if let focused = HostTerminal.rexPaneFocused() { tap.setPaneFocused(focused) }
        DispatchQueue.global().async { [weak tap] in
            tap?.setHostChords(Self.hostShortcutChords())
        }
        tap.onCloseButton = { [weak self] in
            self?.closedFromPane = true
            self?.target.close()
        }
        inputTap = tap
        tap.start()
    }

    /// The host screen's refresh rate (60, or 120 on ProMotion): more frames than the pane can show only cost CPU.
    private var effectiveFPS: Int { opts.fps ?? refreshRate }

    // MARK: - Transport Probe

    private func probeSharedMemory() -> Bool {
        let name = "/tn\(getpid())_probe"
        guard let p = tapp_shm_create(name, 4) else { return false }
        memset(p, 0xff, 4)
        tapp_shm_unmap(p, 4)
        defer { shm_unlink(name) }
        tty.write("\u{1b}_Gi=31337,s=1,v=1,a=q,t=s,f=32;\(Data(name.utf8).base64EncodedString())\u{1b}\\")
        var reply = [UInt8]()
        let deadline = Date().addingTimeInterval(0.35)
        var buf = [UInt8](repeating: 0, count: 512)
        while Date() < deadline {
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 40) > 0 else { continue }
            let n = read(STDIN_FILENO, &buf, buf.count)
            guard n > 0 else { break }
            reply += buf[0..<n]
            let s = String(decoding: reply, as: UTF8.self)
            if s.contains("i=31337") && s.contains("\u{1b}\\") { return s.contains("i=31337;OK") }
        }
        return false
    }

    // MARK: - Capture Start & Auto-Recovery

    private func startCaptureStream() async throws {
        if let scDisplay {
            try await capture.start(filter: displayCaptureFilter(scDisplay), config: displayCaptureConfig())
        } else {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            shareable = content
            guard let scWin = content.windows.first(where: { $0.windowID == target.windowID }) else {
                throw AppError("window \(target.windowID) not found in ScreenCaptureKit")
            }
            try await capture.start(filter: SCContentFilter(desktopIndependentWindow: scWin), config: windowCaptureConfig())
        }
    }

    private func handleStreamInterruption(_ error: Error) {
        guard !shuttingDown, !swapping, !recoveringStream else { return }
        if target.state() == .gone {
            shutdown(message: "\(appName) closed its window")
            return
        }
        recoveringStream = true
        recoveryAttempt += 1
        let delayMs = min(1500, 150 * (1 << min(recoveryAttempt - 1, 3)))
        log("stream recovery attempt #\(recoveryAttempt) in \(delayMs)ms")

        Task {
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            let alive = await MainActor.run { !self.shuttingDown && self.target.state() != .gone }
            guard alive else { return }
            do {
                let fresh = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                await MainActor.run {
                    self.shareable = fresh
                    if let vd = self.vd, let d = fresh.displays.first(where: { $0.displayID == vd.id }) {
                        self.scDisplay = d
                    }
                }
                try await startCaptureStream()
                await MainActor.run {
                    self.recoveringStream = false
                    let sz = self.tty.size()
                    self.pump.queue.async {
                        self.renderer.reset(cellWidth: sz.cellWidth, cellHeight: sz.cellHeight, paneWidth: sz.width, paneHeight: sz.height)
                    }
                }
                log("stream recovered on attempt #\(recoveryAttempt)")
            } catch {
                log("stream recovery #\(recoveryAttempt) failed: \(error)")
                await MainActor.run {
                    self.recoveringStream = false
                    if self.recoveryAttempt < 12 {
                        self.handleStreamInterruption(error)
                    } else {
                        self.shutdown(message: "capture stopped after retries: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    // MARK: - Host Shortcuts

    private static func hostShortcutChords() -> Set<InputTap.Chord> {
        var chords: Set<InputTap.Chord> = []
        switch HostTerminal.detectedKind {
        case .rex:
            for spec in ["cmd+shift+p", "cmd+d", "cmd+shift+d", "cmd+t", "cmd+n", "cmd+[", "cmd+]", "cmd+shift+[", "cmd+shift+]"] {
                if let c = InputTap.chord(spec) { chords.insert(c) }
            }
            let bundledRex = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
            let p = Process()
            if FileManager.default.isExecutableFile(atPath: bundledRex) {
                p.executableURL = URL(fileURLWithPath: bundledRex)
                p.arguments = ["keymap", "--json"]
            } else {
                p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                p.arguments = ["rex", "keymap", "--json"]
            }
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let bindings = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["bindings"] as? [[String: Any]] ?? []
                for b in bindings where b["mode"] == nil {
                    if let first = (b["keys"] as? [String])?.first, let c = InputTap.chord(first) {
                        chords.insert(c)
                    }
                }
            }
        case .ghostty:
            for spec in ["cmd+d", "cmd+shift+d", "cmd+shift+enter", "cmd+shift+[", "cmd+shift+]"] {
                if let c = InputTap.chord(spec) { chords.insert(c) }
            }
        default:
            break
        }
        return chords
    }

    // MARK: - Layout & Capture Config

    /// Centered origin on `vd`, well clear of Stage Manager's left-edge thumbnail strip at `vd.bounds.minX`.
    private func offDesktopOrigin(on vd: VirtualDisplay) -> CGPoint {
        let b = vd.bounds
        let paneW = min(paneSize().width, b.width)
        let cx = (b.minX + max(200, (b.width - paneW) / 2)).rounded(.down)
        return CGPoint(x: min(cx, max(b.minX, b.maxX - 300)), y: b.minY + 80)
    }

    private func paneSize() -> CGSize {
        let size = tty.size()
        return CGSize(
            width: (CGFloat(size.width) / scale).rounded(.down),
            height: (CGFloat(size.height) / scale).rounded(.down)
        )
    }

    private func placeWindow(blocking: Bool = false) {
        var pane = paneSize()
        if let vd {
            let b = vd.bounds, mb = vd.menuBarHeight
            let w = min(pane.width, b.width)
            let h = min(pane.height, b.height - mb)
            // Center horizontally on the virtual display so sheets wider than a narrow split pane
            // (e.g. macOS 892pt min-width NSOpenPanel on a 513pt Retina split) never spill off vd.minX!
            let cx = (b.minX + max(0, (b.width - w) / 2)).rounded(.down)
            contentRect = CGRect(x: cx, y: b.minY + mb, width: w, height: h)
        } else {
            let hostFrame = HostTerminal.window()?.frame ?? CGDisplayBounds(CGMainDisplayID())
            contentRect = CGRect(x: hostFrame.minX + 20, y: hostFrame.minY + 40, width: pane.width, height: pane.height)
        }
        pane = contentRect.size

        var f = target.frame(fresh: true)
        if abs(f.width - pane.width) > 1 || abs(f.height - pane.height) > 1 {
            target.setSize(pane)
            if blocking {
                f = target.waitForFrame(timeout: 0.04) { abs($0.width - pane.width) < 2 && abs($0.height - pane.height) < 2 }
            } else if let actual = target.ax.flatMap(target.axFrame) {
                f = actual
            }
        }
        let orig = origin(for: f.size)
        if abs(f.minX - orig.x) > 1 || abs(f.minY - orig.y) > 1 {
            target.setPosition(orig)
            if blocking {
                f = target.waitForFrame(timeout: 0.04) { abs($0.minX - orig.x) < 2 && abs($0.minY - orig.y) < 2 }
            } else if let actual = target.ax.flatMap(target.axFrame) {
                f = actual
            } else {
                f = CGRect(origin: orig, size: f.size)
            }
        }
        // If macOS pushed a full-pane window down below the virtual display's menu bar (<= 48pt),
        // align contentRect.minY to the window's actual top edge so we NEVER capture an empty strip at the top!
        if let vd, abs(f.width - pane.width) <= 8, f.minY > contentRect.minY + 1, f.minY - contentRect.minY <= 48 {
            let maxH = max(100, min(pane.height, vd.bounds.maxY - f.minY))
            contentRect = CGRect(x: contentRect.minX, y: f.minY, width: contentRect.width, height: maxH)
            if abs(f.height - maxH) > 2 {
                target.setSize(CGSize(width: pane.width, height: maxH))
                f.size.height = maxH
            }
        }
        expectedFrame = CGRect(origin: origin(for: f.size), size: f.size)
        if vd == nil { contentRect = expectedFrame }
        (activeCaptureRect, activeDrawSize) = baseViewport()

        if debugInput {
            log("geometry window=\(Int(expectedFrame.minX)),\(Int(expectedFrame.minY)) content=\(Int(contentRect.minX)),\(Int(contentRect.minY)) size=\(Int(expectedFrame.width))x\(Int(expectedFrame.height)) pane=\(Int(contentRect.width))x\(Int(contentRect.height)) viewport=\(Int(activeCaptureRect.minX)),\(Int(activeCaptureRect.minY)),\(Int(activeCaptureRect.width)) draw=\(Int(activeDrawSize.width))x\(Int(activeDrawSize.height))")
        }
        let fillsPane = abs(expectedFrame.width - contentRect.width) <= 8 && abs(expectedFrame.height - contentRect.height) <= 8
        pump?.queue.async { [weak self] in
            self?.renderer?.fillRoundedCorners = fillsPane
        }
    }

    /// What's captured and how large it's drawn: the pane's area, 1:1; or, when the window is
    /// larger than the pane and can't shrink (Calculator in a small pane), the pane's area grown
    /// to hold the whole window, scaled down to fit (the window shown whole, like a sheet).
    private func baseViewport() -> (CGRect, CGSize) {
        guard vd != nil, expectedFrame.width > contentRect.width + 2 || expectedFrame.height > contentRect.height + 2 else {
            return (contentRect, contentRect.size)
        }
        let r = contentRect.union(expectedFrame)
        let k = min(contentRect.width / max(r.width, 1), contentRect.height / max(r.height, 1), 1)
        return (r, CGSize(width: max(2, (r.width * k).rounded(.down)), height: max(2, (r.height * k).rounded(.down))))
    }

    private func origin(for size: CGSize) -> CGPoint {
        CGPoint(
            x: contentRect.minX + max(0, (contentRect.width - size.width) / 2).rounded(.down),
            y: contentRect.minY + max(0, (contentRect.height - size.height) / 2).rounded(.down)
        )
    }

    private func layoutForTap() -> InputTap.Layout {
        let close = target.closeButtonOffset()
        let cap = activeCaptureRect.width > 0 ? activeCaptureRect : contentRect
        let drawSz = activeDrawSize.width > 0 ? activeDrawSize : contentRect.size
        return InputTap.Layout(
            content: cap,
            paneSize: drawSz,
            window: expectedFrame,
            closeButton: close.isNull ? close : close.offsetBy(dx: expectedFrame.minX, dy: expectedFrame.minY),
            titleBand: target.titleBandHeight()
        )
    }

    private func displayCaptureFilter(_ display: SCDisplay) -> SCContentFilter {
        let others = shareable.windows.filter {
            $0.isOnScreen
                && $0.owningApplication?.processID != target.pid
                && $0.owningApplication?.applicationName != "Open and Save Panel Service"
                && display.frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
        }
        return SCContentFilter(display: display, excludingWindows: others)
    }

    private func displayCaptureConfig() -> SCStreamConfiguration {
        let origin = vd?.bounds.origin ?? .zero
        let cap = activeCaptureRect.width > 0 ? activeCaptureRect : contentRect
        let drawSz = activeDrawSize.width > 0 ? activeDrawSize : contentRect.size
        return Capture.config(
            width: Int((drawSz.width * scale).rounded()),
            height: Int((drawSz.height * scale).rounded()),
            fps: effectiveFPS,
            sourceRect: cap.offsetBy(dx: -origin.x, dy: -origin.y)
        )
    }

    private func windowCaptureConfig() -> SCStreamConfiguration {
        let f = expectedFrame.width > 0 ? expectedFrame : CGRect(origin: .zero, size: paneSize())
        return Capture.config(width: Int(f.width * scale), height: Int(f.height * scale), fps: effectiveFPS, sourceRect: nil)
    }

    private func relayout() {
        guard !shuttingDown else { return }
        guard captureReady, !swapping else { relayoutDeferred = true; return }

        let activeHostWin = inputTap?.currentHostWindow ?? hostWindowID
        let newScale = HostTerminal.scale(forWindow: activeHostWin).map { CGFloat($0) } ?? scale
        if newScale != scale {
            scale = newScale
            inputTap?.invalidate()
        }

        if let vd {
            let pane = paneSize(), b = vd.bounds
            if Int(scale) != vd.scale || pane.width > b.width || pane.height + vd.menuBarHeight > b.height {
                scheduleDisplaySwap()
                placeWindow()
                inputTap?.setLayout(layoutForTap())
                updateCapture(displayCaptureConfig())
                return
            } else {
                pendingSwapWork?.cancel()
                pendingSwapWork = nil
            }
        }

        let oldSize = contentRect.size
        placeWindow(blocking: false)
        if oldSize != contentRect.size { clampedChildWindows.removeAll() }
        let size = tty.size()
        pump.queue.async {
            self.renderer.reset(cellWidth: size.cellWidth, cellHeight: size.cellHeight, paneWidth: size.width, paneHeight: size.height)
            if let last = self.pump.last { self.renderer.render(last) }
        }
        inputTap?.setLayout(layoutForTap())
        if oldSize != contentRect.size { inputTap?.invalidate() }
        updateCapture(vd != nil ? displayCaptureConfig() : windowCaptureConfig())
    }

    private func scheduleDisplaySwap() {
        pendingSwapWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.swapDisplay() }
        pendingSwapWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func updateCapture(_ config: SCStreamConfiguration) {
        pendingConfig = config
        guard !configInFlight else { return }
        configInFlight = true
        Task {
            while let next = await MainActor.run(body: { () -> SCStreamConfiguration? in
                let c = pendingConfig; pendingConfig = nil
                if c == nil { configInFlight = false }
                return c
            }) {
                await capture.update(filter: nil, config: next)
            }
        }
    }

    private func swapDisplay() {
        guard !swapping, !shuttingDown, let curVD = vd else { return }
        swapping = true
        let t = Date()
        let activeHostWin = inputTap?.currentHostWindow ?? hostWindowID
        let screen = HostTerminal.displayBounds(forWindow: activeHostWin).size
        let size = CGSize(width: max(paneSize().width, screen.width), height: max(paneSize().height, screen.height) + 40)
        let targetScale = Int(scale)
        let hz = refreshRate

        Task {
            let newVD: VirtualDisplay
            let newSC: SCDisplay
            let content: SCShareableContent
            let wasPooled = curVD.isPooled

            if wasPooled {
                await capture.stop()
                if let (nsc, fresh) = await curVD.reconfigure(size: size, scale: targetScale, refreshRate: hz) {
                    newVD = curVD
                    newSC = nsc
                    content = fresh
                } else if !curVD.isValid,
                          let (nvd, nsc, fresh) = await VirtualDisplay.make(name: "Pane · \(appName)", size: size, scale: targetScale, refreshRate: hz) {
                    // The old lease timed out and was closed: take a fresh lease instead of
                    // restarting capture on a display the daemon may have returned to the pool.
                    newVD = nvd
                    newSC = nsc
                    content = fresh
                } else {
                    await MainActor.run {
                        swapping = false
                        relayoutDeferred = false
                        if curVD.isValid {
                            handleStreamInterruption(AppError("display reconfigure failed"))
                        } else {
                            shutdown(message: "lost virtual display lease")
                        }
                    }
                    return
                }
            } else {
                guard let (nvd, nsc, fresh) = await VirtualDisplay.make(name: "Pane · \(appName)", size: size, scale: targetScale, refreshRate: hz) else {
                    await MainActor.run { swapping = false; relayoutDeferred = false }
                    return
                }
                await capture.stop()
                newVD = nvd
                newSC = nsc
                content = fresh
            }

            await MainActor.run {
                target.setPosition(offDesktopOrigin(on: newVD))
                let oldID = vd?.id
                vd = newVD
                scDisplay = newSC
                lastDisplayBounds = newVD.bounds
                if !wasPooled, let oldID, oldID != newVD.id {
                    for _ in 0..<50 where CGDisplayBounds(oldID).width > 0 { usleep(10_000) }
                }
                vd?.moveOutOfTheWay()
                placeWindow()
                inputTap?.setLayout(layoutForTap())
            }
            do {
                shareable = content
                try await capture.start(filter: displayCaptureFilter(newSC), config: displayCaptureConfig())
            } catch {
                await MainActor.run { swapping = false; handleStreamInterruption(error) }
                return
            }
            log(String(format: "display %@ in %.0fms", wasPooled ? "reconfigured" : "swapped", Date().timeIntervalSince(t) * 1000))
            await MainActor.run {
                swapping = false
                let sz = tty.size()
                pump.queue.async { self.renderer.reset(cellWidth: sz.cellWidth, cellHeight: sz.cellHeight, paneWidth: sz.width, paneHeight: sz.height) }
                if relayoutDeferred { relayoutDeferred = false; relayout() }
            }
        }
    }

    // MARK: - Input & Signals

    private func startInput() {
        let t = Thread { [unowned self] in
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = read(STDIN_FILENO, &buf, buf.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { DispatchQueue.main.async { self.shutdown(message: nil) }; return }
                // What this Mac's own mouse and keyboard did just before the bytes came in: the input
                // queue can be behind (calibration waits on the WindowServer), so local vs remote is
                // decided now.
                let physical = self.inputTap?.physicalSnapshot() ?? InputTap.PhysicalSnapshot()
                if debugInput {
                    let shown = buf[0..<n].map { (0x20..<0x7f).contains($0) ? String(UnicodeScalar($0)) : String(format: "\\x%02x", $0) }.joined()
                    log("stdin \(n)B: \(shown)")
                }
                var events = self.parser.feed(buf[0..<n])
                if self.parser.hasPending {
                    // A lone ESC (the Escape key) or a split sequence: if nothing follows soon, it's whole.
                    var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                    if poll(&pfd, 1, 30) == 0 { events += self.parser.flushPending() }
                }
                guard !events.isEmpty else { continue }
                let batch = events
                self.inputQueue.async { self.handle(batch, physical: physical) }
            }
        }
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// SGR mouse buttons (0 left, 1 middle, 2 right) as CoreGraphics numbers them (0 left, 1 right, 2 middle).
    private static func cgButton(sgr: Int) -> Int64 { sgr == 1 ? 2 : sgr == 2 ? 1 : Int64(sgr) }

    private func handle(_ events: [InputEvent], physical: InputTap.PhysicalSnapshot) {
        var keys: [(code: CGKeyCode, text: String?)] = []
        // Keys the terminal reports were typed on a remote client: the tap swallows the pane's keys
        // on this Mac (and after ctrl+esc they're the terminal's, not the app's). Sent in order with
        // the clicks around them.
        func flushKeys() {
            defer { keys.removeAll() }
            guard !keys.isEmpty, let tap = inputTap, !physical.saw(.key) else { return }
            noteRemoteInput()
            tap.remoteKeys(keys)
        }
        for ev in events {
            switch ev {
            case .quit:
                DispatchQueue.main.async { self.shutdown(message: nil) }
                return
            case let .focus(on):
                flushKeys()
                // The terminal moved focus to or from this pane: the keyboard follows (the app is
                // never activated, so this is all it takes).
                if debugInput { log("pane focus \(on)") }
                inputTap?.setPaneFocused(on)
            case let .key(code, text):
                keys.append((code, text))
            case let .mouse(cb, x, y, pressed):
                flushKeys()
                // Buttons 8-11 (cb & 128): nothing to do with them.
                guard let tap = inputTap, x >= 0, y >= 0, cb & 128 == 0 else { continue }
                let panePoint = CGPoint(x: CGFloat(x) / inputScale, y: CGFloat(y) / inputScale)
                let sgrButton = cb & 3
                let isMotion = cb & 32 != 0
                // Reports of a remote client's touches and clicks (the tap saw no real event):
                // delivered from here, and never used to calibrate (the Mac's pointer is elsewhere).
                if cb & 64 != 0 {
                    if !physical.saw(.scroll), sgrButton < 2 {
                        noteRemoteInput()
                        if debugInput { log("remote wheel \(cb) at \(panePoint)") }
                        tap.remoteScroll(panePoint: panePoint, lines: sgrButton == 0 ? 3 : -3)
                    }
                    continue
                }
                let isRelease = !isMotion && (!pressed || sgrButton == 3)
                // A remote button that's down always gets its release (a click on this Mac at the same
                // time mustn't leave the app holding the button).
                if isRelease, remoteButtonDown {
                    remoteButtonDown = false
                    if debugInput { log("remote release at \(panePoint)") }
                    tap.remoteMouse(panePoint: panePoint, button: 0, phase: .up)
                    continue
                }
                if !isMotion, !physical.saw(.button) {
                    guard !isRelease else { continue }
                    noteRemoteInput()
                    if debugInput { log("remote press button \(sgrButton) at \(panePoint)") }
                    remoteButtonDown = true
                    tap.remoteMouse(panePoint: panePoint, button: Self.cgButton(sgr: sgrButton), phase: .down)
                    continue
                }
                if isMotion, remoteButtonDown, !physical.saw(.move) {
                    if sgrButton == 3 {
                        // Motion with no button: the release was lost.
                        remoteButtonDown = false
                        tap.remoteMouse(panePoint: panePoint, button: 0, phase: .up)
                    } else {
                        tap.remoteMouse(panePoint: panePoint, button: Self.cgButton(sgr: sgrButton), phase: .drag)
                    }
                    continue
                }
                // Only this Mac's own pointer calibrates: a report the tap saw no event for (a remote
                // client's pointer) would teach the pane a wrong place.
                guard isMotion ? physical.saw(.move) : physical.saw(.button),
                      let cursor = CGEvent(source: nil)?.location else { continue }
                let isPress = !isMotion && pressed
                let now = ProcessInfo.processInfo.systemUptime
                if isPress || now - lastCalibMotionAt >= (tap.isCalibrated ? 0.25 : 0.05) {
                    lastCalibMotionAt = now
                    tap.calibrate(panePoint: panePoint, cursor: cursor, exact: isPress)
                }
            }
        }
        flushKeys()
    }

    private func installSignals() {
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { [unowned self] in self.shutdown(message: nil) }
            s.resume()
            sources.append(s)
        }
        signal(SIGUSR1, SIG_IGN)
        let shot = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        shot.setEventHandler { [unowned self] in self.writeScreenshot() }
        shot.resume()
        sources.append(shot)

        signal(SIGWINCH, SIG_IGN)
        let w = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .main)
        w.setEventHandler { [unowned self] in self.scheduleRelayout() }
        w.resume()
        sources.append(w)

        if vd != nil {
            CGDisplayRegisterReconfigurationCallback({ display, flags, ctx in
                guard !flags.contains(.beginConfigurationFlag), let ctx else { return }
                let s = Unmanaged<Session>.fromOpaque(ctx).takeUnretainedValue()
                DispatchQueue.main.async {
                    s.scheduleRelayout()
                    // Only our own display going away needs a new stream; other displays (another
                    // pane's, a monitor) just move things, which the watchdog follows. Restarting every
                    // pane's stream on every change would make all of them blink.
                    if flags.contains(.removeFlag), display == s.vd?.id,
                       s.captureReady, !s.swapping, !s.recoveringStream, !s.shuttingDown {
                        s.handleStreamInterruption(AppError("display removed"))
                    }
                }
            }, Unmanaged.passUnretained(self).toOpaque())
        }

        // Recover virtual display placement, calibration, and capture stream cleanly after system or display sleep/wake.
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self, !self.shuttingDown else { return }
                log("system/screen wake detected — re-syncing display and stream")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    guard let self, !self.shuttingDown else { return }
                    self.vd?.moveOutOfTheWay()
                    self.inputTap?.invalidate()
                    self.scheduleRelayout()
                    if !self.recoveringStream && !self.swapping {
                        self.handleStreamInterruption(AppError("wake refresh"))
                    }
                }
            }
            wakeObservers.append(obs)
        }
    }

    private func writeScreenshot() {
        let req = Agent.screenshotRequest(getpid())
        guard let path = try? String(contentsOf: req, encoding: .utf8) else { return }
        let content = contentRect, win = expectedFrame
        let isSheetView = activeCaptureRect != contentRect
        pump.queue.async {
            defer { try? FileManager.default.removeItem(at: req) }
            guard let pb = self.pump.last else { return }
            let image = CIImage(cvPixelBuffer: pb)
            let r: CGRect
            if isSheetView {
                r = image.extent
            } else {
                let k = image.extent.width / max(content.width, 1)
                var crop = CGRect(x: (win.minX - content.minX) * k, y: 0, width: win.width * k, height: win.height * k)
                crop.origin.y = image.extent.height - (win.minY - content.minY) * k - crop.height
                r = crop.intersection(image.extent)
            }
            guard !r.isEmpty,
                  let cg = CIContext().createCGImage(image, from: r),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
        }
    }

    private func scheduleRelayout() {
        guard !relayoutPending else { return }
        let wait = max(0, lastRelayout.addingTimeInterval(1.0 / 60).timeIntervalSinceNow)
        relayoutPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            self.relayoutPending = false
            self.lastRelayout = Date()
            self.relayout()
        }
    }

    /// Tells the watchdog when the app opens a window, sheet or dialog, so they're kept in the
    /// pane right away instead of by polling.
    private func observeChildWindows() {
        var obs: AXObserver?
        guard AXObserverCreate(target.pid, { _, _, _, refcon in
            guard let refcon else { return }
            let s = Unmanaged<Session>.fromOpaque(refcon).takeUnretainedValue()
            s.childWindowsChanged = true
        }, &obs) == .success, let obs else { return }
        let app = AXUIElementCreateApplication(target.pid)
        let me = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXWindowCreatedNotification, kAXSheetCreatedNotification, kAXFocusedWindowChangedNotification] {
            AXObserverAddNotification(obs, app, n as CFString, me)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        windowObserver = obs
    }

    private func startWatchdog() {
        observeChildWindows()
        let t = DispatchSource.makeTimerSource(queue: .main)
        // 4 Hz: moves are undone at once by the position lock (an Accessibility observer), and
        // new sheets and panels are announced (windowObserver); this catches the rest.
        t.schedule(deadline: .now() + 0.25, repeating: 0.25)
        t.setEventHandler { [unowned self] in
            let state = target.state()
            if state == .gone, let next = WindowTarget.frontWindow(pid: target.pid, excluding: windowsBefore.union([target.windowID]), on: nil) {
                adoptWindow(next, reason: "window \(target.windowID) closed")
                return
            }
            goneTicks = state == .gone ? goneTicks + 1 : 0
            let maxGone = closedFromPane ? 2 : 10 // 2.5 s grace for apps (VS Code) replacing a window on Open Folder
            if goneTicks >= maxGone || NSRunningApplication(processIdentifier: target.pid)?.isTerminated != false {
                shutdown(message: "\(appName) closed its window")
                return
            }
            if state == .gone { return }

            if Date().timeIntervalSince(lastStats) > 5 {
                lastStats = Date()
                log(String(
                    format: "stats in=%d drawn=%d (full=%d tile=%d) uploads=%d render=%.3fms/frame",
                    framesIn, renderer.framesDrawn, renderer.fullFrames, renderer.tileFrames,
                    renderer.uploads, renderer.renderTime * 1000 / Double(max(renderer.framesSeen, 1))
                ))
            }
            guard captureReady, !swapping else { return }

            // Detect live virtual-display origin shifts (e.g. when a 2nd pane opens or external monitor changes)
            // straight from WindowServer via SLSGetDisplayBounds — works even without NSApplication event dispatch!
            if let vd {
                let liveBounds = vd.bounds
                if liveBounds.width > 0, liveBounds != lastDisplayBounds {
                    log("virtual display moved \(lastDisplayBounds) -> \(liveBounds)")
                    lastDisplayBounds = liveBounds
                    relayout()
                    if !recoveringStream {
                        handleStreamInterruption(AppError("virtual display moved"))
                    }
                    return
                }
            }

            // Detect dragging Rex/Ghostty/kitty across 1x <-> 2x displays even if SIGWINCH didn't fire.
            watchdogTicks &+= 1
            if remoteMode, ProcessInfo.processInfo.systemUptime > remoteUntil { setRemoteMode(false) }
            let activeHostWin = inputTap?.currentHostWindow ?? hostWindowID
            if watchdogTicks % 4 == 0, let hostScale = HostTerminal.scale(forWindow: activeHostWin), hostScale != Int(scale) {
                log("host display scale changed \(Int(scale))x -> \(hostScale)x (hostWin=\(activeHostWin))")
                scheduleRelayout()
                return
            }

            switch state {
            case .minimized: target.unminimize(); return
            case .hidden: NSRunningApplication(processIdentifier: target.pid)?.unhide(); return
            case .fullScreen: target.leaveFullScreen(); return
            case .shelved:
                // Never activate the app; if Stage Manager shelved it on the virtual display,
                // keep nudging it back to its centered pane origin. In window mode (vd == nil),
                // fall through so sheets and frame clamping still run.
                if vd != nil {
                    target.setPosition(expectedFrame.origin)
                    return
                }
            case .gone, .normal: break
            }

            // Keep sheets and Open/Save panels inside the pane: when the app opens one, and once a second.
            if childWindowsChanged || watchdogTicks % 4 == 0 {
                childWindowsChanged = false
                clampChildWindowsToPane()
            }

            let f = target.frame(fresh: true)
            guard f.width > 0, f != expectedFrame else { lastOddFrame = nil; return }
            // If window ever escaped the virtual display onto the main desktop, snap it back IMMEDIATELY!
            if let vd, !vd.bounds.contains(CGPoint(x: f.midX, y: f.minY + 10)) {
                lastOddFrame = nil
                target.setPosition(expectedFrame.origin)
                return
            }
            guard f == lastOddFrame else { lastOddFrame = f; return }
            lastOddFrame = nil
            if abs(f.width - expectedFrame.width) > 1 || abs(f.height - expectedFrame.height) > 1 {
                relayout()
            } else {
                target.setPosition(expectedFrame.origin)
            }
        }
        t.resume()
        sources.append(t)
    }

    private func adoptWindow(_ next: WindowTarget, reason: String) {
        log("\(reason): switching to \(next.windowID)")
        next.openedForPane = true
        target.stopPositionLock()
        target = next
        target.startPositionLock { [weak self] in self?.expectedFrame.origin ?? .zero }
        Agent.register(.init(
            pid: getpid(),
            appPID: next.pid,
            app: appName,
            windowID: next.windowID,
            block: ProcessInfo.processInfo.environment["REX_BLOCK"]
        ))
        goneTicks = 0
        inputTap?.setTargetWindow(next.windowID)
        relayout()
        SkyLight.silentActivate(pid: next.pid, windowID: next.windowID, windowFrame: expectedFrame)
    }

    private func isOpenSaveHostWindow(_ wid: CGWindowID, ax: AXUIElement) -> Bool {
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(ax, kAXModalAttribute as CFString, &v) == .success, (v as? Bool) == true {
            return true
        }
        v = nil
        if AXUIElementCopyAttributeValue(ax, kAXSubroleAttribute as CFString, &v) == .success,
           let sub = v as? String, sub == kAXDialogSubrole || sub == kAXSystemDialogSubrole {
            return true
        }
        v = nil
        if AXUIElementCopyAttributeValue(ax, kAXRoleAttribute as CFString, &v) == .success,
           (v as? String) == kAXSheetRole {
            return true
        }
        v = nil
        let title = AXUIElementCopyAttributeValue(ax, kAXTitleAttribute as CFString, &v) == .success ? (v as? String) : nil
        guard let b = SkyLight.windowBounds(wid) else { return false }
        return WindowTarget.isOpenSavePanelFrame(b, title: title)
    }

    /// Keeps modal sheets and Open/Save panels (e.g. VS Code's Open Folder dialog) on the virtual display
    /// and 100% visible at razor-sharp 1:1 pixels (NEVER fractional blur scaling!).
    /// - Pulls any Open/Save panel or sheet that spawned on the main desktop straight onto `contentRect`.
    /// - Resizes both the host panel window AND any paired `Open and Save Panel Service` XPC window to fit `contentRect`.
    /// - If a panel's minimum height still exceeds `contentRect.height`, shifts `activeCaptureRect.origin.y` (1:1 pan,
    ///   zero scaling/blur) so the bottom Open/Cancel buttons are always visible and clickable.
    private func clampChildWindowsToPane() {
        guard contentRect.width > 0, contentRect.height > 0 else { return }
        let appAX = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appAX, 0.05)

        var axElements: [AXUIElement] = []
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &ref) == .success,
           let list = ref as? [AXUIElement] {
            axElements += list
        }
        if let mainAX = target.ax {
            for attr in ["AXSheets", kAXChildrenAttribute] {
                ref = nil
                if AXUIElementCopyAttributeValue(mainAX, attr as CFString, &ref) == .success,
                   let list = ref as? [AXUIElement] {
                    for el in list {
                        var role: CFTypeRef?
                        if attr == "AXSheets" || (AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role) == .success && (role as? String) == kAXSheetRole) {
                            axElements.append(el)
                        }
                    }
                }
            }
        }

        var seen = Set<CGWindowID>()
        var sheetUnion = CGRect.null

        for w in axElements {
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(w, &wid) == .success,
                  wid != target.windowID, !windowsBefore.contains(wid),
                  seen.insert(wid).inserted else { continue }
            guard let cur = target.axFrame(w), cur.width > 80, cur.height > 60 else { continue }
            let isPanel = isOpenSaveHostWindow(wid, ax: w)
            let onOurDisplay = vd.map { $0.bounds.intersects(cur) } ?? true
            guard onOurDisplay || isPanel else { continue }

            // Shrink sheet/popup ONCE per window (or after pane resize) so macOS doesn't trickle-shrink 3px/tick.
            let maxW = max(200, contentRect.width - 8)
            let maxH = max(200, contentRect.height - 36)
            var newW = min(cur.width, maxW)
            var newH = min(cur.height, maxH)
            if !clampedChildWindows.contains(wid), abs(newW - cur.width) > 2 || abs(newH - cur.height) > 2 {
                clampedChildWindows.insert(wid)
                var sz = CGSize(width: newW, height: newH)
                if let v = AXValueCreate(.cgSize, &sz) {
                    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v)
                }
                if let updated = target.axFrame(w) { newW = updated.width; newH = updated.height }
            }

            // Pull stray non-sheet panels off the main desktop onto contentRect on our virtual display.
            var role: CFTypeRef?
            let isSheet = AXUIElementCopyAttributeValue(w, kAXRoleAttribute as CFString, &role) == .success && (role as? String) == kAXSheetRole
            if !isSheet {
                let clampedX = min(max(cur.minX, contentRect.minX + 4), max(contentRect.minX + 4, contentRect.maxX - newW - 4))
                let clampedY = min(max(cur.minY, contentRect.minY), max(contentRect.minY, contentRect.maxY - newH))
                if !onOurDisplay || abs(clampedX - cur.minX) > 2 || abs(clampedY - cur.minY) > 2 {
                    var pt = CGPoint(x: clampedX, y: clampedY)
                    if let v = AXValueCreate(.cgPoint, &pt) {
                        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v)
                    }
                }
            }

            let actual = SkyLight.windowBounds(wid) ?? target.axFrame(w) ?? cur
            sheetUnion = sheetUnion.isNull ? actual : sheetUnion.union(actual)
        }

        // Also check CGWindowList directly for sheets/panels on our virtual display
        if let vd {
            let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            for info in infos {
                guard (info[kCGWindowOwnerPID as String] as? pid_t) == target.pid,
                      (info[kCGWindowLayer as String] as? Int) == 0,
                      let wid = info[kCGWindowNumber as String] as? CGWindowID,
                      wid != target.windowID, !windowsBefore.contains(wid),
                      let d = info[kCGWindowBounds as String],
                      let r = CGRect(dictionaryRepresentation: d as! CFDictionary),
                      r.width > 100, r.height > 80, vd.bounds.intersects(r) else { continue }
                sheetUnion = sheetUnion.isNull ? r : sheetUnion.union(r)
            }
        }

        clampedChildWindows.formIntersection(seen)

        var (desired, desiredDraw) = baseViewport()
        if !sheetUnion.isNull, let vd {
            let clamped = sheetUnion.insetBy(dx: -4, dy: -4).intersection(vd.bounds)
            if clamped.width > contentRect.width + 2 {
                // Sheet's macOS minimum width exceeds a narrow split pane (e.g. 892pt NSOpenPanel in a 513pt Retina split):
                // show the ENTIRE sheet with uniform aspect-fit (zero stretching, all file names + Cancel/Open visible!).
                desired = clamped
                let k = min(contentRect.width / max(desired.width, 1), contentRect.height / max(desired.height, 1))
                desiredDraw = CGSize(width: max(2, (desired.width * k).rounded(.down)), height: max(2, (desired.height * k).rounded(.down)))
            } else if clamped.maxY > contentRect.maxY + 2 {
                // Fits horizontally -> pure 1:1 integer vertical pan (zero scaling!) so bottom buttons are always visible.
                let panY = clamped.maxY - contentRect.maxY
                let maxOriginY = max(contentRect.minY, vd.bounds.maxY - contentRect.height)
                desired.origin.y = min(maxOriginY, (contentRect.minY + panY).rounded(.up))
            }
        }
        if abs(desired.minX - activeCaptureRect.minX) > 1 || abs(desired.minY - activeCaptureRect.minY) > 1 ||
           abs(desired.width - activeCaptureRect.width) > 1 || abs(desired.height - activeCaptureRect.height) > 1 ||
           abs(desiredDraw.width - activeDrawSize.width) > 1 || abs(desiredDraw.height - activeDrawSize.height) > 1 {
            activeCaptureRect = desired
            activeDrawSize = desiredDraw
            let cleared = desiredDraw.width < contentRect.width - 1 || desiredDraw.height < contentRect.height - 1
            pump.queue.async { [weak self] in
                guard let self else { return }
                self.renderer.fillRoundedCorners = !cleared && abs(self.expectedFrame.width - self.contentRect.width) <= 8
                if cleared {
                    self.tty.write("\u{1b}_Ga=d,d=A,q=2\u{1b}\\\u{1b}[2J")
                }
            }
            if debugInput { log("capture viewport -> \(activeCaptureRect) draw=\(activeDrawSize)") }
            inputTap?.setLayout(layoutForTap())
            updateCapture(displayCaptureConfig())
        }
    }

    private func keepHostFront(after app: NSRunningApplication) {
        let deadline = Date().addingTimeInterval(1.5)
        while !app.isTerminated, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        for _ in 0..<10 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            guard SkyLight.frontmostPID() != hostPID else { continue }
            NSRunningApplication(processIdentifier: hostPID)?.activate()
            log("\(appName) quit and another app became active: made the terminal active again")
            return
        }
    }

    func shutdown(message: String?) {
        guard !shuttingDown else { return }
        shuttingDown = true
        pendingSwapWork?.cancel()
        for obs in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        wakeObservers.removeAll()
        target.stopPositionLock()
        Agent.unregister()

        let avoidBounds = vd?.bounds ?? .zero
        if launchedByUs && !opts.keepRunning {
            let hostWasFront = hostPID > 0 && SkyLight.frontmostPID() == hostPID
            let app = NSRunningApplication(processIdentifier: target.pid)
            app?.terminate()
            // Wait for the app to quit without flashing slow-quitting apps onto the real screen;
            // only move the window back if a Save/modal sheet appears or it is still alive after ~2 s.
            if let app {
                let quitDeadline = Date().addingTimeInterval(2.0)
                while !app.isTerminated && !target.hasSheet(), Date() < quitDeadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
                if !app.isTerminated {
                    if target.state() != .gone { target.restoreFrame(avoiding: avoidBounds) }
                } else if hostWasFront {
                    keepHostFront(after: app)
                }
            }
        } else if target.openedForPane {
            target.close()
            let closeDeadline = Date().addingTimeInterval(1.5)
            while target.state() != .gone && !target.hasSheet(), Date() < closeDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            if target.state() != .gone {
                target.restoreFrame(avoiding: avoidBounds)
            }
        } else {
            target.restoreFrame(avoiding: avoidBounds)
        }

        renderer?.cleanup()
        tty.write("\u{1b}[?1004l\u{1b}[?1016l\u{1b}[?1006l\u{1b}[?1003l\u{1b}_Ga=d,d=A,q=2\u{1b}\\\u{1b}[?25h\u{1b}[?1049l")
        tty.restore()
        log("exit frames=\(renderer?.framesDrawn ?? 0) uploads=\(renderer?.uploads ?? 0) \(message ?? "")")
        if let message { FileHandle.standardError.write(Data("terminal-app: \(message)\n".utf8)) }

        Task {
            await capture.stop()
            self.vd?.release()
            exit(0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.vd?.release()
            exit(0)
        }
    }
}

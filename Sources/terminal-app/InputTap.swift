import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

/// The pane's mouse and keyboard, without ever activating the app: Rex (or Ghostty, kitty)
/// stays the active app, so Stage Manager never shelves it and cmd+tab and the host's own
/// shortcuts keep working. Events over the pane are swallowed and posted straight to the app
/// (`SLEventPostToPid`), which is told locally that it's active and its window is key.
///
/// The tap's callback only decides (swallow or pass) from cached geometry and never waits on
/// the WindowServer: under load a WindowServer round trip can take 50-250 ms, and a tap that's
/// slow to answer is switched off by macOS, letting clicks and keys slip past. Everything that
/// can wait (which of the app's windows is under the click, title bar checks, posting) happens
/// in order on the delivery queue.
final class InputTap: @unchecked Sendable {
    struct Layout {
        /// Captured rectangle on the virtual display (the pane's area, or wider when a sheet is fitted in).
        var content = CGRect.zero
        /// Visible pane size in points (hit-testing and coordinate mapping).
        var paneSize = CGSize.zero
        var window = CGRect.zero
        var closeButton = CGRect.null
        /// Height of the window's title bar and toolbar (from its close button and toolbar).
        var titleBand: CGFloat = 28
    }

    struct Chord: Hashable { let flags: UInt64; let key: String }

    private struct State {
        var hostPID: pid_t = 0
        var hostWindow: CGWindowID = 0
        /// The host window's frame and the windows above it (menus, other apps, notifications),
        /// refreshed in the background: the tap never asks the WindowServer.
        var hostFrame = CGRect.null
        var covering: [CGRect] = []
        var targetWindow: CGWindowID = 0
        var offset: CGPoint?
        var layout = Layout()
        var paneFocused = true
        var released = false
        var hostChords: Set<Chord> = []
    }

    /// A press over the pane, from down to up (tap thread).
    private struct Gesture {
        let button: Int64
        let hostOrigin: CGPoint
        /// The press also went to the host (to focus the pane), so its release does too.
        let hostSawPress: Bool
        /// Where the pane was at the press: a drag and its release map the same way even if the
        /// pane's place is re-learnt meanwhile (a dropped release leaves the app holding the button).
        let offset: CGPoint
        let layout: Layout
        /// AppKit pairs a press with its drags and release by event number.
        let number: Int64
    }

    /// Where a gesture's events go (delivery queue).
    private struct Delivery {
        let dest: pid_t
        let window: CGWindowID
        let windowOrigin: CGPoint
        let dropped: Bool
        /// A left press, maybe on text (see `placeCaret`), and where.
        var wantsText = false
        var point = CGPoint.zero
        var dragged = false
    }

    private struct RemotePanelCache {
        let hostWID: CGWindowID
        let at: TimeInterval
        let xpcPID: pid_t
        let xpcWID: CGWindowID
        let xpcOrigin: CGPoint
    }

    private let targetPID: pid_t
    private let enableHover: Bool
    private let onClose: () -> Void
    private let onRelease: () -> Void
    private let onPress: () -> Void
    var onCloseButton: () -> Void = {}
    var onCalibrated: (() -> Void)?

    private let state: OSAllocatedUnfairLock<State>
    private let appAX: AXUIElement
    private var tap: CFMachPort?
    private var darwinObserverRegistered = false

    // Tap thread only.
    private var gesture: Gesture?
    private var gestureNumber: Int64 = 0
    private var lastHoverAt: TimeInterval = 0

    // Delivery queue only.
    private let deliverQueue = DispatchQueue(label: "terminal-app.deliver", qos: .userInteractive)
    private var delivery: Delivery?
    private var lastKeyTarget: (pid: pid_t, wid: CGWindowID)?
    private var awakeWindows = Set<CGWindowID>()
    /// Delivery queue only: menu shortcuts per app, and keys whose key up is dropped.
    private var menuCache: [pid_t: (items: [Agent.MenuShortcut: AXUIElement], at: TimeInterval)] = [:]
    private var pressedShortcutKeys = Set<Int>()
    private var remotePanelCache: RemotePanelCache?
    private var scrollTarget: (at: TimeInterval, pid: pid_t, wid: CGWindowID, origin: CGPoint)?
    private var keyTargetCheckedAt: TimeInterval = 0
    private var lastKeyAt: TimeInterval = 0
    private let pendingHover = OSAllocatedUnfairLock<CGPoint?>(initialState: nil)
    /// When a left press was let through because the pane's place wasn't known.
    private let missedPress = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)
    /// An open gesture (button, since when), for the watch on lost releases; the tap's run loop.
    private let openGesture = OSAllocatedUnfairLock<(button: Int64, since: TimeInterval)?>(initialState: nil)
    private var tapRunLoop: CFRunLoop?

    // Input queue only (calibration).
    private var lastSampleOffset: CGPoint?

    private let refresher = DispatchQueue(label: "terminal-app.geometry", qos: .userInitiated)
    private var refreshTimer: DispatchSourceTimer?

    private static let focusNotification = "com.github.frkcn.terminal-app.pane-focused" as CFString
    private static let activePaneFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/terminal-app/active-pane")

    private static let keyNames: [Int64: String] = [
        36: "enter", 48: "tab", 49: "space", 51: "backspace", 53: "esc",
        123: "left", 124: "right", 125: "down", 126: "up",
    ]

    init(
        hostPID: pid_t,
        hostWindow: CGWindowID,
        targetPID: pid_t,
        targetWindow: CGWindowID,
        enableHover: Bool,
        onClose: @escaping () -> Void,
        onRelease: @escaping () -> Void,
        onPress: @escaping () -> Void
    ) {
        self.targetPID = targetPID
        self.enableHover = enableHover
        self.onClose = onClose
        self.onRelease = onRelease
        self.onPress = onPress
        self.state = OSAllocatedUnfairLock(initialState: State(hostPID: hostPID, hostWindow: hostWindow, targetWindow: targetWindow))
        self.appAX = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(self.appAX, 0.05)
    }

    var isCalibrated: Bool { state.withLock { $0.offset != nil } }
    var currentHostWindow: CGWindowID { state.withLock { $0.hostWindow } }

    func setLayout(_ l: Layout) { state.withLock { $0.layout = l } }
    func setTargetWindow(_ id: CGWindowID) {
        state.withLock { $0.targetWindow = id }
        deliverQueue.async { [self] in lastKeyTarget = (targetPID, id) }
    }
    func setHostChords(_ chords: Set<Chord>) { state.withLock { $0.hostChords = chords } }
    func setPaneFocused(_ focused: Bool) {
        let changed = state.withLock { s -> Bool in
            let prev = s.paneFocused
            s.paneFocused = focused
            if !focused { s.released = false }
            return focused && !prev
        }
        if changed { broadcastFocusClaim() }
    }

    func invalidate() {
        lastSampleOffset = nil
        state.withLock { $0.offset = nil }
    }

    deinit {
        refreshTimer?.cancel()
        if darwinObserverRegistered {
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                CFNotificationName(Self.focusNotification),
                nil
            )
        }
    }

    private func registerFocusCoordination() {
        guard !darwinObserverRegistered else { return }
        darwinObserverRegistered = true
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let tap = Unmanaged<InputTap>.fromOpaque(observer).takeUnretainedValue()
                tap.handleExternalFocusClaim()
            },
            Self.focusNotification,
            nil,
            .deliverImmediately
        )
        broadcastFocusClaim()
    }

    /// Off the tap's thread: a file write can stall, and a slow tap is switched off.
    private func broadcastFocusClaim() {
        focusQueue.async {
            try? FileManager.default.createDirectory(at: Self.activePaneFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? "\(getpid())".write(to: Self.activePaneFile, atomically: true, encoding: .utf8)
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(Self.focusNotification), nil, nil, true)
        }
    }
    private let focusQueue = DispatchQueue(label: "terminal-app.focus-claim")

    private func handleExternalFocusClaim() {
        guard let text = try? String(contentsOf: Self.activePaneFile, encoding: .utf8),
              let owner = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              owner != getpid() else { return }
        state.withLock {
            $0.paneFocused = false
            $0.released = false
        }
    }

    // MARK: - Geometry (background)

    /// The host window's frame and what covers it, in one WindowServer query, off the tap thread.
    private func refreshGeometry() {
        refresher.async { [self] in
            let wid = state.withLock { $0.hostWindow }
            guard wid != 0 else { return }
            let infos = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .optionIncludingWindow], wid) as? [[String: Any]] ?? []
            var frame = CGRect.null
            var covering: [CGRect] = []
            for i in infos {
                guard let d = i[kCGWindowBounds as String], let r = CGRect(dictionaryRepresentation: d as! CFDictionary) else { continue }
                if (i[kCGWindowNumber as String] as? CGWindowID) == wid { frame = r; continue }
                // Invisible full-screen overlays (the Dock's, Stage Manager's) don't cover anything.
                let owner = i[kCGWindowOwnerName as String] as? String ?? ""
                if ["Window Server", "Dock", "WindowManager"].contains(owner) { continue }
                if (i[kCGWindowAlpha as String] as? Double ?? 1) < 0.01 { continue }
                covering.append(r)
            }
            let (f, c) = (frame, covering)
            state.withLock { s in
                if !f.isNull { s.hostFrame = f }
                s.covering = c
            }
        }
    }

    /// If `cursor` is over the pane (and nothing covers it there): the point in the pane and the
    /// host window's origin. From cached state only.
    private func paneHit(_ cursor: CGPoint, _ s: State) -> (pane: CGPoint, hostOrigin: CGPoint, size: CGSize)? {
        let size = s.layout.paneSize.width > 0 ? s.layout.paneSize : s.layout.content.size
        guard let off = s.offset, size.width > 0, !s.hostFrame.isNull, s.hostFrame.contains(cursor),
              !s.covering.contains(where: { $0.contains(cursor) }) else { return nil }
        let p = CGPoint(x: cursor.x - s.hostFrame.minX - off.x, y: cursor.y - s.hostFrame.minY - off.y)
        guard p.x >= 0, p.y >= 0, p.x < size.width, p.y < size.height else { return nil }
        return (p, s.hostFrame.origin, size)
    }

    /// A mouse report from the terminal at pane point `p` (points) while the cursor is at
    /// `cursor`; `exact` for presses. Runs on the input queue, where waiting is fine.
    func calibrate(panePoint p: CGPoint, cursor: CGPoint, exact: Bool) {
        guard let top = SkyLight.findWindow(at: cursor),
              top.pid == state.withLock({ $0.hostPID }) || HostTerminal.matchesPID(top.pid) else { return }
        let off = CGPoint(x: (top.windowPoint.x - p.x).rounded(), y: (top.windowPoint.y - p.y).rounded())
        let hostFrameNow = SkyLight.windowBounds(top.windowID) ?? .null
        let already = state.withLock { $0.offset }
        // A press the tap had to let through (it didn't know where the pane was yet): Rex got it
        // and reported it, so it's replayed into the app once the pane's place is known.
        let replay = exact && missedPress.withLock { m -> Bool in
            defer { m = nil }
            return m.map { ProcessInfo.processInfo.systemUptime - $0 < 1 } ?? false
        }
        defer { if replay { replayClick(panePoint: p) } }
        if let already {
            let tol: CGFloat = exact ? 2 : 4
            if abs(already.x - off.x) <= tol, abs(already.y - off.y) <= tol {
                lastSampleOffset = off
                return
            }
            if !exact {
                // Two motion samples in a row must agree before moving an existing calibration.
                let stable = lastSampleOffset.map { abs($0.x - off.x) <= 2 && abs($0.y - off.y) <= 2 } ?? false
                lastSampleOffset = off
                guard stable else { return }
            }
        }
        lastSampleOffset = off
        let wasNil = state.withLock { s -> Bool in
            let was = s.offset == nil
            s.hostPID = top.pid
            if !hostFrameNow.isNull { s.hostFrame = hostFrameNow }
            s.hostWindow = top.windowID
            s.offset = off
            return was
        }
        refreshGeometry()
        if debugInput { log("pane calibrated: offset \(off) in window \(top.windowID)") }
        if wasNil, let cb = onCalibrated {
            onCalibrated = nil
            DispatchQueue.main.async(execute: cb)
        }
    }

    func start() {
        registerFocusCoordination()
        let timer = DispatchSource.makeTimerSource(queue: refresher)
        timer.schedule(deadline: .now(), repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.refreshGeometry(); self?.watchForLostRelease() }
        timer.resume()
        refreshTimer = timer

        // Wake the app's window now (it's told it's active and its window is key), not on the
        // first press: AppKit spends that press making the window key, so a first drag selected
        // nothing.
        let wid = state.withLock { $0.targetWindow }
        deliverQueue.async { [self] in
            if awakeWindows.insert(wid).inserted { SkyLight.silentActivate(pid: targetPID, windowID: wid) }
        }

        let t = Thread { [self] in
            var mask: CGEventMask = 0
            for type: CGEventType in [
                .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                .rightMouseDown, .rightMouseDragged, .rightMouseUp,
                .otherMouseDown, .otherMouseDragged, .otherMouseUp,
                .scrollWheel, .keyDown, .keyUp, .flagsChanged,
            ] {
                mask |= 1 << type.rawValue
            }
            if enableHover { mask |= 1 << CGEventType.mouseMoved.rawValue }

            let refcon = Unmanaged.passUnretained(self).toOpaque()
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, refcon in
                    let t0 = ProcessInfo.processInfo.systemUptime
                    let r = Unmanaged<InputTap>.fromOpaque(refcon!).takeUnretainedValue().handle(type, event)
                    if debugInput, ProcessInfo.processInfo.systemUptime - t0 > 0.005 {
                        log(String(format: "slow tap callback: %.1fms for event type %d", (ProcessInfo.processInfo.systemUptime - t0) * 1000, type.rawValue))
                    }
                    return r
                },
                userInfo: refcon
            ) else {
                log("event tap unavailable: check Accessibility permission")
                return
            }
            self.tap = tap
            tapRunLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        t.name = "terminal-app.input-tap"
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func pass(_ e: CGEvent) -> Unmanaged<CGEvent>? { Unmanaged.passUnretained(e) }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            log("event tap disabled (\(type == .tapDisabledByTimeout ? "timeout" : "user input")): re-enabling")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass(event)
        case .keyDown, .keyUp, .flagsChanged: return handleKey(type, event)
        case .scrollWheel: return handleScroll(event)
        case .mouseMoved: return handleHover(event)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return handleDrag(event)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return handleMouseButton(type, event)
        default: return pass(event)
        }
    }

    // MARK: - Mouse

    private func handleMouseButton(_ type: CGEventType, _ e: CGEvent) -> Unmanaged<CGEvent>? {
        let button = e.getIntegerValueField(.mouseEventButtonNumber)
        let isDown = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
        if debugInput, isDown { log("tap press at \(Int(e.location.x)),\(Int(e.location.y)) focused=\(state.withLock { $0.paneFocused })") }

        if isDown { endLostGesture(at: e.location) }
        if !isDown {
            if debugInput { log("tap release at \(Int(e.location.x)),\(Int(e.location.y)) gesture=\(gesture.map { "\($0.number) button \($0.button)" } ?? "none") button \(button)") }
            guard let g = gesture, g.button == button else { return pass(e) }
            gesture = nil
            openGesture.withLock { $0 = nil }
            forward(e, g, ending: true)
            return g.hostSawPress ? pass(e) : nil
        }

        let s = state.withLock { $0 }
        guard let hit = paneHit(e.location, s) else {
            // Another pane, another app or window: the keyboard goes with the click. (Or the
            // pane's place isn't known yet: the terminal reports the press, and it's replayed.)
            state.withLock { $0.paneFocused = false }
            if type == .leftMouseDown, s.offset == nil || s.hostFrame.isNull {
                missedPress.withLock { $0 = ProcessInfo.processInfo.systemUptime }
            }
            if debugInput {
                let covered = s.covering.filter { $0.contains(e.location) }
                log("press passed at \(e.location): offset \(s.offset.map { "\($0)" } ?? "-") hostWindow \(s.hostWindow) hostFrame \(s.hostFrame) covered by \(covered) pane \(s.layout.paneSize)")
            }
            return pass(e)
        }

        let wasFocused = state.withLock { st -> Bool in
            let prev = st.paneFocused
            st.paneFocused = true
            st.released = false
            return prev
        }
        if !wasFocused { broadcastFocusClaim() }
        DispatchQueue.main.async(execute: onPress)
        gestureNumber += 1
        let number = gestureNumber
        gesture = Gesture(button: button, hostOrigin: hit.hostOrigin, hostSawPress: !wasFocused,
                          offset: s.offset ?? .zero, layout: s.layout, number: number)
        openGesture.withLock { $0 = (button, ProcessInfo.processInfo.systemUptime) }

        let mapped = mapPanePoint(paneX: hit.pane.x, paneY: hit.pane.y, paneSize: hit.size, content: s.layout.content)
        guard let ev = e.copy() else { return nil }
        let isLeftDown = type == .leftMouseDown
        deliverQueue.async { [self] in
            let st = state.withLock { $0 }
            let top = SkyLight.findWindow(at: mapped)
            // The close button (only when the main window is the one there, not a panel over it).
            if top == nil || top?.windowID == st.targetWindow, st.layout.closeButton.insetBy(dx: -2, dy: -2).contains(mapped) {
                delivery = Delivery(dest: 0, window: 0, windowOrigin: .zero, dropped: true)
                if isLeftDown { DispatchQueue.main.async(execute: onCloseButton) }
                return
            }
            let dest = resolveDestination(hit: top, mapped: mapped, s: st)
            // Title bar and window edges: AppKit would drag the window off the pane with the cursor.
            if isLeftDown, dest.pid == targetPID, dest.wid == st.targetWindow,
               isDraggableFrame(mapped: mapped, winLoc: dest.winLoc, windowFrame: st.layout.window, titleBand: st.layout.titleBand) {
                delivery = Delivery(dest: 0, window: 0, windowOrigin: .zero, dropped: true)
                if debugInput { log("swallowed title bar/edge press at \(dest.winLoc)") }
                return
            }
            if !awakeWindows.contains(dest.wid) {
                awakeWindows.insert(dest.wid)
                if dest.pid != targetPID, let hostWID = top?.windowID, awakeWindows.insert(hostWID).inserted {
                    SkyLight.silentActivate(pid: targetPID, windowID: hostWID)
                }
                SkyLight.silentActivate(pid: dest.pid, windowID: dest.wid)
            }
            SkyLight.markActive(pid: dest.pid, windowID: dest.wid)
            if let fresh = Self.freshMouse(like: ev, at: mapped, number: number) {
                SkyLight.postEvent(fresh, toPid: dest.pid, windowID: dest.wid, windowLocation: dest.winLoc)
            }
            // Nothing slow here: the release is queued behind this.
            delivery = Delivery(dest: dest.pid, window: dest.wid, windowOrigin: CGPoint(x: mapped.x - dest.winLoc.x, y: mapped.y - dest.winLoc.y), dropped: false,
                                wantsText: isLeftDown, point: mapped)
            lastKeyTarget = (dest.pid, dest.wid)
            if debugInput { log("click -> pid=\(dest.pid) wid=\(dest.wid) local=\(dest.winLoc) at \(mapped)") }
        }
        // A click that moves Rex's focus to this pane also goes to Rex (it highlights the pane).
        return wasFocused ? nil : pass(e)
    }

    /// A left click at pane point `p`, delivered like one that came through the tap.
    private func replayClick(panePoint p: CGPoint) {
        let s = state.withLock { $0 }
        let size = s.layout.paneSize.width > 0 ? s.layout.paneSize : s.layout.content.size
        guard size.width > 0 else { return }
        state.withLock { $0.paneFocused = true; $0.released = false }
        let mapped = mapPanePoint(paneX: p.x, paneY: p.y, paneSize: size, content: s.layout.content)
        deliverQueue.async { [self] in
            let st = state.withLock { $0 }
            let top = SkyLight.findWindow(at: mapped)
            if top == nil || top?.windowID == st.targetWindow, st.layout.closeButton.insetBy(dx: -2, dy: -2).contains(mapped) {
                DispatchQueue.main.async(execute: onCloseButton)
                return
            }
            let dest = resolveDestination(hit: top, mapped: mapped, s: st)
            if dest.pid == targetPID, dest.wid == st.targetWindow,
               isDraggableFrame(mapped: mapped, winLoc: dest.winLoc, windowFrame: st.layout.window, titleBand: st.layout.titleBand) { return }
            if awakeWindows.insert(dest.wid).inserted { SkyLight.silentActivate(pid: dest.pid, windowID: dest.wid) }
            SkyLight.markActive(pid: dest.pid, windowID: dest.wid)
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                guard let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: mapped, mouseButton: .left) else { continue }
                ev.setIntegerValueField(.mouseEventClickState, value: 1)
                SkyLight.postEvent(ev, toPid: dest.pid, windowID: dest.wid, windowLocation: dest.winLoc)
            }
            lastKeyTarget = (dest.pid, dest.wid)
            if debugInput { log("replayed first click -> pid=\(dest.pid) wid=\(dest.wid) local=\(dest.winLoc)") }
        }
        DispatchQueue.main.async(execute: onPress)
    }

    /// A fresh mouse event like `e` (type, button, click count, modifiers, pressure) at `p`:
    /// a copy of the real event carries the terminal's routing fields, and the app drops some.
    private static func freshMouse(like e: CGEvent, at p: CGPoint, number: Int64) -> CGEvent? {
        let button = CGMouseButton(rawValue: UInt32(e.getIntegerValueField(.mouseEventButtonNumber))) ?? .left
        guard let n = CGEvent(mouseEventSource: nil, mouseType: e.type, mouseCursorPosition: p, mouseButton: button) else { return nil }
        let isUp = e.type == .leftMouseUp || e.type == .rightMouseUp || e.type == .otherMouseUp
        let isDrag = e.type == .leftMouseDragged || e.type == .rightMouseDragged || e.type == .otherMouseDragged
        n.setIntegerValueField(.mouseEventNumber, value: number)
        n.setIntegerValueField(.mouseEventClickState, value: e.getIntegerValueField(.mouseEventClickState))
        let pressure = e.getDoubleValueField(.mouseEventPressure)
        n.setDoubleValueField(.mouseEventPressure, value: isUp ? 0 : (pressure > 0 ? pressure : 1))
        // Only drags move: a press or release with a delta reads as the start of a window drag.
        n.setIntegerValueField(.mouseEventDeltaX, value: isDrag ? e.getIntegerValueField(.mouseEventDeltaX) : 0)
        n.setIntegerValueField(.mouseEventDeltaY, value: isDrag ? e.getIntegerValueField(.mouseEventDeltaY) : 0)
        n.flags = e.flags
        return n
    }

    /// A fresh key event like `e` (key, characters, modifiers, repeat), for the same reason.
    /// The character of a cmd shortcut, as menus list it ("b" for cmd+b and cmd+shift+b).
    private static func shortcutCharacter(_ e: CGEvent, flags: CGEventFlags) -> String? {
        let code = e.getIntegerValueField(.keyboardEventKeycode)
        if let name = keyNames[code] { return name.count == 1 ? name : nil }
        // option changes the character (cmd+opt+b gives "∫"): the US letter for the key instead
        if flags.contains(.maskAlternate) { return usLetters[code] }
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        e.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &chars)
        let s = String(utf16CodeUnits: chars, count: length).lowercased()
        return s.count == 1 ? s : usLetters[code]
    }
    private static let usLetters: [Int64: String] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v", 11: "b", 12: "q",
        13: "w", 14: "e", 15: "r", 16: "y", 17: "t", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5",
        24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 31: "o", 32: "u", 34: "i", 35: "p", 37: "l",
        38: "j", 40: "k", 43: ",", 44: "/", 45: "n", 46: "m", 47: ".",
    ]

    /// The app's menu item for a cmd shortcut, from a per-app cache (built once, rebuilt on a
    /// miss at most every 5 s: menus can change).
    private func menuItem(pid: pid_t, key: String, flags: CGEventFlags) -> AXUIElement? {
        var want = 0
        if flags.contains(.maskShift) { want |= 1 }
        if flags.contains(.maskAlternate) { want |= 2 }
        if flags.contains(.maskControl) { want |= 4 }
        let k = Agent.MenuShortcut(key: key, modifiers: want)
        let now = ProcessInfo.processInfo.systemUptime
        if let c = menuCache[pid], c.items[k] != nil || now - c.at < 5 { return c.items[k] }
        let items = Agent.menuShortcuts(pid: pid)
        menuCache[pid] = (items, now)
        return items[k]
    }

    private static func freshKey(like e: CGEvent) -> CGEvent? {
        let code = CGKeyCode(e.getIntegerValueField(.keyboardEventKeycode))
        guard let n = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: e.type == .keyDown) else { return nil }
        n.type = e.type
        n.flags = e.flags
        n.setIntegerValueField(.keyboardEventAutorepeat, value: e.getIntegerValueField(.keyboardEventAutorepeat))
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        e.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &chars)
        if length > 0 { n.keyboardSetUnicodeString(stringLength: length, unicodeString: chars) }
        return n
    }

    // MARK: - Text clicks

    private static let textRoles: Set<String> = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, "AXSearchField"]

    /// The text element under `p`, if it's one AppKit edits (text views and fields).
    private func textElement(at p: CGPoint, pid: pid_t) -> AXUIElement? {
        let app = pid == targetPID ? appAX : AXUIElementCreateApplication(pid)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &el) == .success, let el else { return nil }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
        return Self.textRoles.contains(role as? String ?? "") ? el : nil
    }

    /// A click in a text view or field. The app is never active, so to AppKit every click is a
    /// click into a background window: it only tries to make the window key (which can't stick)
    /// and leaves the selection alone. So the selection is set the way the click would have:
    /// the caret at the character (1 click), the word (2), the line (3); shift extends. And the
    /// element gets the keyboard.
    private func placeCaret(in el: AXUIElement, at p: CGPoint, clicks: Int, extend: Bool) {
        func range(_ attr: String, _ param: AXValue) -> CFRange? {
            var out: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(el, attr as CFString, param, &out) == .success, let out else { return nil }
            var r = CFRange()
            return AXValueGetValue(out as! AXValue, .cfRange, &r) ? r : nil
        }
        var pt = p
        guard let pv = AXValueCreate(.cgPoint, &pt), let at = range(kAXRangeForPositionParameterizedAttribute, pv) else { return }
        var sel = CFRange(location: at.location, length: 0)
        switch clicks {
        case 2:
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v) == .success, let s = v as? String {
                let u = Array(s.utf16)
                func isWord(_ i: Int) -> Bool {
                    guard i >= 0, i < u.count, let sc = Unicode.Scalar(u[i]) else { return false }
                    return CharacterSet.alphanumerics.contains(sc) || sc == "_"
                }
                var a = at.location, b = at.location
                while isWord(a - 1) { a -= 1 }
                while isWord(b) { b += 1 }
                sel = CFRange(location: a, length: max(0, b - a))
            }
        case 3...:
            var line: CFTypeRef?
            var idx = at.location
            if let iv = CFNumberCreate(nil, .cfIndexType, &idx),
               AXUIElementCopyParameterizedAttributeValue(el, kAXLineForIndexParameterizedAttribute as CFString, iv, &line) == .success,
               let line, let lr = range(kAXRangeForLineParameterizedAttribute, line as! AXValue) {
                sel = lr
            }
        default:
            if extend {
                var cur: CFTypeRef?
                var r = CFRange()
                if AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &cur) == .success, let cur,
                   AXValueGetValue(cur as! AXValue, .cfRange, &r) {
                    let lo = min(r.location, at.location), hi = max(r.location + r.length, at.location)
                    sel = CFRange(location: lo, length: hi - lo)
                }
            }
        }
        AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if let sv = AXValueCreate(.cfRange, &sel) {
            let err = AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, sv)
            if debugInput { log("text click x\(clicks): selection -> \(sel.location),\(sel.length) (\(err.rawValue))") }
        }
    }

    private func handleDrag(_ e: CGEvent) -> Unmanaged<CGEvent>? {
        guard let g = gesture else { return pass(e) }
        forward(e, g, ending: false)
        return nil
    }

    /// The tap never saw a gesture's release (macOS doesn't promise every event reaches a tap):
    /// sends the app one, or it stays in its drag loop, frozen (it handles nothing else, not even
    /// AppleScript) until some later click.
    private func endLostGesture(at p: CGPoint) {
        guard let g = gesture else { return }
        gesture = nil
        openGesture.withLock { $0 = nil }
        let type: CGEventType = g.button == 0 ? .leftMouseUp : g.button == 1 ? .rightMouseUp : .otherMouseUp
        guard let up = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p,
                               mouseButton: CGMouseButton(rawValue: UInt32(g.button)) ?? .left) else { return }
        if debugInput { log("release missing for gesture \(g.number): sending one") }
        forward(up, g, ending: true)
    }

    /// A gesture open a while with its button up (its release never reached the tap, and the
    /// pointer hasn't moved since): ends it on the tap's thread, which owns gestures.
    private func watchForLostRelease() {
        guard let open = openGesture.withLock({ $0 }), ProcessInfo.processInfo.systemUptime - open.since > 0.25,
              let button = CGMouseButton(rawValue: UInt32(open.button)),
              !CGEventSource.buttonState(.hidSystemState, button: button), let rl = tapRunLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            self?.endLostGesture(at: CGEvent(source: nil)?.location ?? .zero)
        }
        CFRunLoopWakeUp(rl)
    }

    /// Sends a drag or button-up of the current gesture where its press went.
    private func forward(_ e: CGEvent, _ g: Gesture, ending: Bool) {
        guard let ev = e.copy() else { return }
        let mapped = map(e.location, hostOrigin: g.hostOrigin, offset: g.offset, layout: g.layout)
        let number = g.number
        deliverQueue.async { [self] in
            guard var d = delivery else { if debugInput, ending { log("release dropped: no delivery for gesture \(number)") }; return }
            if ending { delivery = nil } else { d.dragged = true; delivery = d }
            guard !d.dropped else { return }
            if let fresh = Self.freshMouse(like: ev, at: mapped, number: number) {
                SkyLight.postEvent(fresh, toPid: d.dest, windowID: d.window, windowLocation: CGPoint(x: mapped.x - d.windowOrigin.x, y: mapped.y - d.windowOrigin.y))
            }
            if debugInput, ending { log("release -> pid=\(d.dest) wid=\(d.window) at \(mapped) dragged=\(d.dragged) from host \(ev.location)") }
            if ending, !d.dragged, d.wantsText {
                // After AppKit has handled the click itself (it puts the old selection back).
                let clicks = Int(ev.getIntegerValueField(.mouseEventClickState)), extend = ev.flags.contains(.maskShift), point = d.point
                let pid = d.dest
                deliverQueue.asyncAfter(deadline: .now() + 0.08) { [self] in
                    guard let text = textElement(at: point, pid: pid) else { return }
                    placeCaret(in: text, at: point, clicks: clicks, extend: extend)
                }
            }
        }
    }

    private func handleScroll(_ e: CGEvent) -> Unmanaged<CGEvent>? {
        let s = state.withLock { $0 }
        guard let hit = paneHit(e.location, s), let ev = e.copy() else { return pass(e) }
        let mapped = mapPanePoint(paneX: hit.pane.x, paneY: hit.pane.y, paneSize: hit.size, content: s.layout.content)
        deliverQueue.async { [self] in
            let now = ProcessInfo.processInfo.systemUptime
            // Which window is under the wheel, looked up again at most every 120 ms.
            if scrollTarget == nil || now - scrollTarget!.at > 0.12 {
                let st = state.withLock { $0 }
                let dest = resolveDestination(hit: SkyLight.findWindow(at: mapped), mapped: mapped, s: st)
                scrollTarget = (now, dest.pid, dest.wid, CGPoint(x: mapped.x - dest.winLoc.x, y: mapped.y - dest.winLoc.y))
            }
            let t = scrollTarget!
            ev.location = mapped
            SkyLight.postEvent(ev, toPid: t.pid, windowID: t.wid, windowLocation: CGPoint(x: mapped.x - t.origin.x, y: mapped.y - t.origin.y))
        }
        return nil
    }

    /// Hover: tooltips and hover highlights. Moves are coalesced (only the newest is sent) and the
    /// real event always continues to the host.
    private func handleHover(_ e: CGEvent) -> Unmanaged<CGEvent>? {
        // A plain move means no button is down: a gesture still open lost its release.
        endLostGesture(at: e.location)
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHoverAt >= 0.016 else { return pass(e) }
        let s = state.withLock { $0 }
        guard let hit = paneHit(e.location, s) else { return pass(e) }
        lastHoverAt = now
        let mapped = mapPanePoint(paneX: hit.pane.x, paneY: hit.pane.y, paneSize: hit.size, content: s.layout.content)
        let first = pendingHover.withLock { p -> Bool in
            defer { p = mapped }
            return p == nil
        }
        if first {
            deliverQueue.async { [self] in
                guard let m = pendingHover.withLock({ p -> CGPoint? in defer { p = nil }; return p }) else { return }
                let st = state.withLock { $0 }
                let dest = resolveDestination(hit: SkyLight.findWindow(at: m), mapped: m, s: st)
                guard let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: m, mouseButton: .left) else { return }
                SkyLight.postEvent(ev, toPid: dest.pid, windowID: dest.wid, windowLocation: dest.winLoc)
            }
        }
        return pass(e)
    }

    /// Resolves the exact `(pid, wid, windowPoint)` for a hit on the virtual display.
    /// When an app opens `NSOpenPanel` / `NSSavePanel`, macOS hosts the actual file browser inside a separate
    /// XPC process (`Open and Save Panel Service`) at identical window bounds; we route directly to that XPC window.
    private func resolveDestination(
        hit: (windowID: CGWindowID, pid: pid_t, windowPoint: CGPoint)?,
        mapped: CGPoint,
        s: State
    ) -> (pid: pid_t, wid: CGWindowID, winLoc: CGPoint) {
        guard let hit, hit.pid == targetPID else {
            return (targetPID, s.targetWindow, CGPoint(x: mapped.x - s.layout.window.minX, y: mapped.y - s.layout.window.minY))
        }
        // Main window fast path (zero extra syscalls)
        if hit.windowID == s.targetWindow {
            return (targetPID, hit.windowID, hit.windowPoint)
        }
        // Secondary window (sheet, modal, or NSOpenPanel/NSSavePanel): check for paired Open/Save Panel Service XPC
        let now = ProcessInfo.processInfo.systemUptime
        if let cache = remotePanelCache, cache.hostWID == hit.windowID, now - cache.at < 0.25 {
            if cache.xpcPID != 0 {
                let origin = SkyLight.windowBounds(cache.xpcWID)?.origin ?? cache.xpcOrigin
                return (cache.xpcPID, cache.xpcWID, CGPoint(x: mapped.x - origin.x, y: mapped.y - origin.y))
            }
            return (targetPID, hit.windowID, hit.windowPoint)
        }
        if let hostBounds = SkyLight.windowBounds(hit.windowID) {
            let infos = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
            for info in infos {
                guard (info[kCGWindowOwnerName as String] as? String) == "Open and Save Panel Service",
                      let xpcPID = info[kCGWindowOwnerPID as String] as? pid_t,
                      let xpcWID = info[kCGWindowNumber as String] as? CGWindowID,
                      let d = info[kCGWindowBounds as String],
                      let r = CGRect(dictionaryRepresentation: d as! CFDictionary),
                      r.width > 100,
                      (abs(r.minX - hostBounds.minX) < 16 && abs(r.minY - hostBounds.minY) < 40)
                          || (abs(r.midX - hostBounds.midX) < 16 && abs(r.midY - hostBounds.midY) < 40) else { continue }
                remotePanelCache = RemotePanelCache(hostWID: hit.windowID, at: now, xpcPID: xpcPID, xpcWID: xpcWID, xpcOrigin: r.origin)
                return (xpcPID, xpcWID, CGPoint(x: mapped.x - r.minX, y: mapped.y - r.minY))
            }
        }
        remotePanelCache = RemotePanelCache(hostWID: hit.windowID, at: now, xpcPID: 0, xpcWID: 0, xpcOrigin: .zero)
        return (targetPID, hit.windowID, hit.windowPoint)
    }

    // MARK: - Keyboard

    static func chord(_ s: String) -> Chord? {
        var flags: CGEventFlags = []
        var key = ""
        for part in s.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init) {
            switch part {
            case "cmd", "command", "super": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            case "": key = "+"
            default: key = part
            }
        }
        guard !key.isEmpty, !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty else { return nil }
        return Chord(flags: flags.rawValue, key: key)
    }

    private func handleKey(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let s = state.withLock { $0 }
        guard s.paneFocused, !s.released, SkyLight.frontmostPID() == s.hostPID else { return pass(event) }

        let flags = event.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        // Modifier changes go to both: the app needs them, and the system needs to know cmd is
        // held for its own shortcuts (cmd+tab).
        if type == .flagsChanged {
            if let ev = event.copy() {
                deliverQueue.async { [self] in
                    let dest = lastKeyTarget ?? (targetPID, state.withLock { $0.targetWindow })
                    SkyLight.postEvent(Self.freshKey(like: ev) ?? ev, toPid: dest.pid, windowID: dest.wid)
                }
            }
            return pass(event)
        }
        if type == .keyDown {
            if flags == .maskControl && keyCode == 12 { // ctrl+q: close the pane
                DispatchQueue.main.async(execute: onClose)
                return nil
            }
            if flags == .maskControl && keyCode == 53 { // ctrl+esc: keyboard back to the host
                state.withLock { $0.released = true }
                DispatchQueue.main.async(execute: onRelease)
                return nil
            }
            // Minimize, hide and full screen: the pane is the window.
            if (flags == .maskCommand && (keyCode == 46 || keyCode == 4)) || (flags == [.maskControl, .maskCommand] && keyCode == 3) {
                return nil
            }
            // cmd+tab and the host's own shortcuts (its leader key, splits, command palette) go to
            // the host; the keyboard follows them.
            if flags.contains(.maskCommand) && keyCode == 48 { return pass(event) }
            if !s.hostChords.isEmpty {
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &chars)
                let name = Self.keyNames[keyCode] ?? String(utf16CodeUnits: chars, count: length).lowercased()
                if s.hostChords.contains(Chord(flags: flags.rawValue, key: name)) {
                    state.withLock { $0.paneFocused = false }
                    return pass(event)
                }
            }
        }

        guard let ev = event.copy() else { return nil }
        let isDown = type == .keyDown
        let shortcutKey = flags.contains(.maskCommand) ? Self.shortcutCharacter(event, flags: flags) : nil
        deliverQueue.async { [self] in
            let st = state.withLock { $0 }
            // A sheet or Open/Save panel over the middle of the pane gets the keys; once it's gone,
            // the main window again.
            var keyDest = lastKeyTarget ?? (targetPID, st.targetWindow)
            // Looked up again at most every 150 ms: typing doesn't wait on the WindowServer per key.
            let now = ProcessInfo.processInfo.systemUptime
            if st.layout.content.width > 0, now - keyTargetCheckedAt > 0.15 {
                keyTargetCheckedAt = now
                let center = CGPoint(x: st.layout.content.midX, y: st.layout.content.midY)
                if let hit = SkyLight.findWindow(at: center), hit.pid == targetPID, hit.windowID != st.targetWindow {
                    let d = resolveDestination(hit: hit, mapped: center, s: st)
                    keyDest = (d.pid, d.wid)
                } else if keyDest.pid != targetPID || keyDest.wid != st.targetWindow {
                    if SkyLight.windowBounds(keyDest.wid).map({ st.layout.content.intersects($0) }) != true {
                        keyDest = (targetPID, st.targetWindow)
                    }
                }
                lastKeyTarget = keyDest
            }
            if awakeWindows.insert(keyDest.wid).inserted {
                SkyLight.silentActivate(pid: keyDest.pid, windowID: keyDest.wid)
            } else if isDown, now - lastKeyAt > 0.5 {
                SkyLight.markActive(pid: keyDest.pid, windowID: keyDest.wid)
            }
            if isDown { lastKeyAt = now }
            // A cmd shortcut: AppKit only looks in the menus of the active app, and the app is
            // never activated, so its menu item is pressed through Accessibility (the key up too
            // is dropped). Keys that aren't a menu shortcut (cmd+arrows in text) are posted.
            if let shortcutKey {
                if !isDown, pressedShortcutKeys.remove(Int(ev.getIntegerValueField(.keyboardEventKeycode))) != nil { return }
                if isDown, let item = menuItem(pid: keyDest.pid, key: shortcutKey, flags: flags) {
                    pressedShortcutKeys.insert(Int(ev.getIntegerValueField(.keyboardEventKeycode)))
                    let r = AXUIElementPerformAction(item, kAXPressAction as CFString)
                    if debugInput { log("cmd shortcut \(shortcutKey) -> menu item (\(r.rawValue))") }
                    if r == .success { return }
                    menuCache[keyDest.pid] = nil
                }
            }
            SkyLight.postEvent(Self.freshKey(like: ev) ?? ev, toPid: keyDest.pid, windowID: keyDest.wid)
        }
        return nil
    }

    /// Returns true if `(mapped, winLoc)` is on a window resize border or empty draggable titlebar chrome
    /// (allowing real toolbar buttons, tabs, and search fields in the titlebar to remain clickable).
    private func isDraggableFrame(mapped: CGPoint, winLoc: CGPoint, windowFrame: CGRect, titleBand: CGFloat) -> Bool {
        // 1. Outer 4pt resize border of the window
        if windowFrame.contains(mapped), !windowFrame.insetBy(dx: 4, dy: 4).contains(mapped) {
            return true
        }
        // 2. Only the title bar and toolbar (the window's own, not a fixed height: a text view
        //    starts right under a plain title bar).
        guard winLoc.y < titleBand else { return false }

        var el: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(appAX, Float(mapped.x), Float(mapped.y), &el)
        guard err == .success, let el else { return true }

        func str(_ attr: String) -> String {
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(el, attr as CFString, &v)
            return v as? String ?? ""
        }
        let role = str(kAXRoleAttribute)
        let subrole = str(kAXSubroleAttribute)

        // Always block traffic lights (minimize / zoom / fullscreen)
        if [kAXMinimizeButtonSubrole, kAXFullScreenButtonSubrole, kAXZoomButtonSubrole].contains(subrole) {
            return true
        }
        // Allow genuine interactive controls in the titlebar (buttons, tabs, search bar, menus)
        let interactiveRoles: Set<String> = [
            kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
            kAXMenuButtonRole, kAXTextFieldRole, "AXSearchField", "AXTab", "AXLink", kAXMenuItemRole,
        ]
        if interactiveRoles.contains(role) { return false }

        // Check if element itself supports AXPress (excluding container/window/toolbar/group drag surfaces)
        if ![kAXWindowRole, kAXToolbarRole, kAXApplicationRole, kAXGroupRole, "AXWebArea", kAXStaticTextRole].contains(role) {
            var names: CFArray?
            AXUIElementCopyActionNames(el, &names)
            if (names as? [String] ?? []).contains(kAXPressAction) { return false }
        }
        if role == kAXGroupRole, controlByFrame(at: mapped, roles: interactiveRoles) { return false }
        return true
    }

    /// Chrome's hit test answers with a plain group anywhere on its tab strip, so the tab under
    /// the point is found by walking the window's children by frame.
    private func controlByFrame(at p: CGPoint, roles: Set<String>) -> Bool {
        func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
        }
        func holds(_ e: AXUIElement) -> Bool {
            guard let pos = attr(e, kAXPositionAttribute), let size = attr(e, kAXSizeAttribute) else { return false }
            var origin = CGPoint.zero, extent = CGSize.zero
            AXValueGetValue(pos as! AXValue, .cgPoint, &origin)
            AXValueGetValue(size as! AXValue, .cgSize, &extent)
            return CGRect(origin: origin, size: extent).contains(p)
        }
        guard var e = (attr(appAX, kAXWindowsAttribute) as? [AXUIElement])?.first(where: holds) else { return false }
        for _ in 0..<16 {
            guard let next = (attr(e, kAXChildrenAttribute) as? [AXUIElement])?.first(where: holds) else { return false }
            if roles.contains(attr(next, kAXRoleAttribute) as? String ?? "") { return true }
            e = next
        }
        return false
    }

    private func mapPanePoint(paneX: CGFloat, paneY: CGFloat, paneSize: CGSize, content c: CGRect) -> CGPoint {
        let sx = paneSize.width > 0 ? c.width / paneSize.width : 1
        let sy = paneSize.height > 0 ? c.height / paneSize.height : 1
        let x = min(max(paneX * sx, 0), c.width - 1)
        let y = min(max(paneY * sy, 0), c.height - 1)
        return CGPoint(x: c.minX + x, y: c.minY + y)
    }

    private func map(_ p: CGPoint, hostOrigin o: CGPoint, offset off: CGPoint, layout l: Layout) -> CGPoint {
        let pSize = l.paneSize.width > 0 ? l.paneSize : l.content.size
        return mapPanePoint(paneX: p.x - o.x - off.x, paneY: p.y - o.y - off.y, paneSize: pSize, content: l.content)
    }
}

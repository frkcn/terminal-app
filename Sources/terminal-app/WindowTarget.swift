import AppKit
import ApplicationServices
import ScreenCaptureKit

/// One window of a running macOS app: discovery, Accessibility geometry control, state checks, and cleanup.
final class WindowTarget {
    let pid: pid_t
    let windowID: CGWindowID
    private(set) var ax: AXUIElement?
    private(set) var originalSize: CGSize?
    private(set) var originalOrigin: CGPoint?
    private var cache: (rect: CGRect, at: TimeInterval)?
    private let initialFrame: CGRect
    private var posLockObserver: AXObserver?
    private var expectedOriginProvider: (() -> CGPoint)?
    private var settingOwnPosition = false

    var openedForPane = false

    deinit { stopPositionLock() }

    init(pid: pid_t, windowID: CGWindowID, bounds: CGRect) {
        self.pid = pid
        self.windowID = windowID
        self.initialFrame = bounds
        refreshAX()
        let f = ax.flatMap(axFrame) ?? frame(fresh: true)
        originalSize = f.size
        originalOrigin = f.origin
    }

    /// The close button's frame relative to the window's top-left (both read through
    /// Accessibility: the window server's frame can lag behind a move, and mixing the two put
    /// the "close button" over a key of the app after the pane was zoomed).
    func closeButtonOffset() -> CGRect {
        guard let ax, let win = axFrame(ax) else { return .null }
        var b: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXCloseButtonAttribute as CFString, &b) == .success, let b,
              let r = axFrame(b as! AXUIElement) else { return .null }
        return r.offsetBy(dx: -win.minX, dy: -win.minY)
    }

    func close() {
        guard let ax else { return }
        var b: CFTypeRef?
        if AXUIElementCopyAttributeValue(ax, kAXCloseButtonAttribute as CFString, &b) == .success, let b {
            AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString)
        }
    }

    func refreshAX() {
        ax = nil
        let app = AXUIElementCreateApplication(pid)
        // Enables full Accessibility tree in Electron/Chromium apps (e.g. VS Code) so titlebar buttons are distinguishable from drag regions.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var candidates: [AXUIElement] = []
        for attr in [kAXWindowsAttribute, kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, attr as CFString, &v) == .success, let v else { continue }
            if let list = v as? [AXUIElement] { candidates += list }
            else if CFGetTypeID(v) == AXUIElementGetTypeID() { candidates.append(v as! AXUIElement) }
        }
        for w in candidates {
            var id: CGWindowID = 0
            if _AXUIElementGetWindow(w, &id) == .success, id == windowID {
                AXUIElementSetMessagingTimeout(w, 0.25)
                ax = w
                return
            }
        }
    }

    func axFrame(_ w: AXUIElement) -> CGRect? {
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success,
              let pv, let sv else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    func info() -> [String: Any]? {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first
    }

    func frame(fresh: Bool = false) -> CGRect {
        let now = Date().timeIntervalSinceReferenceDate
        if !fresh, let c = cache, now - c.at < 0.25 { return c.rect }
        guard let dict = info()?[kCGWindowBounds as String] as! CFDictionary?,
              let rect = CGRect(dictionaryRepresentation: dict) else { return cache?.rect ?? initialFrame }
        cache = (rect, now)
        return rect
    }

    @discardableResult
    func setSize(_ size: CGSize) -> Bool {
        guard let ax else { return false }
        var s = size
        guard let v = AXValueCreate(.cgSize, &s) else { return false }
        cache = nil
        return AXUIElementSetAttributeValue(ax, kAXSizeAttribute as CFString, v) == .success
    }

    @discardableResult
    func setPosition(_ point: CGPoint) -> Bool {
        guard let ax else { return false }
        var p = point
        guard let v = AXValueCreate(.cgPoint, &p) else { return false }
        cache = nil
        settingOwnPosition = true
        defer { settingOwnPosition = false }
        return AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, v) == .success
    }

    /// Instantaneously snaps the hosted window back if a titlebar drag or app tries to move it off its pane slot.
    func startPositionLock(expectedOrigin: @escaping () -> CGPoint) {
        stopPositionLock()
        guard let ax else { return }
        expectedOriginProvider = expectedOrigin
        var obs: AXObserver?
        let err = AXObserverCreate(pid, { _, _, _, refcon in
            guard let refcon else { return }
            let target = Unmanaged<WindowTarget>.fromOpaque(refcon).takeUnretainedValue()
            target.handleMovedNotification()
        }, &obs)
        guard err == .success, let obs else { return }
        AXObserverAddNotification(obs, ax, kAXMovedNotification as CFString, Unmanaged.passUnretained(self).toOpaque())
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        posLockObserver = obs
    }

    func stopPositionLock() {
        if let obs = posLockObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            posLockObserver = nil
        }
        expectedOriginProvider = nil
    }

    private func handleMovedNotification() {
        guard !settingOwnPosition, let expected = expectedOriginProvider?() else { return }
        let cur = frame(fresh: true).origin
        if abs(cur.x - expected.x) > 1 || abs(cur.y - expected.y) > 1 {
            if debugInput { log("window moved to \(cur): putting it back at \(expected)") }
            setPosition(expected)
        }
    }

    func titleBandHeight() -> CGFloat {
        guard let ax else { return 28 }
        let top = frame().minY
        var band: CGFloat = 28
        var kids: CFTypeRef?
        AXUIElementCopyAttributeValue(ax, kAXChildrenAttribute as CFString, &kids)
        for k in (kids as? [AXUIElement]) ?? [] {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(k, kAXRoleAttribute as CFString, &role)
            guard (role as? String) == kAXToolbarRole, let f = axFrame(k) else { continue }
            band = max(band, f.maxY - top)
        }
        var close: CFTypeRef?
        if AXUIElementCopyAttributeValue(ax, kAXCloseButtonAttribute as CFString, &close) == .success, let close,
           let f = axFrame(close as! AXUIElement) {
            band = max(band, f.maxY + 6 - top)
        }
        return band
    }

    @discardableResult
    func waitForFrame(timeout: TimeInterval = 0.15, _ done: (CGRect) -> Bool) -> CGRect {
        let deadline = Date().addingTimeInterval(timeout)
        var f = frame(fresh: true)
        while !done(f), Date() < deadline {
            usleep(10_000)
            f = frame(fresh: true)
        }
        return f
    }

    func unminimize() {
        guard let ax else { return }
        AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }

    func leaveFullScreen() {
        if let ax { AXUIElementSetAttributeValue(ax, "AXFullScreen" as CFString, kCFBooleanFalse) }
    }

    /// True if the window currently has an attached sheet (e.g. a "Do you want to save?" prompt).
    func hasSheet() -> Bool {
        guard let ax else { return false }
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(ax, "AXSheets" as CFString, &v) == .success,
           let sheets = v as? [AXUIElement], !sheets.isEmpty {
            return true
        }
        return false
    }

    enum State { case gone, minimized, hidden, fullScreen, shelved, normal }

    func state() -> State {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return .gone }
        guard let ax else { return info() == nil ? .gone : .normal }
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(ax, kAXMinimizedAttribute as CFString, &v)
        if err == .invalidUIElement {
            refreshAX()
            return info() == nil ? .gone : .normal
        }
        if (v as? Bool) == true { return .minimized }
        if app.isHidden { return .hidden }
        v = nil
        if AXUIElementCopyAttributeValue(ax, "AXFullScreen" as CFString, &v) == .success, (v as? Bool) == true { return .fullScreen }
        guard let info = info() else { return .gone }
        guard (info[kCGWindowIsOnscreen as String] as? Bool) == true else { return .shelved }
        if let shown = (info[kCGWindowBounds as String] as! CFDictionary?).flatMap(CGRect.init(dictionaryRepresentation:)),
           let real = axFrame(ax), shown.width < real.width - 4 || shown.height < real.height - 4 { return .shelved }
        return .normal
    }

    func restoreFrame(avoiding r: CGRect) {
        guard var o = originalOrigin else { return }
        if !r.isEmpty && r.contains(o) {
            let main = CGDisplayBounds(CGMainDisplayID())
            o = CGPoint(x: (main.midX - (originalSize?.width ?? 0) / 2).rounded(), y: main.minY + 80)
        }
        setPosition(o)
        waitForFrame(timeout: 0.5) { abs($0.minX - o.x) < 2 && abs($0.minY - o.y) < 2 }
        if let s = originalSize { setSize(s) }
    }

    static func windowIDs(pid: pid_t) -> [CGWindowID] {
        let infos = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return infos.compactMap { i in
            (i[kCGWindowOwnerPID as String] as? pid_t) == pid && (i[kCGWindowLayer as String] as? Int) == 0
                ? i[kCGWindowNumber as String] as? CGWindowID : nil
        }
    }

    static func frontWindow(pid: pid_t, excluding: Set<CGWindowID>, on display: CGRect?) -> WindowTarget? {
        for id in windowIDs(pid: pid) where !excluding.contains(id) {
            let t = WindowTarget(pid: pid, windowID: id, bounds: .zero)
            if t.isDialogOrPanel() { continue }
            if let ax = t.ax, let f = t.axFrame(ax), f.width >= 120, f.height >= 80 {
                if let display, !display.contains(CGPoint(x: f.midX, y: f.minY + 10)) { continue }
                return t
            }
        }
        return nil
    }

    private static let panelTitles: Set<String> = [
        "Open", "Open Folder", "Open File", "Open…", "Save", "Save As", "Save…",
        "Choose Folder", "Select Folder", "Export",
    ]

    private static func score(_ w: SCWindow) -> (Int, Int, CGFloat) {
        ((w.title ?? "").isEmpty ? 0 : 1, w.isOnScreen ? 1 : 0, w.frame.width * w.frame.height)
    }

    static func isOpenSavePanelFrame(_ frame: CGRect, title: String? = nil) -> Bool {
        let isPanelTitle = title.map { panelTitles.contains($0) } ?? false
        let infos = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        let hasService = infos.contains { info in
            guard (info[kCGWindowOwnerName as String] as? String) == "Open and Save Panel Service",
                  let d = info[kCGWindowBounds as String],
                  let r = CGRect(dictionaryRepresentation: d as! CFDictionary),
                  r.width > 100 else { return false }
            let originMatch = abs(r.minX - frame.minX) < 24 && abs(r.minY - frame.minY) < 48
            let centerMatch = abs(r.midX - frame.midX) < 24 && abs(r.midY - frame.midY) < 48
            let sizeMatch = isPanelTitle && abs(r.width - frame.width) <= 8 && abs(r.height - frame.height) <= 48
            return originMatch || centerMatch || sizeMatch || isPanelTitle
        }
        return hasService
    }

    func isDialogOrPanel() -> Bool {
        let f = ax.flatMap(axFrame) ?? frame(fresh: true)
        var title: String?
        if let ax {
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
            if AXUIElementCopyAttributeValue(ax, kAXTitleAttribute as CFString, &v) == .success {
                title = v as? String
            }
        }
        if let title, Self.panelTitles.contains(title) { return true }
        return Self.isOpenSavePanelFrame(f, title: title)
    }

    static func find(pid: pid_t, title: String? = nil, preferNewSince existing: Set<CGWindowID>? = nil) async throws -> WindowTarget {
        let before = existing ?? Set(windowIDs(pid: pid))
        var asked = 0
        for attempt in 0..<40 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let windows = content.windows
                .filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
                .filter { title != nil || !isOpenSavePanelFrame($0.frame, title: $0.title) }
                .filter { title == nil || ($0.title ?? "").localizedCaseInsensitiveContains(title!) }
                .sorted { score($0) > score($1) }
            var targets = windows.map { WindowTarget(pid: pid, windowID: $0.windowID, bounds: $0.frame) }
            if asked > 0 || existing != nil {
                let known = Set(targets.map(\.windowID))
                targets += windowIDs(pid: pid).filter { !before.contains($0) && !known.contains($0) }.map { WindowTarget(pid: pid, windowID: $0, bounds: .zero) }
            }
            if title == nil {
                targets = targets.filter { !$0.isDialogOrPanel() }
            }
            // When the caller opened a specific file/folder via `-- <args>`, wait briefly (~1.5s) for the newly
            // spawned window instead of grabbing an unrelated already-open window of the same app.
            if let existing, attempt < 10 {
                let brandNew = targets.filter { !existing.contains($0.windowID) }
                if !brandNew.isEmpty {
                    targets = brandNew
                } else {
                    try await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }
            }
            let app = NSRunningApplication(processIdentifier: pid)
            let reachable = targets.filter { t in t.ax.flatMap { t.axFrame($0) }.map { $0.width >= 120 && $0.height >= 80 } ?? false }
            let hiddenOK = app?.isHidden == true ? targets.first(where: { $0.frame().width >= 120 }) : nil
            if let t = reachable.first ?? hiddenOK {
                t.openedForPane = (asked > 0 || existing != nil) && !before.contains(t.windowID)
                t.unminimize()
                return t
            }
            if attempt == 0 { log("no window yet for pid \(pid), waiting") }
            if let title, existing == nil, attempt >= 25, app?.isFinishedLaunching == true {
                let openTitles = content.windows
                    .filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
                    .compactMap { $0.title }
                    .filter { !$0.isEmpty }
                let hasMatch = openTitles.contains { $0.localizedCaseInsensitiveContains(title) }
                if !hasMatch, !openTitles.isEmpty {
                    let list = openTitles.map { "\"\($0)\"" }.joined(separator: ", ")
                    throw AppError("the app has no open window titled \"\(title)\" (open windows: \(list))")
                }
            }
            if title == nil, app?.isFinishedLaunching == true {
                if attempt >= 2, app?.isHidden == true {
                    app?.unhide()
                }
                if asked == 0, attempt >= 3, let url = app?.bundleURL {
                    asked = 1
                    log("no window: reopening \(url.lastPathComponent)")
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    p.arguments = ["-g", url.path]
                    try? p.run()
                    p.waitUntilExit()
                } else if asked == 1, attempt >= 10 {
                    asked = 2
                    log("still no window: File > New")
                    pressNewMenuItem(pid: pid)
                }
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        if let title,
           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) {
            let openTitles = content.windows
                .filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
                .compactMap { $0.title }
                .filter { !$0.isEmpty }
            if !openTitles.isEmpty {
                let list = openTitles.map { "\"\($0)\"" }.joined(separator: ", ")
                throw AppError("the app has no open window titled \"\(title)\" (open windows: \(list))")
            }
        }
        throw AppError("the app has no open window\(title.map { " titled \"\($0)\"" } ?? "") and didn't open one")
    }

    private static func pressNewMenuItem(pid: pid_t) {
        func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
        }
        func kids(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        guard let bar = attr(app, kAXMenuBarAttribute) else { return }
        for top in kids(bar as! AXUIElement) {
            for menu in kids(top) {
                for item in kids(menu)
                    where (attr(item, kAXMenuItemCmdCharAttribute) as? String)?.uppercased() == "N"
                    && (attr(item, kAXMenuItemCmdModifiersAttribute) as? Int ?? 0) == 0
                    && (attr(item, kAXEnabledAttribute) as? Bool ?? false) {
                    AXUIElementPerformAction(item, kAXPressAction as CFString)
                    return
                }
            }
        }
    }
}

func normalize(_ s: String) -> String { s.lowercased().filter { !$0.isWhitespace } }

func resolveApp(
    _ query: String,
    launchHidden: Bool = false,
    appArgs: [String] = []
) async throws -> (app: NSRunningApplication, launched: Bool, existingWindows: Set<CGWindowID>?) {
    let q = normalize(query)
    func names(_ app: NSRunningApplication) -> [String] {
        [app.bundleIdentifier, app.localizedName, app.bundleURL?.deletingPathExtension().lastPathComponent]
            .compactMap { $0 }
            .map(normalize)
    }

    func resolveArgURLs(_ raw: [String]) -> [URL] {
        let fm = FileManager.default
        return raw.compactMap { arg in
            if arg.hasPrefix("-") { return nil }
            if let u = URL(string: arg), let scheme = u.scheme, ["http", "https", "file", "vscode"].contains(scheme.lowercased()) {
                return u
            }
            let expanded = (arg as NSString).expandingTildeInPath
            let path = expanded.hasPrefix("/") ? expanded : URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(expanded).standardizedFileURL.path
            if fm.fileExists(atPath: path) || arg.hasPrefix(".") || arg.hasPrefix("/") || arg.hasPrefix("~") {
                return URL(fileURLWithPath: path)
            }
            return nil
        }
    }

    let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    if let running = regular.first(where: { names($0).contains(q) }) ?? regular.first(where: { names($0).contains { $0.hasPrefix(q) } }) {
        if !appArgs.isEmpty, let bundleURL = running.bundleURL {
            let before = Set(WindowTarget.windowIDs(pid: running.processIdentifier))
            let urls = resolveArgURLs(appArgs)
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            cfg.hides = false
            if !urls.isEmpty {
                _ = try await NSWorkspace.shared.open(urls, withApplicationAt: bundleURL, configuration: cfg)
            } else {
                cfg.arguments = appArgs
                _ = try await NSWorkspace.shared.openApplication(at: bundleURL, configuration: cfg)
            }
            return (running, false, before)
        }
        return (running, false, nil)
    }

    var url: URL?
    if query.hasSuffix(".app") { url = URL(fileURLWithPath: query) }
    if url == nil { url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) }
    if url == nil { url = spotlightApp(query) }
    guard let url else { throw AppError("no app named \"\(query)\" is running or installed") }

    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = false
    cfg.hides = launchHidden
    if !appArgs.isEmpty {
        let urls = resolveArgURLs(appArgs)
        if !urls.isEmpty {
            let app = try await NSWorkspace.shared.open(urls, withApplicationAt: url, configuration: cfg)
            return (app, true, nil)
        }
        cfg.arguments = appArgs
    }
    let app = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
    return (app, true, nil)
}

private func spotlightApp(_ name: String) -> URL? {
    let escaped = name.replacingOccurrences(of: "'", with: "")
    for pattern in ["\(escaped).app", "\(escaped.replacingOccurrences(of: " ", with: "")).app", "\(escaped)*.app"] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["kMDItemContentType == 'com.apple.application-bundle' && kMDItemFSName == '\(pattern)'cd"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try? p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let paths = out.split(separator: "\n").map(String.init)
            .filter { !$0.contains("/Library/Developer/") && !$0.contains(".app/Contents/") || $0.hasPrefix("/Applications/Xcode.app/Contents/Applications/") }
        if let best = paths.min(by: { $0.count < $1.count }) { return URL(fileURLWithPath: best) }
    }
    return nil
}

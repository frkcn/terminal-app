import AppKit
import ApplicationServices
import CGVirtualDisplayPrivate
import CoreGraphics
import Darwin
import Foundation
import MachO

/// Persistent background pool of private virtual displays (`terminal-app --display-daemon`).
///
/// Every `CGVirtualDisplay` created since boot adds ~25 requests/minute to macOS's
/// `colorsync.displayservices` permanently until restart, even after the display is destroyed
/// and even when display identities are reused. Keeping virtual displays alive as warm spares
/// across quick pane open/close cycles avoids creating a fresh display per pane, while an idle
/// timeout (default 60 minutes) retires spares once you're done so no invisible display lingers
/// in Mission Control or Stage Manager all day.
enum DisplayPool {
    static let protocolVersion = 2
    /// Default idle lifetime for warm spares before automatic retirement (60 minutes; 0 = never).
    static let defaultIdleTTL: TimeInterval = 3600

    static var idleTTL: TimeInterval {
        if let raw = ProcessInfo.processInfo.environment["TERMINAL_APP_POOL_IDLE_SECONDS"],
           let secs = Double(raw), secs >= 0 {
            return secs
        }
        return defaultIdleTTL
    }

    static var cacheDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/terminal-app")
    }

    static var socketPath: String {
        let p = cacheDir.appendingPathComponent("displayd.sock").path
        // Unix domain socket sun_path limit is 104 bytes on macOS.
        if p.utf8.count < 100 { return p }
        return "/tmp/terminal-app-\(getuid())-displayd.sock"
    }

    static var lockPath: String {
        cacheDir.appendingPathComponent("displayd.lock").path
    }

    /// Identifies the running binary build via its Mach-O `LC_UUID` + protocol version so copies
    /// with different mtimes (`.build/release` vs `~/.local/bin`) or no-op rebuilds share the
    /// same daemon, while an actual code change retires the old daemon once its leases finish.
    static let binaryFingerprint: String = {
        guard let uuid = machOUUID() else { return "\(protocolVersion):\(terminalAppVersion)" }
        return "\(protocolVersion):\(uuid)"
    }()

    private static func machOUUID() -> String? {
        guard let raw = _dyld_get_image_header(0) else { return nil }
        let magic = raw.pointee.magic
        let ncmds: UInt32
        var cmdPtr: UnsafeRawPointer
        if magic == MH_MAGIC_64 {
            let hdr = UnsafeRawPointer(raw).assumingMemoryBound(to: mach_header_64.self)
            ncmds = hdr.pointee.ncmds
            cmdPtr = UnsafeRawPointer(raw).advanced(by: MemoryLayout<mach_header_64>.size)
        } else if magic == MH_MAGIC {
            ncmds = raw.pointee.ncmds
            cmdPtr = UnsafeRawPointer(raw).advanced(by: MemoryLayout<mach_header>.size)
        } else {
            return nil
        }
        for _ in 0..<ncmds {
            let lc = cmdPtr.assumingMemoryBound(to: load_command.self).pointee
            if lc.cmd == LC_UUID {
                let uuid = cmdPtr.assumingMemoryBound(to: uuid_command.self).pointee.uuid
                return UUID(uuid: uuid).uuidString
            }
            guard lc.cmdsize > 0 else { break }
            cmdPtr = cmdPtr.advanced(by: Int(lc.cmdsize))
        }
        return nil
    }

    // MARK: - Wire Types

    struct Request: Codable {
        let cmd: String
        var pid: pid_t?
        var width: Int?
        var height: Int?
        var scale: Int?
        var refreshRate: Int?
        var force: Bool?
        var `protocol`: Int?
        var fingerprint: String?
    }

    struct DisplayInfo: Codable {
        let slot: UInt32
        let displayID: CGDirectDisplayID
        let width: Int
        let height: Int
        let scale: Int
        let refreshRate: Int
        let leasedBy: pid_t?
        let leases: Int
        var idleSecondsRemaining: Int?
    }

    struct Response: Codable {
        let ok: Bool
        var error: String?
        var restart: Bool?
        var pid: pid_t?
        var `protocol`: Int?
        var fingerprint: String?
        var startedAt: TimeInterval?
        var slot: UInt32?
        var displayID: CGDirectDisplayID?
        var width: Int?
        var height: Int?
        var scale: Int?
        var refreshRate: Int?
        var reused: Bool?
        var reconfigured: Bool?
        var inUse: Int?
        var stopped: Int?
        var displays: [DisplayInfo]?
    }

    // MARK: - Client Lease

    /// An active lease on one pooled virtual display, backed by an open Unix socket to the daemon.
    /// Closing the socket (or process exit/crash) automatically returns the display to the spare pool.
    final class Lease {
        private var fd: Int32
        private let lock = NSLock()
        private(set) var slot: UInt32
        private(set) var displayID: CGDirectDisplayID
        private(set) var width: Int
        private(set) var height: Int
        private(set) var scale: Int
        private(set) var refreshRate: Int
        let reused: Bool

        var isValid: Bool {
            lock.lock()
            defer { lock.unlock() }
            return fd >= 0
        }

        fileprivate init(
            fd: Int32,
            slot: UInt32,
            displayID: CGDirectDisplayID,
            width: Int,
            height: Int,
            scale: Int,
            refreshRate: Int,
            reused: Bool
        ) {
            self.fd = fd
            self.slot = slot
            self.displayID = displayID
            self.width = width
            self.height = height
            self.scale = scale
            self.refreshRate = refreshRate
            self.reused = reused
        }

        deinit { release() }

        func reconfigure(size: CGSize, scale: Int, refreshRate: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard fd >= 0 else { return false }
            let mw = Int(min(max(size.width.rounded(.up), scale == 2 ? 800 : 320), 3840))
            let mh = Int(min(max(size.height.rounded(.up), scale == 2 ? 600 : 240), 2160))
            let req = Request(cmd: "reconfigure", pid: getpid(), width: mw, height: mh, scale: scale, refreshRate: refreshRate)
            // Timeout exceeds worst-case daemon reconfigure + fallback creation (~24.5 s).
            guard DisplayPool.sendLine(fd: fd, req),
                  let resp = DisplayPool.readLine(fd: fd, timeoutMs: 30_000) else {
                // On any I/O error or timeout, close the lease socket so the daemon and client
                // can never go out of step or leave an unread reply buffered in the socket.
                close(fd)
                fd = -1
                return false
            }
            guard resp.ok,
                  let did = resp.displayID,
                  let slot = resp.slot,
                  let w = resp.width,
                  let h = resp.height,
                  let sc = resp.scale,
                  let hz = resp.refreshRate else {
                if resp.restart == true {
                    close(fd)
                    fd = -1
                }
                return false
            }
            self.slot = slot
            self.displayID = did
            self.width = w
            self.height = h
            self.scale = sc
            self.refreshRate = hz
            return true
        }

        func release() {
            lock.lock()
            let cur = fd
            fd = -1
            lock.unlock()
            guard cur >= 0 else { return }
            _ = DisplayPool.sendLine(fd: cur, Request(cmd: "release"))
            _ = DisplayPool.readLine(fd: cur, timeoutMs: 300)
            close(cur)
        }
    }

    // MARK: - Client API

    static func acquire(size: CGSize, scale: Int, refreshRate: Int) -> Lease? {
        signal(SIGPIPE, SIG_IGN)
        let mw = Int(min(max(size.width.rounded(.up), scale == 2 ? 800 : 320), 3840))
        let mh = Int(min(max(size.height.rounded(.up), scale == 2 ? 600 : 240), 2160))

        // At most one retry if an outdated daemon retired itself on our request.
        for attempt in 0..<2 {
            guard let fd = connectOrSpawn() else { return nil }
            let req = Request(
                cmd: "acquire",
                pid: getpid(),
                width: mw,
                height: mh,
                scale: scale,
                refreshRate: refreshRate,
                protocol: protocolVersion,
                fingerprint: binaryFingerprint
            )
            // Timeout exceeds worst-case daemon acquire (~15.5 s).
            guard sendLine(fd: fd, req),
                  let resp = readLine(fd: fd, timeoutMs: 25_000) else {
                close(fd)
                return nil
            }
            if resp.restart == true, attempt == 0 {
                close(fd)
                waitForDaemonExit(timeout: 2.0)
                continue
            }
            guard resp.ok,
                  let slot = resp.slot,
                  let did = resp.displayID,
                  let w = resp.width,
                  let h = resp.height,
                  let sc = resp.scale,
                  let hz = resp.refreshRate else {
                close(fd)
                return nil
            }
            return Lease(
                fd: fd,
                slot: slot,
                displayID: did,
                width: w,
                height: h,
                scale: sc,
                refreshRate: hz,
                reused: resp.reused ?? false
            )
        }
        return nil
    }

    static func status() -> Response? {
        signal(SIGPIPE, SIG_IGN)
        guard let fd = connectSocket() else { return nil }
        defer { close(fd) }
        guard sendLine(fd: fd, Request(cmd: "status")) else { return nil }
        return readLine(fd: fd, timeoutMs: 3_000)
    }

    static func stop(force: Bool) -> Response? {
        signal(SIGPIPE, SIG_IGN)
        guard let fd = connectSocket() else { return nil }
        defer { close(fd) }
        guard sendLine(fd: fd, Request(cmd: "stop", force: force)) else { return nil }
        return readLine(fd: fd, timeoutMs: 5_000)
    }

    /// Returns the live daemon PID from `displayd.lock` if a daemon currently holds the lock,
    /// even while it is busy creating or reconfiguring a display (so `doctor` doesn't mistake a
    /// busy daemon for stuck `terminal-app open` processes).
    static func runningDaemonPID() -> pid_t? {
        let fd = open(lockPath, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return nil   // lock is unheld: no live daemon
        }
        guard let text = try? String(contentsOfFile: lockPath, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return nil }
        return pid
    }

    /// CLI handler for `terminal-app pool [status|stop [--force]]`.
    static func runCLI(_ args: [String]) -> Int32 {
        let sub = args.first ?? "status"
        switch sub {
        case "status":
            guard let st = status(), st.ok else {
                if let busyPID = runningDaemonPID() {
                    print("display pool daemon pid \(busyPID) is busy (creating or reconfiguring a display)")
                    return 0
                }
                print("display pool is not running (0 warm displays)")
                return 0
            }
            let displays = st.displays ?? []
            let inUse = displays.filter { $0.leasedBy != nil }.count
            let spares = displays.count - inUse
            print("display pool daemon pid \(st.pid ?? 0): \(displays.count) online (\(inUse) in use, \(spares) warm spare\(spares == 1 ? "" : "s"))")
            for d in displays {
                let state: String
                if let pid = d.leasedBy {
                    state = "leased by pid \(pid)"
                } else if let rem = d.idleSecondsRemaining {
                    state = "warm spare (retires in \(rem / 60)m \(rem % 60)s)"
                } else {
                    state = "warm spare"
                }
                print("  slot \(d.slot)  display \(d.displayID)  \(d.width)x\(d.height)@\(d.scale)x \(d.refreshRate)Hz  \(state)  (reuses: \(max(0, d.leases - 1)))")
            }
            return 0
        case "stop", "clear":
            let force = args.contains("--force") || args.contains("-f")
            guard let resp = stop(force: force) else {
                print("display pool is not running")
                return 0
            }
            if resp.ok {
                let n = resp.stopped ?? 0
                print("display pool stopped (\(n) display\(n == 1 ? "" : "s") released)")
                return 0
            } else {
                let msg = resp.error ?? "couldn't stop display pool"
                FileHandle.standardError.write(Data("terminal-app: \(msg)\n".utf8))
                return 1
            }
        default:
            FileHandle.standardError.write(Data("usage: terminal-app pool [status | stop [--force]]\n".utf8))
            return 2
        }
    }

    // MARK: - Socket & Spawning Helpers

    private static func waitForDaemonExit(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while runningDaemonPID() != nil, Date() < deadline {
            usleep(25_000)
        }
    }

    private static func connectOrSpawn() -> Int32? {
        if let fd = connectSocket() {
            return fd
        }
        guard spawnDaemon() else { return nil }
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if let fd = connectSocket() { return fd }
            usleep(25_000)
        }
        log("display pool: timed out waiting for daemon socket")
        return nil
    }

    private static func spawnDaemon() -> Bool {
        guard let exe = resolveExecutableURL() else { return false }
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--display-daemon"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            return true
        } catch {
            log("display pool: couldn't spawn daemon: \(error)")
            return false
        }
    }

    static func resolveExecutableURL() -> URL? {
        if let url = Bundle.main.executableURL, FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in path + ["/opt/homebrew/bin", "/usr/local/bin", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path] {
            let candidate = "\(dir)/terminal-app"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }

    private static func connectSocket() -> Int32? {
        let path = socketPath
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < maxLen else { close(fd); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
        }
        if rc != 0 {
            close(fd)
            return nil
        }
        return fd
    }

    fileprivate static func sendLine<T: Encodable>(fd: Int32, _ value: T) -> Bool {
        guard var data = try? JSONEncoder().encode(value) else { return false }
        data.append(0x0A)
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
    }

    fileprivate static func readLine(fd: Int32, timeoutMs: Int32) -> Response? {
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            let remaining = max(1, Int32(deadline.timeIntervalSinceNow * 1000))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = poll(&pfd, 1, remaining)
            if pr < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if pr == 0 { return nil }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            buf.append(contentsOf: chunk[0..<n])
            if let nl = buf.firstIndex(of: 0x0A) {
                let line = buf[buf.startIndex..<nl]
                return try? JSONDecoder().decode(Response.self, from: line)
            }
        }
        return nil
    }

    // MARK: - Daemon

    static func runDaemon() -> Never {
        _ = setsid()
        signal(SIGPIPE, SIG_IGN)
        signal(SIGHUP, SIG_IGN)

        let devNull = open("/dev/null", O_RDWR)
        if devNull >= 0 {
            dup2(devNull, STDIN_FILENO)
            dup2(devNull, STDOUT_FILENO)
            dup2(devNull, STDERR_FILENO)
            if devNull > STDERR_FILENO { close(devNull) }
        }

        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let lockFD = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            exit(0)
        }
        let pidText = "\(getpid())\n"
        ftruncate(lockFD, 0)
        lseek(lockFD, 0, SEEK_SET)
        _ = pidText.withCString { Darwin.write(lockFD, $0, strlen($0)) }

        let daemon = Daemon(lockFD: lockFD)
        daemon.start()
        CFRunLoopRun()
        exit(0)
    }

    private final class Daemon {
        final class Entry {
            let slot: UInt32
            let slotLockFD: Int32
            let display: CGVirtualDisplay
            var id: CGDirectDisplayID { display.displayID }
            var width: Int
            var height: Int
            var scale: Int
            var refreshRate: Int
            var leases: Int = 0
            var leasedFD: Int32? = nil
            var leasedPID: pid_t? = nil
            var cleanRelease = false
            var idleSince: Date? = nil

            init(slot: UInt32, slotLockFD: Int32, display: CGVirtualDisplay, width: Int, height: Int, scale: Int, refreshRate: Int) {
                self.slot = slot
                self.slotLockFD = slotLockFD
                self.display = display
                self.width = width
                self.height = height
                self.scale = scale
                self.refreshRate = refreshRate
            }

            deinit {
                if slotLockFD >= 0 { close(slotLockFD) }
            }
        }

        private let lockFD: Int32
        private let startedAt = Date().timeIntervalSince1970
        private let fingerprint = DisplayPool.binaryFingerprint
        private let ttl = DisplayPool.idleTTL
        private let queue = DispatchQueue(label: "terminal-app.display-pool", qos: .userInteractive)
        private var listenFD: Int32 = -1
        private var acceptSource: DispatchSourceRead?
        private var idleTimer: DispatchSourceTimer?
        private var signalSources: [DispatchSourceSignal] = []
        private var wakeObservers: [NSObjectProtocol] = []
        private var clients: [Int32: (source: DispatchSourceRead, buffer: Data)] = [:]
        private var entries: [Entry] = []
        private var parkWork: DispatchWorkItem?
        private var pendingUpgradeExit = false
        private var stopping = false

        init(lockFD: Int32) {
            self.lockFD = lockFD
        }

        func start() {
            let path = DisplayPool.socketPath
            unlink(path)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                log("display pool: socket() failed errno=\(errno)")
                exit(1)
            }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                raw.initializeMemory(as: UInt8.self, repeating: 0)
                for (i, b) in bytes.enumerated() { raw[i] = b }
            }
            let len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
            }
            guard bound == 0 else {
                log("display pool: bind(\(path)) failed errno=\(errno)")
                close(fd)
                exit(1)
            }
            chmod(path, 0o600)
            guard listen(fd, 16) == 0 else {
                log("display pool: listen() failed errno=\(errno)")
                close(fd)
                unlink(path)
                exit(1)
            }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            listenFD = fd

            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.acceptPending() }
            src.resume()
            acceptSource = src

            for sig in [SIGINT, SIGTERM] {
                signal(sig, SIG_IGN)
                let s = DispatchSource.makeSignalSource(signal: sig, queue: queue)
                s.setEventHandler { [weak self] in self?.shutdown() }
                s.resume()
                signalSources.append(s)
            }

            if ttl > 0 {
                let t = DispatchSource.makeTimerSource(queue: queue)
                t.schedule(deadline: .now() + 15, repeating: 15)
                t.setEventHandler { [weak self] in self?.retireExpiredSpares() }
                t.resume()
                idleTimer = t
            }

            CGDisplayRegisterReconfigurationCallback({ _, flags, ctx in
                guard !flags.contains(.beginConfigurationFlag), let ctx else { return }
                let d = Unmanaged<Daemon>.fromOpaque(ctx).takeUnretainedValue()
                d.scheduleParkIdleSpares(delay: 0.6)
            }, Unmanaged.passUnretained(self).toOpaque())

            let nc = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
                let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.scheduleParkIdleSpares(delay: 0.6)
                }
                wakeObservers.append(obs)
            }

            log("display pool daemon started pid=\(getpid()) socket=\(path) ttl=\(Int(ttl))s fp=\(fingerprint)")
        }

        private func retireExpiredSpares() {
            guard ttl > 0, !stopping else { return }
            pruneDeadSpares()
            let now = Date()
            var retired = 0
            entries.removeAll { e in
                guard e.leasedFD == nil, let since = e.idleSince, now.timeIntervalSince(since) >= ttl else {
                    return false
                }
                let bounds = SkyLight.displayBounds(e.id)
                if bounds.width > 0 { rescueStrandedWindows(on: bounds) }
                log("display pool: retiring idle spare slot \(e.slot) (display \(e.id)) after \(Int(now.timeIntervalSince(since)))s idle")
                retired += 1
                return true
            }
            if retired > 0, entries.isEmpty {
                log("display pool: all spares retired; daemon exiting cleanly")
                shutdown()
            }
        }

        private func scheduleParkIdleSpares(delay: TimeInterval) {
            queue.async { [weak self] in
                guard let self, !self.stopping else { return }
                self.parkWork?.cancel()
                let work = DispatchWorkItem { [weak self] in self?.parkIdleSpares() }
                self.parkWork = work
                self.queue.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }

        private func parkIdleSpares() {
            pruneDeadSpares()
            for e in entries.sorted(by: { $0.slot < $1.slot }) where e.leasedFD == nil {
                VirtualDisplay.moveOutOfTheWay(id: e.id)
            }
        }

        private func acceptPending() {
            while true {
                let cfd = accept(listenFD, nil, nil)
                if cfd < 0 { break }
                var nosig: Int32 = 1
                setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
                _ = fcntl(cfd, F_SETFL, O_NONBLOCK)
                let src = DispatchSource.makeReadSource(fileDescriptor: cfd, queue: queue)
                src.setEventHandler { [weak self] in self?.readFromClient(cfd) }
                src.setCancelHandler { close(cfd) }
                clients[cfd] = (src, Data())
                src.resume()
            }
        }

        private func readFromClient(_ fd: Int32) {
            var tmp = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &tmp, tmp.count)
                if n > 0 {
                    clients[fd]?.buffer.append(contentsOf: tmp[0..<n])
                    processClientLines(fd)
                    if clients[fd] == nil { return }
                } else if n == 0 {
                    disconnectClient(fd)
                    return
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    if errno == EINTR { continue }
                    disconnectClient(fd)
                    return
                }
            }
        }

        private func processClientLines(_ fd: Int32) {
            while var state = clients[fd], let nl = state.buffer.firstIndex(of: 0x0A) {
                let line = Data(state.buffer[state.buffer.startIndex..<nl])
                state.buffer.removeSubrange(state.buffer.startIndex...nl)
                clients[fd] = state
                guard !line.isEmpty else { continue }
                guard let req = try? JSONDecoder().decode(Request.self, from: line) else {
                    _ = DisplayPool.sendLine(fd: fd, Response(ok: false, error: "invalid request"))
                    continue
                }
                handle(req, from: fd)
                if clients[fd] == nil { return }
            }
        }

        private func disconnectClient(_ fd: Int32) {
            if let entry = entries.first(where: { $0.leasedFD == fd }) {
                let wasClean = entry.cleanRelease
                let pid = entry.leasedPID ?? 0
                let bounds = SkyLight.displayBounds(entry.id)
                entry.leasedFD = nil
                entry.leasedPID = nil
                entry.cleanRelease = false
                entry.idleSince = Date()
                log("display pool: released slot \(entry.slot) (display \(entry.id), client pid \(pid), clean=\(wasClean)) -> warm spare")
                // Rescue any window still on this spare display on EVERY release (not only crashes):
                // e.g., an app that stayed open with a "Do you want to save?" sheet after terminate()/close().
                // Wait 1.5 s so slow-quitting apps finish exiting invisibly without flashing onto the main screen.
                if bounds.width > 0 {
                    queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        guard let self, !self.stopping, entry.leasedFD == nil else { return }
                        self.rescueStrandedWindows(on: bounds)
                    }
                }
                if pendingUpgradeExit && entries.allSatisfy({ $0.leasedFD == nil }) {
                    log("display pool: last lease released after binary update; retiring outdated daemon")
                    if let state = clients.removeValue(forKey: fd) { state.source.cancel() }
                    shutdown()
                    return
                }
                scheduleParkIdleSpares(delay: 0.2)
            }
            if let state = clients.removeValue(forKey: fd) {
                state.source.cancel()
            }
        }

        private func handle(_ req: Request, from fd: Int32) {
            switch req.cmd {
            case "acquire":
                handleAcquire(req, from: fd)
            case "reconfigure":
                handleReconfigure(req, from: fd)
            case "release":
                if let entry = entries.first(where: { $0.leasedFD == fd }) {
                    entry.cleanRelease = true
                }
                _ = DisplayPool.sendLine(fd: fd, Response(ok: true))
                disconnectClient(fd)
            case "status":
                pruneDeadSpares()
                let now = Date()
                let list = entries.sorted(by: { $0.slot < $1.slot }).map { e -> DisplayInfo in
                    var rem: Int? = nil
                    if e.leasedFD == nil, ttl > 0, let since = e.idleSince {
                        rem = max(0, Int((ttl - now.timeIntervalSince(since)).rounded(.up)))
                    }
                    return DisplayInfo(
                        slot: e.slot,
                        displayID: e.id,
                        width: e.width,
                        height: e.height,
                        scale: e.scale,
                        refreshRate: e.refreshRate,
                        leasedBy: e.leasedPID,
                        leases: e.leases,
                        idleSecondsRemaining: rem
                    )
                }
                _ = DisplayPool.sendLine(fd: fd, Response(
                    ok: true,
                    pid: getpid(),
                    protocol: DisplayPool.protocolVersion,
                    fingerprint: fingerprint,
                    startedAt: startedAt,
                    displays: list
                ))
                disconnectClient(fd)
            case "stop":
                pruneDeadSpares()
                let inUse = entries.filter { $0.leasedFD != nil }.count
                if inUse > 0 && req.force != true {
                    _ = DisplayPool.sendLine(fd: fd, Response(
                        ok: false,
                        error: "\(inUse) pane\(inUse == 1 ? "" : "s") still using the display pool (close them first, or pass --force)",
                        inUse: inUse
                    ))
                    disconnectClient(fd)
                    return
                }
                let count = entries.count
                _ = DisplayPool.sendLine(fd: fd, Response(ok: true, stopped: count))
                disconnectClient(fd)
                shutdown()
            default:
                _ = DisplayPool.sendLine(fd: fd, Response(ok: false, error: "unknown command \(req.cmd)"))
            }
        }

        private func handleAcquire(_ req: Request, from fd: Int32, excludingSlot: UInt32? = nil) {
            pruneDeadSpares()

            // Retire outdated daemon automatically after a rebuild or update.
            let protoMismatch = req.protocol != nil && req.protocol != DisplayPool.protocolVersion
            let fpMismatch = req.fingerprint != nil && req.fingerprint != fingerprint
            if protoMismatch || fpMismatch {
                let anyLeased = entries.contains { $0.leasedFD != nil && $0.leasedFD != fd }
                if !anyLeased {
                    log("display pool: binary/protocol changed (\(fingerprint) -> \(req.fingerprint ?? "?")); restarting daemon")
                    _ = DisplayPool.sendLine(fd: fd, Response(ok: false, error: "daemon outdated", restart: true))
                    disconnectClient(fd)
                    shutdown()
                    return
                }
                pendingUpgradeExit = true
                if protoMismatch {
                    _ = DisplayPool.sendLine(fd: fd, Response(ok: false, error: "daemon protocol \(DisplayPool.protocolVersion) != \(req.protocol ?? 0)"))
                    disconnectClient(fd)
                    return
                }
            }

            let scale = req.scale ?? 2
            let hz = req.refreshRate ?? 60
            let mw = Int(min(max(Double(req.width ?? 1440), scale == 2 ? 800 : 320), 3840))
            let mh = Int(min(max(Double(req.height ?? 900), scale == 2 ? 600 : 240), 2160))
            let clientPID = req.pid ?? 0

            if let prev = entries.first(where: { $0.leasedFD == fd }) {
                prev.leasedFD = nil
                prev.leasedPID = nil
                prev.idleSince = Date()
            }

            let spares = entries.filter { $0.leasedFD == nil && $0.slot != excludingSlot }.sorted { $0.slot < $1.slot }

            // Tier 1: zero-reconfigure reuse of an existing warm spare (instant, zero ColorSync/WindowServer events).
            if let match = spares.first(where: {
                $0.scale == scale
                    && $0.width >= mw
                    && $0.height >= mh
                    && ($0.refreshRate >= hz || hz <= 60)
                    && isOnline($0.id)
            }) {
                VirtualDisplay.moveOutOfTheWay(id: match.id)
                match.leasedFD = fd
                match.leasedPID = clientPID
                match.cleanRelease = false
                match.idleSince = nil
                match.leases += 1
                log("display pool: reused slot \(match.slot) (display \(match.id) \(match.width)x\(match.height)@\(match.scale)x \(match.refreshRate)Hz, lease #\(match.leases)) for pid \(clientPID)")
                _ = DisplayPool.sendLine(fd: fd, Response(
                    ok: true,
                    slot: match.slot,
                    displayID: match.id,
                    width: match.width,
                    height: match.height,
                    scale: match.scale,
                    refreshRate: match.refreshRate,
                    reused: true,
                    reconfigured: false
                ))
                return
            }

            // Tier 2: reconfigure an existing warm spare in place (zero new CGVirtualDisplay created).
            let orderedSpares = spares.sorted {
                let aSame = $0.scale == scale, bSame = $1.scale == scale
                if aSame != bSame { return aSame }
                return $0.slot < $1.slot
            }
            for spare in orderedSpares where isOnline(spare.id) {
                let targetW = spare.scale == scale ? max(spare.width, mw) : mw
                let targetH = spare.scale == scale ? max(spare.height, mh) : mh
                if reconfigureEntry(spare, width: targetW, height: targetH, scale: scale, refreshRate: hz) {
                    spare.leasedFD = fd
                    spare.leasedPID = clientPID
                    spare.cleanRelease = false
                    spare.idleSince = nil
                    spare.leases += 1
                    log("display pool: reconfigured & reused slot \(spare.slot) (display \(spare.id) \(spare.width)x\(spare.height)@\(spare.scale)x \(spare.refreshRate)Hz, lease #\(spare.leases)) for pid \(clientPID)")
                    _ = DisplayPool.sendLine(fd: fd, Response(
                        ok: true,
                        slot: spare.slot,
                        displayID: spare.id,
                        width: spare.width,
                        height: spare.height,
                        scale: spare.scale,
                        refreshRate: spare.refreshRate,
                        reused: true,
                        reconfigured: true
                    ))
                    return
                }
            }

            // Tier 3: create a new pooled CGVirtualDisplay.
            guard let created = createEntry(width: mw, height: mh, scale: scale, refreshRate: hz) else {
                _ = DisplayPool.sendLine(fd: fd, Response(ok: false, error: "couldn't create virtual display"))
                return
            }
            created.leasedFD = fd
            created.leasedPID = clientPID
            created.cleanRelease = false
            created.idleSince = nil
            created.leases = 1
            entries.append(created)
            log("display pool: created slot \(created.slot) (display \(created.id) \(created.width)x\(created.height)@\(created.scale)x \(created.refreshRate)Hz) for pid \(clientPID)")
            _ = DisplayPool.sendLine(fd: fd, Response(
                ok: true,
                slot: created.slot,
                displayID: created.id,
                width: created.width,
                height: created.height,
                scale: created.scale,
                refreshRate: created.refreshRate,
                reused: false,
                reconfigured: false
            ))
        }

        private func handleReconfigure(_ req: Request, from fd: Int32) {
            pruneDeadSpares()
            guard let entry = entries.first(where: { $0.leasedFD == fd }) else {
                _ = DisplayPool.sendLine(fd: fd, Response(ok: false, error: "no active lease"))
                return
            }
            let scale = req.scale ?? entry.scale
            let hz = req.refreshRate ?? entry.refreshRate
            let mw = Int(min(max(Double(req.width ?? entry.width), scale == 2 ? 800 : 320), 3840))
            let mh = Int(min(max(Double(req.height ?? entry.height), scale == 2 ? 600 : 240), 2160))

            if entry.scale == scale, entry.width >= mw, entry.height >= mh, (entry.refreshRate >= hz || hz <= 60), isOnline(entry.id) {
                VirtualDisplay.moveOutOfTheWay(id: entry.id)
                _ = DisplayPool.sendLine(fd: fd, Response(
                    ok: true,
                    slot: entry.slot,
                    displayID: entry.id,
                    width: entry.width,
                    height: entry.height,
                    scale: entry.scale,
                    refreshRate: entry.refreshRate,
                    reused: true,
                    reconfigured: false
                ))
                return
            }

            let targetW = entry.scale == scale ? max(entry.width, mw) : mw
            let targetH = entry.scale == scale ? max(entry.height, mh) : mh
            if isOnline(entry.id), reconfigureEntry(entry, width: targetW, height: targetH, scale: scale, refreshRate: hz) {
                log("display pool: reconfigured leased slot \(entry.slot) in place -> \(entry.width)x\(entry.height)@\(entry.scale)x \(entry.refreshRate)Hz")
                _ = DisplayPool.sendLine(fd: fd, Response(
                    ok: true,
                    slot: entry.slot,
                    displayID: entry.id,
                    width: entry.width,
                    height: entry.height,
                    scale: entry.scale,
                    refreshRate: entry.refreshRate,
                    reused: true,
                    reconfigured: true
                ))
                return
            }

            // Fallback: swap this client's lease to another matching spare or a newly created display.
            let oldEntry = entry
            let clientPID = oldEntry.leasedPID ?? 0
            oldEntry.leasedFD = nil
            oldEntry.leasedPID = nil
            oldEntry.idleSince = Date()
            handleAcquire(
                Request(cmd: "acquire", pid: clientPID, width: mw, height: mh, scale: scale, refreshRate: hz),
                from: fd,
                excludingSlot: oldEntry.slot
            )
        }

        private func createEntry(width mw: Int, height mh: Int, scale: Int, refreshRate hz: Int) -> Entry? {
            guard let (slot, slotLockFD) = allocateDaemonSlot() else {
                log("display pool: all \(VirtualDisplay.poolSize) slots in use")
                return nil
            }
            if let e = makeEntry(slot: slot, slotLockFD: slotLockFD, width: mw, height: mh, scale: scale, refreshRate: hz) {
                return e
            }
            if slotLockFD >= 0 { close(slotLockFD) }
            return nil
        }

        private func makeEntry(slot: UInt32, slotLockFD: Int32, width mw: Int, height mh: Int, scale: Int, refreshRate hz: Int) -> Entry? {
            let desc = CGVirtualDisplayDescriptor()
            desc.queue = DispatchQueue(label: "terminal-app.virtual-display.\(slot)", qos: .userInteractive)
            desc.name = "Terminal Pane \(slot)"
            desc.maxPixelsWide = 7680
            desc.maxPixelsHigh = 4320
            desc.sizeInMillimeters = CGSize(width: 600, height: 340)
            desc.productID = VirtualDisplay.productID
            desc.vendorID = VirtualDisplay.vendorID
            desc.serialNum = slot
            desc.terminationHandler = { [weak self] _, terminated in
                let tid = terminated.displayID
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    log("display pool: display \(tid) (slot \(slot)) terminated by macOS")
                    self.entries.removeAll { $0.id == tid }
                }
            }
            guard let d = CGVirtualDisplay(descriptor: desc) else { return nil }

            let attempts = hz != 60 ? [hz, 60] : [60]
            for rate in attempts {
                guard applyMode(to: d, width: mw, height: mh, scale: scale, refreshRate: rate) else { continue }
                let deadline = Date().addingTimeInterval(2.5)
                while SkyLight.displayBounds(d.displayID).width == 0, Date() < deadline { usleep(10_000) }
                if runConfigureSubprocess(id: d.displayID, width: mw, height: mh, scale: scale, refreshRate: rate) {
                    return Entry(slot: slot, slotLockFD: slotLockFD, display: d, width: mw, height: mh, scale: scale, refreshRate: rate)
                }
            }
            return nil
        }

        private func reconfigureEntry(_ entry: Entry, width mw: Int, height mh: Int, scale: Int, refreshRate hz: Int) -> Bool {
            if applyAndConfigure(entry.display, width: mw, height: mh, scale: scale, refreshRate: hz) {
                entry.width = mw
                entry.height = mh
                entry.scale = scale
                entry.refreshRate = hz
                return true
            }
            if hz != 60, applyAndConfigure(entry.display, width: mw, height: mh, scale: scale, refreshRate: 60) {
                entry.width = mw
                entry.height = mh
                entry.scale = scale
                entry.refreshRate = 60
                return true
            }
            return false
        }

        private func applyAndConfigure(_ d: CGVirtualDisplay, width mw: Int, height mh: Int, scale: Int, refreshRate hz: Int) -> Bool {
            guard applyMode(to: d, width: mw, height: mh, scale: scale, refreshRate: hz) else { return false }
            return runConfigureSubprocess(id: d.displayID, width: mw, height: mh, scale: scale, refreshRate: hz)
        }

        private func applyMode(to d: CGVirtualDisplay, width mw: Int, height mh: Int, scale: Int, refreshRate hz: Int) -> Bool {
            let settings = CGVirtualDisplaySettings()
            settings.hiDPI = scale == 2 ? 1 : 0
            var modes = [CGVirtualDisplayMode(width: UInt32(mw), height: UInt32(mh), refreshRate: Double(hz))]
            if hz != 60 {
                modes.append(CGVirtualDisplayMode(width: UInt32(mw), height: UInt32(mh), refreshRate: 60))
            }
            settings.modes = modes
            guard d.apply(settings) else {
                log("display pool: applySettings failed \(mw)x\(mh)@\(scale)x \(hz)Hz")
                return false
            }
            return true
        }

        private func runConfigureSubprocess(id: CGDirectDisplayID, width mw: Int, height mh: Int, scale: Int, refreshRate hz: Int) -> Bool {
            guard let exe = DisplayPool.resolveExecutableURL() else { return false }
            let p = Process()
            p.executableURL = exe
            p.arguments = ["--configure-display", "\(id)", "\(mw)", "\(mh)", "\(scale)", "\(hz)"]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch {
                log("display pool: can't run \(exe.path): \(error)")
                return false
            }
            let done = DispatchSemaphore(value: 0)
            p.terminationHandler = { _ in done.signal() }
            if done.wait(timeout: .now() + 4.5) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                log("display pool: configuring display \(id) timed out")
                return false
            }
            return p.terminationStatus == 0
        }

        private func allocateDaemonSlot() -> (UInt32, Int32)? {
            let used = Set(entries.map(\.slot))
            let dir = DisplayPool.cacheDir
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for slot: UInt32 in 1...VirtualDisplay.poolSize where !used.contains(slot) {
                let fd = open(dir.appendingPathComponent("display-\(slot).lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
                if fd < 0 { continue }
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); continue }
                let deadline = Date().addingTimeInterval(1.5)
                while VirtualDisplay.onlineSerials().contains(slot), Date() < deadline { usleep(50_000) }
                return (slot, fd)
            }
            return nil
        }

        private func isOnline(_ id: CGDirectDisplayID) -> Bool {
            CGDisplayIsOnline(id) != 0 && SkyLight.displayBounds(id).width > 0
        }

        private func pruneDeadSpares() {
            entries.removeAll { e in
                if e.leasedFD == nil && !isOnline(e.id) {
                    log("display pool: pruned offline spare slot \(e.slot) (display \(e.id))")
                    return true
                }
                return false
            }
        }

        /// Moves any layer-0 window still sitting on an idle warm spare back onto the main screen
        /// (handles both crashed panes and apps that kept a window open for a "Save?" dialog).
        private func rescueStrandedWindows(on displayBounds: CGRect) {
            guard AXIsProcessTrusted() else { return }
            let main = CGDisplayBounds(CGMainDisplayID())
            let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            var byPID: [pid_t: [CGWindowID]] = [:]
            for info in infos {
                guard (info[kCGWindowLayer as String] as? Int) == 0,
                      let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                      let wid = info[kCGWindowNumber as String] as? CGWindowID,
                      let dict = info[kCGWindowBounds as String],
                      let rect = CGRect(dictionaryRepresentation: dict as! CFDictionary),
                      rect.width > 40, rect.height > 40,
                      displayBounds.contains(CGPoint(x: rect.midX, y: rect.midY)) else { continue }
                byPID[pid, default: []].append(wid)
            }
            for (pid, wids) in byPID {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.25)
                var ref: CFTypeRef?
                guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success,
                      let wins = ref as? [AXUIElement] else { continue }
                let wanted = Set(wids)
                for w in wins {
                    var wid: CGWindowID = 0
                    guard _AXUIElementGetWindow(w, &wid) == .success, wanted.contains(wid) else { continue }
                    var pt = CGPoint(x: main.minX + 80, y: main.minY + 80)
                    if let v = AXValueCreate(.cgPoint, &pt) {
                        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v)
                        log("display pool: rescued stranded window \(wid) (pid \(pid)) back to main display")
                    }
                }
            }
        }

        private func shutdown() {
            guard !stopping else { return }
            stopping = true
            parkWork?.cancel()
            idleTimer?.cancel()
            acceptSource?.cancel()
            for (_, state) in clients { state.source.cancel() }
            clients.removeAll()
            for obs in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
            wakeObservers.removeAll()
            let count = entries.count
            entries.removeAll()
            unlink(DisplayPool.socketPath)
            close(lockFD)
            log("display pool daemon stopped (\(count) display\(count == 1 ? "" : "s") released)")
            exit(0)
        }
    }
}

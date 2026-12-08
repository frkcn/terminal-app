import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// `terminal-app doctor [--fix]`: checks what terminal-app needs and what older versions may
/// have left behind, and fixes what it can without a password.
enum Doctor {
    /// Display profile names older versions (and their tests) registered with ColorSync, one per
    /// run: hundreds of them keep ColorSync (and with it the WindowServer) busy.
    static let staleProfilePrefixes = ["Rex pane", "test-", "terminal-app test-", "t-", "mode test-", "hidden test-", "Pane · "]
    static let profilesDir = "/Library/ColorSync/Profiles/Displays"

    static func run(fix: Bool) -> Int32 {
        var problems = 0
        func ok(_ s: String) { print("  ok     \(s)") }
        func warn(_ s: String, _ hint: String? = nil) {
            problems += 1
            print("  issue  \(s)")
            if let hint { for line in hint.split(separator: "\n") { print("         \(line)") } }
        }

        print("terminal-app \(terminalAppVersion) (\(Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? "?"))")

        // Permissions (they're the host terminal's: Rex Server, Ghostty, kitty).
        AXIsProcessTrusted() ? ok("Accessibility") : warn("no Accessibility permission",
            "allow \(HostTerminal.detectedKind == .rex ? "Rex Server" : HostTerminal.detectedKind.rawValue) in System Settings > Privacy & Security > Accessibility")
        CGPreflightScreenCaptureAccess() ? ok("Screen Recording") : warn("no Screen Recording permission",
            "allow \(HostTerminal.detectedKind == .rex ? "Rex Server" : HostTerminal.detectedKind.rawValue) in System Settings > Privacy & Security > Screen Recording")

        // Several copies on PATH: the first one wins.
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let copies = path.map { "\($0)/terminal-app" }.filter { FileManager.default.isExecutableFile(atPath: $0) }
        var seen = Set<String>()
        let distinct = copies.filter { seen.insert((try? FileManager.default.destinationOfSymbolicLink(atPath: $0)) ?? $0).inserted }
        distinct.count <= 1 ? ok("one terminal-app on PATH") : warn("\(distinct.count) copies on PATH: \(distinct.joined(separator: ", "))",
            "the first one runs; remove the others (brew uninstall terminal-app, or rm ~/.local/bin/terminal-app)")

        // cmd+tab: versions before the merge switched it off while an app had the keyboard.
        if SkyLight.appSwitcherEnabled() == false {
            if fix { SkyLight.setAppSwitcher(enabled: true); ok("cmd+tab was off: turned back on") }
            else { warn("cmd+tab (the app switcher) is off", "terminal-app doctor --fix turns it back on") }
        } else { ok("cmd+tab") }

        // Phantom display profiles.
        let stale = staleProfiles()
        if stale.isEmpty {
            ok("no leftover display profiles")
        } else {
            let pattern = staleProfilePrefixes.map { "\"\($0)\"*.icc" }.joined(separator: " ")
            warn("\(stale.count) leftover display profiles in \(profilesDir) (from older versions); they keep ColorSync busy",
                 "remove them (needs your password), then restart ColorSync:\n" +
                 "sudo sh -c 'cd \"\(profilesDir)\" && rm -f \(pattern)' && \(restartColorSync)")
        }
        if let cpu = colorSyncCPU(), cpu > 25 {
            warn(String(format: "ColorSync is using %.0f%% CPU: the WindowServer is slow and clicks can be late or lost", cpu),
                 "leftover display profiles (above), or many private displays created since startup (each new\ndisplay adds load until a restart); restarting ColorSync may help:\n\(restartColorSync)")
        }

        // Private displays: warm spares owned by the display pool daemon are expected and reused across panes.
        let ours = onlineDisplays().count
        let running = Agent.panes().count
        if let pool = DisplayPool.status(), pool.ok {
            let pooled = pool.displays ?? []
            let inUse = pooled.filter { $0.leasedBy != nil }.count
            let spares = pooled.count - inUse
            if ours > pooled.count {
                warn("\(ours) private displays online but pool owns \(pooled.count) (\(ours - pooled.count) unpooled)",
                     "a non-pooled terminal-app process may be stuck: pkill -f 'terminal-app open'")
            } else {
                ok("display pool: \(pooled.count) online (\(inUse) in use, \(spares) warm spare\(spares == 1 ? "" : "s"), daemon pid \(pool.pid ?? 0))")
            }
        } else if let busyPID = DisplayPool.runningDaemonPID() {
            ok("display pool daemon pid \(busyPID) is busy (creating or reconfiguring a display); \(ours) private display\(ours == 1 ? "" : "s") online")
        } else if ours > running {
            warn("\(ours) private displays online but \(running) panes running", "a terminal-app process may be stuck: pkill -f 'terminal-app open'")
        } else {
            ok("private displays: \(ours) for \(running) panes")
        }

        // What terminal-app-next (merged into terminal-app) installed.
        let legacy = legacyInstalls()
        if legacy.isEmpty {
            ok("no terminal-app-next leftovers")
        } else if fix {
            removeLegacy()
            ok("removed terminal-app-next's Rex command and skill (\(legacy.joined(separator: ", ")))")
        } else {
            warn("terminal-app-next leftovers: \(legacy.joined(separator: ", "))", "it's part of terminal-app now: terminal-app doctor --fix removes them")
        }

        print(problems == 0 ? "All good." : "\(problems) issue\(problems == 1 ? "" : "s").")
        return problems == 0 ? 0 : 1
    }

    /// killall doesn't find these two (its process names are cut short); pkill -x does.
    static let restartColorSync = "sudo pkill -x 'colorsyncd|colorsync.displayservices'"

    static func staleProfiles() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: profilesDir)) ?? []
        return files.filter { f in f.hasSuffix(".icc") && staleProfilePrefixes.contains { f.hasPrefix($0) } }
    }

    static func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(32, &ids, &n)
        return ids.prefix(Int(n)).filter { CGDisplayVendorNumber($0) == 0x3758 }
    }

    /// ColorSync's CPU use now: CPU time used over 1.5 s (ps's %cpu is a decaying average, which
    /// stays high for a while after a display came or went).
    private static func colorSyncCPU() -> Double? {
        func cpuSeconds() -> Double? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-axo", "time=,comm="]
            let pipe = Pipe()
            p.standardOutput = pipe
            guard (try? p.run()) != nil else { return nil }
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            // time is [[dd-]hh:]mm:ss.ss
            return out.split(separator: "\n").filter { $0.contains("colorsync") }.compactMap { line -> Double? in
                guard let t = line.trimmingCharacters(in: .whitespaces).split(separator: " ").first else { return nil }
                let parts = t.replacingOccurrences(of: "-", with: ":").split(separator: ":").compactMap { Double($0) }
                return parts.reduce(0) { $0 * 60 + $1 }
            }.reduce(0, +)
        }
        guard let a = cpuSeconds() else { return nil }
        usleep(1_500_000)
        guard let b = cpuSeconds() else { return nil }
        return max(0, b - a) / 1.5 * 100
    }

    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    private static let legacyLuaName = "terminal-app-next.lua"

    static func legacyInstalls() -> [String] {
        var found: [String] = []
        let rex = home.appendingPathComponent(".config/rex")
        if FileManager.default.fileExists(atPath: rex.appendingPathComponent(legacyLuaName).path) { found.append("Rex command") }
        if Skill.legacyDirs.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { found.append("agent skill") }
        return found
    }

    static func removeLegacy() {
        let rex = home.appendingPathComponent(".config/rex")
        let initFile = rex.appendingPathComponent("init.lua")
        if var initLua = try? String(contentsOf: initFile, encoding: .utf8) {
            let lines = initLua.split(separator: "\n", omittingEmptySubsequences: false)
            let kept = lines.filter { !$0.contains(legacyLuaName) }
            if kept.count != lines.count {
                initLua = kept.joined(separator: "\n")
                try? initLua.write(to: initFile, atomically: true, encoding: .utf8)
            }
        }
        try? FileManager.default.removeItem(at: rex.appendingPathComponent(legacyLuaName))
        for d in Skill.legacyDirs { try? FileManager.default.removeItem(at: d) }
    }
}

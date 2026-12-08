import AppKit
import ApplicationServices
import CGVirtualDisplayPrivate
import Foundation
import ScreenCaptureKit


struct AppError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

private let logFD: Int32 = {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/terminal-app.log")
    return open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
}()

let debugInput = ProcessInfo.processInfo.environment["TERMINAL_APP_DEBUG"] != nil

func log(_ message: String) {
    guard logFD >= 0 else { return }
    let line = "\(ISO8601DateFormatter().string(from: Date())) [\(getpid())] \(message)\n"
    line.withCString { _ = write(logFD, $0, strlen($0)) }
}

struct Options {
    var app: String?
    var appArgs: [String] = []
    var fps: Int?
    var list = false
    var keepRunning = false
    var noVirtualDisplay = false
    var noHover = false
    var window: String?
}

func parseOptions() -> Options {
    var o = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    var rest: [String] = []
    while !args.isEmpty {
        let a = args.removeFirst()
        if a == "--" {
            o.appArgs = args
            break
        }
        switch a {
        case "-h", "--help": usage(0)
        case "--list", "-l": o.list = true
        case "--keep-running": o.keepRunning = true
        case "--no-virtual-display": o.noVirtualDisplay = true
        case "--no-hover": o.noHover = true
        case "--window":
            guard let v = args.first else { usage(2) }
            o.window = v; args.removeFirst()
        case "--fps":
            guard let v = args.first.flatMap(Int.init) else { usage(2) }
            o.fps = v; args.removeFirst()
        case "open" where rest.isEmpty: continue
        default: rest.append(a)
        }
    }
    if !rest.isEmpty { o.app = rest.joined(separator: " ") }
    return o
}

func usage(_ code: Int32) -> Never {
    let text = """
    usage: terminal-app [open] [options] <app name | bundle id | path.app> [-- <args for the app>]

    Runs a macOS app inside this terminal pane (Rex, Ghostty, kitty). The app gets a private
    display, its window fills the pane, and it gets the pane's mouse and keyboard.

      --window TITLE        show the app's window whose title contains TITLE
      --fps N               frame rate cap (default: the screen's, 60 or 120)
      --no-virtual-display  capture the window where it is, without a private display
      --no-hover            don't forward the pointer's movement (hover)
      --keep-running        don't quit an app this pane launched when the pane closes
      --list, -l            list apps with windows
      -- <args...>          folders, files, URLs or arguments for the app (open "Visual Studio Code" -- .)

    In the pane: ctrl+q (or the window's red button) closes it, ctrl+esc gives the keyboard
    back to the terminal.

      terminal-app rex install|uninstall   "Terminal App: Open App in a Pane…" in Rex's command palette
      terminal-app skill setup|remove|status|show   teach agents (Claude Code, Codex…) to use terminal-app
      terminal-app pool [status|stop]      inspect or stop the warm virtual display pool
      terminal-app doctor [--fix]          check permissions, display pool, and leftovers
      terminal-app update                  install the latest release (Homebrew: brew upgrade)
      terminal-app --version

    For agents and scripts, on the app in a running pane:
    \(Agent.usage)
    """
    FileHandle.standardError.write(Data(text.utf8))
    exit(code)
}

func listWindows() async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    var seen = Set<pid_t>()
    for w in content.windows where w.windowLayer == 0 && w.frame.width >= 120 && w.frame.height >= 80 {
        guard let app = w.owningApplication, !app.applicationName.isEmpty, seen.insert(app.processID).inserted else { continue }
        print("\(app.applicationName.padding(toLength: 28, withPad: " ", startingAt: 0)) \(app.bundleIdentifier)")
    }
}

// Internal: persistent background display pool daemon (keeps virtual displays warm across panes).
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--display-daemon" {
    DisplayPool.runDaemon()
}

// Internal: configure a private display from a fresh process (avoids stale CGDisplayMode cache).
if CommandLine.arguments.count == 7, CommandLine.arguments[1] == "--configure-display" {
    alarm(4)
    let a = CommandLine.arguments.dropFirst(2).compactMap { Int($0) }
    let ok = a.count == 5 && VirtualDisplay.configure(CGDirectDisplayID(a[0]), width: a[1], height: a[2], scale: a[3], refreshRate: a[4])
    exit(ok ? 0 : 1)
}

// Plugin, skill, and metadata subcommands
if CommandLine.arguments.count >= 2 {
    let a = Array(CommandLine.arguments.dropFirst())
    do {
        switch a {
        case ["rex", "install"]: try RexPlugin.install(); exit(0)
        case ["rex", "uninstall"]: try RexPlugin.uninstall(); exit(0)
        case ["--list-apps"]: RexPlugin.listApps(); exit(0)
        case ["--version"], ["version"]: print("terminal-app \(terminalAppVersion)"); exit(0)
        case ["update"]:
            // Installed with Homebrew (bin/terminal-app links into its Cellar): brew upgrades it.
            if let me = Bundle.main.executableURL?.resolvingSymlinksInPath().path, me.contains("/Cellar/") {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: me.components(separatedBy: "/Cellar/")[0] + "/bin/brew")
                p.arguments = ["upgrade", "terminal-app"]
                try p.run(); p.waitUntilExit(); exit(p.terminationStatus)
            }
            // Otherwise rerun the installer, replacing this copy where it is.
            let installer = ProcessInfo.processInfo.environment["TERMINAL_APP_INSTALLER_URL"]
                ?? "https://raw.githubusercontent.com/frkcn/terminal-app/main/scripts/install.sh"
            var env = ProcessInfo.processInfo.environment
            if env["TERMINAL_APP_INSTALL_DIR"] == nil, let me = Bundle.main.executableURL?.resolvingSymlinksInPath() {
                env["TERMINAL_APP_INSTALL_DIR"] = me.deletingLastPathComponent().path
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "curl -fsSL \"$0\" | sh", installer]
            p.environment = env
            try p.run(); p.waitUntilExit(); exit(p.terminationStatus)
        case ["doctor"]: exit(Doctor.run(fix: false))
        case ["doctor", "--fix"]: exit(Doctor.run(fix: true))
        case _ where a.first == "pool": exit(DisplayPool.runCLI(Array(a.dropFirst())))
        case ["skill", "setup"]: try Skill.setup(); exit(0)
        case ["skill", "remove"]: Skill.remove(); exit(0)
        case ["skill", "status"]: Skill.status(); exit(0)
        case ["skill", "show"]: print(Skill.guide); exit(0)
        default: break
        }
    } catch {
        FileHandle.standardError.write(Data("terminal-app: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

// Agent simulator commands (ls, screenshot, ui, press, tap, type, key, scroll)
if CommandLine.arguments.count >= 2 {
    let args = Array(CommandLine.arguments.dropFirst())
    let done = DispatchSemaphore(value: 0)
    var code: Int32? = nil
    Task.detached { code = await Agent.run(args); done.signal() }
    done.wait()
    if let code { exit(code) }
}

let options = parseOptions()
var session: Session?

Task {
    do {
        if options.list { try await listWindows(); exit(0) }
        guard let name = options.app else { usage(2) }
        guard isatty(STDOUT_FILENO) == 1, isatty(STDIN_FILENO) == 1 else {
            throw AppError("run this in a terminal pane (Rex, Ghostty, or kitty)")
        }
        guard AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) else {
            throw AppError("allow \(HostTerminal.detectedKind.rawValue) in System Settings > Privacy & Security > Accessibility, then run this again")
        }

        let scale = HostTerminal.scale() ?? 2
        let hz = options.fps ?? HostTerminal.refreshRate()
        let tsize = TTY().size()
        let hostFrame = HostTerminal.window()?.frame.size ?? .zero

        if options.noVirtualDisplay {
            // Window-only mode: zero CGVirtualDisplay created
            let resolved = try await resolveApp(name, launchHidden: false, appArgs: options.appArgs)
            let target = try await WindowTarget.find(pid: resolved.app.processIdentifier, title: options.window, preferNewSince: resolved.existingWindows)
            let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let s = Session(
                target: target,
                opts: options,
                appName: resolved.app.localizedName ?? name,
                launchedByUs: resolved.launched,
                display: nil,
                scDisplay: nil,
                shareable: shareable,
                scale: scale,
                refreshRate: hz
            )
            session = s
            do { try await s.start() } catch {
                if resolved.launched && !options.keepRunning { resolved.app.terminate() }
                throw error
            }
        } else {
            // Size the single virtual display ONCE to match the host display so pane resizes/zooms
            // never trigger a 2.2s display swap freeze!
            let screenBounds = HostTerminal.displayBounds().size
            let paneSize = CGSize(
                width: max(CGFloat(tsize.width) / CGFloat(scale), max(hostFrame.width, screenBounds.width)),
                height: max(CGFloat(tsize.height) / CGFloat(scale), max(hostFrame.height, screenBounds.height)) + 40
            )
            let displayTask = Task.detached {
                await VirtualDisplay.make(name: "Pane · \(name)", size: paneSize, scale: scale, refreshRate: hz)
            }
            let resolved = try await resolveApp(name, launchHidden: true, appArgs: options.appArgs)
            let target: WindowTarget
            let display: (VirtualDisplay, SCDisplay, SCShareableContent)
            do {
                target = try await WindowTarget.find(pid: resolved.app.processIdentifier, title: options.window, preferNewSince: resolved.existingWindows)
                guard let d = await displayTask.value else { throw AppError("couldn't create the pane's display") }
                display = d
            } catch {
                if resolved.launched && !options.keepRunning { resolved.app.terminate() }
                throw error
            }
            let s = Session(
                target: target,
                opts: options,
                appName: resolved.app.localizedName ?? name,
                launchedByUs: resolved.launched,
                display: display.0,
                scDisplay: display.1,
                shareable: display.2,
                scale: scale,
                refreshRate: hz
            )
            session = s
            do { try await s.start() } catch {
                if resolved.launched && !options.keepRunning { resolved.app.terminate() }
                throw error
            }
        }
    } catch {
        log("fatal: \(error)")
        FileHandle.standardError.write(Data("terminal-app: \(error)\n".utf8))
        exit(1)
    }
}

CFRunLoopRun()

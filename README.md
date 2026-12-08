# terminal-app

Run a native macOS app inside a terminal pane (Rex, Ghostty, kitty), as if the pane were its
own little machine. Swift, no Electron.

[![Demo: Calculator, an agent and TextEdit, each in a Rex terminal pane (53 s, click to play)](assets/demo.jpg)](assets/demo.mp4)

**Status: release candidate.** It works day to day; the known problems (see [Limits](#limits))
get fixed before 0.1.0.

```sh
curl -fsSL https://raw.githubusercontent.com/frkcn/terminal-app/main/scripts/install.sh | sh
brew install frkcn/tap/terminal-app       # or with Homebrew
```

`terminal-app update` updates it either way (with Homebrew: `brew upgrade terminal-app`).
Use one of the two: an install in ~/.local/bin hides Homebrew's if it comes first in PATH.

For Rex's command palette (cmd+shift+p → **Terminal App: Open App in a Pane…**):

```sh
terminal-app rex install                    # terminal-app rex uninstall removes it
```

Use it in a pane:

```sh
terminal-app open Calculator
terminal-app open "Visual Studio Code" -- .          # arguments for the app (folders, files, URLs)
terminal-app open --window notes TextEdit            # one window of a running app
```

In the pane: the window's **red button** or **ctrl+q** closes it, **ctrl+esc** gives the
keyboard back to the terminal. Everything else is the app's: clicks, drags, scroll, hover,
the keyboard, cmd-shortcuts. `terminal-app doctor` checks permissions and leftovers.

From another device attached to the same Rex session (Rex on an iPhone, another Mac), taps,
clicks and typing reach the app too: the terminal reports them, and input this Mac's own mouse
and keyboard didn't make is delivered to the app. While such input is recent the pane sends
changes sparingly (20 fps, changed tiles only), which keeps Rex's server from falling behind.
Rex on iOS sends only taps (no drags or scrolling), and opens the keyboard on a tap unless
Settings › Keyboard › Open Keyboard Manually is on.

## How it works

1. **A pooled private display per pane.** `CGVirtualDisplay` (private CoreGraphics API,
   `VirtualDisplay.swift`) makes an invisible display, as large as the screen the terminal
   is on and at its scale (Retina or not) and refresh rate (60/120 Hz), at the far corner of
   the display arrangement. A pane that's resized or zoomed is a crop of it, so it never
   has to be replaced.
   - **Warm display pool (`DisplayPool.swift`):** a lightweight background daemon
     (`terminal-app --display-daemon`, auto-started on first pane) owns the virtual displays
     and leases them to panes over a local Unix socket. When a pane closes, its display stays
     alive as a warm spare (retiring automatically after 60 minutes idle, configurable via
     `TERMINAL_APP_POOL_IDLE_SECONDS`) and is reused immediately by the next pane — avoiding
     repeated `CGVirtualDisplay` creation across pane open/close cycles and making subsequent
     panes start much faster. Resolution or scale changes reconfigure the existing display in
     place. `terminal-app pool` inspects the pool; `terminal-app pool stop` tears down idle
     displays right away (note: the next pane will then have to create a fresh display).
   - Displays reuse a small pool of identities ("Terminal Pane 1…8"): macOS keeps a colour
     profile for every display it has seen, and new ones keep ColorSync, and with it the
     WindowServer, busy.
   - Its mode is set by a fresh process of ours (`--configure-display`): once a process has
     read display modes, it never sees the modes of displays added later.
2. **The pane is the window.** The window fills the pane (fixed-size windows like
   Calculator keep their size, centred). An Accessibility observer puts it back the moment
   it moves; a watchdog undoes resizes, minimize, hide, full screen and Stage Manager's
   strip. Sheets and Open/Save panels (which run in a separate process) are kept inside
   the pane; a panel wider than a narrow pane is shown whole, scaled to fit.
3. **Pixels.** ScreenCaptureKit captures the pane's area of that display, without other apps'
   windows (wallpaper, desktop, menu bar), in sRGB, at the screen's refresh rate. The stream
   restarts by itself if macOS interrupts it (sleep, wake, display changes).
4. **Drawing.** kitty graphics through POSIX shared memory (`t=s`): the changed area is found
   with ARM NEON (64 bytes at a time, against the previous frame, which is kept without a
   copy), converted BGRA→RGBA with NEON, and sent as a few cell-aligned tiles or one image,
   inside synchronized output (`?2026`). Rounded window corners are filled with the
   window's own colour.
5. **Input: the app is never activated.** The terminal stays the active app, so Stage
   Manager never shelves it, cmd+tab works, and the terminal's own shortcuts (Rex's leader
   key, splits, command palette) go to it. An event tap swallows clicks, drags, scroll,
   hover and keys meant for the pane and posts them straight to the app
   (`SLEventPostToPid`), which is told locally that it's active and its window is key.
   - The tap's callback decides from cached geometry only and never waits on the
     WindowServer (under load a round trip can take 50–250 ms, and macOS switches off a tap
     that's slow to answer, letting events slip past). Finding which of the app's windows is
     under a click, title bar checks and posting happen in order on a delivery queue.
   - Apps get fresh events (never copies of the terminal's, which carry its routing), and
     are told again before every press that they're active. Text views get the caret, word
     and line selection through Accessibility, since their window is never truly key.
   - Presses on the title bar and window edges, minimize and zoom are dropped (AppKit would
     drag the window off the pane); buttons, tabs and search fields in the title bar work.
   - The pane's place on screen is learnt from the terminal's mouse reports (SGR pixels,
     `?1003`/`?1016`), seeded from Rex's layout so hover works before the first move.
   - Several panes hand the keyboard to each other (a Darwin notification).
6. **Launching.** An app the pane launches starts hidden; its window is moved to the pane's
   display before it's shown. An app with no window is asked for one (reopen, then
   File > New). Closing: an app the pane launched is quit; a window it opened is closed (it
   still asks to save); a window that was already there goes back where it was.

## For agents and scripts

Use the app in a pane from the command line, like a simulator, without touching the mouse or
keyboard:

```sh
terminal-app ls                     # panes running an app
terminal-app screenshot             # PNG of the app's window (from the pane's own frames)
terminal-app ui                     # its controls: #id, role, label, value, frame, actions
terminal-app press "Save"           # by label or #id
terminal-app tap 120 340            # the control at a window point
terminal-app type "hello"           # at the cursor
terminal-app key cmd+s              # a menu shortcut, or return, esc, arrows…
terminal-app scroll down
```

`--pane NAME|BLOCK|PID` picks a pane. `terminal-app skill setup` (run by the installer)
teaches Claude Code, Codex and other agents to use it.

## Permissions

The terminal's: for Rex, **Rex Server** needs Screen Recording and Accessibility
(System Settings > Privacy & Security).

## Limits

- One window per pane (a second window the app opens shows on the pane's display too).
- The menu bar shows the terminal's menus, not the app's (its shortcuts work).
- Input methods that compose text in a separate window (Japanese, Chinese) are untested.
- A warm pooled display stays visible in System Settings > Displays (and Mission Control)
  for 60 minutes after your last pane closes so subsequent panes reuse it without creating a
  new display, then retires automatically. `terminal-app pool stop` removes idle displays
  sooner, at the cost of creating a fresh display on the next pane.
- **Each newly created private display adds a small permanent ColorSync cost until restart.**
  Every time macOS creates a fresh `CGVirtualDisplay` (additional concurrent panes, after the
  60-minute idle retirement, after `terminal-app pool stop`, or after an update restarts the
  pool daemon), macOS asks ColorSync for display info a bit more often until reboot. Reusing
  warm spares eliminates that cost across consecutive panes; `terminal-app doctor` warns if
  ColorSync CPU ever gets high.

## Testing

```sh
./scripts/test.sh            # in a Rex pane; VERBOSE=1 for geometry
```

Opens two panes next to yours and drives them with real mouse and keyboard input:
Calculator (clicks, typing, latency), other panes and cmd+tab still working, the agent
commands, zoom and unzoom, TextEdit (drag-select, title bar, scroll), and a clean exit. Don't
touch the mouse or keyboard while it runs (about two minutes).

## Debugging

```sh
TERMINAL_APP_DEBUG=1 terminal-app open Calculator   # clicks, latency, layout, render stats
tail -f ~/Library/Logs/terminal-app.log
terminal-app doctor
```

## License

MIT: see [LICENSE](LICENSE).

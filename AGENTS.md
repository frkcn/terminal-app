# terminal-app: notes for agents

Runs a native macOS app inside a terminal pane (Rex, which is built on libghostty; Ghostty;
kitty). Swift only, no Electron. README.md says what it does and how; this is about working
on it.

## Build, run, test

```sh
swift build -c release                                   # .build/release/terminal-app
.build/release/terminal-app open Calculator              # in a Rex pane
TERMINAL_APP_DEBUG=1 .build/release/terminal-app open Calculator
tail -f ~/Library/Logs/terminal-app.log                  # all logging goes here (stdout is the picture)
./scripts/test.sh                                        # end-to-end, from a Rex pane
.build/release/terminal-app doctor                       # permissions, leftovers, ColorSync
```

`scripts/test.sh` splits two panes next to yours and drives them with the real mouse and
keyboard (`scripts/testkit.swift`). Run it after any change to input, layout, capture or the
display, and check `sysctl -n vm.loadavg` and `terminal-app doctor` first: on a loaded Mac
(ColorSync busy) the WindowServer is slow and results mean nothing. The script measures
WindowServer hit-test latency first (`testkit latency`) and refuses when it's slow.

Releases: push a tag `vX.Y.Z` (.github/workflows/release.yml builds a universal binary,
publishes it with its SHA-256, and updates frkcn/homebrew-tap once the repo is public).

## Layout

- `main.swift`: options, subcommands (rex, skill, doctor, update, agent commands), startup.
- `Session.swift`: one pane: start, layout, capture, recovery, watchdog, shutdown.
- `InputTap.swift`: the event tap and the delivery queue; calibration; focus handoff.
- `SkyLight.swift`: private SkyLight calls (post to a pid, silent activation, hit tests).
- `HostTerminal.swift`: which terminal we're in, its window, scale, refresh rate.
- `VirtualDisplay.swift`: the pane's private display (pooled lease, mode, placement).
- `DisplayPool.swift`: persistent background display pool daemon (`--display-daemon`, `pool status|stop`, warm spare reuse, in-place reconfigure, crash window rescue).
- `WindowTarget.swift`: one app window through Accessibility; finding/launching the app.
- `Capture.swift`, `KittyRenderer.swift`: ScreenCaptureKit stream, kitty graphics.
- `Sources/CGVirtualDisplayPrivate`: private display API declarations, NEON diff/swizzle, shm.
- `Agent.swift`, `Skill.swift`, `RexPlugin.swift`, `Doctor.swift`: agent commands, agent skill,
  Rex palette command, `doctor`.

## Things that were learnt the hard way

- **Never wait on the WindowServer in the event tap's callback.** SkyLight hit tests and
  `CGWindowListCopyWindowInfo` are microseconds on an idle Mac and 50-250 ms on a loaded one;
  macOS then switches the tap off and clicks and keys slip past it (intermittent lost input).
  The callback decides from cached geometry; the rest runs on the delivery queue.
- **Display identities:** every new (vendor, product, serial) gets a permanent ColorSync
  profile in /Library/ColorSync/Profiles/Displays. Hundreds of them pinned ColorSync at 100%
  CPU and made the WindowServer crawl (a frozen Mac). Even a few new ones can set ColorSync
  off for good (until it's restarted): six made while display setup kept failing did. Use the
  pool (`VirtualDisplay.Slot`); never take a new identity for a retry. `doctor` finds
  leftovers from older versions.
- **Every private display created costs ColorSync a little, until reboot.** A macOS agent keeps
  asking colorsync.displayservices for display info, about 25 more requests a minute for every
  private display ever created since boot (measured: Rex splits add none; 3 panes added 74). A
  day of heavy testing gets ColorSync to 40% CPU and more. This is why `DisplayPool.swift`
  keeps virtual displays alive as warm spares (retiring after 60 min idle, configurable via
  `TERMINAL_APP_POOL_IDLE_SECONDS`) in a persistent background daemon and reconfigures them in
  place (`applySettings:`) rather than creating/destroying a `CGVirtualDisplay` per pane or
  swap. Don't call `terminal-app pool stop` in test loops — reusing warm spares keeps total
  creations per boot minimal (typically 1–2).
- **Display modes:** once a process has read display modes, it never sees later displays'
  modes; the mode is set by a fresh process (`--configure-display`). `CGDisplayPixelsWide`
  reports points for HiDPI modes.
- **Give apps fresh events, never copies of the terminal's.** A copy keeps the terminal's
  routing fields (window under the pointer and more) and apps drop some of those clicks.
  Re-send the local activation event (`SkyLight.markActive`) before every press: AppKit's
  belief that it's active fades, and then a click counts as one into a background window.
- **Text views and clicks:** the window is never really key, so AppKit ignores a plain click
  in a text view (drags still work). The caret, word, line and shift-click selection are set
  through Accessibility after the click (`InputTap.placeCaret`).
- **Rex can have several windows**: the host window is the front-most on-screen one; a press
  before the pane's place is known goes to Rex, which reports it, and it's replayed.
- **The pane's keyboard state starts from Rex** (`focused_block_id` of the active window): a
  pane started with `rex split --focus=false` doesn't have the keyboard.
- **Modifier keys (flagsChanged) always go to the system too**, or cmd+tab misses cmd.
- **A degraded display system looks like a hang in our code.** With ColorSync stuck busy, a new
  process's first display call (`CGMainDisplayID`, SkyLight's `initDisplayState`) has taken 20+ s
  and WindowServer lookups 50-150 ms: panes don't start and tests fail at random. Check
  `terminal-app doctor` first; the fix is a ColorSync restart (it prints the command) or a reboot.
- **Tests need an unlocked screen** (the front app is `loginwindow` when locked), and synthetic
  modifier presses must be released with a key-up event or the system keeps them held.
- **Never activate the app.** Activating it (as versions before the merge did) shelves the
  terminal in Stage Manager and needs hacks for cmd+tab and the terminal's shortcuts.
- **Capture filter:** the display *excluding* other apps' windows. "Only the app's windows"
  marks them shared (a sharing badge over the traffic lights). Never update the stream's
  filter (TCC error -3801): restart the stream.
- **ScreenCaptureKit's window list can lag** for windows opened after the process asked once.
  Stage Manager lists strip windows at thumbnail size: use Accessibility's frame.
- **cmd shortcuts:** AppKit matches key equivalents only against the active app's menus, and
  the app is never active, so a cmd key from the keyboard presses the app's menu item through
  Accessibility (`InputTap.menuItem`, cached per app). Keys that aren't a menu shortcut
  (cmd+arrows in text) are posted as usual.
- **Traffic lights** live in a separate small window; the close button ignores clicks without
  hover, so it's pressed through Accessibility.
- **Main run loop:** `CFRunLoopRun()`, not `dispatchMain()` (display callbacks, AX observers).
- Only ever act on the exact window (by window id), never "the main window".

## Rules when testing on a real Mac

- Never close, quit or rearrange the user's own windows or documents. Use scratch files
  (`.build/test-doc.txt`), close only those by name, and check the user isn't using the app
  under test (two panes on one app interfere).
- Never capture the full screen; capture the terminal's window (`screencapture -l <id>`) cropped
  to the pane, or `terminal-app screenshot`.
- Every private display created costs a ColorSync profile unless it reuses the pool: don't
  write tests that create displays with new identities.
- Keep README.md in step with behaviour. Don't commit planning or research notes.

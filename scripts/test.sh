#!/bin/bash
# End-to-end test in real Rex panes, with real mouse and keyboard input: don't touch the
# mouse or keyboard while it runs (about two minutes). Run it from a Rex pane: ./scripts/test.sh
set -u
cd "$(dirname "$0")/.."
LOG=~/Library/Logs/terminal-app.log
BIN="$PWD/.build/release/terminal-app"
KIT=.build/testkit
DOC=.build/test-doc.txt
pass=0; fail=0
ok()   { echo "  ok    $1"; pass=$((pass + 1)); }
bad()  { echo "  FAIL  $1"; fail=$((fail + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

[ -n "${REX_BLOCK:-}" ] || { echo "run this in a Rex pane"; exit 2; }
swift build -c release 2>&1 | tail -1
swiftc -O -o "$KIT" scripts/testkit.swift || exit 2
printf 'ALPHA BRAVO CHARLIE DELTA\n' > "$DOC"; for i in $(seq 1 300); do echo "line $i of a long document" >> "$DOC"; done
DISPLAYS0=$("$KIT" displays)
INUSE0=$("$BIN" pool status | head -1 | sed -nE 's/.*\(([0-9]+) in use.*/\1/p')
INUSE0=${INUSE0:-0}
# A slow WindowServer (a busy ColorSync, a loaded Mac) makes results mean nothing: measure what
# matters, its hit-test latency (about 0.1 ms when healthy, tens of ms when not).
# (best of three: a build just finished can cause a passing spike)
for _ in 1 2 3; do
  read -r ws50 ws90 < <("$KIT" latency)
  awk -v a="$ws50" -v b="$ws90" 'BEGIN { exit !(a > 2 || b > 10) }' || break
  sleep 2
done
if awk -v a="$ws50" -v b="$ws90" 'BEGIN { exit !(a > 2 || b > 10) }'; then
  echo "the WindowServer is slow (hit test p50 ${ws50} ms, p90 ${ws90} ms):"
  "$BIN" doctor | grep -E -A2 'issue' | head -8
  echo "fix that first (FORCE=1 runs anyway)"; [ -n "${FORCE:-}" ] || exit 2
fi

PANE=$(rex split -b "$REX_BLOCK" --focus=false)              # the app's pane
OTHER=$(rex split -b "$PANE" --split=below --focus=false)    # a plain shell next to it
sleep 2   # let their shells start
# answers APP: the app still answers AppleScript (within 10 s; an app that stops handling
# Apple events hangs every script that talks to it)
answers() {
  osascript -e "tell application \"$1\" to get name" >/dev/null 2>&1 & local p=$!
  for _ in $(seq 1 100); do kill -0 $p 2>/dev/null || { wait $p; return; }; sleep 0.1; done
  kill $p 2>/dev/null; return 1
}
# osa SCRIPT: run an AppleScript, giving up after 10 s
osa() {
  osascript -e "$1" >/dev/null 2>&1 & local p=$!
  for _ in $(seq 1 100); do kill -0 $p 2>/dev/null || return 0; sleep 0.1; done
  kill $p 2>/dev/null; return 1
}
# The display mustn't sleep mid-run (it can be set to sleep after a minute or two).
caffeinate -d -i -w $$ &
cleanup() {
  rex send-key -b "$PANE" ctrl+q >/dev/null 2>&1; sleep 1
  rex block close "$PANE" "$OTHER" >/dev/null 2>&1
  osa 'quit app "Calculator"'
  osa 'tell application "TextEdit" to close (every document whose name is "test-doc.txt") saving no'
  "$KIT" release >/dev/null
}
trap cleanup EXIT

lines() { wc -l < "$LOG"; }
since() { tail -n +$(($1 + 1)) "$LOG"; }
# start APP-ARGS: run terminal-app in the test pane and wait for the first frame
start() {
  rex send-key -b "$PANE" ctrl+q >/dev/null 2>&1; sleep 1.2
  rex send-key -b "$PANE" ctrl+c >/dev/null 2>&1; sleep 0.3   # in some shells ctrl+q starts a search
  N=$(lines)
  rex send -b "$PANE" "env TERMINAL_APP_DEBUG=1 $BIN $*" && rex send-key -b "$PANE" enter
  for _ in $(seq 1 60); do sleep 0.2; since "$N" | grep -q -E 'first frame|fatal' && break; done
  since "$N" | grep -q 'first frame'
}
# calibrate: hover over the pane so it learns where it is; sets PX PY (pane top-left on
# screen) and WX WY (the window's offset inside the pane)
calibrate() {
  local n; n=$(lines)
  open -a Rex; sleep 0.4
  read -r RX RY RW RH < <("$KIT" rex)
  for x in $(seq $((RX + RW - 30)) -40 $((RX + 30))); do
    "$KIT" move "$x" $((RY + RH / 3)); sleep 0.12; "$KIT" move $((x + 3)) $((RY + RH / 3)); sleep 0.12
    since "$n" | grep -q calibrated && break; done
  local off geo
  off=$(grep calibrated "$LOG" | tail -1 | sed -E 's/.*offset \(([-0-9.]+), ([-0-9.]+)\).*/\1 \2/')
  # the window's place, and what's captured (viewport x,y,width) and drawn (width): a window
  # larger than the pane is shown whole, scaled down
  geo=$(grep geometry "$LOG" | tail -1 | sed -E 's/.*window=([-0-9]+),([-0-9]+) .* viewport=([-0-9]+),([-0-9]+),([0-9]+) draw=([0-9]+)x.*/\1 \2 \3 \4 \5 \6/')
  read -r OX OY <<< "$off"; read -r GX GY CX CY VW DW <<< "$geo"
  PX=$((RX + ${OX%.*})); PY=$((RY + ${OY%.*})); WX=$((GX - CX)); WY=$((GY - CY))
  K=$(echo "scale=4; $DW / $VW" | bc)
  [ -n "${VERBOSE:-}" ] && echo "        pane at $PX,$PY, window at +$WX,+$WY in it, drawn at x$K"
}
# at X Y: screen point of window point X Y
at() { echo "$PX $PY $WX $WY $1 $2 $K" | awk '{ printf "%d %d\n", $1 + ($3 + $5) * $7, $2 + ($4 + $6) * $7 }'; }
calc() { "$KIT" calc | sed -E 's/.*\| //'; }

echo "Calculator: mouse"
osa 'quit app "Calculator"'; sleep 0.5
N=$(lines)
start open Calculator && ok "starts" || bad "starts"
since "$N" | grep -o 't+[0-9]*ms first frame' | sed 's/^/        /'
calibrate
for k in "88 155" "33 210" "198 320" "88 320" "198 375"; do "$KIT" click $(at $k); sleep 0.25; done   # AC 7 + 2 =
check "7 + 2 = 9" "$(calc)" "9"
check "Rex stays the active app" "$("$KIT" front)" "Rex"
since "$N" | grep -o 'click -> next frame [0-9.]*ms' | sed 's/^/        /' | head -5

echo "Calculator: keyboard"
"$KIT" click $(at 88 155); sleep 0.3           # AC, and the pane has the keyboard
for k in "28" "28 shift" "20" "24"; do "$KIT" key $k; sleep 0.15; done   # 8 * 3 =
sleep 0.3
check "typed 8*3= gives 24" "$(calc)" "24"
check "Rex still the active app" "$("$KIT" front)" "Rex"

echo "Other panes and Rex shortcuts"
rex focus "$OTHER"; sleep 0.6
for k in 7 16 6; do "$KIT" key $k; sleep 0.06; done   # x y z
sleep 0.4
rex capture -b "$OTHER" 2>/dev/null | grep -q xyz && ok "typing goes to the focused pane" || bad "typing goes to the focused pane"
rex send-key -b "$OTHER" ctrl+u >/dev/null 2>&1
check "the app didn't get it" "$(calc)" "24"
rex focus "$PANE"; sleep 0.4
"$KIT" click $(at 88 155); sleep 0.3
check "cmd+tab still works" "$("$KIT" switcher)" "shown"
sleep 0.8; open -a Rex; sleep 0.5

echo "Agent commands"
"$BIN" ls | grep -q Calculator && ok "ls" || bad "ls"
"$BIN" ui | grep -q -E '"(All Clear|Clear)"' && ok "ui" || bad "ui"
"$BIN" press "All Clear" >/dev/null 2>&1 || "$BIN" press Clear >/dev/null 2>&1
for b in 6 Multiply 7 Equals; do "$BIN" press "$b" >/dev/null || bad "press $b"; done
check "press 6 x 7 = 42" "$(calc)" "42"
SHOT=$("$BIN" screenshot "$PWD/.build/test-shot.png" | cut -f1)
[ -s "$SHOT" ] && ok "screenshot" || bad "screenshot"
"$BIN" ls | grep -q Calculator && ok "pane survives agent commands" || bad "pane survives agent commands"

echo "Zoom the pane, click, unzoom"
rex zoom -b "$PANE" --on; sleep 2
calibrate; "$KIT" click $(at 88 155); sleep 0.25; "$KIT" click $(at 33 210); sleep 0.3
check "click after zoom" "$(calc)" "7"
rex zoom -b "$PANE" --off; sleep 2
calibrate; "$KIT" click $(at 88 155); sleep 0.25; "$KIT" click $(at 88 320); sleep 0.3
check "click after unzoom" "$(calc)" "2"
answers Calculator && ok "Calculator still answers AppleScript" || bad "Calculator still answers AppleScript"
osa 'quit app "Calculator"'

"$KIT" release >/dev/null   # nothing held from the steps before (a ctrl-click is a right click)
echo "TextEdit: select, title bar, scroll"
open -g -a TextEdit "$DOC"; sleep 1
N=$(lines)
start open --window test-doc.txt TextEdit && ok "starts" || bad "starts"
since "$N" | grep -q 'pool slot .*, reused' && ok "reused warm pooled display" || bad "reused warm pooled display"
calibrate
"$KIT" drag $(at 8 37) 80; sleep 0.3
check "drag selects" "$("$KIT" selected test-doc.txt | cut -c 1-5)" "ALPHA"
"$KIT" click $(at 60 37); sleep 0.4                  # a click in the text moves the cursor...
read -r C0 _ <<< "$("$KIT" caret test-doc.txt)"
[ "${C0:-0}" -gt 0 ] && ok "click places the cursor" || bad "click places the cursor (at ${C0:-?})"
"$KIT" key 6 shift; sleep 0.4                          # ...and typing goes there (Z)
"$KIT" selected test-doc.txt >/dev/null
"$KIT" text test-doc.txt | head -1 | grep -q Z && ok "typing goes to the cursor" || bad "typing goes to the cursor"
"$KIT" key 0 cmd; sleep 0.4                            # a cmd shortcut: its menu item (Edit > Select All)
read -r S0 S1 <<< "$("$KIT" caret test-doc.txt)"
[ "${S0:-1}" = 0 ] && [ "${S1:-0}" -gt 5000 ] && ok "cmd+a selects all (menu shortcut)" || bad "cmd+a selects all (selection ${S0:-?} ${S1:-?})"
answers TextEdit && ok "TextEdit still answers AppleScript" || bad "TextEdit still answers AppleScript"
F0=$("$KIT" frame test-doc.txt)
"$KIT" drag $(at 300 12) 120; sleep 0.8
check "title bar doesn't move it" "$("$KIT" frame test-doc.txt)" "$F0"
"$KIT" scroll $(at 300 300) -40 40; sleep 0.5
[ "$("$KIT" visible test-doc.txt)" -gt 0 ] && ok "scrolls" || bad "scrolls"
rex send-key -b "$PANE" ctrl+q; sleep 1.5

echo "After the pane closes"
check "Rex is the active app" "$("$KIT" front)" "Rex"
check "cmd+tab is on" "$("$KIT" hotkeys)" "on"
POOL_LINE=$("$BIN" pool status | head -1)
INUSE=$(echo "$POOL_LINE" | sed -nE 's/.*\(([0-9]+) in use.*/\1/p')
INUSE=${INUSE:-0}
check "display returned to warm pool (in use unchanged)" "$INUSE" "$INUSE0"
POOLED=$(echo "$POOL_LINE" | sed -nE 's/.*: ([0-9]+) online.*/\1/p')
check "no unpooled private display left" "$("$KIT" displays)" "${POOLED:-$DISPLAYS0}"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]

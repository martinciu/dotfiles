#!/opt/homebrew/bin/bash
# Smoke tests for tmux-claude-status and the <prefix> s binding that runs it.
#
# Real tmux, no mocks. A private server (-L …-$$, -f /dev/null) holds the
# sessions. A temp HOME holds a fixture Claude session registry
# ($HOME/.claude/sessions/<pid>.json) and links .config/tmux to this checkout,
# so the binding's `~/.config/tmux/bin/tmux-claude-status` is the helper under
# test, also from a worktree. Registry pids are real processes, because the
# helper joins a Claude session to a window by process ancestry.
#
# The last section presses the real key: a second private server runs a client
# of the first one in a pane, and the chooser is read back with capture-pane.
set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO/.config/tmux/bin/tmux-claude-status"
CONF="$REPO/.config/tmux/tmux.conf"

# Must match the helper. The working colour is the theme's orange; these
# servers load no palette, so the helper falls back to ANSI yellow.
FREE='#[fg=green]✓#[default]'
WORK='#[fg=yellow]◐#[default]'
ASKS='#[fg=magenta]?#[default]'
NONE='#[dim]·#[default]'
ORANGE='#e69875'   # a palette's @color_accent_orange, for the cases that set it

TMP=$(mktemp -d); TMP=$(cd "$TMP" && pwd -P)
FAKE_HOME="$TMP/home"
REG="$FAKE_HOME/.claude/sessions"
mkdir -p "$REG" "$FAKE_HOME/.config"
ln -s "$REPO/.config/tmux" "$FAKE_HOME/.config/tmux"

# Both servers spawn panes through /bin/sh, whatever $SHELL the test runs
# under: a pane command here must not depend on fish or zsh syntax, nor load
# the user's shell config against the temp HOME.
# RGB on every client, so a palette hex reaches the screen as true colour.
printf "set -g default-shell /bin/sh\nset -as terminal-features ',*:RGB'\n" > "$TMP/server.conf"
SOCK="test-claude-status-$$"
OUTER="test-claude-status-outer-$$"
BARE=(env -u TMUX -u TMUX_PANE -u CLAUDE_CONFIG_DIR)
T=("${BARE[@]}" HOME="$FAKE_HOME" tmux -u -L "$SOCK" -f "$TMP/server.conf")
O=("${BARE[@]}" tmux -u -L "$OUTER" -f "$TMP/server.conf")

FOREIGN=""
SOCK_PATH=""
cleanup() {
  "${T[@]}" kill-server 2>/dev/null || true
  "${O[@]}" kill-server 2>/dev/null || true
  # tmux leaves the socket files behind after kill-server.
  [ -n "$SOCK_PATH" ] && rm -f "$SOCK_PATH" "${SOCK_PATH%/*}/$OUTER"
  [ -n "$FOREIGN" ] && kill "$FOREIGN" 2>/dev/null
  [ -n "$TMP" ] && rm -rf "$TMP"
}
trap cleanup EXIT

pass=0
fail=0
fail_msgs=()

assert_eq() {
  local got="$1" want="$2" desc="$3"
  if [ "$got" = "$want" ]; then
    pass=$((pass+1)); echo "  PASS  $desc"
  else
    fail=$((fail+1))
    fail_msgs+=("FAIL  $desc"$'\n'"        got:  '$got'"$'\n'"        want: '$want'")
    echo "  FAIL  $desc"
  fi
}

assert_contains() {
  local hay="$1" needle="$2" desc="$3"
  if printf '%s' "$hay" | /usr/bin/grep -q -F -- "$needle"; then
    pass=$((pass+1)); echo "  PASS  $desc"
  else
    fail=$((fail+1))
    fail_msgs+=("FAIL  $desc"$'\n'"        needle not found: '$needle'"$'\n'"        in: '$(printf '%s' "$hay" | head -n 12)'")
    echo "  FAIL  $desc"
  fi
}

assert_absent() {
  local hay="$1" needle="$2" desc="$3"
  if printf '%s' "$hay" | /usr/bin/grep -q -F -- "$needle"; then
    fail=$((fail+1))
    fail_msgs+=("FAIL  $desc"$'\n'"        unexpected: '$needle'")
    echo "  FAIL  $desc"
  else
    pass=$((pass+1)); echo "  PASS  $desc"
  fi
}

# ─── Fixture: sessions on the private server ────────────────────────────────
# alpha         0:w-busy  1:w-free  2:w-mixed (two panes)
# work/feature  0:only
# plain         0:quiet   (never has a Claude)
cat > "$TMP/pane-with-child.sh" <<'EOF'
#!/bin/sh
# A pane whose registered process is a child of the pane's own process.
sleep 600 &
echo $! > "$1"
wait
EOF
chmod +x "$TMP/pane-with-child.sh"

"${T[@]}" new-session -d -s alpha -n w-busy -x 100 -y 30 'sleep 600'
"${T[@]}" new-window -d -t '=alpha:' -n w-free "$TMP/pane-with-child.sh $TMP/child.pid"
"${T[@]}" new-window -d -t '=alpha:' -n w-mixed 'sleep 600'
"${T[@]}" split-window -d -t '=alpha:2' 'sleep 600'
"${T[@]}" new-session -d -s work/feature -n only 'sleep 600'
"${T[@]}" new-session -d -s plain -n quiet 'sleep 600'

for _ in $(seq 1 50); do [ -s "$TMP/child.pid" ] && break; sleep 0.1; done

pane_pid() { "${T[@]}" display-message -p -t "$1" '#{pane_pid}'; }
P_BUSY=$(pane_pid '=alpha:0')
P_FREE_CHILD=$(cat "$TMP/child.pid" 2>/dev/null)
P_MIX_A=$(pane_pid '=alpha:2.0')
P_MIX_B=$(pane_pid '=alpha:2.1')
P_WF=$(pane_pid '=work/feature:0')
# Ids of alpha's first two panes as the registry's `tmux` field spells them.
ID_W0=$("${T[@]}" display-message -p -t '=alpha:0' '#{window_id}.#{pane_id}')
ID_W1=$("${T[@]}" display-message -p -t '=alpha:1' '#{window_id}.#{pane_id}')

sleep 600 & FOREIGN=$!                 # alive, but under no pane of this server
( exit 0 ) & DEAD=$!; wait "$DEAD"     # reaped

SOCK_PATH=$("${T[@]}" display-message -p '#{socket_path}')
SERVER_PID=$("${T[@]}" display-message -p '#{pid}')

# ─── Helpers ────────────────────────────────────────────────────────────────
noisy=0
# Run the helper the way run-shell does: $TMUX names the server, HOME the home.
run_helper() {
  local out rc
  out=$("${BARE[@]}" HOME="$FAKE_HOME" TMUX="$SOCK_PATH,$SERVER_PID,0" "$@" "$SCRIPT" 2>&1); rc=$?
  if [ "$rc" -ne 0 ] || [ -n "$out" ]; then
    noisy=$((noisy+1)); echo "        (helper rc=$rc output: $out)"
  fi
}

reg_clear() { rm -f "$REG"/*.json; }
# reg <pid> <status> [tmux-field]  — single line, no trailing newline, as Claude writes it.
reg() { printf '{"pid":%s,"status":"%s","tmux":"%s","waitingFor":null}' "$1" "$2" "${3:-}" > "$REG/$1.json"; }

summary() { "${T[@]}" show-options -qv -t "=$1:" @claude_summary; }
glyph()   { "${T[@]}" show-options -wqv -t "=$1" @claude_glyph; }

echo
echo "tmux-claude-status: registry → tmux options"
echo "───────────────────────────────────────────"

assert_eq "$([ -n "$P_BUSY" ] && [ -n "$P_FREE_CHILD" ] && [ -n "$P_MIX_A" ] && [ -n "$P_MIX_B" ] && [ -n "$P_WF" ] && echo ready)" \
  "ready" "fixture: every pane has a process to register"

# 1. The three states, joined by pane pid itself and by a descendant.
reg_clear
reg "$P_BUSY" busy
reg "$P_FREE_CHILD" idle
reg "$P_WF" waiting
"${T[@]}" set-option -t '=plain:' @claude_summary stale
"${T[@]}" set-option -w -t '=plain:0' @claude_glyph stale
run_helper
assert_eq "$(glyph alpha:0)" "$WORK" "busy → working glyph on its window (pid is the pane's process)"
assert_eq "$(glyph alpha:1)" "$FREE" "idle → free glyph (pid is a child of the pane's process)"
assert_eq "$(glyph work/feature:0)" "$ASKS" "waiting → asks glyph, session name with a slash"
assert_eq "$(glyph alpha:2)" "" "window without a Claude carries no glyph"
assert_eq "$(summary alpha)" "$WORK $FREE $NONE" "session summary: one glyph per window, in window order, placeholder for the empty one"
assert_eq "$(summary work/feature)" "$ASKS" "single-window session summary is that one glyph"
assert_eq "$(summary plain)" "" "session without a Claude: stale summary cleared"
assert_eq "$(glyph plain:0)" "" "session without a Claude: stale window glyph cleared"

# 2. Two Claudes in one window: the one that needs me most wins (asks, then
# free, then working), whichever file is read first.
reg_clear
reg "$P_MIX_A" busy
reg "$P_MIX_B" idle
run_helper
assert_eq "$(glyph alpha:2)" "$FREE" "mixed window (busy + idle) → free"
reg_clear
reg "$P_MIX_A" idle
reg "$P_MIX_B" busy
run_helper
assert_eq "$(glyph alpha:2)" "$FREE" "mixed window (idle + busy) → free"
assert_eq "$(summary alpha)" "$NONE $NONE $FREE" "summary follows the windows, not the registry order"
assert_eq "$(glyph alpha:0)" "" "glyph from the previous run is cleared when its Claude is gone"
reg_clear
reg "$P_MIX_A" waiting
reg "$P_MIX_B" idle
run_helper
assert_eq "$(glyph alpha:2)" "$ASKS" "mixed window (waiting + idle) → asks"
reg_clear
reg "$P_MIX_A" idle
reg "$P_MIX_B" waiting
run_helper
assert_eq "$(glyph alpha:2)" "$ASKS" "mixed window (idle + waiting) → asks"
reg_clear
reg "$P_MIX_A" busy
reg "$P_MIX_B" waiting
run_helper
assert_eq "$(glyph alpha:2)" "$ASKS" "mixed window (busy + waiting) → asks"

# 3. Entries that must not mark anything.
reg_clear
reg "$FOREIGN" idle "alpha:$ID_W0"     # live process elsewhere whose registry names our pane id
reg "$DEAD" idle "alpha:$ID_W1"        # reaped process, file left behind
reg "$P_BUSY" compacting               # a status this helper does not know
run_helper
assert_eq "$(summary alpha)" "" "foreign pid, dead pid and unknown status: no summary"
assert_eq "$(glyph alpha:0)$(glyph alpha:1)$(glyph alpha:2)" "" "foreign pid, dead pid and unknown status: no window glyph"

# 4. A damaged registry does not hide the healthy entries.
reg_clear
printf '{"pid":%s,"sta' "$P_FREE_CHILD" > "$REG/broken.json"
: > "$REG/empty.json"
printf '[1,2]' > "$REG/array.json"
printf '{\n  "pid": %s,\n  "status": "busy"\n}\n' "$P_BUSY" > "$REG/$P_BUSY.json"   # pretty-printed
run_helper
assert_eq "$(summary alpha)" "$WORK $NONE $NONE" "broken, empty and non-object files are skipped; a pretty-printed one still counts"

# 5. No registry at all → everything cleared.
mv "$FAKE_HOME/.claude" "$FAKE_HOME/.claude.off"
run_helper
assert_eq "$(summary alpha)$(glyph alpha:0)" "" "missing registry directory clears the options"
mv "$FAKE_HOME/.claude.off" "$FAKE_HOME/.claude"

# 6. CLAUDE_CONFIG_DIR relocates the registry, as it does for Claude Code.
reg_clear
mkdir -p "$TMP/altconf/sessions"
printf '{"pid":%s,"status":"idle"}' "$P_WF" > "$TMP/altconf/sessions/$P_WF.json"
run_helper CLAUDE_CONFIG_DIR="$TMP/altconf"
assert_eq "$(summary work/feature)" "$FREE" "registry is read from \$CLAUDE_CONFIG_DIR/sessions when set"
run_helper
assert_eq "$(summary work/feature)" "" "…and from ~/.claude/sessions when it is not"

# 7. The working colour is the theme's orange, read on every run.
reg_clear
reg "$P_BUSY" busy
"${T[@]}" set-option -g @color_accent_orange "$ORANGE"
run_helper
assert_eq "$(glyph alpha:0)" "#[fg=$ORANGE]◐#[default]" "working glyph takes the palette's @color_accent_orange"
# rose-pine names its red "orange"; red is the one colour the glyphs avoid.
"${T[@]}" set-option -g @color_accent_orange '#eb6f92'
"${T[@]}" set-option -g @color_accent_red '#EB6F92'
run_helper
assert_eq "$(glyph alpha:0)" "$WORK" "a palette whose orange is its red → yellow"
"${T[@]}" set-option -g @color_accent_red '#e67e80'
"${T[@]}" set-option -g @color_accent_orange "$ORANGE"
run_helper
assert_eq "$(glyph alpha:0)" "#[fg=$ORANGE]◐#[default]" "a palette with a red of its own keeps its orange"
"${T[@]}" set-option -gu @color_accent_red
"${T[@]}" set-option -g @color_accent_orange 'red,bg=blue'
run_helper
assert_eq "$(glyph alpha:0)" "$WORK" "a palette value that is not #rrggbb → yellow"
"${T[@]}" set-option -gu @color_accent_orange
run_helper
assert_eq "$(glyph alpha:0)" "$WORK" "no palette loaded → yellow"

# 8. No tmux server to talk to.
out=$("${BARE[@]}" HOME="$FAKE_HOME" TMUX="$TMP/no-such-socket,1,0" "$SCRIPT" 2>&1); rc=$?
assert_eq "$rc:$out" "0:" "no reachable server: silent, exit 0"

assert_eq "$noisy" "0" "every run above was silent and exited 0"

echo
echo "<prefix> s binding"
echo "──────────────────"

# The binding as tmux.conf has it (with its continuation lines), through
# tmux's own config parser.
awk '/^bind s /{p=1} p{print} p && !/\\$/{exit}' "$CONF" > "$TMP/bind.conf"
"${T[@]}" source-file "$TMP/bind.conf"
# Filtered, not `list-keys -T prefix s`: a 3.7 server prints nothing for that.
keys=$("${T[@]}" list-keys -T prefix | /usr/bin/grep -E -- '-T prefix +s ')
assert_eq "$(printf '%s\n' "$keys" | /usr/bin/grep -c .)" "1" "prefix s has one binding"
assert_contains "$keys" "tmux-claude-status" "binding runs the helper"
assert_contains "$keys" "choose-tree -Zs -F" "…and then opens tmux's chooser with a format, in the same binding"

# Real key presses. The client sits on `plain`, so that row is the selected one.
wait_for() {   # wait_for <fixed string>: up to 5 s; leaves the screen in $screen
  local i
  for ((i = 0; i < 50; i++)); do
    screen=$("${O[@]}" capture-pane -p -t '=outer:')
    printf '%s' "$screen" | /usr/bin/grep -q -F -- "$1" && return 0
    sleep 0.1
  done
  return 1
}
open_chooser() { "${O[@]}" send-keys -t '=outer:' C-b "$1"; wait_for "work/feature:" || true; }
# M-+ opens every session; a window's panes need Right on its own row, so go
# to the top (alpha), three rows down (w-mixed, the two-pane window), Right.
expand_tree() {
  "${O[@]}" send-keys -t '=outer:' M-+; wait_for "w-free" || true
  "${O[@]}" send-keys -t '=outer:' g Down Down Down Right; wait_for "sleep" || true
}
close_chooser() {
  local i
  "${O[@]}" send-keys -t '=outer:' q
  for ((i = 0; i < 50; i++)); do
    "${O[@]}" capture-pane -p -t '=outer:' | /usr/bin/grep -q -F "alpha:" || return 0
    sleep 0.1
  done
}
tree_rows() { printf '%s\n' "$screen" | /usr/bin/grep -E '^\([0-9]+\) '; }

reg_clear
run_helper                     # start from cleared options: only the key press may set them
reg "$P_BUSY" busy
reg "$P_FREE_CHILD" idle
reg "$P_WF" waiting

"${O[@]}" new-session -d -s outer -x 120 -y 40 \
  "env -u TMUX -u TMUX_PANE HOME=$FAKE_HOME tmux -u -L $SOCK attach -t plain"
screen=""
wait_for "[plain]" || true     # inner status line is up → the client is attached

open_chooser s
assert_contains "$screen" "alpha: ◐ ✓ ·  3 windows" "chooser row: glyph per window, right after the session name"
assert_contains "$screen" "work/feature: ?  1 windows" "chooser row: single-window session"
assert_contains "$screen" "plain: 1 windows (attached)" "chooser row: session without a Claude is unchanged"
assert_absent "$screen" "#[" "style markers are drawn, not printed"

colours=$("${O[@]}" capture-pane -e -p -t '=outer:')
assert_contains "$colours" "32m✓" "free glyph is drawn in ANSI green"
assert_contains "$colours" "33m◐" "working glyph is drawn in ANSI yellow when no palette is loaded"
assert_contains "$colours" "35m?" "asks glyph is drawn in ANSI magenta"

expand_tree
assert_contains "$screen" "0: ◐ w-busy" "expanded: working glyph before the window name"
assert_contains "$screen" "1: ✓ w-free" "expanded: free glyph before the window name"
assert_contains "$screen" "2: w-mixed" "expanded: window without a Claude has no glyph"
close_chooser

# State is read again on every press.
reg "$P_BUSY" idle
open_chooser s
assert_contains "$screen" "alpha: ✓ ✓ ·  3 windows" "second press shows the state as it is now"
close_chooser

# With a palette loaded, the working glyph is drawn in the palette's orange.
reg "$P_BUSY" busy
"${T[@]}" set-option -g @color_accent_orange "$ORANGE"
open_chooser s
colours=$("${O[@]}" capture-pane -e -p -t '=outer:')
assert_contains "$colours" "38;2;230;152;117m◐" "working glyph is drawn in the palette's orange"
close_chooser
"${T[@]}" set-option -gu @color_accent_orange

# With no Claude anywhere, every row (session, window, pane) is what tmux's
# own chooser draws: the format in tmux.conf restates tmux's default, and this
# is what notices when a tmux upgrade changes that default.
reg_clear
"${T[@]}" bind-key -T prefix S choose-tree -Zs
open_chooser s; expand_tree; ours=$(tree_rows); close_chooser
open_chooser S; expand_tree; stock=$(tree_rows); close_chooser
assert_eq "$(printf '%s\n' "$ours" | /usr/bin/grep -c .)" "10" "expanded tree lists 3 sessions, 5 windows and the 2 panes of the split window"
assert_eq "$ours" "$stock" "no Claude anywhere → rows identical to tmux's default chooser"

echo
echo "─────────────────"
echo "test-tmux-claude-status.sh passed: $pass"
echo "test-tmux-claude-status.sh failed: $fail"
if [ "$fail" -gt 0 ]; then
  echo
  printf '%s\n' "${fail_msgs[@]}"
  exit 1
fi
exit 0

#!/opt/homebrew/bin/bash
# Smoke tests for bin/s.
# Invoked from scripts/test-helpers.sh; can also be run standalone.
#
# Manual smoke-test checklist (run these by hand after the suite passes):
#  1. Inside tmux session `dotfiles`, `s feature-x` -> new session
#     `dotfiles/feature-x` at the worktree path. Repeating `s feature-x`
#     -> switch-client to existing session, no second worktree created.
#  2. Outside tmux, `s` -> fzf picker -> pick `dotfiles` -> attach to
#     `dotfiles` session at ~/code/dotfiles.
#  3. Outside tmux, `s dotfiles feature-x` -> fresh `dotfiles/feature-x`
#     session with worktree at ~/code/dotfiles/.claude/worktrees/feature-x.
set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
S="$REPO/bin/s"

pass=0
fail=0
fail_msgs=()

assert_eq() {
  local got="$1" want="$2" desc="$3"
  if [ "$got" = "$want" ]; then
    pass=$((pass+1))
    echo "  PASS  $desc"
  else
    fail=$((fail+1))
    fail_msgs+=("FAIL  $desc"$'\n'"        got:  '$got'"$'\n'"        want: '$want'")
    echo "  FAIL  $desc"
  fi
}

assert_contains() {
  local got="$1" needle="$2" desc="$3"
  if printf '%s' "$got" | grep -q -F -- "$needle"; then
    pass=$((pass+1))
    echo "  PASS  $desc"
  else
    fail=$((fail+1))
    fail_msgs+=("FAIL  $desc"$'\n'"        got:  '$got'"$'\n'"        needle: '$needle'")
    echo "  FAIL  $desc"
  fi
}

assert_not_contains() {
  local got="$1" needle="$2" desc="$3"
  if printf '%s' "$got" | grep -q -F -- "$needle"; then
    fail=$((fail+1))
    fail_msgs+=("FAIL  $desc"$'\n'"        got:  '$got'"$'\n'"        unwanted: '$needle'")
    echo "  FAIL  $desc"
  else
    pass=$((pass+1))
    echo "  PASS  $desc"
  fi
}

echo
echo "bin/s"
echo "─────"

# Tracked file: missing = FAIL; only a missing tool SKIPs (#431).
if [ ! -x "$S" ]; then
  fail=$((fail+1))
  fail_msgs+=("FAIL  $S missing or not executable")
  echo "  FAIL  $S missing or not executable"
else
  # too many args -> usage
  out=$(env -u TMUX "$S" a b c 2>&1); rc=$?
  assert_eq "$rc" "1" "too many args -> exit 1"
  assert_contains "$out" "Usage:" "too many args -> usage on stderr"

  # 0 args inside tmux -> usage (spec: in-tmux requires at least 1 arg)
  out=$(env TMUX=fake "$S" 2>&1); rc=$?
  assert_eq "$rc" "1" "0-arg in-tmux -> exit 1"
  assert_contains "$out" "Usage:" "0-arg in-tmux -> usage on stderr"

  # ─── shim helpers ──────────────────────────
  # Each test creates a fresh shimdir, writes shims, and prepends to PATH.
  # Shims that record args write to "$shimdir/<name>.log".
  make_shimdir() { mktemp -d; }

  write_sesh_shim() {
    # $1 = shimdir, $2 = JSON to emit for `sesh list -c -j`
    local d="$1" json="$2"
    cat >"$d/sesh" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$d/sesh.log"
if [ "\$1" = "list" ]; then
  printf '%s\n' '$json'
  exit 0
fi
echo "sesh shim: unsupported args: \$*" >&2; exit 99
SHIM
    chmod +x "$d/sesh"
  }

  write_tmux_shim() {
    local d="$1"
    cat >"$d/tmux" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$d/tmux.log"
case "\$1" in
  has-session)
    if [ -f "$d/tmux.has_session_exit" ]; then
      exit "\$(cat "$d/tmux.has_session_exit")"
    fi
    exit 1
    ;;
  attach)
    # No terminal => the real \`tmux attach\` fails; tests opt in to that.
    if [ -f "$d/tmux.attach_exit" ]; then
      exit "\$(cat "$d/tmux.attach_exit")"
    fi
    exit 0
    ;;
  *)
    exit 0 ;;
esac
SHIM
    chmod +x "$d/tmux"
  }

  # ─── project lookup: not found ─────────────
  shimdir=$(make_shimdir)
  write_sesh_shim "$shimdir" '[{"Name":"dotfiles","Path":"/tmp/dotfiles"}]'
  out=$(env -u TMUX PATH="$shimdir:$PATH" "$S" nope 2>&1); rc=$?
  assert_eq "$rc" "1" "explicit project not in sesh -> exit 1"
  assert_contains "$out" "no project named 'nope'" "explicit project not in sesh -> error message"
  rm -rf "$shimdir"

  # ─── project lookup: sesh broken -> distinct error (not "no project named")
  # Without this distinction, a broken sesh sends users hunting for a typo in
  # sesh.local.toml when the real fix is to install/repair sesh.
  shimdir=$(make_shimdir)
  cat >"$shimdir/sesh" <<'SHIM'
#!/opt/homebrew/bin/bash
exit 1
SHIM
  chmod +x "$shimdir/sesh"
  out=$(env -u TMUX PATH="$shimdir:$PATH" "$S" anything 2>&1); rc=$?
  assert_eq "$rc" "1" "sesh broken -> exit 1 (not 127)"
  assert_contains "$out" "sesh list failed" "sesh broken -> distinct error, not 'no project named'"
  rm -rf "$shimdir"

  # ─── picker: outside tmux, 0 args, mocked fzf auto-selects ─────────
  shimdir=$(make_shimdir)
  # Two real-repo fixtures + one non-repo to verify filtering.
  fixture=$(mktemp -d)
  mkdir -p "$fixture/dotfiles" "$fixture/strava"
  ( cd "$fixture/dotfiles" && git init -q && git -c user.email=t@t -c user.name=t commit --allow-empty -q -m i )
  ( cd "$fixture/strava"   && git init -q && git -c user.email=t@t -c user.name=t commit --allow-empty -q -m i )
  json=$(printf '[{"Name":"home","Path":"%s"},{"Name":"dotfiles","Path":"%s"},{"Name":"strava","Path":"%s"}]' \
    "$fixture" "$fixture/dotfiles" "$fixture/strava")
  write_sesh_shim "$shimdir" "$json"
  write_tmux_shim "$shimdir"
  # fzf shim: log stdin, emit the first line back (auto-pick).
  cat >"$shimdir/fzf" <<'SHIM'
#!/opt/homebrew/bin/bash
input=$(cat)
echo "$input" >"$(dirname "$0")/fzf.stdin"
printf '%s\n' "$input" | head -n1
SHIM
  chmod +x "$shimdir/fzf"
  out=$(env -u TMUX PATH="$shimdir:$PATH" "$S" 2>&1); rc=$?
  assert_eq "$rc" "0" "picker auto-pick completes successfully"
  # The picker input must NOT contain the non-repo "home" entry.
  picker_in=$(cat "$shimdir/fzf.stdin")
  if printf '%s' "$picker_in" | grep -q '^home	'; then
    fail=$((fail+1))
    fail_msgs+=("FAIL  picker should filter out non-repo 'home' entry"$'\n'"        input: '$picker_in'")
    echo "  FAIL  picker should filter out non-repo 'home' entry"
  else
    pass=$((pass+1))
    echo "  PASS  picker filters non-repo entries"
  fi
  rm -rf "$shimdir" "$fixture"

  # ─── picker: user cancels (fzf exits 130) -> clean exit 0 ──────────
  shimdir=$(make_shimdir)
  write_sesh_shim "$shimdir" '[{"Name":"dotfiles","Path":"/tmp"}]'
  cat >"$shimdir/fzf" <<'SHIM'
#!/opt/homebrew/bin/bash
exit 130
SHIM
  chmod +x "$shimdir/fzf"
  out=$(env -u TMUX PATH="$shimdir:$PATH" "$S" 2>&1); rc=$?
  assert_eq "$rc" "0" "fzf cancel -> exit 0"
  rm -rf "$shimdir"

  # ─── infer project from cwd (inside tmux) ──────────────────────────
  shimdir=$(make_shimdir)
  fixture=$(mktemp -d)
  ( cd "$fixture" && git init -q && git -c user.email=t@t -c user.name=t commit --allow-empty -q -m i )
  # Add a worktree so we can verify --git-common-dir resolves to the main repo.
  ( cd "$fixture" && git worktree add -q wt-x -b feat/x >/dev/null 2>&1 )
  # Use physical path (resolves macOS /var -> /private/var symlink) to match
  # what git rev-parse --path-format=absolute returns.
  fixture_real=$(cd "$fixture" && pwd -P)
  json=$(printf '[{"Name":"fixproject","Path":"%s"}]' "$fixture_real")
  write_sesh_shim "$shimdir" "$json"
  write_tmux_shim "$shimdir"
  cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$shimdir/wt.log"
printf '{"action":"created","branch":"feature-y","path":"$fixture_real/.claude/worktrees/feature-y"}\n'
SHIM
  chmod +x "$shimdir/wt"
  # Run from inside the worktree subdir.
  out=$( cd "$fixture/wt-x" && env TMUX=fake PATH="$shimdir:$PATH" "$S" feature-y 2>&1 ); rc=$?
  assert_eq "$rc" "0" "inferred-project flow completes (switch-client)"
  assert_contains "$(cat "$shimdir/tmux.log")" "switch-client -t =fixproject/feature-y:" \
    "infers project name 'fixproject' from cwd's main worktree path"
  rm -rf "$shimdir" "$fixture"

  # ─── infer fail: cwd not in any git repo ───────────────────────────
  shimdir=$(make_shimdir)
  fixture=$(mktemp -d)  # not a git repo
  write_sesh_shim "$shimdir" '[]'
  out=$( cd "$fixture" && env TMUX=fake PATH="$shimdir:$PATH" "$S" feature-y 2>&1 ); rc=$?
  assert_eq "$rc" "1" "cwd not in repo -> exit 1"
  assert_contains "$out" "not in a git repo" "cwd not in repo -> error message"
  rm -rf "$shimdir" "$fixture"

  # ─── infer fail: cwd's repo not in sesh config ─────────────────────
  shimdir=$(make_shimdir)
  fixture=$(mktemp -d)
  ( cd "$fixture" && git init -q && git -c user.email=t@t -c user.name=t commit --allow-empty -q -m i )
  write_sesh_shim "$shimdir" '[{"Name":"otherproject","Path":"/some/other/path"}]'
  out=$( cd "$fixture" && env TMUX=fake PATH="$shimdir:$PATH" "$S" feature-y 2>&1 ); rc=$?
  assert_eq "$rc" "1" "cwd repo not in sesh -> exit 1"
  assert_contains "$out" "cwd's repo is not in your sesh config" "cwd repo not in sesh -> error message"
  rm -rf "$shimdir" "$fixture"

  # ─── worktree creation: 2-arg flow invokes wt with correct args ────
  shimdir=$(make_shimdir)
  write_sesh_shim "$shimdir" '[{"Name":"dotfiles","Path":"/tmp/fakerepo"}]'
  write_tmux_shim "$shimdir"
  cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$shimdir/wt.log"
# Emit the same JSON shape as real wt --format=json
printf '{"action":"created","branch":"feature-x","path":"/tmp/fakerepo/.claude/worktrees/feature-x"}\n'
SHIM
  chmod +x "$shimdir/wt"
  out=$(env -u TMUX PATH="$shimdir:$PATH" "$S" dotfiles feature-x 2>&1); rc=$?
  assert_eq "$rc" "0" "2-arg flow completes after wt (attach)"
  wt_args=$(cat "$shimdir/wt.log")
  assert_contains "$wt_args" "-C /tmp/fakerepo switch --create --no-cd --format=json feature-x" \
    "wt invoked with -C <project_path> switch --create --no-cd --format=json <name>"
  rm -rf "$shimdir"

  # ─── 1-arg out: session=<project>, no worktree, no wt call ─────────
  shimdir=$(make_shimdir)
  write_sesh_shim "$shimdir" '[{"Name":"dotfiles","Path":"/tmp/fakerepo"}]'
  write_tmux_shim "$shimdir"
  # wt shim that fails loudly if invoked
  cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
echo "wt should not be called in 1-arg-out flow" >&2; exit 99
SHIM
  chmod +x "$shimdir/wt"
  out=$(env -u TMUX PATH="$shimdir:$PATH" "$S" dotfiles 2>&1); rc=$?
  assert_eq "$rc" "0" "1-arg-out happy path -> exit 0"
  log=$(cat "$shimdir/tmux.log")
  assert_contains "$log" "has-session -t =dotfiles:" "1-arg-out checks has-session for project name"
  assert_contains "$log" "new-session -d -s dotfiles -c /tmp/fakerepo" \
    "1-arg-out creates tmux session at project path"
  assert_contains "$log" "attach -t =dotfiles:" "1-arg-out attaches (TMUX unset)"
  assert_contains "$log" "set-option -t =dotfiles: @session_root /tmp/fakerepo" \
    "1-arg-out stamps @session_root with project root"
  assert_not_contains "$log" "send-keys" "1-arg-out does not bootstrap claude (project main session, no worktree)"
  assert_not_contains "$log" "new-window" "1-arg-out does not open a second window"
  rm -rf "$shimdir"

  # ─── 2-arg out: session=<project>/<name>, wt creates worktree ──────
  shimdir=$(make_shimdir)
  write_sesh_shim "$shimdir" '[{"Name":"dotfiles","Path":"/tmp/fakerepo"}]'
  write_tmux_shim "$shimdir"
  cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$shimdir/wt.log"
printf '{"action":"created","branch":"feature-x","path":"/tmp/fakerepo/.claude/worktrees/feature-x"}\n'
SHIM
  chmod +x "$shimdir/wt"
  out=$(env -u TMUX PATH="$shimdir:$PATH" "$S" dotfiles feature-x 2>&1); rc=$?
  assert_eq "$rc" "0" "2-arg out happy path -> exit 0"
  log=$(cat "$shimdir/tmux.log")
  assert_contains "$log" "new-session -d -s dotfiles/feature-x -c /tmp/fakerepo/.claude/worktrees/feature-x" \
    "2-arg-out creates tmux session named <project>/<name> at worktree path"
  assert_contains "$log" "attach -t =dotfiles/feature-x:" "2-arg-out attaches (TMUX unset)"
  assert_contains "$log" "set-option -t =dotfiles/feature-x: @session_root /tmp/fakerepo/.claude/worktrees/feature-x" \
    "2-arg-out stamps @session_root on the session"
  assert_contains "$log" "send-keys -t =dotfiles/feature-x: claude Enter" \
    "2-arg-out fresh session sends 'claude' to window 1"
  assert_contains "$log" "new-window -d -t =dotfiles/feature-x: -c /tmp/fakerepo/.claude/worktrees/feature-x" \
    "2-arg-out fresh session opens window 2 in background at worktree path"
  rm -rf "$shimdir"

  # ─── 2-arg in tmux: switch-client instead of attach ─────────────────
  shimdir=$(make_shimdir)
  write_sesh_shim "$shimdir" '[{"Name":"dotfiles","Path":"/tmp/fakerepo"}]'
  write_tmux_shim "$shimdir"
  cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$shimdir/wt.log"
printf '{"action":"created","branch":"feature-x","path":"/tmp/fakerepo/.claude/worktrees/feature-x"}\n'
SHIM
  chmod +x "$shimdir/wt"
  out=$(env TMUX=fake PATH="$shimdir:$PATH" "$S" dotfiles feature-x 2>&1); rc=$?
  assert_eq "$rc" "0" "2-arg in tmux happy path -> exit 0"
  log=$(cat "$shimdir/tmux.log")
  assert_contains "$log" "switch-client -t =dotfiles/feature-x:" \
    "2-arg-in uses switch-client (TMUX set)"
  if printf '%s' "$log" | grep -q "attach -t"; then
    fail=$((fail+1))
    fail_msgs+=("FAIL  in-tmux must not use 'attach -t'"$'\n'"        log: '$log'")
    echo "  FAIL  in-tmux must not use 'attach -t'"
  else
    pass=$((pass+1))
    echo "  PASS  in-tmux does not use 'attach -t'"
  fi
  assert_contains "$log" "set-option -t =dotfiles/feature-x: @session_root /tmp/fakerepo/.claude/worktrees/feature-x" \
    "2-arg-in stamps @session_root on the session"
  rm -rf "$shimdir"

  # ─── has-session short-circuit: no new-session, but wt + stamp still run ──
  # When the session already exists, we skip new-session creation but STILL
  # call wt (idempotent per bin/s:25) and re-stamp @session_root — the latter
  # is how sessions whose options were lost self-heal.
  shimdir=$(make_shimdir)
  write_sesh_shim "$shimdir" '[{"Name":"dotfiles","Path":"/tmp/fakerepo"}]'
  write_tmux_shim "$shimdir"
  echo 0 >"$shimdir/tmux.has_session_exit"   # session "exists"
  cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$shimdir/wt.log"
printf '{"action":"existing","branch":"feature-x","path":"/tmp/fakerepo/.claude/worktrees/feature-x"}\n'
SHIM
  chmod +x "$shimdir/wt"
  out=$(env -u TMUX PATH="$shimdir:$PATH" "$S" dotfiles feature-x 2>&1); rc=$?
  assert_eq "$rc" "0" "has-session=0 short-circuit -> exit 0"
  log=$(cat "$shimdir/tmux.log")
  if printf '%s' "$log" | grep -q "new-session"; then
    fail=$((fail+1))
    fail_msgs+=("FAIL  has-session=0 should skip new-session"$'\n'"        log: '$log'")
    echo "  FAIL  has-session=0 should skip new-session"
  else
    pass=$((pass+1))
    echo "  PASS  has-session=0 skips new-session"
  fi
  assert_contains "$log" "set-option -t =dotfiles/feature-x: @session_root /tmp/fakerepo/.claude/worktrees/feature-x" \
    "has-session=0 still stamps @session_root (handles post-restore wipe)"
  assert_contains "$log" "attach -t =dotfiles/feature-x:" "has-session=0 still attaches"
  assert_not_contains "$log" "send-keys" "existing session is not re-bootstrapped (no extra send-keys)"
  assert_not_contains "$log" "new-window" "existing session is not re-bootstrapped (no extra new-window)"
  rm -rf "$shimdir"

  # ─── 0-arg picker -> session=<project>, no worktree ────────────────
  shimdir=$(make_shimdir)
  fixture=$(mktemp -d)
  mkdir -p "$fixture/dotfiles"
  ( cd "$fixture/dotfiles" && git init -q && git -c user.email=t@t -c user.name=t commit --allow-empty -q -m i )
  fixture_real=$(cd "$fixture/dotfiles" && pwd -P)
  json=$(printf '[{"Name":"dotfiles","Path":"%s"}]' "$fixture_real")
  write_sesh_shim "$shimdir" "$json"
  write_tmux_shim "$shimdir"
  cat >"$shimdir/fzf" <<'SHIM'
#!/opt/homebrew/bin/bash
head -n1
SHIM
  chmod +x "$shimdir/fzf"
  out=$(env -u TMUX PATH="$shimdir:$PATH" "$S" 2>&1); rc=$?
  assert_eq "$rc" "0" "picker happy path -> exit 0"
  log=$(cat "$shimdir/tmux.log")
  assert_contains "$log" "new-session -d -s dotfiles -c $fixture_real" \
    "picker creates session at picked project path"
  assert_contains "$log" "set-option -t =dotfiles: @session_root $fixture_real" \
    "picker stamps @session_root with picked project path"
  assert_not_contains "$log" "send-keys" "picker does not bootstrap claude (project main session, no worktree)"
  assert_not_contains "$log" "new-window" "picker does not open a second window"
  rm -rf "$shimdir" "$fixture"

  # ─── 1-arg in tmux: session=<project>/<name>, wt creates worktree ──
  shimdir=$(make_shimdir)
  fixture=$(mktemp -d)
  ( cd "$fixture" && git init -q && git -c user.email=t@t -c user.name=t commit --allow-empty -q -m i )
  fixture_real=$(cd "$fixture" && pwd -P)
  json=$(printf '[{"Name":"fixproject","Path":"%s"}]' "$fixture_real")
  write_sesh_shim "$shimdir" "$json"
  write_tmux_shim "$shimdir"
  cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$shimdir/wt.log"
printf '{"action":"created","branch":"feature-y","path":"$fixture_real/.claude/worktrees/feature-y"}\n'
SHIM
  chmod +x "$shimdir/wt"
  out=$( cd "$fixture" && env TMUX=fake PATH="$shimdir:$PATH" "$S" feature-y 2>&1 ); rc=$?
  assert_eq "$rc" "0" "1-arg in-tmux happy path -> exit 0"
  log=$(cat "$shimdir/tmux.log")
  assert_contains "$log" "new-session -d -s fixproject/feature-y -c $fixture_real/.claude/worktrees/feature-y" \
    "1-arg in-tmux creates session named <inferred-project>/<name> at worktree"
  assert_contains "$log" "switch-client -t =fixproject/feature-y:" \
    "1-arg in-tmux uses switch-client"
  assert_contains "$log" "set-option -t =fixproject/feature-y: @session_root $fixture_real/.claude/worktrees/feature-y" \
    "1-arg-in stamps @session_root with worktree path"
  assert_contains "$log" "send-keys -t =fixproject/feature-y: claude Enter" \
    "1-arg-in fresh session sends 'claude' to window 1"
  assert_contains "$log" "new-window -d -t =fixproject/feature-y: -c $fixture_real/.claude/worktrees/feature-y" \
    "1-arg-in fresh session opens window 2 in background at worktree path"
  rm -rf "$shimdir" "$fixture"

  # ─── S_NO_ATTACH=1: create/reuse worktree + session, never attach ──
  # Headless callers (the quickfix-factory daemon) have no terminal, so
  # `tmux attach` would fail; the session must just exist afterwards.
  shimdir=$(make_shimdir)
  write_sesh_shim "$shimdir" '[{"Name":"proj","Path":"/tmp/fakerepo"}]'
  write_tmux_shim "$shimdir"
  cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$shimdir/wt.log"
printf '{"action":"created","branch":"feat","path":"/tmp/fakerepo/.claude/worktrees/feat"}\n'
SHIM
  chmod +x "$shimdir/wt"
  echo 1 >"$shimdir/tmux.attach_exit"   # like the real tmux: no terminal, attach fails
  out=$(env -u TMUX S_NO_ATTACH=1 PATH="$shimdir:$PATH" "$S" proj feat 2>/dev/null); rc=$?
  assert_eq "$rc" "0" "s: S_NO_ATTACH=1, 2 args, outside tmux -> exit 0"
  log=$(cat "$shimdir/tmux.log")
  verdict="bad: $log"
  if printf '%s' "$log" | grep -q -F -- "new-session -d -s proj/feat" \
     && ! printf '%s' "$log" | grep -q -E -- "attach|switch-client"; then
    verdict=ok
  fi
  assert_eq "$verdict" "ok" "s: S_NO_ATTACH=1 -> new-session logged, no attach"
  assert_eq "$out" "proj/feat" "s: S_NO_ATTACH=1 -> session name on stdout"
  rm -rf "$shimdir"

  shimdir=$(make_shimdir)
  write_sesh_shim "$shimdir" '[{"Name":"proj","Path":"/tmp/fakerepo"}]'
  write_tmux_shim "$shimdir"
  cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$shimdir/wt.log"
printf '{"action":"created","branch":"feat","path":"/tmp/fakerepo/.claude/worktrees/feat"}\n'
SHIM
  chmod +x "$shimdir/wt"
  out=$(env TMUX=fake S_NO_ATTACH=1 PATH="$shimdir:$PATH" "$S" proj feat 2>&1); rc=$?
  log=$(cat "$shimdir/tmux.log")
  assert_not_contains "$log" "switch-client" "s: S_NO_ATTACH=1 inside tmux -> no switch-client"
  rm -rf "$shimdir"

  # ─── exact tmux targets: dotted project name (ciunelis.pl) ─────────
  # A bare `-t ciunelis.pl/42-x` is parsed as session.pane and fails on a
  # real tmux, so every session-targeted call must use the exact `=name:`
  # form. S_NO_ATTACH still prints the PLAIN session name (not `=name:`).
  shimdir=$(make_shimdir)
  write_sesh_shim "$shimdir" '[{"Name":"ciunelis.pl","Path":"/tmp/fakerepo"}]'
  write_tmux_shim "$shimdir"
  cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$shimdir/wt.log"
printf '{"action":"created","branch":"42-x","path":"/tmp/fakerepo/.claude/worktrees/42-x"}\n'
SHIM
  chmod +x "$shimdir/wt"
  out=$(env -u TMUX S_NO_ATTACH=1 S_CLAUDE_CMD="claude --resume abc" PATH="$shimdir:$PATH" "$S" ciunelis.pl 42-x 2>/dev/null); rc=$?
  assert_eq "$rc" "0" "s: dotted project, S_NO_ATTACH=1 -> exit 0"
  assert_eq "$out" "ciunelis.pl/42-x" "s: dotted project -> plain session name on stdout"
  log=$(cat "$shimdir/tmux.log")
  assert_contains "$log" "has-session -t =ciunelis.pl/42-x:" "s: dotted project -> has-session uses exact target"
  assert_contains "$log" "new-session -d -s ciunelis.pl/42-x -c" "s: dotted project -> new-session keeps the plain name"
  assert_contains "$log" "send-keys -t =ciunelis.pl/42-x: claude --resume abc Enter" \
    "s: dotted project -> send-keys uses exact target and S_CLAUDE_CMD"
  assert_contains "$log" "new-window -d -t =ciunelis.pl/42-x: -c" "s: dotted project -> new-window uses exact target"
  assert_contains "$log" "set-option -t =ciunelis.pl/42-x: @session_root" "s: dotted project -> set-option uses exact target"
  rm -rf "$shimdir"

  # ─── exact tmux targets: real tmux on an isolated socket ───────────
  # Shims can't prove the targets resolve; a throwaway `-L` server can.
  # Covers (1) a dotted project name end to end, twice (the second call
  # must find the session, not die on "duplicate session"), and (2) a bare
  # number branch ("proj/42") that must NOT prefix-match "proj/422-x".
  real_tmux=$(command -v tmux || true)
  if [ -z "$real_tmux" ]; then
    echo "  SKIP  real-tmux exact-target tests (tmux not installed)"
  else
    shimdir=$(make_shimdir)
    sock="s-test-$$-$RANDOM"
    wtdir=$(mktemp -d)
    write_sesh_shim "$shimdir" '[{"Name":"ciunelis.pl","Path":"/tmp"},{"Name":"proj","Path":"/tmp"}]'
    cat >"$shimdir/tmux" <<SHIM
#!/opt/homebrew/bin/bash
exec "$real_tmux" -L "$sock" -f /dev/null "\$@"
SHIM
    chmod +x "$shimdir/tmux"
    cat >"$shimdir/wt" <<SHIM
#!/opt/homebrew/bin/bash
printf '{"action":"created","branch":"x","path":"$wtdir"}\n'
SHIM
    chmod +x "$shimdir/wt"
    run_s() { env -u TMUX S_NO_ATTACH=1 S_CLAUDE_CMD="true" PATH="$shimdir:$PATH" "$S" "$@" 2>/dev/null; }

    out=$(run_s ciunelis.pl 42-x); rc=$?
    assert_eq "$rc" "0" "s: real tmux, dotted project -> exit 0"
    assert_eq "$out" "ciunelis.pl/42-x" "s: real tmux, dotted project -> plain session name"
    out=$(run_s ciunelis.pl 42-x); rc=$?
    assert_eq "$rc" "0" "s: real tmux, dotted project, second call finds the session (no duplicate)"
    assert_eq "$("$shimdir/tmux" list-windows -t "=ciunelis.pl/42-x:" 2>/dev/null | wc -l | tr -d ' ')" "2" \
      "s: real tmux, dotted project -> window 1 + background window 2, not re-bootstrapped"
    assert_eq "$("$shimdir/tmux" show-options -v -t "=ciunelis.pl/42-x:" @session_root 2>/dev/null)" "$wtdir" \
      "s: real tmux, dotted project -> @session_root stamped"

    "$shimdir/tmux" new-session -d -s "proj/422-x" -c /tmp
    out=$(run_s proj 42); rc=$?
    assert_eq "$rc" "0" "s: real tmux, bare-number branch -> exit 0"
    assert_eq "$("$shimdir/tmux" has-session -t "=proj/42:" 2>&1 && echo yes)" "yes" \
      "s: real tmux, proj/42 is created despite existing proj/422-x"
    assert_eq "$("$shimdir/tmux" show-options -v -t "=proj/422-x:" @session_root 2>/dev/null)" "" \
      "s: real tmux, proj/422-x is not stamped by an s run for proj/42"

    "$shimdir/tmux" kill-server 2>/dev/null
    # kill-server leaves the socket file behind: drop it, or every run adds one.
    rm -f "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$sock"
    rm -rf "$shimdir" "$wtdir"
  fi
fi

# ─── Summary ────────────────────────────────
echo
echo "─────────────────"
echo "test-s.sh passed: $pass"
echo "test-s.sh failed: $fail"
if [ "$fail" -gt 0 ]; then
  echo
  printf '%s\n' "${fail_msgs[@]}"
  exit 1
fi
exit 0

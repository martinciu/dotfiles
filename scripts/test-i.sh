#!/opt/homebrew/bin/bash
# Smoke tests for bin/i, bin/ap and their shared bin/_issue-session — the closed-bead guard in particular.
# Invoked from scripts/test-helpers.sh; can also be run standalone.
#
# Harness: real `bd` against a scratch .beads per fixture; gh / sesh / s are
# PATH shims (pattern from test-s.sh). The slug is always passed explicitly
# so the slm pipeline is never invoked — these tests stay deterministic and
# offline.
set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
I="$REPO/bin/i"
AP="$REPO/bin/ap"
HELPER="$REPO/bin/_issue-session"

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
echo "bin/i + bin/ap"
echo "──────────────"

# Tracked file: missing = FAIL; only a missing tool SKIPs (#431).
if [ ! -x "$I" ]; then
  fail=$((fail+1))
  fail_msgs+=("FAIL  $I missing or not executable")
  echo "  FAIL  $I missing or not executable"
elif [ ! -x "$AP" ]; then
  fail=$((fail+1))
  fail_msgs+=("FAIL  $AP missing or not executable")
  echo "  FAIL  $AP missing or not executable"
elif [ ! -f "$HELPER" ]; then
  fail=$((fail+1))
  fail_msgs+=("FAIL  $HELPER missing")
  echo "  FAIL  $HELPER missing"
elif ! command -v bd >/dev/null 2>&1; then
  echo "  SKIP — bd not installed"
else
  # ─── fixture + shim helpers ────────────────
  # A fixture is a temp git repo with its own scratch .beads (prefix t-, so
  # issue 7 → bead t-7). Shims shadow gh / sesh / s on PATH; bd, jq, git
  # stay real.
  make_fixture() {
    local fx
    fx=$(mktemp -d)
    ( cd "$fx" && git init -q . && bd init --stealth --prefix t- >/dev/null 2>&1 )
    # Physical path (resolves macOS /var -> /private/var) to match what
    # bin/_issue-session computes via git rev-parse --path-format=absolute + pwd -P.
    cd "$fx" && pwd -P
  }

  write_shims() {
    # $1 = shimdir, $2 = fixture real path (sesh must map it to a project)
    local d="$1" fx="$2"
    cat >"$d/gh" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$d/gh.log"
printf '{"title":"Test issue seven","body":"Test body","url":"https://github.com/x/y/issues/7"}\n'
SHIM
    cat >"$d/sesh" <<SHIM
#!/opt/homebrew/bin/bash
printf '[{"Name":"fixproject","Path":"%s"}]\n' '$fx'
SHIM
    cat >"$d/s" <<SHIM
#!/opt/homebrew/bin/bash
echo "\$@" >>"$d/s.log"
echo "S_CLAUDE_CMD=\${S_CLAUDE_CMD:-}" >>"$d/s.log"
exit 0
SHIM
    chmod +x "$d/gh" "$d/sesh" "$d/s"
  }

  bead_status() { ( cd "$1" && bd show t-7 --json 2>/dev/null | jq -r '.[0].status // empty' ); }
  bead_json()   { ( cd "$1" && bd show t-7 --json 2>/dev/null ); }

  # ─── non-numeric issue arg -> usage error ──────────────────────────
  out=$("$I" notanumber 2>&1); rc=$?
  assert_eq "$rc" "1" "non-numeric issue -> exit 1"
  assert_contains "$out" "issue must be a number" "non-numeric issue -> error message"

  # ─── fresh issue: bead created, s exec'd with project + branch ─────
  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"
  out=$( cd "$fx" && env PATH="$shimdir:$PATH" "$I" 7 myslug 2>&1 ); rc=$?
  assert_eq "$rc" "0" "fresh issue -> exit 0"
  assert_eq "$(bead_status "$fx")" "open" "fresh issue -> bead t-7 created open"
  assert_contains "$(bead_json "$fx")" "branch:7-myslug" "fresh issue -> branch label added"
  assert_contains "$(cat "$shimdir/s.log")" "fixproject 7-myslug" "fresh issue -> s called with project + branch"
  assert_contains "$(cat "$shimdir/s.log")" "/mc:brainstorm" "fresh issue -> s seeded with /mc:brainstorm"

  # ─── re-run on an OPEN bead: adopt silently, no prompt ─────────────
  out=$( cd "$fx" && env PATH="$shimdir:$PATH" "$I" 7 otherslug 2>&1 ); rc=$?
  assert_eq "$rc" "0" "open-bead re-run -> exit 0"
  assert_not_contains "$out" "closed" "open-bead re-run -> no closed-bead prompt"
  assert_contains "$(cat "$shimdir/s.log")" "fixproject 7-otherslug" "open-bead re-run -> s called with new branch"
  rm -rf "$shimdir" "$fx"

  # ─── closed bead + d: delete & recreate fresh ──────────────────────
  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"
  ( cd "$fx" && env PATH="$shimdir:$PATH" "$I" 7 first >/dev/null 2>&1 )
  ( cd "$fx" && bd comment t-7 "plan: .superpowers/plans/old.md" >/dev/null 2>&1 \
             && bd update t-7 --description "distilled summary of discarded spec" >/dev/null 2>&1 \
             && bd close t-7 >/dev/null 2>&1 )
  out=$( cd "$fx" && printf 'd\n' | env PATH="$shimdir:$PATH" "$I" 7 fresh 2>&1 ); rc=$?
  assert_eq "$rc" "0" "closed+d -> exit 0"
  assert_contains "$out" "recreated" "closed+d -> announces recreate"
  assert_eq "$(bead_status "$fx")" "open" "closed+d -> bead is open again"
  json=$(bead_json "$fx")
  assert_contains "$json" "Test body" "closed+d -> description refreshed from the live issue"
  assert_not_contains "$json" "distilled summary" "closed+d -> stale description gone"
  assert_not_contains "$json" "plan: .superpowers/plans/old.md" "closed+d -> stale plan comment gone"
  assert_not_contains "$json" "branch:7-first" "closed+d -> stale branch label gone"
  assert_contains "$json" "branch:7-fresh" "closed+d -> new branch label present"
  assert_contains "$(cat "$shimdir/s.log")" "fixproject 7-fresh" "closed+d -> s called with new branch"
  rm -rf "$shimdir" "$fx"

  # ─── closed bead + r: reopen & adopt, history kept ─────────────────
  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"
  ( cd "$fx" && env PATH="$shimdir:$PATH" "$I" 7 first >/dev/null 2>&1 )
  ( cd "$fx" && bd update t-7 --description "distilled summary of prior spec" >/dev/null 2>&1 \
             && bd close t-7 >/dev/null 2>&1 )
  out=$( cd "$fx" && printf 'r\n' | env PATH="$shimdir:$PATH" "$I" 7 again 2>&1 ); rc=$?
  assert_eq "$rc" "0" "closed+r -> exit 0"
  assert_contains "$out" "reopened" "closed+r -> announces reopen"
  assert_eq "$(bead_status "$fx")" "open" "closed+r -> bead is open again"
  json=$(bead_json "$fx")
  assert_contains "$json" "distilled summary of prior spec" "closed+r -> prior description kept"
  assert_contains "$json" "branch:7-first" "closed+r -> prior branch label kept"
  assert_contains "$json" "branch:7-again" "closed+r -> new branch label added"
  rm -rf "$shimdir" "$fx"

  # ─── closed bead + abort (explicit 'a' and EOF) ────────────────────
  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"
  ( cd "$fx" && env PATH="$shimdir:$PATH" "$I" 7 first >/dev/null 2>&1 )
  ( cd "$fx" && bd close t-7 >/dev/null 2>&1 )
  : >"$shimdir/s.log"
  out=$( cd "$fx" && printf 'a\n' | env PATH="$shimdir:$PATH" "$I" 7 fresh 2>&1 ); rc=$?
  assert_eq "$rc" "1" "closed+a -> exit 1"
  assert_contains "$out" "aborted" "closed+a -> abort message"
  assert_eq "$(bead_status "$fx")" "closed" "closed+a -> bead left closed"
  out=$( cd "$fx" && printf '' | env PATH="$shimdir:$PATH" "$I" 7 fresh 2>&1 ); rc=$?
  assert_eq "$rc" "1" "closed+EOF -> exit 1 (non-interactive fails safe)"
  assert_eq "$(bead_status "$fx")" "closed" "closed+EOF -> bead left closed"
  assert_not_contains "$(cat "$shimdir/s.log")" "7-fresh" "abort paths never reach s"
  rm -rf "$shimdir" "$fx"

  # ─── shared helper (#425) ───────────────────────────────────────────
  out=$("$I" 2>&1); rc=$?
  assert_eq "$rc" "1" "no-arg i -> exit 1"
  assert_eq "$out" "usage: i <issue-number> [slug]" "no-arg i -> clean usage line"
  out=$("$I" "" 2>&1); rc=$?
  assert_eq "$rc" "1" "empty-arg i -> exit 1"
  assert_eq "$out" "usage: i <issue-number> [slug]" "empty-arg i -> clean usage line"

  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"
  out=$( cd "$fx" && env PATH="$shimdir:$PATH" S_CLAUDE_CMD='claude "/bogus"' "$I" 7 envslug 2>&1 ); rc=$?
  assert_eq "$rc" "0" "inherited S_CLAUDE_CMD -> exit 0"
  assert_contains "$(cat "$shimdir/s.log")" 'S_CLAUDE_CMD=claude "/mc:brainstorm"' "inherited S_CLAUDE_CMD -> i still seeds /mc:brainstorm"
  assert_not_contains "$(cat "$shimdir/s.log")" "/bogus" "inherited S_CLAUDE_CMD -> ignored"
  rm -rf "$shimdir" "$fx"

  # Error guards must survive the move (`local x=$(cmd) || …` would mask them).
  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"
  printf '#!/opt/homebrew/bin/bash\nexit 1\n' >"$shimdir/gh"
  out=$( cd "$fx" && env PATH="$shimdir:$PATH" "$I" 7 ghfail 2>&1 ); rc=$?
  assert_eq "$rc" "1" "gh failure -> exit 1"
  assert_contains "$out" "gh issue view #7 failed" "gh failure -> guard message"
  assert_not_contains "$(cat "$shimdir/s.log" 2>/dev/null)" "7-ghfail" "gh failure -> s never called"
  rm -rf "$shimdir" "$fx"
  nogit=$(mktemp -d); shimdir=$(mktemp -d); write_shims "$shimdir" "$nogit"
  out=$( cd "$nogit" && env PATH="$shimdir:$PATH" GIT_CEILING_DIRECTORIES="$(dirname "$nogit")" "$I" 7 x 2>&1 ); rc=$?
  assert_eq "$rc" "1" "outside a git repo -> exit 1"
  assert_contains "$out" "not in a git repo" "outside a git repo -> guard message"
  assert_eq "$(cat "$shimdir/s.log" 2>/dev/null)" "" "outside a git repo -> s never called"
  rm -rf "$shimdir" "$nogit"

  out=$(bash "$HELPER" 2>&1); rc=$?
  assert_eq "$rc" "0" "_issue-session run directly -> exit 0"
  assert_eq "$out" "" "_issue-session run directly -> no output (defines only)"

  # ─── bin/ap (#425) ──────────────────────────────────────────────────
  out=$("$AP" 2>&1); rc=$?
  assert_eq "$rc" "1" "no-arg ap -> exit 1"
  assert_eq "$out" "usage: ap <issue-number> [slug]" "no-arg ap -> clean usage line"
  out=$("$AP" "" 2>&1); rc=$?
  assert_eq "$rc" "1" "empty-arg ap -> exit 1"
  assert_eq "$out" "usage: ap <issue-number> [slug]" "empty-arg ap -> clean usage line"
  out=$("$AP" notanumber 2>&1); rc=$?
  assert_contains "$out" "ap: issue must be a number" "non-numeric ap -> ap: prefix"

  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"
  out=$( cd "$fx" && env PATH="$shimdir:$PATH" "$AP" 7 apslug 2>&1 ); rc=$?
  assert_eq "$rc" "0" "ap fresh issue -> exit 0"
  assert_eq "$(bead_status "$fx")" "open" "ap fresh issue -> bead t-7 created open"
  assert_contains "$(bead_json "$fx")" "branch:7-apslug" "ap fresh issue -> branch label added"
  assert_contains "$(cat "$shimdir/s.log")" "fixproject 7-apslug" "ap fresh issue -> s called with project + branch"
  assert_contains "$(cat "$shimdir/s.log")" 'S_CLAUDE_CMD=claude "/mc:autopilot"' "ap fresh issue -> s seeded with /mc:autopilot"
  assert_not_contains "$(cat "$shimdir/s.log")" "/mc:brainstorm" "ap fresh issue -> not seeded with /mc:brainstorm"

  # Via a symlink elsewhere (like ~/.local/bin/ap), with a poisoned `i` on PATH.
  linkdir=$(mktemp -d); ln -s "$AP" "$linkdir/ap"
  printf '#!/opt/homebrew/bin/bash\necho PATH-i-called >>"%s/i.log"\n' "$shimdir" >"$shimdir/i"; chmod +x "$shimdir/i"
  # Poisoned helpers too: bash `source <bare-name>` searches PATH, and after
  # bootstrap ~/.local/bin holds the primary checkout's copies of both.
  for h in _issue-session _slug-from-issue; do
    printf '#!/opt/homebrew/bin/bash\necho PATH-%s-loaded >>"%s/helper.log"\n' "$h" "$shimdir" >"$shimdir/$h"; chmod +x "$shimdir/$h"
  done
  out=$( cd "$fx" && env PATH="$shimdir:$PATH" "$linkdir/ap" 7 viasym 2>&1 ); rc=$?
  assert_eq "$rc" "0" "ap via symlink -> exit 0"
  assert_contains "$(cat "$shimdir/s.log")" "fixproject 7-viasym" "ap via symlink -> s called"
  assert_eq "$(cat "$shimdir/i.log" 2>/dev/null)" "" "ap via symlink -> never runs PATH i"
  assert_eq "$(cat "$shimdir/helper.log" 2>/dev/null)" "" "ap via symlink -> never loads a PATH helper"

  ( cd "$fx" && bd close t-7 >/dev/null 2>&1 )
  : >"$shimdir/s.log"
  out=$( cd "$fx" && printf '' | env PATH="$shimdir:$PATH" "$AP" 7 again 2>&1 ); rc=$?
  assert_eq "$rc" "1" "ap closed+EOF -> exit 1"
  assert_contains "$out" "ap: aborted" "ap closed+EOF -> abort text names ap"
  assert_not_contains "$(cat "$shimdir/s.log")" "7-again" "ap closed+EOF -> s never reached"
  assert_contains "$out" "ap: bead t-7 exists but is closed" "ap closed+EOF -> prompt names ap"
  assert_eq "$(bead_status "$fx")" "closed" "ap closed+EOF -> bead left closed"
  rm -rf "$shimdir" "$fx" "$linkdir"

  # ─── issue_prepare: bead + branch, no tmux handoff (#445) ───────────
  # What a headless caller (quickfix-factory) runs: sourced, from the target
  # checkout, in a subshell, stdin at EOF. stdout carries only the branch; every
  # message goes to stderr.
  run_prepare() {   # $1 = shimdir, $2 = fixture, $3 = stderr file, rest = issue_prepare args
    local d="$1" fx="$2" errf="$3"
    shift 3
    ( cd "$fx" && env PATH="$d:$PATH" HELPER="$HELPER" \
        /opt/homebrew/bin/bash -c 'set -euo pipefail; source "$HELPER"; issue_prepare "$@"' _ "$@" \
        </dev/null 2>"$errf" )
  }

  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"; errf=$(mktemp)
  out=$(run_prepare "$shimdir" "$fx" "$errf" qff 7 slugx); rc=$?
  assert_eq "$rc" "0" "issue_prepare -> exit 0"
  assert_eq "$out" "7-slugx" "issue_prepare prints the branch (and only the branch) on stdout"
  assert_contains "$(cat "$errf")" "qff: issue #7 → bead t-7" "issue_prepare reports on stderr"
  assert_eq "$(bead_status "$fx")" "open" "issue_prepare creates bead t-7 open"
  json=$(bead_json "$fx")
  assert_contains "$json" "branch:7-slugx" "issue_prepare labels the bead"
  assert_eq "$(cat "$shimdir/s.log" 2>/dev/null)" "" "issue_prepare never calls s"
  rm -rf "$shimdir" "$fx" "$errf"

  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"; errf=$(mktemp)
  run_prepare "$shimdir" "$fx" "$errf" qff 7 first >/dev/null; rc=$?
  assert_eq "$rc" "0" "issue_prepare: closed-bead setup (first run) -> exit 0"
  ( cd "$fx" && bd close t-7 >/dev/null 2>&1 )
  out=$(run_prepare "$shimdir" "$fx" "$errf" qff 7 again); rc=$?
  assert_eq "$rc" "1" "issue_prepare: closed bead + EOF -> exit 1"
  assert_eq "$out" "" "issue_prepare: closed bead + EOF -> nothing on stdout"
  assert_contains "$(cat "$errf")" "aborted" "issue_prepare: closed bead + EOF -> abort message"
  # Exact line on purpose: the factory parses the last stderr line of a failed prepare.
  assert_eq "$(tail -n1 "$errf")" "qff: aborted — bead t-7 left closed ('bd reopen t-7' or 'bd delete t-7' to resolve by hand)" "issue_prepare: closed bead + EOF -> the abort line is the last stderr line"
  assert_eq "$(bead_status "$fx")" "closed" "issue_prepare: closed bead + EOF -> bead left closed"
  assert_eq "$(cat "$shimdir/s.log" 2>/dev/null)" "" "issue_prepare: closed bead + EOF -> s never called"
  rm -rf "$shimdir" "$fx" "$errf"

  # ─── issue_prepare fails inside $(…) || (#445) ───────────────────────
  # The consumer call shape: in-process, as `branch=$(issue_prepare …) || rc=$?`.
  # Bash suppresses errexit inside a command substitution and on the left of
  # `||`, so only explicit guards stop issue_prepare there — a failing bd or gh
  # must still surface as a non-zero exit and no branch on stdout.
  source "$HELPER"
  real_bd=$(command -v bd)
  has_bead() { ( cd "$1" && bd show t-7 --json >/dev/null 2>&1 ) && echo yes || echo no; }
  prepare_subst() {  # $1 shimdir, $2 fixture, $3 stderr file, $4 bd subcommand to fail, $5 stdin text, rest = args
    local d="$1" fxp="$2" ef="$3" failsub="$4" input="$5"
    shift 5
    (
      cd "$fxp" || exit 99
      export PATH="$d:$PATH" BD_FAIL_SUB="$failsub"
      local rc=0 branch
      branch=$(issue_prepare "$@" 2>"$ef" <<<"$input") || rc=$?
      echo "rc=$rc branch=[$branch]"
    )
  }

  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"; errf=$(mktemp)
  # A bd that fails on the subcommand named by $BD_FAIL_SUB (after `-C <path>`), else the real one.
  cat >"$shimdir/bd" <<SHIM
#!/opt/homebrew/bin/bash
[ -n "\${BD_FAIL_SUB:-}" ] && [ "\${3:-}" = "\$BD_FAIL_SUB" ] && { echo "bd \$BD_FAIL_SUB FAILED (shim)" >&2; exit 1; }
exec "$real_bd" "\$@"
SHIM
  chmod +x "$shimdir/bd"

  out=$(prepare_subst "$shimdir" "$fx" "$errf" create "" qff 7 slugx)
  assert_eq "$out" "rc=1 branch=[]" "issue_prepare in \$(…) ||: bd create fails -> exit 1, no branch"
  assert_contains "$(cat "$errf")" "qff: bd create t-7 failed" "issue_prepare in \$(…) ||: bd create fails -> says what failed"
  assert_eq "$(has_bead "$fx")" "no" "issue_prepare in \$(…) ||: bd create fails -> no bead"

  out=$(prepare_subst "$shimdir" "$fx" "$errf" "" "" qff 7 slugx)
  assert_eq "$out" "rc=0 branch=[7-slugx]" "issue_prepare in \$(…) ||: success -> branch on stdout, exit 0"

  out=$(prepare_subst "$shimdir" "$fx" "$errf" update "" qff 7 slugx)
  assert_eq "$out" "rc=1 branch=[]" "issue_prepare in \$(…) ||: bd update fails -> exit 1, no branch"
  out=$(prepare_subst "$shimdir" "$fx" "$errf" label "" qff 7 slugx)
  assert_eq "$out" "rc=1 branch=[]" "issue_prepare in \$(…) ||: bd label add fails -> exit 1, no branch"

  # Same failure through the launcher: i must stop before the handoff, not exec s on an unlabeled bead.
  out=$( cd "$fx" && env PATH="$shimdir:$PATH" BD_FAIL_SUB=label "$I" 7 slugx 2>&1 ); rc=$?
  assert_eq "$rc" "1" "i: bd label add fails -> exit 1"
  assert_contains "$out" "i: bd label add t-7 failed" "i: bd label add fails -> says what failed"
  assert_eq "$(cat "$shimdir/s.log" 2>/dev/null)" "" "i: bd label add fails -> s never called"

  ( cd "$fx" && bd close t-7 >/dev/null 2>&1 )
  out=$(prepare_subst "$shimdir" "$fx" "$errf" reopen "r" qff 7 again)
  assert_eq "$out" "rc=1 branch=[]" "issue_prepare in \$(…) ||: closed + r, bd reopen fails -> exit 1, no branch"
  assert_eq "$(bead_status "$fx")" "closed" "issue_prepare in \$(…) ||: bd reopen fails -> bead left closed"
  out=$(prepare_subst "$shimdir" "$fx" "$errf" delete "d" qff 7 again)
  assert_eq "$out" "rc=1 branch=[]" "issue_prepare in \$(…) ||: closed + d, bd delete fails -> exit 1, no branch"
  assert_eq "$(bead_status "$fx")" "closed" "issue_prepare in \$(…) ||: bd delete fails -> bead left closed"
  rm -rf "$shimdir" "$fx" "$errf"

  fx=$(make_fixture); shimdir=$(mktemp -d); write_shims "$shimdir" "$fx"; errf=$(mktemp)
  printf '#!/opt/homebrew/bin/bash\necho "this is not json"\n' >"$shimdir/gh"
  out=$(prepare_subst "$shimdir" "$fx" "$errf" "" "" qff 7 slugx)
  assert_eq "$out" "rc=1 branch=[]" "issue_prepare in \$(…) ||: unparsable gh JSON -> exit 1, no branch"
  assert_eq "$(has_bead "$fx")" "no" "issue_prepare in \$(…) ||: unparsable gh JSON -> no bead"
  rm -rf "$shimdir" "$fx" "$errf"
fi

# ─── Summary ────────────────────────────────
echo
echo "─────────────────"
echo "test-i.sh passed: $pass"
echo "test-i.sh failed: $fail"
if [ "$fail" -gt 0 ]; then
  echo
  printf '%s\n' "${fail_msgs[@]}"
  exit 1
fi
exit 0

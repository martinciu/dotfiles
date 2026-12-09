#!/opt/homebrew/bin/bash
# Smoke tests for bin/_quickfix-factory (the quickfix-factory library), the
# bin/quickfix-factory CLI (run as a child process) and its launchd plist.
# Invoked from scripts/test-helpers.sh; can also be run standalone.
# QFF_TEST_STRESS=<n> runs `report --json` and `status --json` n times each
# in a bare env (no LANG/LC_*); off by default.
#
# Harness: the library is SOURCED into this shell so the functions are
# exercised in their real call shapes (`x=$(qff_fn …) || …`, and under
# `set -euo pipefail` in a child shell). gh / sesh / bd are PATH shims that
# read fixture files from their own dir and fail like the real tools when
# asked to; git is real, against temp repos with a bare-repo origin.
# Nothing here touches real GitHub, tmux, or ~/.config: HOME, QFF_STATE_DIR
# and QFF_LOG_DIR all point into one temp tree that the EXIT trap removes.
#
# Layout: harness + shared helpers first, then one `# ─── section ───` block
# per library area. New sections go ABOVE the "sections end here" marker.
set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$REPO/bin/_quickfix-factory"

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
echo "bin/_quickfix-factory"
echo "─────────────────────"

# ─── hermetic environment ───────────────────
ORIG_PATH="$PATH"
T=$(mktemp -d "${TMPDIR:-/tmp}/qff-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
mkdir -p "$HOME"
STRESS_RUNS=${QFF_TEST_STRESS-}   # read before the unset below: the locale stress loop's knob (#477)
unset "${!QFF_@}"   # the caller's QFF_* knobs never leak in: a test sets the ones it needs
export QFF_STATE_DIR="$T/state" QFF_LOG_DIR="$T/logs"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_TERMINAL_PROMPT=0
export GIT_CEILING_DIRECTORIES="$T"   # a "not a repo" fixture must not find an enclosing repo
unset TMUX

# Tracked file: missing = FAIL (once). The tests still run, so each one
# fails on its own ("command not found") instead of the suite going silent.
if [ -f "$LIB" ]; then
  # shellcheck source=../bin/_quickfix-factory
  source "$LIB"
else
  fail=$((fail+1))
  fail_msgs+=("FAIL  $LIB missing")
  echo "  FAIL  $LIB missing"
fi

# ─── shared shim + fixture helpers ──────────
# Later sections reuse these. new_world makes a fresh shim dir ($SHIM)
# holding every shim below, puts it first on PATH, points QFF_BIN_DIR at
# $SHIM/bin (the `s` shim) and clears the state + log dirs. Each shim logs its
# args to <tool>.log under $SHIM, and most also append "<tool> <args>" to
# $SHIM/calls.log, so tests can assert the order of calls across tools.
#
#   gh   search issues  → $SHIM/search.json            (search.fail → exit 1)
#          --label factory:working → $SHIM/working.json, else []  (working.fail)
#          --label factory:needs-you → $SHIM/needs-you.json, else []  (needs-you.fail)
#          --label factory:ready → $SHIM/ready.json, else []  (ready.fail)
#        issue view     → $SHIM/issue-view.json        (issue-view.fail)
#          --json state[,labels] → $SHIM/issue-state-<n>.json, else the
#                          world's $SHIM/issue-state.json, else
#                          {"state":"OPEN","labels":[]} (issue-state.fail; with
#                          issue-state.rc it answers, then exits with that rc)
#          --json number,author,labels,createdAt,state (the queue's live
#                          re-read) → $SHIM/issue-live-<n>.json, else the
#                          issue's search.json entry with state OPEN (issue-live.fail)
#          --json title,body,url (issue_prepare) → $SHIM/issue-meta.json, else
#                          a plain title/body/url      (issue-view.fail)
#        issue edit     --add-label (add-label.fail, or add-label.<label>.fail
#                          for that label only) / --remove-label (remove-label.fail)
#        label list     → $SHIM/labels.json, else []   (label-list.fail)
#        label create   → rc 0                          (label-create.fail)
#        every call also appends "<cwd>\t<args>" to gh-cwd.log, and first
#        runs $SHIM/gh.hook <args> when it exists (a side effect mid-pass)
#        issue comment  (comment.fail)   issue close (issue-close.fail)
#        api …/<n>/comments → $SHIM/comments-<n>.json, else comments.json,
#                          else []                     (comments.fail)
#        api graphql    → $SHIM/graphql.json, else a clean edit history
#                          (graphql-clean.json)        (graphql.fail)
#          arguments holding "pullRequest(" (the PR lock check; matched first,
#                          graphql.json / graphql.fail don't apply)
#                          → $SHIM/pr-lock-<pr>.json as is when it exists, else
#                          an answer built from pr-created-<pr> (an ISO time,
#                          else createdAt of pr-view-<pr>.json when it has one,
#                          else now), locked-<pr> (else false; not the world's
#                          locked default) and lock-events-<pr> (lines
#                          "LockedEvent <ISO>" / "UnlockedEvent <ISO>"; any
#                          other line → exit 99, never an event left out)
#                          (pr-lock.fail). <pr> is the number=<pr> argument
#                          (none, or not a number → exit 99).
#                          Times are whole seconds, UTC (YYYY-MM-DDTHH:MM:SSZ):
#                          jq's fromdateiso8601 rejects a fraction, which the
#                          `ago` helper prints. pr_hist writes pr-created and
#                          lock-events.
#        pr list        → $SHIM/prs.json, else []      (prs.fail)
#          --state merged → $SHIM/prs-merged.json, else [] (prs-merged.fail)
#        pr view        → $SHIM/pr-view-<pr>.json, else pr-view.json (pr-view.fail);
#          --json mergeable (a re-query) → next line of mergeable.queue, else MERGEABLE
#          --json state  → $SHIM/pr-state.json, else MERGED once `pr merge`
#                          succeeded for <pr> (merged-<pr>), else OPEN
#        pr checks      → stdout checks.out, stderr checks.err, rc checks.rc; with
#                          no checks.rc: like the real tool when no check is
#                          registered (stderr "no checks reported…", rc 1)
#        pr merge       → rc 0 (pr-merge.fail: rc 1 + a two-line stderr); with
#                          $SHIM/pr-head, refused (rc 1) unless --match-head-commit
#                          names exactly that oid, like GitHub when the head moved
#        repo view --json defaultBranchRef --jq .defaultBranchRef.name
#                       → $SHIM/default-branch, else main (repo-view.fail)
#        repo view --json nameWithOwner -q .nameWithOwner (the repo of the cwd)
#                       → $SHIM/repo-name, else <owner/repo> from the cwd's
#                          origin URL, like gh (repo-name.fail; with
#                          repo-name.rc it answers, then exits with that rc)
#        api repos/<repo>/actions/workflows --jq .total_count
#                       → $SHIM/workflows-count, else 0 (workflows.fail)
#        api "repos/<repo>/pulls?head=<owner>:<branch>&state=open&per_page=100"
#                       (the PR lookup by head: exactly this query and no other
#                       argument, anything else exits 99)
#                       → $SHIM/pr-lookup.json as is, else [] (pr-lookup.fail);
#                          set_pr_lookup writes a one-entry answer
#        api repos/<repo>/pulls/<pr>/files --paginate (required)
#                       → $SHIM/pr-files.json as is (several arrays = pages),
#                          else one modified cmd/main.go; always a "hint:" line
#                          on stderr like the real tool (pr-files.fail)
#        api repos/<repo>/pulls/<pr> --jq .changed_files
#                       → $SHIM/pr-changed-files, else the number of entries in
#                          pr-files.json (pr-changed.fail)
#        api repos/<repo>/pulls/<pr>/comments --paginate (required)
#                       → $SHIM/review-comments-<pr>.json as is, else []
#                          (review-comments.fail)
#        api repos/<repo>/pulls/<pr>/reviews --paginate (required)
#                       → $SHIM/reviews-<pr>.json as is, else [] (reviews.fail)
#        repo view <repo> --json visibility --jq .visibility
#                       → $SHIM/visibility, else PUBLIC (visibility.fail)
#        api repos/<repo>/issues/<n> --jq .locked (the lock state, printed as is)
#                       → $SHIM/locked-<n>, else $SHIM/locked (the world's
#                          default, like issue-state.json), else false
#                          (locked.fail)
#        api repos/<repo>/issues/<n>/lock -X PUT
#                       → writes true to $SHIM/locked-<n> and appends
#                          "LockedEvent <time>" to lock-events-<n>: the time is
#                          lock-stamp-<n> as is when that file exists (what
#                          GitHub's history will say, whenever the call really
#                          comes: pr_lock_gap writes it), else now (lock.fail,
#                          or lock-<n>.fail for that number only, so a PR's
#                          lock fails and its issue's doesn't; lock.noop
#                          succeeds without changing either)
#        api repos/<repo>/issues/<n>/lock -X DELETE
#                       → writes false to $SHIM/locked-<n> and appends
#                          "UnlockedEvent <now>" to lock-events-<n> (unlock.fail,
#                          or unlock-<n>.fail for that number only, so one of
#                          an issue's and its PR's unlocks fails and the other
#                          doesn't; unlock.noop succeeds without changing either)
#        api repos/<repo>/git/trees/<ref> (a branch's root tree; no other argument)
#                       → $SHIM/tree.json as is, else a tree holding only
#                          README.md (tree.fail)
#        api repos/<repo>/git/blobs/<sha> -H "Accept: application/vnd.github.raw+json"
#                       (a file's bytes; the raw Accept header is required)
#                       → $SHIM/hold-rules as is (blob.fail)
#        anything else  → exit 99 (extend the shim when a task needs more)
#   sesh list -c -j     → $SHIM/sesh.json              (sesh.fail)
#   bd -C <dir> status  → exit 0 unless <dir> is listed in $SHIM/bd.fail
#      -C <dir> show <id> --json → status closed when <id> is in bd-closed (bd-show.fail)
#      -C <dir> close <id>       → appends <id> to bd-closed (bd-close.fail)
#      -C <dir> config get issue_prefix → $SHIM/bd-prefix, else "ccpulse"
#      -C <dir> update … / label add … → rc 0 (issue_prepare's bead shaping)
#   tmux, osascript, wt, git (pass-through), $SHIM/bin/s — see write_ops_shims
#   ccpulse — see write_ccpulse_shim
REAL_GIT_BIN=$(PATH="$ORIG_PATH" command -v git)

write_gh_shim() {
  cat >"$SHIM/gh" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")" && pwd)
echo "$*" >>"$d/gh.log"
echo "gh $*" >>"$d/calls.log"
printf '%s\t%s\n' "$(pwd -P)" "$*" >>"$d/gh-cwd.log"
[ -x "$d/gh.hook" ] && "$d/gh.hook" "$@"
die() { echo "gh: $1" >&2; exit 1; }
A=" $* "
# Anything not listed below is a bug in the caller: exit 99, never a silent success.
case "$1 $2" in
  "search issues") case $A in
                     *" --label factory:working "*)
                       [ -e "$d/working.fail" ] && die "HTTP 502"
                       if [ -f "$d/working.json" ]; then cat "$d/working.json"; else echo '[]'; fi ;;
                     *" --label factory:needs-you "*)
                       [ -e "$d/needs-you.fail" ] && die "HTTP 502"
                       if [ -f "$d/needs-you.json" ]; then cat "$d/needs-you.json"; else echo '[]'; fi ;;
                     *" --label factory:ready "*)
                       [ -e "$d/ready.fail" ] && die "HTTP 502"
                       if [ -f "$d/ready.json" ]; then cat "$d/ready.json"; else echo '[]'; fi ;;
                     *) [ -e "$d/search.fail" ] && die "HTTP 401: Bad credentials"
                       cat "$d/search.json" ;;
                   esac ;;
  "issue view")    case $A in
                     *" --json state"*)
                       [ -e "$d/issue-state.fail" ] && die "HTTP 502"
                       if [ -f "$d/issue-state-$3.json" ]; then cat "$d/issue-state-$3.json"
                       elif [ -f "$d/issue-state.json" ]; then cat "$d/issue-state.json"
                       else echo '{"state":"OPEN","labels":[]}'; fi
                       [ -f "$d/issue-state.rc" ] && exit "$(cat "$d/issue-state.rc")"; : ;;
                     *" --json number,author,labels,createdAt,state "*)
                       [ -e "$d/issue-live.fail" ] && die "HTTP 502"
                       if [ -f "$d/issue-live-$3.json" ]; then cat "$d/issue-live-$3.json"
                       else jq -c --arg r "$5" --argjson n "$3" \
                         '[.[] | select(.repository.nameWithOwner == $r and .number == $n)][0] | .state //= "OPEN"' \
                         "$d/search.json"; fi ;;
                     *" --json title,body,url "*)
                       [ -e "$d/issue-view.fail" ] && die "Could not resolve to an Issue"
                       if [ -f "$d/issue-meta.json" ]; then cat "$d/issue-meta.json"
                       else printf '{"title":"Fix the thing","body":"sketch","url":"https://github.com/x/y/issues/%s"}\n' "$3"; fi ;;
                     *) [ -e "$d/issue-view.fail" ] && die "Could not resolve to an Issue"
                       cat "$d/issue-view.json" ;;
                   esac ;;
  "label list")    [ -e "$d/label-list.fail" ] && die "HTTP 502"
                   if [ -f "$d/labels.json" ]; then cat "$d/labels.json"; else echo '[]'; fi ;;
  "label create")  [ -e "$d/label-create.fail" ] && die "HTTP 422: already exists"
                   echo "✓ Label \"$3\" created" ;;
  "issue edit")    case $A in
                     *" --add-label "*)    [ -e "$d/add-label.fail" ] && die "HTTP 502"
                                           lab=$A; lab=${lab#* --add-label }; lab=${lab%% *}
                                           [ -e "$d/add-label.$lab.fail" ] && die "HTTP 502" ;;
                     *" --remove-label "*) [ -e "$d/remove-label.fail" ] && die "HTTP 502" ;;
                     *) echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
                   esac
                   echo "https://github.com/x/y/issues/$3" ;;
  "issue comment") [ -e "$d/comment.fail" ] && die "HTTP 502"
                   echo "https://github.com/x/y/issues/$3#issuecomment-1" ;;
  "issue close")   [ -e "$d/issue-close.fail" ] && die "HTTP 502"
                   echo "✓ Closed issue #$3" ;;
  "pr list")       case $A in
                     *" --state merged "*)
                       [ -e "$d/prs-merged.fail" ] && die "HTTP 502"
                       if [ -f "$d/prs-merged.json" ]; then cat "$d/prs-merged.json"; else echo '[]'; fi ;;
                     *) [ -e "$d/prs.fail" ] && die "HTTP 502"
                       if [ -f "$d/prs.json" ]; then cat "$d/prs.json"; else echo '[]'; fi ;;
                   esac ;;
  "pr view")       [ -e "$d/pr-view.fail" ] && die "GraphQL: Could not resolve to a PullRequest with the number of $3."
                   case $A in
                     *" --json state "*)
                       if [ -f "$d/pr-state.json" ]; then cat "$d/pr-state.json"
                       elif [ -e "$d/merged-$3" ]; then echo '{"state":"MERGED"}'
                       else echo '{"state":"OPEN"}'; fi ;;
                     *" --json mergeable "*)
                       m=MERGEABLE
                       if [ -s "$d/mergeable.queue" ]; then
                         m=$(head -n1 "$d/mergeable.queue")
                         tail -n +2 "$d/mergeable.queue" >"$d/mergeable.queue.tmp"
                         mv "$d/mergeable.queue.tmp" "$d/mergeable.queue"
                       fi
                       printf '{"mergeable":"%s"}\n' "$m" ;;
                     *) if [ -f "$d/pr-view-$3.json" ]; then cat "$d/pr-view-$3.json"
                       elif [ -f "$d/pr-view.json" ]; then cat "$d/pr-view.json"
                       else die "no PR fixture for #$3"; fi ;;
                   esac ;;
  "pr checks")     if [ ! -e "$d/checks.rc" ]; then
                     echo "no checks reported on the '547-fix' branch" >&2; exit 1
                   fi
                   [ -f "$d/checks.err" ] && cat "$d/checks.err" >&2
                   [ -f "$d/checks.out" ] && cat "$d/checks.out"
                   exit "$(cat "$d/checks.rc")" ;;
  "pr merge")      if [ -e "$d/pr-merge.fail" ]; then
                     printf 'X Pull request martinciu/ccpulse#%s is not mergeable: the merge commit cannot be cleanly created.\nTo have the pull request merged after all the requirements have been met, add the `--auto` flag.\n' "$3" >&2
                     exit 1
                   fi
                   if [ -f "$d/pr-head" ]; then
                     m="" prev=""
                     for a in "$@"; do [ "$prev" = --match-head-commit ] && m=$a; prev=$a; done
                     if [ "$m" != "$(cat "$d/pr-head")" ]; then
                       echo "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)" >&2
                       exit 1
                     fi
                   fi
                   touch "$d/merged-$3"
                   echo "✓ Squashed and merged pull request #$3" ;;
  "repo view")     case $A in
                     *" --json nameWithOwner -q .nameWithOwner "*)
                       [ -e "$d/repo-name.fail" ] && die "none of the git remotes configured for this repository point to a known GitHub host"
                       if [ -f "$d/repo-name" ]; then cat "$d/repo-name"
                       else u=$(git remote get-url origin 2>/dev/null) || die "not a git repository"
                         u=${u%.git}; printf '%s\n' "${u##*github.com[:/]}"; fi
                       [ -f "$d/repo-name.rc" ] && exit "$(cat "$d/repo-name.rc")"; : ;;
                     *" --json defaultBranchRef --jq .defaultBranchRef.name "*)
                       [ -e "$d/repo-view.fail" ] && die "HTTP 502"
                       if [ -f "$d/default-branch" ]; then cat "$d/default-branch"; else echo main; fi ;;
                     *" --json visibility --jq .visibility "*)
                       [ -e "$d/visibility.fail" ] && die "HTTP 502"
                       if [ -f "$d/visibility" ]; then cat "$d/visibility"; else echo PUBLIC; fi ;;
                     *) echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
                   esac ;;
  "api repos/"*/actions/workflows)
                   case $A in
                     *" --jq .total_count "*) ;;
                     *) echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
                   esac
                   [ -e "$d/workflows.fail" ] && die "HTTP 404: Not Found"
                   if [ -f "$d/workflows-count" ]; then cat "$d/workflows-count"; else echo 0; fi ;;
  "api repos/"*"/pulls?head="*"&state=open&per_page=100")
                   [ "$#" -eq 2 ] || { echo "gh shim: unsupported args: $*" >&2; exit 99; }
                   [ -e "$d/pr-lookup.fail" ] && die "HTTP 502"
                   if [ -f "$d/pr-lookup.json" ]; then cat "$d/pr-lookup.json"; else echo '[]'; fi ;;
  "api repos/"*/git/trees/*)
                   [ $# -eq 2 ] || { echo "gh shim: unsupported args: $*" >&2; exit 99; }
                   [ -e "$d/tree.fail" ] && die "HTTP 502"
                   if [ -f "$d/tree.json" ]; then cat "$d/tree.json"
                   else echo '{"sha":"t","tree":[{"path":"README.md","mode":"100644","type":"blob","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}],"truncated":false}'; fi ;;
  "api repos/"*/git/blobs/*)
                   case $A in
                     *" -H Accept: application/vnd.github.raw+json "*) ;;
                     *) echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
                   esac
                   [ -e "$d/blob.fail" ] && die "HTTP 502"
                   cat "$d/hold-rules" ;;
  "api repos/"*/pulls/*/files)
                   case $A in
                     *" --paginate "*) ;;
                     *) echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
                   esac
                   echo "hint: pages are printed one after another" >&2
                   [ -e "$d/pr-files.fail" ] && die "HTTP 502"
                   if [ -f "$d/pr-files.json" ]; then cat "$d/pr-files.json"
                   else echo '[{"filename":"cmd/main.go","previous_filename":null,"status":"modified"}]'; fi ;;
  "api repos/"*/pulls/*/comments)
                   case $A in
                     *" --paginate "*) ;;
                     *) echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
                   esac
                   [ -e "$d/review-comments.fail" ] && die "HTTP 502"
                   n=${2%/comments}; n=${n##*/}
                   if [ -f "$d/review-comments-$n.json" ]; then cat "$d/review-comments-$n.json"
                   else echo '[]'; fi ;;
  "api repos/"*/pulls/*/reviews)
                   case $A in
                     *" --paginate "*) ;;
                     *) echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
                   esac
                   [ -e "$d/reviews.fail" ] && die "HTTP 502"
                   n=${2%/reviews}; n=${n##*/}
                   if [ -f "$d/reviews-$n.json" ]; then cat "$d/reviews-$n.json"
                   else echo '[]'; fi ;;
  "api repos/"*/pulls/*)
                   case $A in
                     *" --jq .changed_files "*) ;;
                     *) echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
                   esac
                   [ -e "$d/pr-changed.fail" ] && die "HTTP 502"
                   if [ -f "$d/pr-changed-files" ]; then cat "$d/pr-changed-files"
                   elif [ -f "$d/pr-files.json" ]; then jq -s '[.[][]] | length' "$d/pr-files.json" 2>/dev/null || echo 1
                   else echo 1; fi ;;
  "api graphql")   case $A in
                     *"pullRequest("*)
                       n=""; for a in "$@"; do case $a in number=*) n=${a#number=} ;; esac; done
                       case $n in
                         ''|*[!0-9]*) echo "gh shim: a pullRequest( query needs number=<pr>, got '$n'" >&2; exit 99 ;;
                       esac
                       [ -e "$d/pr-lock.fail" ] && die "HTTP 502"
                       if [ -f "$d/pr-lock-$n.json" ]; then cat "$d/pr-lock-$n.json"
                       else
                         created=""
                         if [ -f "$d/pr-created-$n" ]; then created=$(cat "$d/pr-created-$n")
                         elif [ -f "$d/pr-view-$n.json" ]; then created=$(jq -r '.createdAt // empty' "$d/pr-view-$n.json" 2>/dev/null); fi
                         [ -n "$created" ] || created=$(date -u +%FT%TZ)
                         locked=false
                         [ -f "$d/locked-$n" ] && [ "$(cat "$d/locked-$n")" = true ] && locked=true
                         if [ -f "$d/lock-events-$n" ]; then
                           events=$(jq -Rnc '[inputs | split(" ")
                             | if length == 2 and (.[0] == "LockedEvent" or .[0] == "UnlockedEvent")
                               then {__typename: .[0], createdAt: .[1]} else error("bad line") end]' \
                             "$d/lock-events-$n" 2>/dev/null) \
                             || { echo "gh shim: a line of lock-events-$n is not '<LockedEvent|UnlockedEvent> <time>'" >&2; exit 99; }
                         else events='[]'; fi
                         jq -nc --arg c "$created" --argjson l "$locked" --argjson ev "$events" \
                           '{data:{repository:{pullRequest:{createdAt:$c, locked:$l,
                              timelineItems:{pageInfo:{hasNextPage:false}, nodes:$ev}}}}}'
                       fi ;;
                     *) [ -e "$d/graphql.fail" ] && die "HTTP 502"
                        if [ -f "$d/graphql.json" ]; then cat "$d/graphql.json"; else cat "$d/graphql-clean.json"; fi ;;
                   esac ;;
  "api repos/"*/comments)
                   [ -e "$d/comments.fail" ] && die "HTTP 502"
                   n=${2%/comments}; n=${n##*/}
                   if [ -f "$d/comments-$n.json" ]; then cat "$d/comments-$n.json"
                   elif [ -f "$d/comments.json" ]; then cat "$d/comments.json"
                   else echo '[]'; fi ;;
  "api repos/"*/issues/*/lock)
                   n=${2%/lock}; n=${n##*/}
                   case $A in
                     *" -X PUT "*)    { [ -e "$d/lock.fail" ] || [ -e "$d/lock-$n.fail" ]; } && die "HTTP 403"
                                      [ -e "$d/lock.noop" ] || { echo true >"$d/locked-$n"
                                        at=""; [ -f "$d/lock-stamp-$n" ] && at=$(cat "$d/lock-stamp-$n")
                                        echo "LockedEvent ${at:-$(date -u +%FT%TZ)}" >>"$d/lock-events-$n"; } ;;
                     *" -X DELETE "*) { [ -e "$d/unlock.fail" ] || [ -e "$d/unlock-$n.fail" ]; } && die "HTTP 403"
                                      [ -e "$d/unlock.noop" ] || { echo false >"$d/locked-$n"
                                        echo "UnlockedEvent $(date -u +%FT%TZ)" >>"$d/lock-events-$n"; } ;;
                     *) echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
                   esac ;;
  "api repos/"*/issues/*)
                   case $A in
                     *" --jq .locked "*) ;;
                     *) echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
                   esac
                   [ -e "$d/locked.fail" ] && die "HTTP 502"
                   n=${2##*/}
                   if [ -f "$d/locked-$n" ]; then cat "$d/locked-$n"
                   elif [ -f "$d/locked" ]; then cat "$d/locked"
                   else echo false; fi ;;
  *)               echo "gh shim: unsupported args: $*" >&2; exit 99 ;;
esac
SHIM
  chmod +x "$SHIM/gh"
  # What a never-edited issue with one comment by its owner looks like (the
  # shape verified against the real API); tests override with $SHIM/graphql.json.
  cat >"$SHIM/graphql-clean.json" <<'JSON'
{"data":{"repository":{"issue":{"author":{"__typename":"User","login":"martinciu"},"editor":null,"lastEditedAt":null,"userContentEdits":{"pageInfo":{"hasNextPage":false},"nodes":[]},"timelineItems":{"pageInfo":{"hasNextPage":false},"nodes":[]},"comments":{"pageInfo":{"hasNextPage":false},"nodes":[{"author":{"__typename":"User","login":"martinciu"},"editor":null,"userContentEdits":{"pageInfo":{"hasNextPage":false},"nodes":[]}}]}}}}}
JSON
}

write_sesh_shim() {
  cat >"$SHIM/sesh" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")" && pwd)
echo "$*" >>"$d/sesh.log"
if [ "$1" = list ]; then
  [ -e "$d/sesh.fail" ] && { echo "sesh: boom" >&2; exit 1; }
  if [ -f "$d/sesh.json" ]; then cat "$d/sesh.json"; else echo '[]'; fi
  exit 0
fi
echo "sesh shim: unsupported args: $*" >&2; exit 99
SHIM
  chmod +x "$SHIM/sesh"
}

write_bd_shim() {
  cat >"$SHIM/bd" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")" && pwd)
echo "$*" >>"$d/bd.log"
echo "bd $*" >>"$d/calls.log"
if [ "$1" = -C ]; then
  case "$3" in
    status)
      if [ -f "$d/bd.fail" ] && grep -qxF -- "$2" "$d/bd.fail"; then
        echo "bd: no beads database found" >&2; exit 1
      fi
      exit 0 ;;
    show)
      [ -e "$d/bd-show.fail" ] && { echo "bd: no issue found: $4" >&2; exit 1; }
      st=in_progress
      if [ -f "$d/bd-closed" ] && grep -qxF -- "$4" "$d/bd-closed"; then st=closed; fi
      printf '[{"id":"%s","status":"%s"}]\n' "$4" "$st"; exit 0 ;;
    close)
      # The real bd closes the LAST TOUCHED issue when the id is missing.
      [ -n "${4-}" ] || { echo "bd shim: close without an id" >&2; exit 98; }
      [ -e "$d/bd-close.fail" ] && { echo "bd: close failed" >&2; exit 1; }
      echo "$4" >>"$d/bd-closed"; echo "✓ Closed $4"; exit 0 ;;
    config)
      if [ "$4 $5" = "get issue_prefix" ]; then
        if [ -f "$d/bd-prefix" ]; then cat "$d/bd-prefix"; else echo ccpulse; fi
        exit 0
      fi ;;
    update | label)   # issue_prepare shaping an adopted bead
      exit 0 ;;
  esac
fi
echo "bd shim: unsupported args: $*" >&2; exit 99
SHIM
  chmod +x "$SHIM/bd"
}

# tmux, osascript, wt, a logging git pass-through and the `s` shim
# ($SHIM/bin/s, reached through QFF_BIN_DIR — never through PATH).
#   tmux: sessions are the lines of $SHIM/tmux-sessions; the clients of
#         session S are the lines of $SHIM/tmux-clients-<S with / → _>.
#         Targets parse like tmux 3.8's: "<name>:" is a session; without a
#         ":", a "." splits window.pane ("=a.b/1" → "can't find window: a");
#         "=name" is exact, a bare name is exact and then PREFIX. Errors use
#         tmux's texts ("can't find session: <name>").
#         $SHIM/tmux-server: down (stale socket) / nosocket / anything else
#         (permission denied) → every call fails like tmux with no server.
#         tmux-list-clients.fail / tmux-kill.fail → that call fails.
#         tmux-list-clients.queue: each list-clients call pops one line and
#         prints it instead ("-" = no client), so a client can attach between
#         two calls.
#   osascript: each call appends its argv (one item per line) to
#         osascript.argv, the -e program lines to osascript.e and every other
#         item to osascript.args (osascript.fail → rc 1).
#   wt:   rc 0 and a line on stdout (wt.fail → rc 1); `-C <dir> switch …`
#         prints {"path": <the path in $SHIM/wt-switch.path>} (wt-switch.fail
#         → rc 1, two stderr lines). Every call appends "<cwd>\t<args>" to
#         wt-cwd.log.
#   s:    records its argv and S_NO_ATTACH / S_CLAUDE_CMD in $SHIM/s.log,
#         prints "<project>/<name>" (s.fail → rc 1).
write_ops_shims() {
  cat >"$SHIM/tmux" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")" && pwd)
echo "$*" >>"$d/tmux.log"
echo "tmux $*" >>"$d/calls.log"
sock=/private/tmp/tmux-501/default
if [ -f "$d/tmux-server" ]; then
  case $(cat "$d/tmux-server") in
    down)     echo "no server running on $sock" >&2 ;;
    nosocket) echo "error connecting to $sock (No such file or directory)" >&2 ;;
    *)        echo "error connecting to $sock (Permission denied)" >&2 ;;
  esac
  exit 1
fi
t=""; prev=""
for a in "$@"; do [ "$prev" = -t ] && t=$a; prev=$a; done
touch "$d/tmux-sessions"
case $t in
  *:*) name=${t%%:*}
       [ -z "${t#*:}" ] || { echo "tmux shim: window targets unsupported: $t" >&2; exit 99; } ;;
  *.*) w=${t%%.*}; echo "can't find window: ${w#=}" >&2; exit 1 ;;
  *)   name=$t ;;
esac
if [[ $name == =* ]]; then
  s=$(grep -xF -- "${name#=}" "$d/tmux-sessions" | head -n1)
else
  s=$(grep -xF -- "$name" "$d/tmux-sessions" | head -n1)
  [ -n "$s" ] || s=$(awk -v p="$name" 'index($0, p) == 1 { print; exit }' "$d/tmux-sessions")
fi
[ -n "$s" ] || { echo "can't find session: ${name#=}" >&2; exit 1; }
case "$1" in
  has-session)  exit 0 ;;
  list-clients) [ -e "$d/tmux-list-clients.fail" ] && { echo "server exited unexpectedly" >&2; exit 1; }
                if [ -s "$d/tmux-list-clients.queue" ]; then
                  q=$(head -n1 "$d/tmux-list-clients.queue")
                  tail -n +2 "$d/tmux-list-clients.queue" >"$d/tmux-list-clients.queue.tmp"
                  mv "$d/tmux-list-clients.queue.tmp" "$d/tmux-list-clients.queue"
                  [ "$q" = - ] || printf '%s\n' "$q"
                  exit 0
                fi
                f="$d/tmux-clients-${s//\//_}"
                if [ -f "$f" ]; then cat "$f"; fi
                exit 0 ;;
  kill-session) [ -e "$d/tmux-kill.fail" ] && { echo "lost server" >&2; exit 1; }
                grep -vxF -- "$s" "$d/tmux-sessions" >"$d/tmux-sessions.tmp"
                mv "$d/tmux-sessions.tmp" "$d/tmux-sessions" ;;
  *)            echo "tmux shim: unsupported args: $*" >&2; exit 99 ;;
esac
SHIM
  cat >"$SHIM/osascript" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")" && pwd)
echo "osascript" >>"$d/calls.log"
echo "--- call" >>"$d/osascript.argv"
e=0
for a in "$@"; do
  printf '%s\n' "$a" >>"$d/osascript.argv"
  if [ "$e" = 1 ]; then printf '%s\n' "$a" >>"$d/osascript.e"; e=0
  elif [ "$a" = -e ]; then e=1
  else printf '%s\n' "$a" >>"$d/osascript.args"; fi
done
[ -e "$d/osascript.fail" ] && { echo "osascript: execution error" >&2; exit 1; }
exit 0
SHIM
  cat >"$SHIM/wt" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")" && pwd)
echo "$*" >>"$d/wt.log"
echo "wt $*" >>"$d/calls.log"
printf '%s\t%s\n' "$(pwd -P)" "$*" >>"$d/wt-cwd.log"
[ -e "$d/wt.fail" ] && { echo "wt: boom" >&2; exit 1; }
if [ "$3" = switch ]; then
  [ -e "$d/wt-switch.fail" ] && { printf 'wt: branch is checked out elsewhere\nhint: run wt list\n' >&2; exit 1; }
  printf '{"action":"created","path":"%s"}\n' "$(cat "$d/wt-switch.path")"
  exit 0
fi
echo "✓ Removed worktree"
exit 0
SHIM
  cat >"$SHIM/git" <<SHIM
#!/opt/homebrew/bin/bash
echo "git \$*" >>"$SHIM/calls.log"
exec "$REAL_GIT_BIN" "\$@"
SHIM
  mkdir -p "$SHIM/bin"
  cat >"$SHIM/bin/s" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")/.." && pwd)
{ printf 'argv:'; printf ' [%s]' "$@"; printf '\n'
  echo "S_NO_ATTACH=${S_NO_ATTACH-<unset>}"
  echo "S_CLAUDE_CMD=${S_CLAUDE_CMD-<unset>}"; } >>"$d/s.log"
echo "s $*" >>"$d/calls.log"
[ -e "$d/s.fail" ] && { echo "s: boom" >&2; exit 1; }
printf '%s/%s\n' "$1" "$2"
SHIM
  chmod +x "$SHIM/tmux" "$SHIM/osascript" "$SHIM/wt" "$SHIM/git" "$SHIM/bin/s"
}

# ccpulse: appends "<args>" to ccpulse.log and "ccpulse <args>" to calls.log.
#   ccpulse.sleep → ignores SIGALRM (like the Go binary) and execs
#   `sleep <n>`; ccpulse.fork → the same, after backgrounding a `sleep <n>` of
#   its own that inherits stdout (a grandchild holding the caller's pipe);
#   ccpulse.fail → a stderr line, rc 1; ccpulse.out → printed
#   verbatim (raw text, for garbage); ccpulse.json → printed (set_quota writes
#   it); else the default answer, under the line and stamped now.
write_ccpulse_shim() {
  cat >"$SHIM/ccpulse" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")" && pwd)
echo "$*" >>"$d/ccpulse.log"
echo "ccpulse $*" >>"$d/calls.log"
if [ -f "$d/ccpulse.sleep" ]; then trap '' ALRM; exec sleep "$(cat "$d/ccpulse.sleep")"; fi
if [ -f "$d/ccpulse.fork" ]; then n=$(cat "$d/ccpulse.fork"); sleep "$n" & trap '' ALRM; exec sleep "$n"; fi
[ -e "$d/ccpulse.fail" ] && { echo "ccpulse: database is locked" >&2; exit 1; }
[ -f "$d/ccpulse.out" ] && { cat "$d/ccpulse.out"; exit 0; }
[ -f "$d/ccpulse.json" ] && { cat "$d/ccpulse.json"; exit 0; }
printf '{"has_7d":true,"percent_7d":10,"minutes_to_reset_7d":5000,"quota_source":"api","quota_updated_at":"%s.123456789Z"}\n' \
  "$(date -u +%FT%T)"
SHIM
  chmod +x "$SHIM/ccpulse"
}

new_world() {
  SHIM=$(mktemp -d "$T/shim.XXXXXX")
  write_gh_shim; write_sesh_shim; write_bd_shim; write_ops_shims; write_ccpulse_shim
  PATH="$SHIM:$ORIG_PATH"
  QFF_BIN_DIR="$SHIM/bin"
  rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"
}

# reset_logs → forget every shim call and the factory log (fixtures stay).
reset_logs() {
  rm -f "${SHIM:?}"/*.log "${SHIM:?}"/osascript.*
  rm -rf "${QFF_LOG_DIR:?}"
}

# set_sesh <name> <path> [<name> <path> …] → what `sesh list -c -j` prints.
set_sesh() {
  jq -nc '[$ARGS.positional as $p | range(0; $p|length; 2) | {Name:$p[.], Path:$p[.+1]}]' \
    --args "$@" >"$SHIM/sesh.json"
}

# mk_repo <root> <owner/repo> → prints the checkout path. origin is a real
# bare repo whose path ends in github.com/<owner/repo>.git, so
# qff_checkout_for's remote match works against a repo ls-remote can reach.
mk_repo() {
  local root="$1" slug="$2" bare co
  bare="$root/github.com/$slug.git"
  co="$root/checkouts/${slug#*/}"
  mkdir -p "$(dirname "$bare")" "$co"
  git init -q --bare -b main "$bare"
  git init -q -b main "$co"
  git -C "$co" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  git -C "$co" remote add origin "$bare"
  git -C "$co" push -q origin main
  printf '%s\n' "$co"
}

# issue_obj <owner/repo> <n> <author> <createdAt> [label …] → one gh-style
# issue object (same shape for `search issues` and `issue view`).
issue_obj() {
  local repo="$1" n="$2" author="$3" created="$4"
  shift 4
  jq -nc --arg r "$repo" --argjson n "$n" --arg a "$author" --arg c "$created" \
    '{repository:{name:($r|split("/")[1]), nameWithOwner:$r}, number:$n,
      author:{login:$a, is_bot:false}, labels:($ARGS.positional|map({name:.})),
      createdAt:$c}' --args "$@"
}

# set_search <issue_obj …> → the `gh search issues` result array.
set_search() { printf '%s\n' "$@" | jq -s . >"$SHIM/search.json"; }

# set_quota <jq-filter> → what `ccpulse status --json` prints: the shim's
# default answer (stamped now) with <jq-filter> applied, e.g.
# set_quota '.percent_7d = 90'.
set_quota() {
  jq -nc --arg at "$(date -u +%FT%T).123456789Z" \
    '{has_7d: true, percent_7d: 10, minutes_to_reset_7d: 5000, quota_source: "api", quota_updated_at: $at}
     | '"$1" >"$SHIM/ccpulse.json"
}
# ago <seconds> → a UTC stamp that many seconds back, as ccpulse writes it.
ago() { date -u -r $(( $(date +%s) - $1 )) +%FT%T.5Z; }

# set_comments <file-suffix> <login …> → comments fixture. Suffix is an issue
# number (comments-<n>.json) or "" for the default (comments.json).
set_comments() {
  local suffix="$1" f
  shift
  if [ -n "$suffix" ]; then f="$SHIM/comments-$suffix.json"; else f="$SHIM/comments.json"; fi
  jq -nc '$ARGS.positional | map({user:{login:.}, body:"x"})' --args "$@" >"$f"
}

# set_pr_thread <review-comments|reviews> <pr> <login>… → that PR endpoint's answer
set_pr_thread() {
  local kind="$1" pr="$2"; shift 2
  jq -nc '$ARGS.positional | map({user:{login:.}, body:"x", state:"COMMENTED"})' --args "$@" >"$SHIM/$kind-$pr.json"
}

# set_pr_lookup <pr> [jq-filter] → what the PR lookup by head answers
# (pr-lookup.json): one entry, the CLI world's PR as the REST list shows it
# (open, head 547 of martinciu/ccpulse, by the owner, created now, unlocked).
# The filter is applied to that entry and says what differs.
set_pr_lookup() {
  jq -nc --argjson n "$1" --arg c "$(date -u +%FT%TZ)" \
    '[{number:$n, state:"open", locked:false, created_at:$c, user:{login:"martinciu"},
       head:{ref:"547", repo:{full_name:"martinciu/ccpulse"}}} | '"${2:-.}"']' >"$SHIM/pr-lookup.json"
}

# pr_hist <pr> <created-ago-s> [<LockedEvent|UnlockedEvent> <ago-s>]… → the PR's
# history for the shim's lock-check answer: pr-created-<pr> and lock-events-<pr>
# (one event per line, in the order given), each time that many seconds back.
# Times are whole-second UTC (what GitHub's GraphQL prints and jq's
# fromdateiso8601 accepts; `ago` prints a fraction). `now` is read once, so
# 100 and 90 are always exactly 10 s apart.
pr_hist() {
  local pr="$1" now
  now=$(date +%s)
  date -u -r $((now - $2)) +%FT%TZ >"$SHIM/pr-created-$pr"
  : >"$SHIM/lock-events-$pr"
  shift 2
  while [ "$#" -ge 2 ]; do
    printf '%s %s\n' "$1" "$(date -u -r $((now - $2)) +%FT%TZ)" >>"$SHIM/lock-events-$pr"
    shift 2
  done
}
# pr_locked_in_time <pr> → PR <pr> as GitHub shows one that was locked in time
# and still is: opened 100 s ago, locked 2 s later, locked now. What a world
# needs wherever the lock check (qff_pr_lock_reason) is to find nothing: the
# merge gate's passing world, a waiting retry's recorded PR, a PR somebody else
# locked. A bare `echo true >locked-<pr>` is no such PR: locked with no lock
# event on record reads "PR lock unavailable".
pr_locked_in_time() { pr_hist "$1" 100 LockedEvent 98; echo true >"$SHIM/locked-$1"; }
# pr_lock_gap <pr> <gap-s> → PR <pr>, not locked yet, as GitHub will date it:
# opened at one whole second (pr-created-<pr>), and a lock call on it stamped
# <gap-s> seconds after that (lock-stamp-<pr>), whenever the call really comes.
# The gap the lock check measures is then this number, never the time a pass
# took to reach its PUT: no CLI case depends on the wall clock for it.
pr_lock_gap() {
  local now
  now=$(date +%s)
  date -u -r $((now - 100)) +%FT%TZ >"$SHIM/pr-created-$1"
  date -u -r $((now - 100 + $2)) +%FT%TZ >"$SHIM/lock-stamp-$1"
}

HF=.quickfix-factory-hold
# set_hold <rules text> → the base branch carries the rule file; no_hold → it doesn't.
set_hold() {
  printf '%s\n' "$1" >"$SHIM/hold-rules"
  jq -nc --arg p "$HF" '{sha:"t", truncated:false, tree:[
    {path:"README.md", mode:"100644", type:"blob", sha:("a" * 40)},
    {path:$p, mode:"100644", type:"blob", sha:("b" * 40)}]}' >"$SHIM/tree.json"
}
no_hold() { rm -f "$SHIM/hold-rules" "$SHIM/tree.json"; }
# hold <pages> → "<rc>|<stdout>" of qff_hold_reason for a PR with those files.
hold() { local o r=0; printf '%s' "$1" >"$SHIM/pr-files.json"; o=$(qff_hold_reason martinciu/ccpulse 12) || r=$?; printf '%s|%s' "$r" "$o"; }

# set_graphql <jq-filter> → the edit-history answer: the clean fixture with
# <jq-filter> applied to .data.repository.issue (so a test names only what differs).
set_graphql() {
  jq -c ".data.repository.issue |= ($1)" "$SHIM/graphql-clean.json" >"$SHIM/graphql.json"
}
# actor JSON snippets for set_graphql filters
A_USER='{"__typename":"User","login":"%s"}'
actor() { printf "$A_USER" "$1"; }

TAB=$'\t'
EM='—'

# ─── section: library defaults ──────────────
echo
echo "defaults"

out=$(env -i HOME=/nohome PATH="$ORIG_PATH" "$BASH" -c \
  'source "$1"; printf "%s|%s|%s|%s|%s|%s|%s" "$QFF_OWNER" "$QFF_NO_MERGE" "$QFF_DAILY_CAP" "$QFF_TIMEOUT" "$QFF_STATE_DIR" "$QFF_LOG_DIR" "$QFF_TRUSTED_COMMENTERS"' _ "$LIB")
assert_eq "$out" "martinciu|||7200|/nohome/.config/quickfix-factory|/nohome/Library/Logs/quickfix-factory|claude[bot]" \
  "defaults: every QFF_* variable has its table default"
out=$(env -i HOME=/nohome PATH="$ORIG_PATH" "$BASH" -c \
  'source "$1"; printf "%s|%s|%s|%s" "$QFF_QUOTA_RESERVE_PER_DAY" "$QFF_QUOTA_HEADROOM" "$QFF_QUOTA_MAX_AGE" "$QFF_QUOTA_TIMEOUT"' _ "$LIB")
assert_eq "$out" "8|5|14400|60" "defaults: quota knobs"
out=$(env -i HOME=/nohome PATH="$ORIG_PATH" "$BASH" -c \
  'source "$1"; printf "%s|%s" "$QFF_RETRY_DELAYS" "$QFF_INFRA_DENIALS"' _ "$LIB")
assert_eq "$out" "1800 7200|3" "defaults: retry knobs"
out=$(env -i HOME=/nohome PATH="$ORIG_PATH" "$BASH" -c \
  'source "$1"; printf "%s" "$QFF_RETRY_MISSES"' _ "$LIB")
assert_eq "$out" "3" "defaults: QFF_RETRY_MISSES"
out=$(env -i HOME=/nohome PATH="$ORIG_PATH" "$BASH" -c \
  'source "$1"; printf "%s|%s|%s|%s" "$QFF_PR_LOCK_MAX_GAP" "$QFF_PR_WATCH_TICK" "$QFF_PR_WATCH_PUSHED" "$QFF_PR_WATCH_SLOW"' _ "$LIB")
assert_eq "$out" "10|2|5|30" "defaults: PR lock and watcher knobs"
out=$(env -i HOME=/nohome PATH="$ORIG_PATH" QFF_RETRY_DELAYS= QFF_INFRA_DENIALS= "$BASH" -c \
  'source "$1"; printf "[%s][%s]" "$QFF_RETRY_DELAYS" "$QFF_INFRA_DENIALS"' _ "$LIB")
assert_eq "$out" "[][3]" "defaults: QFF_RETRY_DELAYS set-but-empty stays empty; QFF_INFRA_DENIALS gets its default"

out=$(env -i HOME=/nohome PATH="$ORIG_PATH" QFF_OWNER=bob QFF_NO_MERGE=foo QFF_DAILY_CAP=9 "$BASH" -c \
  'source "$1"; printf "%s|%s|%s" "$QFF_OWNER" "$QFF_NO_MERGE" "$QFF_DAILY_CAP"' _ "$LIB")
assert_eq "$out" "bob|foo|9" "defaults: env overrides win"

out=$(env -i HOME=/nohome PATH="$ORIG_PATH" QFF_TRUSTED_COMMENTERS= QFF_NO_MERGE= QFF_OWNER= QFF_DAILY_CAP= "$BASH" -c \
  'source "$1"; printf "[%s][%s][%s][%s]" "$QFF_TRUSTED_COMMENTERS" "$QFF_NO_MERGE" "$QFF_OWNER" "$QFF_DAILY_CAP"' _ "$LIB")
assert_eq "$out" "[][][martinciu][]" \
  "defaults: QFF_TRUSTED_COMMENTERS, QFF_NO_MERGE and QFF_DAILY_CAP set-but-empty stay empty; other empty knobs (QFF_OWNER) get their default"

mkdir -p "$T/h2"
env -i HOME="$T/h2" PATH="$ORIG_PATH" "$BASH" -c 'source "$1"' _ "$LIB"
assert_eq "$(ls -A "$T/h2")" "" "defaults: sourcing creates no directories"

mkdir -p "$T/linkdir"
ln -sf "$LIB" "$T/linkdir/_quickfix-factory"
want=$(cd "$REPO/bin" && pwd -P)
out=$(env -i HOME=/nohome PATH="$ORIG_PATH" "$BASH" -c 'source "$1"; printf "%s" "$QFF_BIN_DIR"' _ "$T/linkdir/_quickfix-factory")
assert_eq "$out" "$want" "defaults: QFF_BIN_DIR is the library's real dir, even sourced through a symlink"
out=$(env -i HOME=/nohome PATH="$ORIG_PATH" QFF_BIN_DIR=/shims "$BASH" -c 'source "$1"; printf "%s" "$QFF_BIN_DIR"' _ "$LIB")
assert_eq "$out" "/shims" "defaults: QFF_BIN_DIR env override wins"

if [ -f "$LIB" ] && [ ! -x "$LIB" ]; then
  pass=$((pass+1)); echo "  PASS  library file is not executable (sourced, not run)"
else
  fail=$((fail+1)); fail_msgs+=("FAIL  library file must exist and not be executable")
  echo "  FAIL  library file must exist and not be executable"
fi

# ─── section: qff_log ───────────────────────
echo
echo "qff_log"

rm -rf "$QFF_LOG_DIR"
qff_log "hello — world"; rc=$?
assert_eq "$rc" "0" "log: rc 0"
line=$(cat "$QFF_LOG_DIR/factory.log" 2>/dev/null)
if printf '%s' "$line" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} hello — world$'; then
  pass=$((pass+1)); echo "  PASS  log: creates the dir and appends '<date> <time> <msg>'"
else
  fail=$((fail+1)); fail_msgs+=("FAIL  log line format"$'\n'"        got: '$line'")
  echo "  FAIL  log: creates the dir and appends '<date> <time> <msg>'"
fi
qff_log "second"
assert_eq "$(wc -l <"$QFF_LOG_DIR/factory.log" | tr -d ' ')" "2" "log: appends, never truncates"

# An unwritable log dir must not make the library fail (it is a diagnostic).
printf x >"$T/afile"
out=$(QFF_LOG_DIR="$T/afile/logs" qff_log "nope" 2>&1); rc=$?
assert_eq "$rc" "0" "log: unwritable log dir -> still rc 0"
assert_eq "$out" "" "log: unwritable log dir -> silent"

# ─── section: qff_classify ──────────────────
echo
echo "qff_classify"

assert_eq "$(qff_classify $'did things\nFACTORY: merge-ready PR #12')" "merge-ready 12" \
  "classify: merge-ready"
assert_eq "$(qff_classify $'FACTORY: merge-ready PR #1\nmore work\nFACTORY: needs-you PR #2 — Smoke test not run: tui')" \
  "needs-you 2 Smoke test not run: tui" "classify: last FACTORY line wins"
assert_eq "$(qff_classify "FACTORY: stopped — Step 1: the issue has no usable sketch")" \
  "stopped Step 1: the issue has no usable sketch" "classify: stopped"
assert_eq "$(qff_classify "")" "none" "classify: empty input -> none"
assert_eq "$(qff_classify $'all done\nno marker here')" "none" "classify: no FACTORY line -> none"
assert_eq "$(qff_classify $'FACTORY: merge-ready PR #12\n\n  \n')" "merge-ready 12" \
  "classify: trailing blank lines after the FACTORY line are fine"
assert_eq "$(qff_classify $'FACTORY: merge-ready PR #12  \r\n')" "merge-ready 12" \
  "classify: trailing whitespace / CR on merge-ready is tolerated"

# merge-ready is only ever the exact line (a merge hangs on this).
assert_eq "$(qff_classify "FACTORY: merge-ready PR #12 and then some")" "none" \
  "classify: merge-ready with trailing text -> none"
assert_eq "$(qff_classify "FACTORY: merge-ready PR 12")" "none" \
  "classify: merge-ready without '#' -> none"
assert_eq "$(qff_classify "FACTORY: merge-ready PR #")" "none" \
  "classify: merge-ready without a number -> none"
assert_eq "$(qff_classify "FACTORY: merge-ready PR #12a")" "none" \
  "classify: merge-ready with a non-numeric suffix -> none"
assert_eq "$(qff_classify "FACTORY: merge-ready")" "none" \
  "classify: bare merge-ready -> none"
assert_eq "$(qff_classify "FACTORY: merge-ready PR #12 — ok")" "none" \
  "classify: merge-ready with a reason -> none"
assert_eq "$(qff_classify "FACTORY:merge-ready PR #12")" "none" \
  "classify: no space after 'FACTORY:' -> none"
assert_eq "$(qff_classify "  FACTORY: merge-ready PR #12")" "none" \
  "classify: indented FACTORY line is not a line start -> none"
assert_eq "$(qff_classify "see FACTORY: merge-ready PR #12")" "none" \
  "classify: FACTORY mid-line -> none"

# A malformed LAST line does not fall back to an earlier valid one.
assert_eq "$(qff_classify $'FACTORY: merge-ready PR #1\nFACTORY: merge-ready PR #2 soon')" "none" \
  "classify: malformed last FACTORY line -> none (no fallback to an earlier one)"
assert_eq "$(qff_classify "FACTORY: needs-you PR #2 - ascii hyphen")" "none" \
  "classify: needs-you with an ASCII hyphen instead of the em dash -> none"
assert_eq "$(qff_classify "FACTORY: needs-you PR #2 $EM ")" "none" \
  "classify: needs-you with an empty reason -> none"
assert_eq "$(qff_classify "FACTORY: stopped $EM ")" "none" \
  "classify: stopped with an empty reason -> none"
assert_eq "$(qff_classify "FACTORY: stopped")" "none" "classify: bare stopped -> none"
assert_eq "$(qff_classify "FACTORY: whatever else")" "none" "classify: unknown FACTORY verb -> none"
assert_eq "$(qff_classify $'FACTORY: needs-you PR #7 — CI is red — twice\r')" "needs-you 7 CI is red — twice" \
  "classify: a reason may contain an em dash; CR is stripped"

# launchd gives the daemon no LANG: the em-dash regexes and the whitespace trim
# must work byte-wise in the C locale too.
out=$(env -i HOME="$HOME" PATH="$ORIG_PATH" LC_ALL=C "$BASH" -c \
  'source "$1"; qff_classify "FACTORY: needs-you PR #2 — CI réd"; qff_classify "FACTORY: stopped — Step 1: x"; qff_classify $'"'"'FACTORY: merge-ready PR #12  \r'"'"'; qff_classify "FACTORY: needs-you PR #2 - ascii"' _ "$LIB")
assert_eq "$out" $'needs-you 2 CI réd\nstopped Step 1: x\nmerge-ready 12\nnone' \
  "classify: same results in the C locale (launchd has no LANG)"

# ─── section: qff_infra_reason ──────────────
echo
echo "infra classification + retry ladder"
irj() { jq -nc "$1" >"$T/ir.json"; }                       # irj <jq expr> → the run JSON
ir() { local o r=0; o=$(qff_infra_reason "$1" "$T/ir.json" "${2-}") || r=$?; printf '%s|%s' "$r" "$o"; }
OK='{type:"result",subtype:"success",is_error:false,result:"x"}'
irj "$OK + {terminal_reason:\"api_error\", is_error:true}"
assert_eq "$(ir 1)" "1|infrastructure $EM API error ?" "infra: terminal_reason api_error"
irj "$OK + {is_error:true, api_error_status:529}"
assert_eq "$(ir 1)" "1|infrastructure $EM API error 529" "infra: api_error_status"
for m in auto_mode_unchecked "Classifier unavailable" "Auto mode could not evaluate"; do
  irj "$OK + {permission_denials:[{tool_name:\"Bash\", reason:\"$m\"},{tool_name:\"Edit\"}]}"
  assert_eq "$(ir 0 'stopped Step 3: x')" "1|infrastructure $EM auto mode couldn't check 1 action(s): Bash" "infra: marker $m"
done
irj "$OK + {permission_denials:[{tool_name:\"Bash\"},{tool_name:\"Bash\"},{tool_name:\"Edit\"}]}"
assert_eq "$(ir 0 'stopped Step 3: x')" "1|infrastructure $EM 3 actions denied (auto mode unavailable?)" "infra: 3 plain denials at rc 0"
assert_eq "$(ir 0 none)" "1|infrastructure $EM 3 actions denied (auto mode unavailable?)" "infra: 3 plain denials, no FACTORY line"
assert_eq "$(ir 1 '')" "0|" "infra: 3 plain denials at rc 1 -> not infra (Manual-mode needs rc 0)"
assert_eq "$(ir 0 'merge-ready 12')" "0|" "infra: clean merge-ready with 3 denials -> not infra"
assert_eq "$(ir x 'stopped Step 3: x')" "0|" "infra: non-numeric rc -> not infra, no arithmetic error"
irj "$OK + {permission_denials:[{tool_name:\"Bash\"},{tool_name:\"Edit\"}]}"
assert_eq "$(ir 0 'stopped Step 3: x')" "0|" "infra: 2 plain denials -> not infra"
assert_eq "$(ir 142 '')" "0|" "infra: rc 142 -> never"
: >"$T/ir.json";              assert_eq "$(ir 1 '')" "0|" "infra: empty file -> not infra"
echo nope >"$T/ir.json";      assert_eq "$(ir 1 '')" "0|" "infra: invalid JSON -> not infra"
irj "$OK";                    assert_eq "$(ir 0 'stopped Step 1: fixed')" "0|" "infra: stopped, no signal -> not infra"
irj "$OK + {permission_denials:[{tool_name:\"Bash\", x:\"auto_mode_unchecked\"}]}"
assert_eq "$(ir 0 'merge-ready 12')" "0|" "infra: merge-ready + undecided denial -> not infra (§6 handles it)"
irj "$OK + {permission_denials:[{tool_name:\"Bash\"},{tool_name:\"Edit\"}]}"
assert_eq "$(QFF_INFRA_DENIALS=2 ir 0 'stopped Step 3: x')" "1|infrastructure $EM 2 actions denied (auto mode unavailable?)" "infra: QFF_INFRA_DENIALS=2 -> 2 plain denials count"
irj "$OK + {permission_denials:[{tool_name:\"Edit\"},{tool_name:\"Bash\", x:\"Classifier unavailable\"}]}"
assert_eq "$(qff_denials "$T/ir.json" undecided)" $'1\tBash' "qff_denials: undecided count + names"
assert_eq "$(qff_denials "$T/ir.json" all)" $'2\tBash, Edit' "qff_denials: all, sorted unique"
irj "$OK + {permission_denials:null}"
assert_eq "$(qff_denials "$T/ir.json" all)" $'0\t' "qff_denials: null -> 0"
# A marker in tool_input is text the model wrote: never an undecided denial.
irj "$OK + {permission_denials:[{tool_name:\"Bash\", tool_input:{command:\"echo auto_mode_unchecked\"}}]}"
assert_eq "$(qff_denials "$T/ir.json" undecided)" $'0\t' "qff_denials: a marker inside tool_input doesn't count"
assert_eq "$(qff_denials "$T/ir.json" all)" $'1\tBash' "qff_denials: ... the entry is still a denial"
assert_eq "$(ir 1 '')" "0|" "infra: a marker only inside tool_input -> not infra"
irj "$OK + {permission_denials:[{tool_name:\"Bash\", tool_input:{command:\"Classifier unavailable\"}, reason:\"Auto mode could not evaluate\"}]}"
assert_eq "$(qff_denials "$T/ir.json" undecided)" $'1\tBash' "qff_denials: a marker outside tool_input still counts beside one inside"
assert_eq "$(qff_denials "$T/none.json" all)" $'0\t' "qff_denials: missing file -> 0"
# A marker in tool_name is text the model chose too: never an undecided denial.
irj "$OK + {permission_denials:[{tool_name:\"mcp__x__auto_mode_unchecked\", tool_input:{}}]}"
assert_eq "$(qff_denials "$T/ir.json" undecided)" $'0\t' "qff_denials: a marker only in tool_name doesn't count"
assert_eq "$(qff_denials "$T/ir.json" all)" $'1\tmcp__x__auto_mode_unchecked' "qff_denials: ... the entry is still a denial, tool named"
assert_eq "$(ir 0 'stopped Step 3: x')" "0|" "infra: a marker only in tool_name -> not infra"
assert_eq "$(QFF_RETRY_DELAYS='1800 7200' qff_retry_max)" "3" "ladder: default length 3"
assert_eq "$(QFF_RETRY_DELAYS='' qff_retry_max)" "1" "ladder: empty -> 1"
assert_eq "$(qff_retry_next 1)|$(qff_retry_next 2)|$(qff_retry_next 3)|$(qff_retry_next 4)" "1800|7200|pause|pause" "ladder: delays then pause"
r=$(qff_retry_knobs_reason); rc=$?
assert_eq "$r|$rc" "|0" "knobs: retry defaults valid"
r=$(QFF_RETRY_DELAYS='30 x' qff_retry_knobs_reason); rc=$?
assert_eq "$r|$rc" "bad QFF_RETRY_DELAYS (30 x)|1" "knobs: bad delay"
r=$(QFF_INFRA_DENIALS=0 qff_retry_knobs_reason); rc=$?
assert_eq "$r|$rc" "bad QFF_INFRA_DENIALS (0)|1" "knobs: bad denials"
r=$(QFF_RETRY_DELAYS='' qff_retry_knobs_reason); rc=$?
assert_eq "$r|$rc" "|0" "knobs: empty delays (no retries) valid"
r=$(QFF_RETRY_DELAYS='08' qff_retry_knobs_reason); rc=$?
assert_eq "$r|$rc" "bad QFF_RETRY_DELAYS (08)|1" "knobs: a leading-zero delay (octal to bash arithmetic) -> bad"
r=$(QFF_RETRY_DELAYS='0 60' qff_retry_knobs_reason); rc=$?
assert_eq "$r|$rc" "|0" "knobs: a zero delay is a number (valid)"
r=$(QFF_RETRY_DELAYS='99999999999999999999' qff_retry_knobs_reason); rc=$?
assert_eq "$r|$rc" "bad QFF_RETRY_DELAYS (99999999999999999999)|1" "knobs: a 20-digit delay (would wrap) -> bad"
r=$(QFF_RETRY_DELAYS='999999999' qff_retry_knobs_reason); rc=$?
assert_eq "$r|$rc" "|0" "knobs: a 9-digit delay is valid"
for bad in 0 '' x 03 -1; do
  r=$(QFF_RETRY_MISSES=$bad qff_retry_knobs_reason); rc=$?
  assert_eq "$r|$rc" "bad QFF_RETRY_MISSES ($bad)|1" "knobs: QFF_RETRY_MISSES='$bad' -> bad"
done
for ok in 1 12; do
  r=$(QFF_RETRY_MISSES=$ok qff_retry_knobs_reason); rc=$?
  assert_eq "$r|$rc" "|0" "knobs: QFF_RETRY_MISSES=$ok is valid"
done

# ─── section: qff_may_merge ─────────────────
echo
echo "qff_may_merge"

( QFF_NO_MERGE="gruppo dotfiles"; qff_may_merge gruppo );   assert_eq "$?" "1" "may_merge: gruppo -> rc 1"
( QFF_NO_MERGE="gruppo dotfiles"; qff_may_merge dotfiles ); assert_eq "$?" "1" "may_merge: dotfiles -> rc 1"
( QFF_NO_MERGE="gruppo dotfiles"; qff_may_merge ccpulse );  assert_eq "$?" "0" "may_merge: ccpulse -> rc 0"
( QFF_NO_MERGE="gruppo dotfiles"; qff_may_merge gruppo-x ); assert_eq "$?" "0" "may_merge: a name that merely starts with a listed one -> rc 0"
( QFF_NO_MERGE="gruppo dotfiles"; qff_may_merge martinciu/gruppo ); assert_eq "$?" "1" "may_merge: owner/repo form is reduced to the repo name -> rc 1"
( QFF_NO_MERGE="gruppo dotfiles"; qff_may_merge "" );       assert_eq "$?" "1" "may_merge: empty name -> rc 1 (never mergeable)"
( QFF_NO_MERGE="gruppo dotfiles"; qff_may_merge "x/" );     assert_eq "$?" "1" "may_merge: a name that reduces to nothing -> rc 1"
( QFF_NO_MERGE="martinciu/dotfiles foo"; qff_may_merge dotfiles ); assert_eq "$?" "1" "may_merge: owner/repo entries in the list match the bare repo name"
( QFF_NO_MERGE="martinciu/dotfiles"; qff_may_merge martinciu/ccpulse ); assert_eq "$?" "0" "may_merge: ... and not other repos"
( QFF_NO_MERGE="foo"; qff_may_merge gruppo ); assert_eq "$?" "0" "may_merge: QFF_NO_MERGE override replaces the list"
( QFF_NO_MERGE="foo bar"; qff_may_merge bar ); assert_eq "$?" "1" "may_merge: QFF_NO_MERGE override is a space-separated word list"
mm='set -euo pipefail; source "$1"; for r in gruppo dotfiles ccpulse; do rc=0; qff_may_merge "$r" || rc=$?; printf "%s=%s " "$r" "$rc"; done; echo alive'
out=$(env -i HOME=/nohome PATH="$ORIG_PATH" "$BASH" -c "$mm" _ "$LIB" 2>&1)
assert_eq "$out" "gruppo=0 dotfiles=0 ccpulse=0 alive" "may_merge: QFF_NO_MERGE unset -> every repo mergeable, set -u safe"
out=$(env -i HOME=/nohome PATH="$ORIG_PATH" QFF_NO_MERGE= "$BASH" -c "$mm" _ "$LIB" 2>&1)
assert_eq "$out" "gruppo=0 dotfiles=0 ccpulse=0 alive" "may_merge: QFF_NO_MERGE= (set, empty) -> the same"
out=$(env -i HOME=/nohome PATH="$ORIG_PATH" QFF_NO_MERGE="gruppo dotfiles" "$BASH" -c "$mm" _ "$LIB" 2>&1)
assert_eq "$out" "gruppo=1 dotfiles=1 ccpulse=0 alive" "may_merge: QFF_NO_MERGE=\"gruppo dotfiles\" -> both kept out, ccpulse mergeable"
( QFF_NO_MERGE=; qff_may_merge "" ); assert_eq "$?" "1" "may_merge: empty name -> rc 1 with an empty list too"

# ─── section: qff_project_for / qff_checkout_for ──
echo
echo "qff_project_for / qff_checkout_for"

new_world
mkdir -p "$T/notarepo"
R="$T/lookup"
DECOY=$(mk_repo "$R" martinciu/ccpulse-x)
C_CCP=$(mk_repo "$R" martinciu/ccpulse)
C_STR=$(mk_repo "$R" martinciu/strava-timeline)
# Remote URL forms that never get contacted: ssh, https, https without .git.
SSHR="$T/lookup/ssh"; mkdir -p "$SSHR"; git init -q -b main "$SSHR"
git -C "$SSHR" remote add origin git@github.com:martinciu/fitcat.git
HTTPR="$T/lookup/http"; mkdir -p "$HTTPR"; git init -q -b main "$HTTPR"
git -C "$HTTPR" remote add origin https://github.com/martinciu/watch-face-test
OWNX="$T/lookup/ownx"; mkdir -p "$OWNX"; git init -q -b main "$OWNX"
git -C "$OWNX" remote add origin https://github.com/xmartinciu/ccpulse.git
DOTX="$T/lookup/dotx"; mkdir -p "$DOTX"; git init -q -b main "$DOTX"
git -C "$DOTX" remote add origin https://github.com/martinciu/ciunelisXpl.git
DOTR="$T/lookup/dot"; mkdir -p "$DOTR"; git init -q -b main "$DOTR"
git -C "$DOTR" remote add origin https://github.com/martinciu/ciunelis.pl.git
# The decoy and the non-repo come first so a loose or fragile match would hit them.
set_sesh decoy "$DECOY" ownx "$OWNX" notarepo "$T/notarepo" missing "$T/does-not-exist" \
  ccpulse "$C_CCP" strava "$C_STR" fitcat "$SSHR" watch "$HTTPR" dotx "$DOTX" dot "$DOTR"

assert_eq "$(qff_project_for "$C_CCP")" "ccpulse" "project_for: Path equal -> sesh Name"
assert_eq "$(qff_project_for "$HTTPR")" "watch" "project_for: another entry"
out=$(qff_project_for "$T/elsewhere"); rc=$?
assert_eq "$rc:$out" "1:" "project_for: no such Path -> empty, rc 1"
out=$(qff_project_for "$C_CCP/"); rc=$?
assert_eq "$rc:$out" "1:" "project_for: exact Path equality (trailing slash is a different path)"

assert_eq "$(qff_checkout_for martinciu/ccpulse)" "$C_CCP" \
  "checkout_for: anchored — ccpulse is matched by neither ccpulse-x nor xmartinciu/ccpulse listed first"
assert_eq "$(qff_checkout_for martinciu/ccpulse-x)" "$DECOY" "checkout_for: the -x repo finds its own checkout"
assert_eq "$(qff_checkout_for martinciu/strava-timeline)" "$C_STR" "checkout_for: https remote with .git"
assert_eq "$(qff_checkout_for martinciu/fitcat)" "$SSHR" "checkout_for: ssh remote (github.com:owner/repo.git)"
assert_eq "$(qff_checkout_for martinciu/watch-face-test)" "$HTTPR" "checkout_for: https remote without .git"
assert_eq "$(qff_checkout_for martinciu/ciunelis.pl)" "$DOTR" "checkout_for: '.' in a repo name is literal, not a wildcard"
assert_eq "$(qff_checkout_for Martinciu/CCPulse)" "$C_CCP" "checkout_for: owner/repo match is case-insensitive"
out=$(qff_checkout_for martinciu/nothing); rc=$?
assert_eq "$rc:$out" "1:" "checkout_for: unknown repo -> empty, rc 1"
out=$(qff_checkout_for martinciu/ccp); rc=$?
assert_eq "$rc:$out" "1:" "checkout_for: a prefix of a repo name does not match"
out=$(qff_checkout_for ""); rc=$?
assert_eq "$rc:$out" "1:" "checkout_for: empty argument -> empty, rc 1"
touch "$SHIM/sesh.fail"
out=$(qff_checkout_for martinciu/ccpulse); rc=$?
assert_eq "$rc:$out" "2:" "checkout_for: sesh failing -> empty, rc 2 (distinct from 'no such project')"
out=$(qff_project_for "$C_CCP"); rc=$?
assert_eq "$rc:$out" "1:" "project_for: sesh failing -> empty, rc 1"
rm -f "$SHIM/sesh.fail"
printf '%s' 'not json' >"$SHIM/sesh.json"
out=$(qff_checkout_for martinciu/ccpulse); rc=$?
assert_eq "$rc:$out" "2:" "checkout_for: unparseable sesh output -> empty, rc 2"

# ─── section: qff_comment_reason ────────────
echo
echo "qff_comment_reason"

new_world
cr() { qff_comment_reason martinciu/ccpulse 547; }
out=$(cr); rc=$?
assert_eq "$rc:$out" "0:" "comments: no comments at all -> clean (rc 0, silent)"
assert_contains "$(cat "$SHIM/gh.log")" "api repos/martinciu/ccpulse/issues/547/comments --paginate" \
  "comments: read via 'gh api repos/<repo>/issues/<n>/comments --paginate'"
set_comments "" martinciu "claude[bot]"
out=$(cr); rc=$?
assert_eq "$rc:$out" "0:" "comments: owner + claude[bot] only -> clean"
set_comments "" martinciu bob "claude[bot]"
out=$(cr); rc=$?
assert_eq "$rc:$out" "1:comment by bob" "comments: a foreign commenter -> rc 1, 'comment by bob'"
set_comments "" bob mallory
out=$(cr); assert_eq "$out" "comment by bob" "comments: the first foreign commenter is named"
printf '%s' '[{"user":{"login":"martinciu"}}][{"user":{"login":"bob"}}]' >"$SHIM/comments.json"
out=$(cr); rc=$?
assert_eq "$rc:$out" "1:comment by bob" "comments: a foreign commenter on a later page is found"
printf '%s' '[{"user":null}]' >"$SHIM/comments.json"
out=$(cr); rc=$?
assert_eq "$rc:$out" "1:comment by unknown" "comments: a comment with no user is not trusted"
rm -f "$SHIM/comments.json"
touch "$SHIM/comments.fail"
out=$(cr 2>&1); rc=$?
assert_eq "$rc:$out" "1:comments unavailable" "comments: gh api fails (non-zero + stderr) -> rc 1, 'comments unavailable'"
rm -f "$SHIM/comments.fail"
for bad in '' 'not json' '{"message":"Not Found"}' '[][{"user":{"login":"martinciu"}}'; do
  printf '%s' "$bad" >"$SHIM/comments.json"
  out=$(cr); rc=$?
  assert_eq "$rc:$out" "1:comments unavailable" "comments: answer '${bad:-<empty>}' -> 'comments unavailable' (never read as no comments)"
done
rm -f "$SHIM/comments.json"
out=$(qff_comment_reason martinciu 547); rc=$?
assert_eq "$rc:$out" "1:comments unavailable" "comments: repo without an owner -> 'comments unavailable'"
out=$(qff_comment_reason martinciu/ccpulse 5x); rc=$?
assert_eq "$rc:$out" "1:comments unavailable" "comments: non-numeric issue number -> 'comments unavailable'"
set_comments "" "helper[bot]" other
out=$(QFF_TRUSTED_COMMENTERS="helper[bot] other" cr); rc=$?
assert_eq "$rc:$out" "0:" "comments: QFF_TRUSTED_COMMENTERS override is a word list"
out=$(QFF_TRUSTED_COMMENTERS="helper[bot]" cr); rc=$?
assert_eq "$rc:$out" "1:comment by other" "comments: ... and replaces the default trusted list"
set_comments "" martinciu "claude[bot]"
out=$(QFF_TRUSTED_COMMENTERS="" cr); rc=$?
assert_eq "$rc:$out" "1:comment by claude[bot]" "comments: QFF_TRUSTED_COMMENTERS set-but-empty distrusts every bot"
set_comments "" martinciu
out=$(QFF_TRUSTED_COMMENTERS="" cr); rc=$?
assert_eq "$rc:$out" "0:" "comments: ... and the owner is always trusted"
# The contract is rc 0 = clean, so the safe call shape is `if ! r=$(…)`.
set_comments "" bob
if ! r=$(cr); then v="blocked: $r"; else v="clean"; fi
assert_eq "$v" "blocked: comment by bob" "comments: 'if ! r=\$(qff_comment_reason …)' blocks a foreign commenter"
touch "$SHIM/comments.fail"
if ! r=$(cr); then v="blocked: $r"; else v="clean"; fi
assert_eq "$v" "blocked: comments unavailable" "comments: ... and an unreadable thread"
rm -f "$SHIM/comments.fail"

# ─── section: qff_skip_reason ───────────────
echo
echo "qff_skip_reason"

new_world
SR=0
# fresh_co → a brand-new repo + origin per case (CO), so branch fixtures never leak.
fresh_co() { SR=$((SR+1)); CO=$(mk_repo "$T/sr$SR" martinciu/ccpulse); ORIGIN="$T/sr$SR/github.com/martinciu/ccpulse.git"; }
skip() { qff_skip_reason martinciu/ccpulse 547 "${CO}" "$1"; }
J_OK=$(issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T10:00:00Z bug quick-fix)

fresh_co
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "0:" "skip: a clean issue is eligible (rc 0, no output)"

out=$(skip "$(issue_obj martinciu/ccpulse 547 someone 2026-11-01T10:00:00Z quick-fix)"); rc=$?
assert_eq "$rc:$out" "1:author someone" "skip: foreign author -> 'author someone'"
for lbl in factory:needs-you factory:working factory:ready; do
  out=$(skip "$(issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T10:00:00Z quick-fix "$lbl")"); rc=$?
  assert_eq "$rc:$out" "1:label $lbl" "skip: factory label -> 'label $lbl'"
done
out=$(skip "$(issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T10:00:00Z quick-fix factory-ish)"); rc=$?
assert_eq "$rc:$out" "0:" "skip: a label that merely resembles factory:* is not a skip"

printf '%s\n' "$CO" >"$SHIM/bd.fail"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:no beads" "skip: bd status fails in the checkout -> 'no beads'"
rm -f "$SHIM/bd.fail"
assert_contains "$(cat "$SHIM/bd.log")" "-C $CO status" "skip: beads probed with 'bd -C <checkout> status'"

# The repo gh resolves inside the checkout (what issue_prepare and the run
# will use) must be the issue's own repo.
printf 'martinciu/other\n' >"$SHIM/repo-name"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:repo mismatch: martinciu/other" "skip: the checkout resolves to another repo -> 'repo mismatch: <x>'"
printf 'MartinCiu/CCPulse\n' >"$SHIM/repo-name"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "0:" "skip: repo names compare case-insensitively"
printf '' >"$SHIM/repo-name"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:repo check failed" "skip: an empty answer -> 'repo check failed'"
rm -f "$SHIM/repo-name"; touch "$SHIM/repo-name.fail"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:repo check failed" "skip: gh repo view failing -> 'repo check failed'"
rm -f "$SHIM/repo-name.fail"
echo 1 >"$SHIM/repo-name.rc"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:repo check failed" "skip: gh repo view prints the right repo but exits 1 -> 'repo check failed'"
rm -f "$SHIM/repo-name.rc"
assert_contains "$(cat "$SHIM/gh-cwd.log")" "$(cd "$CO" && pwd -P)${TAB}repo view --json nameWithOwner -q .nameWithOwner" \
  "skip: the repo is asked with 'gh repo view --json nameWithOwner -q .nameWithOwner' inside the checkout"
printf 'martinciu/other\n' >"$SHIM/repo-name"
printf '%s\n' "$CO" >"$SHIM/bd.fail"
out=$(skip "$J_OK")
assert_eq "$out" "no beads" "skip order: no beads before repo mismatch"
rm -f "$SHIM/bd.fail"
set_comments "" bob
out=$(skip "$J_OK")
assert_eq "$out" "repo mismatch: martinciu/other" "skip order: repo mismatch before comments"
rm -f "$SHIM/repo-name" "$SHIM/comments.json"

# The checkout must be a real directory before anything runs in it.
out=$(qff_skip_reason martinciu/ccpulse 547 "" "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:no checkout" "skip: empty checkout argument -> 'no checkout'"
out=$(qff_skip_reason martinciu/ccpulse 547 "$T/does-not-exist" "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:no checkout" "skip: checkout that is not a directory -> 'no checkout'"
out=$(qff_skip_reason martinciu/ccpulse 547 "" "$(issue_obj martinciu/ccpulse 547 someone 2026-11-01T10:00:00Z quick-fix)"); rc=$?
assert_eq "$rc:$out" "1:author someone" "skip order: author before no-checkout"

# `labels` missing or not a list is an unreadable issue, not "no labels".
for shape in 'del(.labels)' '.labels = null' '.labels = "quick-fix"'; do
  out=$(skip "$(jq -c "$shape" <<<"$J_OK")"); rc=$?
  assert_eq "$rc:$out" "1:issue unreadable" "skip: issue JSON with labels ($shape) -> 'issue unreadable'"
done

set_comments "" bob
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:comment by bob" "skip: foreign comment -> 'comment by bob'"
set_comments "" martinciu "claude[bot]"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "0:" "skip: owner + claude[bot] comments -> still eligible"
set_comments "" martinciu "claude[bot]" bob "claude[bot]"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:comment by bob" "skip: a foreign comment among trusted ones is still found"
printf '%s' '[{"user":{"login":"martinciu"}}][{"user":{"login":"bob"}}]' >"$SHIM/comments.json"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:comment by bob" "skip: paginated comments (arrays back to back) are all read"
printf '%s' '[{"user":null}]' >"$SHIM/comments.json"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:comment by unknown" "skip: a comment with no user is not trusted"
( QFF_TRUSTED_COMMENTERS="helper[bot] other"; set_comments "" "helper[bot]" other
  skip "$J_OK" >/dev/null ); assert_eq "$?" "0" "skip: QFF_TRUSTED_COMMENTERS override is a word list"
( QFF_TRUSTED_COMMENTERS="helper[bot]"; set_comments "" "claude[bot]"
  skip "$J_OK" >/dev/null ); assert_eq "$?" "1" "skip: ... and replaces the default trusted list"
rm -f "$SHIM/comments.json"
assert_contains "$(cat "$SHIM/gh.log")" "api repos/martinciu/ccpulse/issues/547/comments --paginate" \
  "skip: comments read via 'gh api repos/<repo>/issues/<n>/comments --paginate'"

fresh_co; git -C "$CO" branch 547-dst
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:local branch 547-dst" "skip: local branch 547-dst -> 'local branch 547-dst'"
fresh_co; git -C "$CO" branch 547
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:local branch 547" "skip: local branch named exactly <n> counts"

fresh_co; git -C "$CO" push -q origin main:refs/heads/547-x
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:remote branch 547-x" "skip: origin has refs/heads/547-x -> 'remote branch 547-x'"

# issue_prepare names the branch just "<n>" when no slug is generated: a pushed
# bare refs/heads/<n> (another machine, local branch deleted) must count too.
fresh_co; git -C "$CO" push -q origin main:refs/heads/547
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:remote branch 547" "skip: origin has bare refs/heads/547 -> 'remote branch 547'"
# ... but only that exact name: a longer number or a nested path is no match.
fresh_co
git -C "$CO" push -q origin main:refs/heads/5470
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "0:" "skip: origin has only refs/heads/5470 -> still eligible (no false skip)"
git -C "$CO" push -q origin main:refs/heads/foo/547
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "0:" "skip: origin has refs/heads/5470 and refs/heads/foo/547 -> still eligible"

# ls-remote runs with no prompts and a bounded ssh (launchd has no terminal).
REAL_GIT=$(command -v git)
GS=$(mktemp -d "$T/gitshim.XXXXXX")
cat >"$GS/git" <<SHIM
#!/opt/homebrew/bin/bash
case "\$*" in *ls-remote*) { echo "SSH=\${GIT_SSH_COMMAND-<unset>}"; echo "PROMPT=\${GIT_TERMINAL_PROMPT-<unset>}"; } >"$GS/ls-remote.env" ;; esac
exec "$REAL_GIT" "\$@"
SHIM
chmod +x "$GS/git"
fresh_co
( PATH="$GS:$PATH"; unset GIT_SSH_COMMAND GIT_TERMINAL_PROMPT; skip "$J_OK" >/dev/null )
env_seen=$(cat "$GS/ls-remote.env" 2>/dev/null)
assert_contains "$env_seen" "BatchMode=yes" "remote check: ssh runs in BatchMode (no password / host-key prompt)"
assert_contains "$env_seen" "ConnectTimeout=15" "remote check: ssh connect is bounded"
assert_contains "$env_seen" "ServerAliveInterval=15" "remote check: a dead connection is detected"
assert_contains "$env_seen" "PROMPT=0" "remote check: GIT_TERMINAL_PROMPT=0"
rm -f "$GS/ls-remote.env"
( PATH="$GS:$PATH"; export GIT_SSH_COMMAND="my-ssh -v"; skip "$J_OK" >/dev/null )
assert_contains "$(cat "$GS/ls-remote.env" 2>/dev/null)" "SSH=my-ssh -v" "remote check: a caller's own GIT_SSH_COMMAND is left alone"

fresh_co; printf '%s' '[{"number":88,"headRefName":"547-y"}]' >"$SHIM/prs.json"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:open PR #88" "skip: open PR with head 547-y -> 'open PR #88'"
printf '%s' '[{"number":89,"headRefName":"547"}]' >"$SHIM/prs.json"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:open PR #89" "skip: open PR with head exactly <n> counts"
assert_contains "$(cat "$SHIM/gh.log")" "pr list -R martinciu/ccpulse --state open --json number,headRefName" \
  "skip: PRs read via 'gh pr list -R <repo> --state open --json number,headRefName'"
rm -f "$SHIM/prs.json"

# Anchored matching: look-alike branches / heads must not count.
fresh_co
git -C "$CO" branch 5470-foo
git -C "$CO" branch 5471
git -C "$CO" branch x547-foo
git -C "$CO" branch feature/547-foo   # local: no leading <n> segment
git -C "$CO" push -q origin main:refs/heads/foo/547-z
git -C "$CO" push -q origin main:refs/heads/5470-q
git -C "$CO" push -q origin main:refs/heads/5471
printf '%s' '[{"number":1,"headRefName":"5470-x"},{"number":2,"headRefName":"foo/547-y"},{"number":3,"headRefName":"x547"},{"number":4,"headRefName":"main"}]' >"$SHIM/prs.json"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "0:" "skip: look-alike local/remote branches and PR heads (5470-*, foo/547-*, x547) do not count"

# A full page of open PRs may hide the issue's own: fail closed.
fresh_co
jq -nc '[range(1; 201) | {number: ., headRefName: "other-\(.)"}]' >"$SHIM/prs.json"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:PR check failed" "skip: 200 open PRs (the list limit) -> 'PR check failed'"
jq -nc '[range(1; 200) | {number: ., headRefName: "other-\(.)"}]' >"$SHIM/prs.json"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "0:" "skip: 199 open PRs, none the issue's -> eligible"
rm -f "$SHIM/prs.json"
rm -f "$SHIM/prs.json"

# Reason order: author, label, no beads, comment, local, remote, PR.
fresh_co; git -C "$CO" branch 547-a; git -C "$CO" push -q origin main:refs/heads/547-b
printf '%s' '[{"number":5,"headRefName":"547-c"}]' >"$SHIM/prs.json"
set_comments "" bob
printf '%s\n' "$CO" >"$SHIM/bd.fail"
JB=$(issue_obj martinciu/ccpulse 547 someone 2026-11-01T10:00:00Z factory:ready)
out=$(skip "$JB"); assert_eq "$out" "author someone" "skip order: author before label"
JB=$(issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T10:00:00Z factory:ready)
out=$(skip "$JB"); assert_eq "$out" "label factory:ready" "skip order: label before no-beads"
JB=$(issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T10:00:00Z quick-fix factory:merged)
out=$(skip "$JB"); assert_eq "$out" "label factory:merged" "skip: a factory:merged issue is never claimed again"
out=$(skip "$J_OK"); assert_eq "$out" "no beads" "skip order: no-beads before comment"
rm -f "$SHIM/bd.fail"
out=$(skip "$J_OK"); assert_eq "$out" "comment by bob" "skip order: comment before edit check"
set_graphql ".editor = $(actor mallory)"
out=$(skip "$J_OK"); assert_eq "$out" "comment by bob" "skip order: comment before edit check (edit also present)"
set_comments ""
out=$(skip "$J_OK"); assert_eq "$out" "edited by mallory" "skip order: edit check before local branch"
rm -f "$SHIM/graphql.json"
out=$(skip "$J_OK"); assert_eq "$out" "local branch 547-a" "skip order: local branch before remote branch"
git -C "$CO" branch -q -D 547-a
out=$(skip "$J_OK"); assert_eq "$out" "remote branch 547-b" "skip order: remote branch before open PR"
git -C "$CO" push -q origin --delete 547-b
out=$(skip "$J_OK"); assert_eq "$out" "open PR #5" "skip order: open PR last"
rm -f "$SHIM/prs.json"

# Fail closed: a failing check is never "eligible".
fresh_co
touch "$SHIM/comments.fail"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:comments unavailable" "fail-closed: gh api comments fails -> 'comments unavailable'"
rm -f "$SHIM/comments.fail"
printf '%s' 'this is not json' >"$SHIM/comments.json"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:comments unavailable" "fail-closed: unparseable comments -> 'comments unavailable'"
for bad in '' '{"message":"Not Found"}' '[][{"user":{"login":"bob"}}'; do
  printf '%s' "$bad" >"$SHIM/comments.json"
  out=$(skip "$J_OK"); rc=$?
  assert_eq "$rc:$out" "1:comments unavailable" "fail-closed: comments answer '${bad:-<empty>}' -> 'comments unavailable'"
done
rm -f "$SHIM/comments.json"
touch "$SHIM/graphql.fail"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "fail-closed: gh api graphql fails -> 'edit check failed'"
rm -f "$SHIM/graphql.fail"
set_graphql ".userContentEdits.nodes = [{editor: $(actor mallory)}]"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:edited by mallory" "skip: issue body edited by someone else -> 'edited by mallory'"
set_graphql ".comments.nodes[0].editor = $(actor mallory)"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:comment edited by mallory" "skip: comment edited by someone else -> 'comment edited by mallory'"
rm -f "$SHIM/graphql.json"
touch "$SHIM/prs.fail"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:PR check failed" "fail-closed: gh pr list fails -> 'PR check failed'"
rm -f "$SHIM/prs.fail"
printf '%s' 'this is not json' >"$SHIM/prs.json"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:PR check failed" "fail-closed: unparseable PR list -> 'PR check failed'"
for bad in '' '{"message":"Not Found"}'; do
  printf '%s' "$bad" >"$SHIM/prs.json"
  out=$(skip "$J_OK"); rc=$?
  assert_eq "$rc:$out" "1:PR check failed" "fail-closed: PR list answer '${bad:-<empty>}' -> 'PR check failed'"
done
rm -f "$SHIM/prs.json"
git -C "$CO" remote set-url origin "$T/nowhere/github.com/martinciu/ccpulse.git"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:remote check failed" "fail-closed: origin unreachable -> 'remote check failed'"
CO="$T/notarepo"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:repo check failed" "fail-closed: checkout is not a git repo -> 'repo check failed' (gh can't tell its repo)"
printf 'martinciu/ccpulse\n' >"$SHIM/repo-name"
out=$(skip "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:local branch check failed" "fail-closed: ... and git can't list its branches -> 'local branch check failed'"
rm -f "$SHIM/repo-name"
fresh_co
out=$(skip "this is not json"); rc=$?
assert_eq "$rc:$out" "1:issue unreadable" "fail-closed: unparseable issue JSON -> 'issue unreadable'"
out=$(skip ""); rc=$?
assert_eq "$rc:$out" "1:issue unreadable" "fail-closed: empty issue JSON -> 'issue unreadable'"
out=$(qff_skip_reason martinciu/ccpulse "5x" "$CO" "$J_OK"); rc=$?
assert_eq "$rc:$out" "1:bad issue number" "fail-closed: non-numeric issue number -> 'bad issue number'"

# ─── section: qff_edit_reason ───────────────
echo
echo "qff_edit_reason"

new_world
edit() { qff_edit_reason martinciu/ccpulse 547; }
UM=$(actor mallory); UO=$(actor martinciu)
BOT_CLAUDE='{"__typename":"Bot","login":"claude"}'
BOT_HELPER='{"__typename":"Bot","login":"helper"}'
# comment_with <author> <editor> <history-editor> → .comments.nodes filter
comment_with() {
  printf '.comments.nodes = [{author: %s, editor: %s, userContentEdits: {pageInfo: {hasNextPage: false}, nodes: [{editor: %s}]}}]' "$1" "$2" "$3"
}

out=$(edit); rc=$?
assert_eq "$rc:$out" "0:" "edits: never-edited issue and comments -> clean (rc 0, silent)"
log=$(cat "$SHIM/gh.log")
assert_contains "$log" "api graphql -f owner=martinciu -f name=ccpulse -F number=547" "edits: one 'gh api graphql' call with owner / name / number"
assert_contains "$log" "RENAMED_TITLE_EVENT" "edits: the query asks for title renames"
assert_contains "$log" "__typename" "edits: the query asks for the actor type (Bot vs User)"
assert_eq "$(grep -c '^api graphql' "$SHIM/gh.log")" "1" "edits: exactly one API call"

set_graphql ".editor = $UO | .userContentEdits.nodes = [{editor: $UO}, {editor: $UO}] | .timelineItems.nodes = [{actor: $UO}]"
out=$(edit); rc=$?
assert_eq "$rc:$out" "0:" "edits: body edited and title renamed by the owner only -> clean"

set_graphql ".userContentEdits.nodes = [{editor: $UO}, {editor: $UM}]"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edited by mallory" "edits: body edit-history node by mallory -> 'edited by mallory'"
set_graphql ".editor = $UM"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edited by mallory" "edits: body's last editor is mallory -> 'edited by mallory'"
set_graphql ".timelineItems.nodes = [{actor: $UM}]"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edited by mallory" "edits: title renamed by mallory -> 'edited by mallory'"
set_graphql ".userContentEdits.nodes = [{editor: $BOT_CLAUDE}]"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edited by claude[bot]" "edits: the issue body is owner-only — a bot edit is not trusted there"

set_graphql "$(comment_with "$UO" "$UM" "$UM")"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:comment edited by mallory" "edits: the owner's comment edited by mallory -> 'comment edited by mallory'"
set_graphql "$(comment_with "$UO" null "$UM")"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:comment edited by mallory" "edits: ... also when only the edit history shows mallory"
set_graphql "$(comment_with "$UO" "$BOT_CLAUDE" "$BOT_CLAUDE")"
out=$(edit); rc=$?
assert_eq "$rc:$out" "0:" "edits: comment edited by Bot 'claude' -> normalised to claude[bot], trusted -> clean"
set_graphql "$(comment_with "$UO" "$UO" "$UO")"
out=$(edit); rc=$?
assert_eq "$rc:$out" "0:" "edits: comment edited by the owner -> clean"
set_graphql "$(comment_with "$UO" "$BOT_HELPER" "$BOT_HELPER")"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:comment edited by helper[bot]" "edits: an untrusted bot's comment edit -> 'comment edited by helper[bot]'"
( QFF_TRUSTED_COMMENTERS="claude[bot] helper[bot]"; edit >/dev/null )
assert_eq "$?" "0" "edits: QFF_TRUSTED_COMMENTERS extends who may edit a comment"
set_graphql "$(comment_with "$UO" "$(actor claude)" "$(actor claude)")"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:comment edited by claude" "edits: a USER named claude is not the claude[bot] bot"

# A null actor is a deleted account → "ghost" (never trusted). A null top-level
# editor just means "never edited" (the clean fixture), so it is not "ghost".
set_graphql ".userContentEdits.nodes = [{editor: null}]"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edited by ghost" "edits: body edited by a deleted user -> 'edited by ghost'"
set_graphql ".timelineItems.nodes = [{actor: null}]"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edited by ghost" "edits: title renamed by a deleted user -> 'edited by ghost'"
set_graphql ".comments.nodes[0].userContentEdits.nodes = [{editor: null}]"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:comment edited by ghost" "edits: comment edited by a deleted user -> 'comment edited by ghost'"

# Odd node shapes are an unreadable answer, not "no edits".
for shape in '.timelineItems.nodes = [null]' '.timelineItems.nodes = ["x"]' '.userContentEdits.nodes = [null]' '.comments.nodes = [null]' '.comments.nodes[0].userContentEdits.nodes = [null]'; do
  set_graphql "$shape"
  out=$(edit); rc=$?
  assert_eq "$rc:$out" "1:edit check failed" "edits: $shape -> 'edit check failed'"
done
set_graphql "$(comment_with "$UO" "$BOT_CLAUDE" "$BOT_CLAUDE")"
out=$(QFF_TRUSTED_COMMENTERS="" edit); rc=$?
assert_eq "$rc:$out" "1:comment edited by claude[bot]" "edits: QFF_TRUSTED_COMMENTERS set-but-empty distrusts the bot's comment edit"

# Truncated histories can't be proven clean.
for where in '.userContentEdits' '.timelineItems' '.comments' '.comments.nodes[0].userContentEdits'; do
  set_graphql "$where.pageInfo.hasNextPage = true"
  out=$(edit); rc=$?
  assert_eq "$rc:$out" "1:too many edits" "edits: hasNextPage on $where -> 'too many edits'"
done
set_graphql ".userContentEdits.pageInfo.hasNextPage = true | .userContentEdits.nodes = [{editor: $UM}]"
out=$(edit); assert_eq "$out" "edited by mallory" "edits: a visible foreign edit is named even when the history is truncated"
set_graphql "$(comment_with "$UO" "$UM" "$UM") | .comments.pageInfo.hasNextPage = true"
out=$(edit); assert_eq "$out" "comment edited by mallory" "edits: a visible comment edit is named even when truncated"
set_graphql "$(comment_with "$UO" "$UM" "$UM") | .userContentEdits.nodes = [{editor: $UM}]"
out=$(edit); assert_eq "$out" "edited by mallory" "edits: body/title reason takes precedence over comment edits"

# Fail closed.
rm -f "$SHIM/graphql.json"; touch "$SHIM/graphql.fail"
out=$(edit 2>&1); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "edits: gh api graphql fails (non-zero + stderr) -> 'edit check failed'"
rm -f "$SHIM/graphql.fail"
printf '%s' 'not json' >"$SHIM/graphql.json"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "edits: unparseable answer -> 'edit check failed'"
printf '%s' '{"errors":[{"message":"Something went wrong"}],"data":{"repository":{"issue":null}}}' >"$SHIM/graphql.json"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "edits: GraphQL errors payload -> 'edit check failed'"
printf '%s' '{"data":{"repository":{"issue":null}}}' >"$SHIM/graphql.json"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "edits: no such issue in the answer -> 'edit check failed'"
printf '%s' '' >"$SHIM/graphql.json"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "edits: empty answer -> 'edit check failed'"
set_graphql "del(.userContentEdits.pageInfo)"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "edits: missing pageInfo (can't tell if truncated) -> 'edit check failed'"
set_graphql ".comments.nodes = null"
out=$(edit); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "edits: comments.nodes not a list -> 'edit check failed'"
rm -f "$SHIM/graphql.json"
out=$(qff_edit_reason martinciu 547); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "edits: repo without an owner -> 'edit check failed'"
out=$(qff_edit_reason martinciu/ccpulse 5x); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "edits: non-numeric issue number -> 'edit check failed'"

# ─── section: qff_next_issue ────────────────
echo
echo "qff_next_issue"

new_world
NR="$T/next"
CO_CCP=$(mk_repo "$NR" martinciu/ccpulse)
CO_STR=$(mk_repo "$NR" martinciu/strava-timeline)
CO_FIT=$(mk_repo "$NR" martinciu/fitcat)
set_sesh ccpulse "$CO_CCP" strava "$CO_STR" fitcat "$CO_FIT"

# oldest eligible wins; an older ineligible issue is skipped and logged.
set_search \
  "$(issue_obj martinciu/ccpulse 10 martinciu 2026-11-01T00:00:00Z quick-fix)" \
  "$(issue_obj martinciu/strava-timeline 11 martinciu 2026-10-01T00:00:00Z quick-fix bug)" \
  "$(issue_obj martinciu/fitcat 12 someone 2026-09-01T00:00:00Z quick-fix)"
out=$(qff_next_issue); rc=$?
assert_eq "$rc" "0" "next: rc 0"
assert_eq "$out" "martinciu/strava-timeline${TAB}11${TAB}$CO_STR" \
  "next: oldest eligible wins (older ineligible skipped)"
assert_contains "$(cat "$QFF_LOG_DIR/factory.log")" "skip: martinciu/fitcat#12 $EM author someone" \
  "next: logs 'skip: <repo>#<n> — <reason>' for the skipped issue"
assert_contains "$(cat "$SHIM/gh.log")" \
  "search issues --owner martinciu --label quick-fix --state open --archived=false --json repository,number,author,labels,createdAt,title --limit 100" \
  "next: searches the owner's open quick-fix issues, archived repos excluded"
assert_not_contains "$(cat "$SHIM/gh.log")" "issues/10/comments" "next: stops at the first eligible issue"

# creation order is by createdAt, not by search order.
set_search \
  "$(issue_obj martinciu/ccpulse 10 martinciu 2026-11-01T00:00:00Z quick-fix)" \
  "$(issue_obj martinciu/strava-timeline 11 martinciu 2026-10-01T00:00:00Z quick-fix)"
out=$(qff_next_issue)
assert_eq "$out" "martinciu/strava-timeline${TAB}11${TAB}$CO_STR" "next: sorted by createdAt, not by result order"

# nothing eligible → nothing, rc 0, every skip logged.
rm -rf "$QFF_LOG_DIR"
set_search \
  "$(issue_obj martinciu/ccpulse 10 martinciu 2026-11-01T00:00:00Z quick-fix factory:working)" \
  "$(issue_obj martinciu/fitcat 12 someone 2026-09-01T00:00:00Z quick-fix)"
out=$(qff_next_issue); rc=$?
assert_eq "$rc:$out" "0:" "next: nothing eligible -> rc 0, empty stdout"
log=$(cat "$QFF_LOG_DIR/factory.log")
assert_contains "$log" "skip: martinciu/ccpulse#10 $EM label factory:working" "next: logs every skip (label)"
assert_contains "$log" "skip: martinciu/fitcat#12 $EM author someone" "next: logs every skip (author)"

# a repo with no sesh entry → 'no checkout', and the next issue is considered.
rm -rf "$QFF_LOG_DIR"
set_search \
  "$(issue_obj martinciu/ghost 5 martinciu 2026-08-01T00:00:00Z quick-fix)" \
  "$(issue_obj martinciu/ccpulse 10 martinciu 2026-11-01T00:00:00Z quick-fix)"
out=$(qff_next_issue)
assert_eq "$out" "martinciu/ccpulse${TAB}10${TAB}$CO_CCP" "next: an issue in a repo without a checkout is passed over"
assert_contains "$(cat "$QFF_LOG_DIR/factory.log")" "skip: martinciu/ghost#5 $EM no checkout" "next: logs 'no checkout'"

# sesh itself failing is a factory failure (rc 2), not "no checkout" for everything.
rm -rf "$QFF_LOG_DIR"
set_search "$(issue_obj martinciu/ccpulse 10 martinciu 2026-11-01T00:00:00Z quick-fix)"
touch "$SHIM/sesh.fail"
out=$(qff_next_issue); rc=$?
assert_eq "$rc:$out" "2:" "next: sesh list fails -> rc 2, empty stdout"
log=$(cat "$QFF_LOG_DIR/factory.log")
assert_contains "$log" "sesh list failed" "next: ... and says why"
assert_not_contains "$log" "no checkout" "next: ... instead of logging 'no checkout' per issue"
rm -f "$SHIM/sesh.fail"

# a fail-closed check inside the filter → the issue is skipped, not claimed.
rm -rf "$QFF_LOG_DIR"
set_search "$(issue_obj martinciu/ccpulse 10 martinciu 2026-11-01T00:00:00Z quick-fix)"
touch "$SHIM/comments.fail"
out=$(qff_next_issue); rc=$?
assert_eq "$rc:$out" "0:" "next: comments unavailable -> nothing claimed"
assert_contains "$(cat "$QFF_LOG_DIR/factory.log")" "skip: martinciu/ccpulse#10 $EM comments unavailable" \
  "next: ... and the reason is logged"
rm -f "$SHIM/comments.fail"

# The candidate is re-read live before it is returned: the search index lags.
reset_logs
set_search \
  "$(issue_obj martinciu/ccpulse 10 martinciu 2026-10-01T00:00:00Z quick-fix)" \
  "$(issue_obj martinciu/strava-timeline 11 martinciu 2026-11-01T00:00:00Z quick-fix)"
jq -c '.[0] | .state = "CLOSED"' "$SHIM/search.json" >"$SHIM/issue-live-10.json"
out=$(qff_next_issue); rc=$?
assert_eq "$rc:$out" "0:martinciu/strava-timeline${TAB}11${TAB}$CO_STR" \
  "next: a candidate closed since the search -> skipped, the next one wins"
assert_contains "$(cat "$QFF_LOG_DIR/factory.log" 2>/dev/null)" "skip: martinciu/ccpulse#10 $EM issue CLOSED" "next: ... logged 'issue <state>'"
assert_contains "$(cat "$SHIM/gh.log" 2>/dev/null)" "issue view 10 -R martinciu/ccpulse --json number,author,labels,createdAt,state" \
  "next: the live re-read is 'gh issue view <n> -R <repo> --json number,author,labels,createdAt,state'"
reset_logs
jq -c '.[0] | .state = "OPEN" | .labels += [{"name":"factory:working"}]' "$SHIM/search.json" >"$SHIM/issue-live-10.json"
out=$(qff_next_issue); rc=$?
assert_eq "$rc:$out" "0:martinciu/strava-timeline${TAB}11${TAB}$CO_STR" \
  "next: a candidate labelled since the search -> the filter sees the live labels"
assert_contains "$(cat "$QFF_LOG_DIR/factory.log" 2>/dev/null)" "skip: martinciu/ccpulse#10 $EM label factory:working" "next: ... logged"
reset_logs
jq -c '.[0] | .state = "OPEN" | .labels = [{"name":"enhancement"}]' "$SHIM/search.json" >"$SHIM/issue-live-10.json"
out=$(qff_next_issue); rc=$?
assert_eq "$rc:$out" "0:martinciu/strava-timeline${TAB}11${TAB}$CO_STR" \
  "next: a candidate whose quick-fix label was removed since the search -> skipped"
assert_contains "$(cat "$QFF_LOG_DIR/factory.log" 2>/dev/null)" "skip: martinciu/ccpulse#10 $EM not quick-fix" "next: ... logged 'not quick-fix'"
reset_logs
jq -c '.[0] | .state = "OPEN" | .labels = "quick-fix"' "$SHIM/search.json" >"$SHIM/issue-live-10.json"
out=$(qff_next_issue)
assert_contains "$(cat "$QFF_LOG_DIR/factory.log" 2>/dev/null)" "skip: martinciu/ccpulse#10 $EM not quick-fix" "next: live labels not a list -> skipped, never eligible"
reset_logs
jq -c '.[0] | .state = "OPEN" | .author.login = "someone"' "$SHIM/search.json" >"$SHIM/issue-live-10.json"
out=$(qff_next_issue)
assert_contains "$(cat "$QFF_LOG_DIR/factory.log" 2>/dev/null)" "skip: martinciu/ccpulse#10 $EM author someone" "next: the filter runs on the live JSON"
reset_logs
printf '%s' 'garbage' >"$SHIM/issue-live-10.json"
out=$(qff_next_issue)
assert_contains "$(cat "$QFF_LOG_DIR/factory.log" 2>/dev/null)" "skip: martinciu/ccpulse#10 $EM issue unreadable" "next: an unreadable live answer -> skipped"
reset_logs
jq -c '.[0] | del(.state)' "$SHIM/search.json" >"$SHIM/issue-live-10.json"
out=$(qff_next_issue)
assert_contains "$(cat "$QFF_LOG_DIR/factory.log" 2>/dev/null)" "skip: martinciu/ccpulse#10 $EM issue unreadable" "next: a live answer without a state -> skipped"
rm -f "$SHIM/issue-live-10.json"
touch "$SHIM/issue-live.fail"
out=$(qff_next_issue 2>/dev/null); rc=$?
assert_eq "$rc:$out" "2:" "next: the live re-read failing -> rc 2, nothing returned"
rm -f "$SHIM/issue-live.fail"

# empty result / search failures.
printf '[]' >"$SHIM/search.json"
out=$(qff_next_issue); rc=$?
assert_eq "$rc:$out" "0:" "next: empty search result -> rc 0, empty stdout"
touch "$SHIM/search.fail"
out=$(qff_next_issue 2>/dev/null); rc=$?
assert_eq "$rc:$out" "2:" "next: gh search fails -> rc 2, empty stdout"
rm -f "$SHIM/search.fail"
printf '%s' 'garbage' >"$SHIM/search.json"
out=$(qff_next_issue 2>/dev/null); rc=$?
assert_eq "$rc:$out" "2:" "next: unparseable search output -> rc 2, empty stdout"
for bad in '' '{"message":"Bad credentials"}'; do
  printf '%s' "$bad" >"$SHIM/search.json"
  out=$(qff_next_issue 2>/dev/null); rc=$?
  assert_eq "$rc:$out" "2:" "next: search answer '${bad:-<empty>}' -> rc 2, empty stdout"
done

# --issue: bypass the search, not the filter.
new_world
CO_CCP=$(mk_repo "$T/next2" martinciu/ccpulse)
set_sesh ccpulse "$CO_CCP"
issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T00:00:00Z bug >"$SHIM/issue-view.json"   # no quick-fix label
set_comments 547 bob
out=$(qff_next_issue --issue martinciu/ccpulse#547); rc=$?
assert_eq "$rc:$out" "0:" "next: --issue with a foreign comment -> nothing (filter still runs)"
assert_contains "$(cat "$SHIM/gh.log")" "issue view 547 -R martinciu/ccpulse --json number,author,labels,createdAt" \
  "next: --issue reads the issue via 'gh issue view'"
assert_not_contains "$(cat "$SHIM/gh.log")" "search" "next: --issue never runs the search"
assert_contains "$(cat "$QFF_LOG_DIR/factory.log")" "skip: martinciu/ccpulse#547 $EM comment by bob" "next: --issue skip is logged"

set_comments 547 martinciu
out=$(qff_next_issue --issue martinciu/ccpulse#547); rc=$?
assert_eq "$rc:$out" "0:martinciu/ccpulse${TAB}547${TAB}$CO_CCP" \
  "next: --issue eligible -> printed (no quick-fix label / open-state requirement)"
jq -c '.state = "CLOSED"' "$SHIM/issue-view.json" >"$SHIM/issue-view.tmp" && mv "$SHIM/issue-view.tmp" "$SHIM/issue-view.json"
out=$(qff_next_issue --issue martinciu/ccpulse#547); rc=$?
assert_eq "$rc:$out" "0:martinciu/ccpulse${TAB}547${TAB}$CO_CCP" "next: --issue accepts a closed issue (no state check)"
assert_not_contains "$(cat "$SHIM/gh.log")" "createdAt,state" "next: --issue makes no second read"

touch "$SHIM/issue-view.fail"
out=$(qff_next_issue --issue martinciu/ccpulse#547 2>/dev/null); rc=$?
assert_eq "$rc:$out" "2:" "next: --issue, gh issue view fails -> rc 2"
rm -f "$SHIM/issue-view.fail"
out=$(qff_next_issue --issue nonsense 2>&1); rc=$?
assert_eq "$rc" "2" "next: --issue with a malformed argument -> rc 2"
assert_contains "$out" "--issue" "next: ... and says what it wanted"
out=$(qff_next_issue --issue 2>&1); rc=$?
assert_eq "$rc" "2" "next: --issue without a value -> rc 2"
out=$(qff_next_issue --bogus 2>&1); rc=$?
assert_eq "$rc" "2" "next: unknown option -> rc 2"

issue_obj martinciu/stranger 3 martinciu 2026-11-01T00:00:00Z >"$SHIM/issue-view.json"
rm -rf "$QFF_LOG_DIR"
out=$(qff_next_issue --issue martinciu/stranger#3); rc=$?
assert_eq "$rc:$out" "0:" "next: --issue in a repo without a checkout -> nothing"
assert_contains "$(cat "$QFF_LOG_DIR/factory.log")" "skip: martinciu/stranger#3 $EM no checkout" "next: --issue 'no checkout' is logged"

# ─── section: strict mode + call shapes ─────
# The functions run inside `x=$(…) || …` and under the caller's
# `set -euo pipefail`, where errexit is off or fatal respectively — so each
# failing check must be handled explicitly. The child script exercises both.
echo
echo "strict mode / call shapes"

cat >"$T/strict.sh" <<'CHILD'
set -euo pipefail
source "$1"
checkout=$2 json=$3
r=$(qff_classify "FACTORY: merge-ready PR #3")
echo "classify=$r"
r=$(qff_classify "")
echo "classify-none=$r"
if qff_may_merge gruppo; then echo "may=yes"; else echo "may=no"; fi
qff_may_merge ccpulse
echo "may-ccpulse=ok"
reason=$(qff_skip_reason martinciu/ccpulse 547 "$checkout" "$json") && rc=0 || rc=$?
echo "skip=$rc:$reason"
if c=$(qff_comment_reason martinciu/ccpulse 547); then echo "comment=clean"; else echo "comment=$c"; fi
if e=$(qff_edit_reason martinciu/ccpulse 547); then echo "edit=clean"; else echo "edit=$e"; fi
rc=0; line=$(qff_next_issue 2>/dev/null) || rc=$?
echo "next=$rc:$line"
rc=0; q=$(qff_quota_reason) || rc=$?
echo "quota=$rc:$q"
CHILD

new_world
CO=$(mk_repo "$T/strict" martinciu/ccpulse)
set_sesh ccpulse "$CO"
set_search "$(issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T00:00:00Z quick-fix)"
run_strict() { PATH="$SHIM:$ORIG_PATH" QFF_NO_MERGE="gruppo dotfiles" "$BASH" "$T/strict.sh" "$LIB" "$CO" "$1" 2>&1; }

out=$(run_strict "$J_OK")
assert_contains "$out" "classify=merge-ready 3" "strict: classify under set -euo pipefail"
assert_contains "$out" "classify-none=none" "strict: classify 'none' does not trip errexit"
assert_contains "$out" "may=no" "strict: may_merge rc 1 is catchable"
assert_contains "$out" "may-ccpulse=ok" "strict: may_merge rc 0 leaves the script alive"
assert_contains "$out" "skip=0:" "strict: skip_reason eligible via \$(…) && … || …"
assert_contains "$out" "comment=clean" "strict: comment_reason clean under 'if c=\$(…)'"
assert_contains "$out" "edit=clean" "strict: edit_reason clean under 'if e=\$(…)'"
assert_contains "$out" "next=0:martinciu/ccpulse${TAB}547${TAB}$CO" "strict: next_issue prints the eligible issue"
assert_eq "$(grep '^quota=' <<<"$out")" "quota=0:" "strict: quota_reason ok (rc 0, silent) under set -euo pipefail"

out=$(run_strict "$(issue_obj martinciu/ccpulse 547 someone 2026-11-01T00:00:00Z quick-fix)")
assert_contains "$out" "skip=1:author someone" "strict: skip_reason rc 1 + reason via \$(…) || …"

touch "$SHIM/comments.fail"
out=$(run_strict "$J_OK")
assert_contains "$out" "comment=comments unavailable" "strict: comment_reason failing gh -> reason, script survives"
assert_contains "$out" "skip=1:comments unavailable" "strict: a failing gh inside \$(…) || … still fails closed"
assert_contains "$out" "next=0:" "strict: next_issue with a failing check -> rc 0, nothing"
assert_not_contains "$out" "next=0:martinciu" "strict: ... and claims nothing"
rm -f "$SHIM/comments.fail"

touch "$SHIM/prs.fail"
out=$(run_strict "$J_OK")
assert_contains "$out" "skip=1:PR check failed" "strict: a failing gh pr list fails closed"
rm -f "$SHIM/prs.fail"

touch "$SHIM/graphql.fail"
out=$(run_strict "$J_OK")
assert_contains "$out" "skip=1:edit check failed" "strict: a failing gh api graphql fails closed"
assert_not_contains "$out" "next=0:martinciu" "strict: ... and next_issue claims nothing"
rm -f "$SHIM/graphql.fail"
set_graphql ".editor = $(actor mallory)"
out=$(run_strict "$J_OK")
assert_contains "$out" "skip=1:edited by mallory" "strict: an edit by someone else is a skip via \$(…) && … || …"
rm -f "$SHIM/graphql.json"

touch "$SHIM/search.fail"
out=$(run_strict "$J_OK")
assert_contains "$out" "next=2:" "strict: next_issue search failure -> rc 2, script survives"
rm -f "$SHIM/search.fail"

# ─── section: carried-over fixes ────────────
echo
echo "qff_may_merge / qff_comment_reason (case, empty login)"

new_world
( QFF_NO_MERGE="gruppo dotfiles"; qff_may_merge Martinciu/Dotfiles ); assert_eq "$?" "1" "may_merge: repo names are case-insensitive (Martinciu/Dotfiles -> rc 1)"
( QFF_NO_MERGE="gruppo dotfiles"; qff_may_merge GRUPPO ); assert_eq "$?" "1" "may_merge: GRUPPO -> rc 1"
( QFF_NO_MERGE="Gruppo"; qff_may_merge gruppo ); assert_eq "$?" "1" "may_merge: list words are compared case-insensitively too"
( QFF_NO_MERGE="gruppo dotfiles"; qff_may_merge CCPulse ); assert_eq "$?" "0" "may_merge: a mergeable repo stays mergeable in any case"
printf '%s' '[{"user":{"login":"martinciu"}},{"user":{"login":""}}]' >"$SHIM/comments.json"
out=$(qff_comment_reason martinciu/ccpulse 547); rc=$?
assert_eq "$rc:$out" "1:comment by unknown" "comments: an empty login is foreign ('comment by unknown'), never skipped"
printf '%s' '[{"user":{}}]' >"$SHIM/comments.json"
out=$(qff_comment_reason martinciu/ccpulse 547); rc=$?
assert_eq "$rc:$out" "1:comment by unknown" "comments: a user without a login -> 'comment by unknown'"
rm -f "$SHIM/comments.json"

# ─── helpers for the outcome sections ───────
SID=0b7c3f0e-8a1d-4f2e-9c3b-5d6e7f8a9b0c   # a session id as uuidgen | tr A-Z a-z prints it
NOTE_TITLE="quick-fix factory"

# assert_order <desc> <needle …> — each needle's first line in calls.log comes
# after the previous needle's.
assert_order() {
  local desc="$1" prev=0 needle ln
  shift
  for needle in "$@"; do
    ln=$(grep -n -F -- "$needle" "$SHIM/calls.log" 2>/dev/null | head -n1 | cut -d: -f1)
    if [ -z "$ln" ] || [ "$ln" -le "$prev" ]; then
      fail=$((fail+1))
      fail_msgs+=("FAIL  $desc"$'\n'"        '$needle' missing or out of order in:"$'\n'"$(cat "$SHIM/calls.log" 2>/dev/null)")
      echo "  FAIL  $desc"
      return
    fi
    prev=$ln
  done
  pass=$((pass+1)); echo "  PASS  $desc"
}
assert_true() {   # assert_true <desc> <command …>
  local desc="$1"; shift
  if "$@"; then pass=$((pass+1)); echo "  PASS  $desc"
  else fail=$((fail+1)); fail_msgs+=("FAIL  $desc"); echo "  FAIL  $desc"; fi
}
logf() { cat "$SHIM/$1" 2>/dev/null; }
flog() { cat "$QFF_LOG_DIR/factory.log" 2>/dev/null; }
clear_fixtures() {
  rm -f "${SHIM:?}"/*.fail "${SHIM:?}/bd-closed" "${SHIM:?}/bd-prefix" "${SHIM:?}"/issue-state-*.json \
    "${SHIM:?}/prs-merged.json" "${SHIM:?}"/pr-view*.json "${SHIM:?}/mergeable.queue" \
    "${SHIM:?}"/tmux-clients-* "${SHIM:?}/working.json" "${SHIM:?}"/comments*.json "${SHIM:?}/graphql.json" \
    "${SHIM:?}/pr-head" "${SHIM:?}/default-branch" "${SHIM:?}/workflows-count" \
    "${SHIM:?}"/merged-* "${SHIM:?}/pr-state.json" "${SHIM:?}/tmux-server" \
    "${SHIM:?}/pr-files.json" "${SHIM:?}/pr-changed-files" "${SHIM:?}/tmux-list-clients.queue" \
    "${SHIM:?}"/issue-live-*.json "${SHIM:?}/repo-name" "${SHIM:?}/gh.hook" \
    "${SHIM:?}/repo-name.rc" "${SHIM:?}/issue-state.rc" \
    "${SHIM:?}"/review-comments*.json "${SHIM:?}"/reviews*.json "${SHIM:?}/visibility" \
    "${SHIM:?}/ccpulse.json" "${SHIM:?}/ccpulse.out" "${SHIM:?}/ccpulse.sleep" "${SHIM:?}/ccpulse.fork" \
    "${SHIM:?}"/locked-* "${SHIM:?}"/*.noop "${SHIM:?}/rec-at-put.json" \
    "${SHIM:?}"/pr-lock-*.json "${SHIM:?}"/pr-created-* "${SHIM:?}"/lock-events-* "${SHIM:?}"/lock-stamp-* \
    "${SHIM:?}/pr-lookup.json" \
    "${SHIM:?}/tree.json" "${SHIM:?}/hold-rules"
}
# claimed_issue → the world's default live issue: open, a claimed quick-fix
# (what the gate re-reads); per-issue issue-state-<n>.json still wins.
claimed_issue() {
  printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"}]}' >"$SHIM/issue-state.json"
}

# ─── section: run records ───────────────────
echo
echo "qff_record_write / qff_record_get / qff_record_delete"

new_world
REC="$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json"
rget() { qff_record_get martinciu/ccpulse 547 "$1"; }
qff_record_write martinciu/ccpulse 547 checkout=/x/co project=ccpulse branch=547-fix worktree=/x/wt \
  session_id="$SID" pr= started=1764800000 outcome=running bead=ccpulse-547; rc=$?
assert_eq "$rc" "0" "record: write -> rc 0"
assert_eq "$(ls -A "$QFF_STATE_DIR/runs")" "martinciu__ccpulse__547.json" \
  "record: one file runs/<owner>__<repo>__<n>.json, no temp file left behind"
got=""
for k in repo n checkout project branch worktree session_id pr started outcome bead; do got+="$k=$(rget "$k");"; done
assert_eq "$got" "repo=martinciu/ccpulse;n=547;checkout=/x/co;project=ccpulse;branch=547-fix;worktree=/x/wt;session_id=$SID;pr=;started=1764800000;outcome=running;bead=ccpulse-547;" \
  "record: every field round-trips (repo and n come from the arguments)"
out=$(rget pr); rc=$?
assert_eq "$rc:$out" "0:" "record: an empty field -> rc 0, nothing printed"
out=$(rget nosuchkey); rc=$?
assert_eq "$rc:$out" "0:" "record: a field never written -> rc 0, nothing printed"
ino1=$(stat -f %i "$REC")
qff_record_write martinciu/ccpulse 547 pr=12 outcome=needs-you; rc=$?
assert_eq "$rc:$(rget pr):$(rget outcome):$(rget branch):$(rget bead)" "0:12:needs-you:547-fix:ccpulse-547" \
  "record: an update changes only the named fields"
ino2=$(stat -f %i "$REC")
assert_true "record: an update replaces the file (temp file + mv), never rewrites it in place" [ "$ino1" != "$ino2" ]
assert_eq "$(ls -A "$QFF_STATE_DIR/runs")" "martinciu__ccpulse__547.json" "record: ... and leaves no temp file"
weird='a "quoted" $(touch '"$T"'/pwned) `id` back\slash'
qff_record_write martinciu/ccpulse 547 worktree="$weird"
assert_eq "$(rget worktree)" "$weird" "record: values are stored literally (quotes, \$(…), backslashes)"
assert_true "record: ... and nothing in them runs" [ ! -e "$T/pwned" ]
assert_eq "$(jq -r '[.[] | type] | unique | join(",")' "$REC")" "string" "record: every value is a JSON string"
out=$(qff_record_get martinciu/ccpulse 999 branch); rc=$?
assert_eq "$rc:$out" "1:" "record: no record -> rc 1, nothing printed"
before=$(cat "$REC")
for bad in bogus=1 outcome=done repo=x/y n=1 noequals; do
  qff_record_write martinciu/ccpulse 547 pr=13 "$bad" 2>/dev/null; rc=$?
  assert_eq "$rc:$(cat "$REC")" "1:$before" "record: field '$bad' is refused and the record is untouched"
done
for id in "../etc 547" "martinciu/../x 547" "martinciu/ccpulse/x 547" "martinciu/ccpulse 5x" "martinciu/ccpulse -1"; do
  # shellcheck disable=SC2086
  qff_record_write $id outcome=running 2>/dev/null; rc=$?
  assert_eq "$rc" "1" "record: bad id '$id' -> rc 1"
done
assert_eq "$(ls -A "$QFF_STATE_DIR/runs")" "martinciu__ccpulse__547.json" "record: ... and bad ids write nothing"
printf 'not json' >"$QFF_STATE_DIR/runs/martinciu__ccpulse__548.json"
qff_record_write martinciu/ccpulse 548 outcome=running 2>/dev/null; rc=$?
assert_eq "$rc:$(cat "$QFF_STATE_DIR/runs/martinciu__ccpulse__548.json")" "1:not json" \
  "record: an unreadable record is never overwritten"
out=$(qff_record_get martinciu/ccpulse 548 outcome); rc=$?
assert_eq "$rc:$out" "1:" "record: an unreadable record reads as missing (rc 1)"
: >"$QFF_STATE_DIR/runs/martinciu__ccpulse__548.json"
qff_record_write martinciu/ccpulse 548 outcome=running 2>/dev/null; rc=$?
assert_eq "$rc:$(wc -c <"$QFF_STATE_DIR/runs/martinciu__ccpulse__548.json" | tr -d ' ')" "1:0" \
  "record: an empty record file is unreadable too (never overwritten)"
out=$(qff_record_get martinciu/ccpulse 548 outcome); rc=$?
assert_eq "$rc:$out" "1:" "record: ... and reads as missing"
# The waiting state: outcome retry + attempts / retry_at / infra.
qff_record_write martinciu/ccpulse 547 outcome=retry attempts=1 retry_at=100 infra=x; rc=$?
assert_eq "$rc:$(rget outcome)|$(rget attempts)|$(rget retry_at)|$(rget infra)" "0:retry|1|100|x" "record: outcome retry and its fields are stored"
assert_eq "$(jq -r '[.[] | type] | unique | join(",")' "$REC")" "string" "record: ... all as JSON strings"
qff_record_write martinciu/ccpulse 547 misses=2 owed=factory:needs-you; rc=$?
assert_eq "$rc|$(qff_record_get martinciu/ccpulse 547 misses)|$(qff_record_get martinciu/ccpulse 547 owed)" \
  "0|2|factory:needs-you" "record: misses and owed are accepted"
qff_record_write martinciu/ccpulse 547 owed= ; rc=$?
assert_eq "$rc|$(qff_record_get martinciu/ccpulse 547 owed)" "0|" "record: owed can be cleared"
err=$(qff_record_write martinciu/ccpulse 547 owed=factory:ready 2>&1); rc=$?
assert_eq "$rc|$err" "1|qff_record_write: bad owed: factory:ready" "record: an owed other than factory:needs-you is refused"
assert_eq "$(qff_record_get martinciu/ccpulse 547 owed)" "" "record: ... and nothing is written"

qff_record_delete martinciu/ccpulse 547; rc=$?
assert_true "record: delete -> rc 0, the file is gone" test "$rc" = 0 -a ! -e "$REC"
out=$(rget branch); rc=$?
assert_eq "$rc:$out" "1:" "record: ... and reads as missing"
qff_record_delete martinciu/ccpulse 547; assert_eq "$?" "0" "record: deleting a missing record is fine"
qff_record_delete ../etc 547; assert_eq "$?" "1" "record: delete with a bad id -> rc 1"

# ─── section: qff_retry_pending ─────────────
echo
echo "qff_retry_pending"

new_world
out=$(qff_retry_pending); rc=$?
assert_eq "$rc:$out" "0:" "pending: no runs dir -> rc 0, nothing"
qff_record_write martinciu/ccpulse 547 outcome=needs-you
out=$(qff_retry_pending); rc=$?
assert_eq "$rc:$out" "0:" "pending: nothing waiting -> rc 0, nothing"
qff_record_write martinciu/ccpulse 547 outcome=retry attempts=1 retry_at=100 infra=x
reset_logs
out=$(qff_retry_pending); rc=$?
assert_eq "$rc:$out" "0:"$'martinciu/ccpulse\t547\t100\t1' "pending: one waiting -> repo, n, retry_at, attempts (tab-separated)"
assert_eq "$(flog)" "" "pending: ... and nothing is logged"
qff_record_write martinciu/gruppo 9 outcome=retry attempts=2 retry_at=50
reset_logs
out=$(qff_retry_pending)
assert_eq "$out" $'martinciu/gruppo\t9\t50\t2' "pending: two waiting -> the earliest retry_at wins"
assert_contains "$(flog)" "retry: martinciu/ccpulse#547 also waiting $EM later" "pending: ... the other is logged"
qff_record_write martinciu/dotfiles 3 outcome=retry attempts=1 retry_at=1000
out=$(qff_retry_pending)
assert_eq "$out" $'martinciu/gruppo\t9\t50\t2' "pending: retry_at compares numerically (50 < 100 < 1000)"
qff_record_write martinciu/dotfiles 3 retry_at=soon
out=$(qff_retry_pending)
assert_eq "$out" $'martinciu/dotfiles\t3\tsoon\t1' "pending: a non-numeric retry_at sorts first and prints as is"
qff_record_write martinciu/dotfiles 3 retry_at=$'a\tb\nc' attempts=1
out=$(qff_retry_pending)
assert_eq "$out" $'martinciu/dotfiles\t3\ta b c\t1' "pending: control characters in a value become spaces"
printf 'not json' >"$QFF_STATE_DIR/runs/martinciu__ccpulse__548.json"
printf '[1]' >"$QFF_STATE_DIR/runs/martinciu__ccpulse__549.json"
printf '%s' '{"repo":"../x","n":"1","outcome":"retry","retry_at":"1"}' >"$QFF_STATE_DIR/runs/bad__a__1.json"
printf '%s' '{"repo":"martinciu/ccpulse","n":"x1","outcome":"retry","retry_at":"1"}' >"$QFF_STATE_DIR/runs/bad__b__1.json"
rm -f "$QFF_STATE_DIR/runs/martinciu__dotfiles__3.json"
out=$(qff_retry_pending); rc=$?
assert_eq "$rc:$out" "0:"$'martinciu/gruppo\t9\t50\t2' "pending: corrupt / odd records are skipped, never fail the call"
out=$(set -euo pipefail; x=$(qff_retry_pending) && printf '%s' "$x"); rc=$?
assert_eq "$rc:$out" "0:"$'martinciu/gruppo\t9\t50\t2' "pending: fine under set -euo pipefail"

# ─── section: qff_notify ────────────────────
echo
echo "qff_notify"

new_world
EVIL='x" & (do shell script "touch '"$T"'/pwned") & "'
out=$(qff_notify "$NOTE_TITLE" "$EVIL"); rc=$?
assert_eq "$rc:$out" "0:" "notify: rc 0, silent"
assert_eq "$(logf osascript.e)" $'on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv) sound name "Glass"\nend run' \
  "notify: the AppleScript program is constant — title and text are never inside it"
assert_eq "$(logf osascript.args)" "$NOTE_TITLE"$'\n'"$EVIL" "notify: title and text reach osascript only as argv items"
touch "$SHIM/osascript.fail"
out=$(qff_notify t x 2>&1); rc=$?
assert_eq "$rc:$out" "0:" "notify: osascript failing -> still rc 0, silent"
assert_contains "$(flog)" "notify failed" "notify: ... and the failure is logged"

# ─── section: qff_needs_you ─────────────────
echo
echo "qff_needs_you"

new_world
NCO=$(mk_repo "$T/ny" martinciu/ccpulse)
set_sesh ccpulse "$NCO"
ny() { qff_needs_you martinciu/ccpulse 547 "$@"; }
comment_line() { grep '^issue comment' "$SHIM/gh.log" 2>/dev/null; }

reset_logs
out=$(ny factory:needs-you "Smoke test not run: tui" "$NCO" 547-fix "$SID" 12); rc=$?
assert_eq "$rc:$out" "0:" "needs-you: rc 0, nothing on stdout"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --add-label factory:needs-you" \
  "needs-you: adds the factory:needs-you label"
assert_eq "$(grep -c '^issue comment' "$SHIM/gh.log")" "1" "needs-you: exactly one issue comment"
assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: Smoke test not run: tui $EM https://github.com/martinciu/ccpulse/pull/12" \
  "needs-you: comment '🏭 quickfix-factory: <reason> — <PR link>'"
assert_contains "$(logf s.log)" "argv: [ccpulse] [547-fix]" "needs-you: s <project> <branch> (project = the checkout's sesh name)"
assert_contains "$(logf s.log)" "S_NO_ATTACH=1" "needs-you: s runs with S_NO_ATTACH=1"
assert_contains "$(logf s.log)" "S_CLAUDE_CMD=claude --resume $SID" "needs-you: S_CLAUDE_CMD resumes the stopped session"
assert_eq "$(logf osascript.args)" "$NOTE_TITLE"$'\n'"martinciu/ccpulse#547: Smoke test not run: tui $EM tmux ccpulse/547-fix" \
  "needs-you: notification '<repo>#<n>: <reason> — tmux <project>/<branch>'"
assert_order "needs-you: label, then comment, then tmux, then notification" \
  "gh issue edit 547" "gh issue comment 547" "s ccpulse 547-fix" "osascript"

reset_logs
out=$(ny factory:ready "ready to merge" "$NCO" 547-fix "$SID" 12); rc=$?
assert_eq "$rc:$out" "0:" "ready: rc 0"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --add-label factory:ready" "ready: adds factory:ready"
assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: ready to merge $EM https://github.com/martinciu/ccpulse/pull/12" \
  "ready: one comment '🏭 quickfix-factory: <reason> — <PR link>', as needs-you"
assert_contains "$(logf s.log)" "argv: [ccpulse] [547-fix]" "ready: still opens the tmux resume"
assert_eq "$(logf osascript.args)" "$NOTE_TITLE"$'\n'"martinciu/ccpulse#547: ready to merge $EM tmux ccpulse/547-fix" "ready: notifies"

for p in - "" 12abc "12 3" "../12"; do
  reset_logs
  ny factory:needs-you "CI is red" "$NCO" 547-fix "$SID" "$p" >/dev/null
  assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: CI is red" \
    "needs-you: PR '$p' -> comment without a link"
done

reset_logs
ny factory:needs-you $'line one\nline two' "$NCO" 547-fix "$SID" - >/dev/null
assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: line one line two" \
  "needs-you: a multi-line reason becomes one line"

# The run's text can't flood the issue or notify anyone: 300 characters at
# most (… marks a cut), and every @ is followed by a zero-width space.
ZW=$(printf '\xe2\x80\x8b')
x300=$(printf 'x%.0s' {1..300})
reset_logs
ny factory:needs-you "${x300}yyyy" "$NCO" 547-fix "$SID" 12 >/dev/null
assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: ${x300}… $EM https://github.com/martinciu/ccpulse/pull/12" \
  "needs-you: a reason over 300 characters is cut to 300 + '…' (the PR link stays)"
reset_logs
ny factory:needs-you "$x300" "$NCO" 547-fix "$SID" - >/dev/null
assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: $x300" \
  "needs-you: exactly 300 characters -> kept whole, no '…'"
e300=$(printf 'é%.0s' {1..300})
reset_logs
ny factory:needs-you "${e300}é" "$NCO" 547-fix "$SID" - >/dev/null
assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: ${e300}…" \
  "needs-you: the cap counts characters, not bytes (301 × é -> 300 + '…')"
reset_logs
ny factory:needs-you "ping @martinciu and @acme/team, mail a@b.c" "$NCO" 547-fix "$SID" - >/dev/null
assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: ping @${ZW}martinciu and @${ZW}acme/team, mail a@${ZW}b.c" \
  "needs-you: every @ in the reason is defused with a zero-width space"
assert_not_contains "$(comment_line)" "@martinciu" "needs-you: ... so no @mention survives"
x299=$(printf 'x%.0s' {1..299})
reset_logs
ny factory:needs-you "${x299}@abc" "$NCO" 547-fix "$SID" - >/dev/null
assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: ${x299}@${ZW}…" \
  "needs-you: cut first, then defused (the zero-width space doesn't count)"

# Untrusted text never becomes code.
reset_logs
ny factory:needs-you "$EVIL" "$NCO" 547-fix "$SID" 12 >/dev/null
assert_not_contains "$(logf osascript.e)" "do shell script" "needs-you: the reason never reaches the AppleScript source (-e)"
assert_eq "$(sed -n 2p "$SHIM/osascript.args")" "martinciu/ccpulse#547: $EVIL $EM tmux ccpulse/547-fix" \
  "needs-you: ... it is passed as an argv item"
assert_true "needs-you: ... and nothing ran" [ ! -e "$T/pwned" ]

for bad in abc '$(touch x)' "$(printf '%s' "$SID" | tr a-f A-F)" "$SID; touch x" "${SID}0" "" -; do
  reset_logs
  ny factory:needs-you "r" "$NCO" 547-fix "$bad" 12 >/dev/null
  assert_eq "$(logf s.log)" "" "needs-you: session id '$bad' is not a UUID -> no tmux resume"
done
assert_eq "$(sed -n 2p "$SHIM/osascript.args")" "martinciu/ccpulse#547: r" "needs-you: no tmux -> the notification drops the tmux part"
assert_contains "$(flog)" "no tmux" "needs-you: ... and the log says why"

for b in - "" 999-other main --help "547-fix; x" "547-../x"; do
  reset_logs
  ny factory:needs-you "r" "$NCO" "$b" "$SID" 12 >/dev/null
  assert_eq "$(logf s.log)" "" "needs-you: branch '$b' -> no tmux resume"
done

reset_logs
ny factory:needs-you "r" "$T/elsewhere" 547-fix "$SID" 12 >/dev/null
assert_eq "$(logf s.log)" "" "needs-you: a checkout without a sesh entry -> no tmux resume"
assert_eq "$(sed -n 2p "$SHIM/osascript.args")" "martinciu/ccpulse#547: r" "needs-you: ... notification without the tmux part"

touch "$SHIM/s.fail"; reset_logs
out=$(ny factory:needs-you "r" "$NCO" 547-fix "$SID" 12 2>&1); rc=$?
assert_eq "$rc:$out" "0:" "needs-you: s failing -> still rc 0, silent"
assert_eq "$(sed -n 2p "$SHIM/osascript.args")" "martinciu/ccpulse#547: r" "needs-you: ... notification without the tmux part"
assert_contains "$(flog)" "tmux resume failed" "needs-you: ... and the failure is logged"
rm -f "$SHIM/s.fail"

touch "$SHIM/add-label.fail"; reset_logs
out=$(ny factory:needs-you "r" "$NCO" 547-fix "$SID" 12 2>&1); rc=$?
assert_eq "$rc:$out" "1:" "needs-you: the label can't be added -> rc 1"
assert_contains "$(logf gh.log)" "issue comment" "needs-you: ... the comment is still posted"
assert_contains "$(logf s.log)" "--resume $SID" "needs-you: ... the tmux resume still opens"
assert_contains "$(logf calls.log)" "osascript" "needs-you: ... and the owner is still notified"
rm -f "$SHIM/add-label.fail"

touch "$SHIM/comment.fail" "$SHIM/osascript.fail"; reset_logs
out=$(ny factory:needs-you "r" "$NCO" 547-fix "$SID" 12 2>&1); rc=$?
assert_eq "$rc:$out" "0:" "needs-you: comment and notification failing -> still rc 0"
rm -f "$SHIM/comment.fail" "$SHIM/osascript.fail"

for lbl in factory:working "" quick-fix; do
  reset_logs
  ny "$lbl" "r" "$NCO" 547-fix "$SID" 12 >/dev/null 2>&1; rc=$?
  assert_eq "$rc:$(logf gh.log)" "1:" "needs-you: label '$lbl' is refused before any gh call"
done
reset_logs
qff_needs_you martinciu 547 factory:needs-you "r" "$NCO" 547-fix "$SID" 12 >/dev/null 2>&1; rc=$?
assert_eq "$rc:$(logf gh.log)" "1:" "needs-you: a repo without an owner is refused"
qff_needs_you martinciu/ccpulse 5x factory:needs-you "r" "$NCO" 547-fix "$SID" 12 >/dev/null 2>&1; rc=$?
assert_eq "$rc:$(logf gh.log)" "1:" "needs-you: a non-numeric issue is refused"

# ─── section: qff_recover_orphans ───────────
echo
echo "qff_recover_orphans"

new_world
OCO=$(mk_repo "$T/orph" martinciu/ccpulse)
set_sesh ccpulse "$OCO"
orphan_547() {
  printf '%s' '[{"repository":{"nameWithOwner":"martinciu/ccpulse"},"number":547}]' >"$SHIM/working.json"
  printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"}]}' >"$SHIM/issue-state-547.json"
}
orphan_547
qff_record_write martinciu/ccpulse 547 checkout="$OCO" project=ccpulse branch=547-fix \
  session_id="$SID" pr=12 started=1764800000 outcome=running
reset_logs
out=$(qff_recover_orphans); rc=$?
assert_eq "$rc:$out" "0:" "orphans: rc 0, nothing on stdout"
log=$(logf gh.log)
assert_contains "$log" "search issues --owner martinciu --label factory:working" "orphans: searches the owner's factory:working issues"
assert_contains "$log" "issue view 547 -R martinciu/ccpulse --json state,labels" "orphans: confirms the label on the issue itself (the search index lags)"
assert_contains "$log" "issue edit 547 -R martinciu/ccpulse --add-label factory:needs-you" "orphans: labels the issue factory:needs-you"
assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: previous run interrupted $EM https://github.com/martinciu/ccpulse/pull/12" \
  "orphans: needs-you with reason 'previous run interrupted' (+ the record's PR)"
assert_contains "$(logf s.log)" "argv: [ccpulse] [547-fix]" "orphans: tmux resume on the record's branch"
assert_contains "$(logf s.log)" "S_CLAUDE_CMD=claude --resume $SID" "orphans: ... with the record's session id"
assert_contains "$log" "issue edit 547 -R martinciu/ccpulse --remove-label factory:working" "orphans: factory:working is removed"
assert_order "orphans: needs-you comes before factory:working is removed" \
  "--add-label factory:needs-you" "--remove-label factory:working"
assert_eq "$(qff_record_get martinciu/ccpulse 547 outcome)" "needs-you" \
  "orphans: the record's outcome becomes needs-you (the janitor can clean it up later)"

# Already reported (outcome needs-you / ready): only retry the label removal.
for oc in needs-you ready; do
  qff_record_write martinciu/ccpulse 547 outcome="$oc"
  reset_logs
  qff_recover_orphans >/dev/null
  log=$(logf gh.log)
  assert_contains "$log" "--add-label factory:$oc" "orphans: record already '$oc' -> its label is (re-)added"
  assert_not_contains "$log" "issue comment" "orphans: record already '$oc' -> no second comment"
  assert_eq "$(logf s.log)" "" "orphans: record already '$oc' -> no second tmux resume"
  assert_contains "$log" "--remove-label factory:working" "orphans: record already '$oc' -> factory:working removal retried"
done

qff_record_delete martinciu/ccpulse 547
reset_logs
qff_recover_orphans >/dev/null
assert_eq "$(qff_record_get martinciu/ccpulse 547 outcome):$(qff_record_get martinciu/ccpulse 547 checkout)" "needs-you:$OCO" \
  "orphans: no record -> one is written (checkout from sesh, outcome needs-you)"
assert_eq "$(comment_line)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: previous run interrupted" \
  "orphans: no record -> comment without a PR link"
assert_eq "$(logf s.log)" "" "orphans: no record -> no branch, no session -> no tmux resume"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "orphans: no record -> factory:working still removed"

qff_record_write martinciu/ccpulse 547 checkout="$OCO" branch=547-fix session_id="$SID" outcome=running
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"}]}' >"$SHIM/issue-state-547.json"
reset_logs
qff_recover_orphans >/dev/null; rc=$?
assert_eq "$rc" "0" "orphans: the issue no longer has factory:working (stale search) -> rc 0"
assert_not_contains "$(logf gh.log)" "issue edit" "orphans: ... and nothing is done to it"
assert_eq "$(qff_record_get martinciu/ccpulse 547 outcome)" "running" "orphans: ... record untouched"
printf '%s' '{"state":"CLOSED","labels":[{"name":"factory:working"}]}' >"$SHIM/issue-state-547.json"
reset_logs
qff_recover_orphans >/dev/null
assert_not_contains "$(logf gh.log)" "issue edit" "orphans: a closed issue -> left alone"
orphan_547
touch "$SHIM/issue-state.fail"; reset_logs
qff_recover_orphans >/dev/null; rc=$?
assert_eq "$rc" "0" "orphans: issue unreadable -> rc 0 (retried next pass)"
assert_not_contains "$(logf gh.log)" "issue edit" "orphans: ... and nothing is done to it"
assert_contains "$(flog)" "orphan martinciu/ccpulse#547" "orphans: ... and it is logged"
rm -f "$SHIM/issue-state.fail"

touch "$SHIM/add-label.fail"; reset_logs
qff_recover_orphans >/dev/null
assert_not_contains "$(logf gh.log)" "--remove-label" "orphans: needs-you label failed -> factory:working kept (retried next pass)"
assert_eq "$(grep -c '^issue comment' "$SHIM/gh.log")" "1" "orphans: ... the owner is still told, once"
assert_eq "$(qff_record_get martinciu/ccpulse 547 outcome)" "needs-you" "orphans: ... and the record is marked told (needs-you)"
reset_logs
qff_recover_orphans >/dev/null
assert_eq "$(grep -c '^issue comment' "$SHIM/gh.log")" "0" "orphans: label still failing next pass -> no second comment"
assert_not_contains "$(logf gh.log)" "--remove-label" "orphans: ... and factory:working still kept"
rm -f "$SHIM/add-label.fail"; reset_logs
qff_recover_orphans >/dev/null
assert_order "orphans: once the label works -> needs-you added, then factory:working removed" \
  "--add-label factory:needs-you" "--remove-label factory:working"
assert_eq "$(grep -c '^issue comment' "$SHIM/gh.log")" "0" "orphans: ... still without a second comment"

orphan_547
qff_record_write martinciu/ccpulse 547 outcome=running
touch "$SHIM/remove-label.fail"; reset_logs
qff_recover_orphans >/dev/null; rc=$?
assert_eq "$rc:$(qff_record_get martinciu/ccpulse 547 outcome)" "0:needs-you" "orphans: removal failing -> rc 0, record already needs-you"
assert_contains "$(flog)" "factory:working" "orphans: ... and the failed removal is logged"
rm -f "$SHIM/remove-label.fail"; reset_logs
qff_recover_orphans >/dev/null
assert_eq "$(grep -c '^issue comment' "$SHIM/gh.log")" "0" "orphans: the next pass retries only the removal (no second comment)"

# Already merged by the factory (the pass died after the merge, or couldn't
# remove factory:working): only factory:working comes off, no hand-off.
orphan_547
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"},{"name":"factory:merged"}]}' >"$SHIM/issue-state-547.json"
qff_record_write martinciu/ccpulse 547 checkout="$OCO" branch=547-fix session_id="$SID" pr=12 outcome=running
touch "$SHIM/remove-label.fail"; reset_logs
qff_recover_orphans >/dev/null; rc=$?
assert_eq "$rc:$(qff_record_get martinciu/ccpulse 547 outcome)" "0:running" "orphans: already factory:merged, removal failing -> rc 0, record kept"
assert_contains "$(flog)" "orphan martinciu/ccpulse#547: already merged $EM removing factory:working failed" "orphans: ... logged"
rm -f "$SHIM/remove-label.fail"; reset_logs
qff_recover_orphans >/dev/null; rc=$?
log=$(logf gh.log)
assert_eq "$rc" "0" "orphans: already factory:merged -> rc 0"
assert_contains "$log" "issue edit 547 -R martinciu/ccpulse --remove-label factory:working" "orphans: already factory:merged -> factory:working removed"
assert_not_contains "$log" "--add-label" "orphans: already factory:merged -> no hand-off label"
assert_not_contains "$log" "issue comment" "orphans: already factory:merged -> no comment"
assert_eq "$(logf s.log)" "" "orphans: already factory:merged -> no tmux resume"
qff_record_get martinciu/ccpulse 547 outcome >/dev/null 2>&1; assert_eq "$?" "1" "orphans: already factory:merged -> its run record is deleted"
assert_contains "$(flog)" "orphan martinciu/ccpulse#547: already merged $EM factory:working removed" "orphans: ... logged"

# A recorded retry (waiting on the clock): only factory:working comes off.
orphan_547
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"},{"name":"factory:retry"}]}' >"$SHIM/issue-state-547.json"
qff_record_write martinciu/ccpulse 547 checkout="$OCO" branch=547-fix session_id="$SID" outcome=retry attempts=1 retry_at=100
reset_logs
qff_recover_orphans >/dev/null; rc=$?
log=$(logf gh.log)
assert_eq "$rc" "0" "orphans: retry recorded -> rc 0"
assert_contains "$log" "issue edit 547 -R martinciu/ccpulse --remove-label factory:working" "orphans: retry recorded -> factory:working removed"
assert_not_contains "$log" "factory:needs-you" "orphans: retry recorded -> no needs-you"
assert_not_contains "$log" "--remove-label factory:retry" "orphans: retry recorded -> factory:retry kept"
assert_not_contains "$log" "issue comment" "orphans: retry recorded -> no comment"
assert_eq "$(logf s.log)" "" "orphans: retry recorded -> no tmux resume"
assert_eq "$(qff_record_get martinciu/ccpulse 547 outcome)" "retry" "orphans: retry recorded -> the record stays retry"
assert_contains "$(flog)" "orphan martinciu/ccpulse#547: retry recorded $EM factory:working removed" "orphans: ... logged"

# A recorded retry keeps its lock: only factory:working comes off.
clear_fixtures; rm -rf "${QFF_STATE_DIR:?}"; orphan_547
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"},{"name":"factory:retry"}]}' >"$SHIM/issue-state-547.json"
qff_record_write martinciu/ccpulse 547 checkout="$OCO" branch=547-fix session_id="$SID" outcome=retry attempts=1 retry_at=100 locked=1
echo true >"$SHIM/locked-547"; reset_logs
qff_recover_orphans >/dev/null
assert_contains "$(logf gh.log)" "--remove-label factory:working" "orphans: retry recorded + locked -> factory:working removed"
assert_not_contains "$(logf gh.log)" "/lock" "orphans: ... the waiting retry keeps its lock"
assert_eq "$(cat "$SHIM/locked-547")|$(qff_record_get martinciu/ccpulse 547 locked)" "true|1" "orphans: ... locked on GitHub and in the record"
qff_record_write martinciu/ccpulse 547 locked=; rm -f "$SHIM/locked-547"   # the next case predates the lock: its record has none

# Record says retry but the issue has no factory:retry: today's hand-off.
orphan_547
reset_logs
qff_recover_orphans >/dev/null
log=$(logf gh.log)
assert_contains "$log" "--add-label factory:needs-you" "orphans: retry record, no factory:retry label -> needs-you"
assert_contains "$(comment_line)" "previous run interrupted" "orphans: ... with today's comment"
assert_eq "$(qff_record_get martinciu/ccpulse 547 outcome)" "needs-you" "orphans: ... record becomes needs-you"

# A resume that died (record running) on an issue still labelled factory:retry.
orphan_547
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"},{"name":"factory:retry"}]}' >"$SHIM/issue-state-547.json"
qff_record_write martinciu/ccpulse 547 checkout="$OCO" branch=547-fix session_id="$SID" outcome=running
reset_logs
qff_recover_orphans >/dev/null
log=$(logf gh.log)
assert_contains "$log" "--add-label factory:needs-you" "orphans: running record + factory:retry -> today's hand-off"
assert_contains "$log" "issue edit 547 -R martinciu/ccpulse --remove-label factory:retry" "orphans: ... and factory:retry is removed too"
assert_eq "$(qff_record_get martinciu/ccpulse 547 outcome)" "needs-you" "orphans: ... record becomes needs-you"
orphan_547
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"},{"name":"factory:retry"}]}' >"$SHIM/issue-state-547.json"
qff_record_write martinciu/ccpulse 547 outcome=running
touch "$SHIM/remove-label.fail"; reset_logs
qff_recover_orphans >/dev/null; rc=$?
assert_eq "$rc" "0" "orphans: removing factory:retry failing -> still rc 0"
assert_contains "$(flog)" "factory:retry" "orphans: ... and it is logged"
rm -f "$SHIM/remove-label.fail"

touch "$SHIM/working.fail"; reset_logs
out=$(qff_recover_orphans); rc=$?
assert_eq "$rc:$out" "2:" "orphans: gh search fails -> rc 2"
assert_eq "$(grep -vc '^search issues' "$SHIM/gh.log")" "0" "orphans: ... and no other gh call"
rm -f "$SHIM/working.fail"
for bad in 'garbage' '{"message":"Bad credentials"}' ''; do
  printf '%s' "$bad" >"$SHIM/working.json"
  out=$(qff_recover_orphans); rc=$?
  assert_eq "$rc:$out" "2:" "orphans: search answer '${bad:-<empty>}' -> rc 2"
done
printf '[]' >"$SHIM/working.json"; reset_logs
out=$(qff_recover_orphans); rc=$?
assert_eq "$rc:$(grep -vc '^search issues' "$SHIM/gh.log")" "0:0" "orphans: none -> rc 0, nothing else asked"

# The factory's lock comes off with factory:working.
orphan_lock() {   # → a dead pass that had locked #547
  clear_fixtures; rm -rf "${QFF_STATE_DIR:?}"; orphan_547; echo true >"$SHIM/locked-547"
  qff_record_write martinciu/ccpulse 547 checkout="$OCO" project=ccpulse branch=547-fix \
    session_id="$SID" pr=12 started=1764800000 outcome=running locked=1
  reset_logs
}
ODEL="api repos/martinciu/ccpulse/issues/547/lock -X DELETE"

orphan_lock; qff_recover_orphans >/dev/null
assert_eq "$(cat "$SHIM/locked-547")" "false" "orphans: a dead pass's lock is removed"
assert_order "orphans: told first, then unlocked, then factory:working off" \
  "--add-label factory:needs-you" "$ODEL" "--remove-label factory:working"
assert_eq "$(qff_record_get martinciu/ccpulse 547 locked)" "" "orphans: ... locked is cleared in the record"

orphan_lock; touch "$SHIM/unlock.fail"; qff_recover_orphans >/dev/null
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "orphans: the unlock fails -> factory:working stays"
assert_contains "$(flog)" "orphan martinciu/ccpulse#547: unlock failed — factory:working kept, retried next pass" "orphans: ... logged"
rm -f "$SHIM/unlock.fail"; reset_logs; qff_recover_orphans >/dev/null
assert_eq "$(comment_line)" "" "orphans: the retry doesn't tell the owner twice"
assert_eq "$(cat "$SHIM/locked-547")" "false" "orphans: ... it unlocks"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "orphans: ... and factory:working comes off"

# The pass died after writing locked=1, before the lock landed.
orphan_lock; echo false >"$SHIM/locked-547"; qff_recover_orphans >/dev/null
assert_contains "$(logf gh.log)" "--remove-label factory:working" "orphans: locked=1 on an issue that was never locked -> handed off all the same"
assert_eq "$(qff_record_get martinciu/ccpulse 547 locked)" "" "orphans: ... locked cleared"

# A lock that isn't the factory's.
orphan_lock; qff_record_write martinciu/ccpulse 547 locked=; reset_logs; qff_recover_orphans >/dev/null
assert_not_contains "$(logf gh.log)" "/lock" "orphans: a record without locked=1 -> the issue's lock is left alone"
assert_eq "$(cat "$SHIM/locked-547")" "true" "orphans: ... it stays locked"
clear_fixtures; rm -rf "${QFF_STATE_DIR:?}"; orphan_547; echo true >"$SHIM/locked-547"; reset_logs
qff_recover_orphans >/dev/null
assert_not_contains "$(logf gh.log)" "/lock" "orphans: no record at all -> the lock is left alone"

# Already merged: unlock, then the label and the record go.
orphan_lock
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"},{"name":"factory:merged"}]}' >"$SHIM/issue-state-547.json"
qff_recover_orphans >/dev/null
assert_order "orphans: already merged -> unlocked before factory:working is removed" "$ODEL" "--remove-label factory:working"
assert_eq "$(cat "$SHIM/locked-547")" "false" "orphans: ... unlocked"
orphan_lock; touch "$SHIM/unlock.fail"
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"},{"name":"factory:merged"}]}' >"$SHIM/issue-state-547.json"
qff_recover_orphans >/dev/null
assert_contains "$(flog)" "orphan martinciu/ccpulse#547: already merged — unlock failed" "orphans: already merged + a failed unlock -> logged"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "orphans: ... the label comes off anyway"

# ─── section: qff_merge_gate ────────────────
echo
echo "qff_merge_gate"

new_world
echo true >"$SHIM/locked"   # the pass locked the issue before the run; clear_fixtures keeps this
claimed_issue
pr_locked_in_time 12        # ... and the watcher locked the run's PR in time (clear_fixtures drops this: seed it again)
QFF_MERGEABLE_WAIT=0
GW=$(mk_repo "$T/gate" martinciu/ccpulse)     # stands in for the run's worktree
git -C "$GW" switch -q -c 547-fix
git -C "$GW" -c user.name=t -c user.email=t@t commit -q --allow-empty -m fix
GSHA=$(git -C "$GW" rev-parse HEAD)
NOW=$(date +%s)
STARTED=$((NOW - 60))
iso() { jq -nr --argjson e "$1" '$e | todate'; }
# set_pr [jq-filter] → the PR as `gh pr view` shows it: open, same-repo, by the
# owner, into main (the repo's default), created now, mergeable, head = the
# worktree's HEAD. The filter says what differs.
set_pr() {
  jq -nc --arg sha "$GSHA" --arg c "$(iso "$NOW")" \
    '{state:"OPEN", isDraft:false, headRefOid:$sha, headRefName:"547-fix", baseRefName:"main", isCrossRepository:false,
      author:{login:"martinciu", is_bot:false}, createdAt:$c, mergeable:"MERGEABLE"} | '"${1:-.}" \
    >"$SHIM/pr-view.json"
}
# set_checks <rc> <stdout> [stderr] → what `gh pr checks` answers; no_checks →
# the real tool's answer when no check is registered.
set_checks() { printf '%s' "$1" >"$SHIM/checks.rc"; printf '%s' "$2" >"$SHIM/checks.out"; printf '%s' "${3-}" >"$SHIM/checks.err"; }
no_checks() { rm -f "$SHIM/checks.rc" "$SHIM/checks.out" "$SHIM/checks.err"; }
GREEN='[{"bucket":"pass"},{"bucket":"skipping"},{"bucket":"pass"}]'
gate() { qff_merge_gate "${GREPO:-martinciu/ccpulse}" 547 12 "${GWT:-$GW}" 547-fix "$STARTED" "${1-}"; }
# The CLI's call shape: a merge only ever follows a passing gate, and merges
# exactly the head the gate verified (its stdout).
gate_then_merge() {
  local r
  if ! r=$(gate "${1-}"); then echo "blocked: $r"; return 1; fi
  qff_merge "${GREPO:-martinciu/ccpulse}" 547 12 "$GW" 547-fix ccpulse-547 "$r" >/dev/null
  echo merged
}
# gate_case <jq-filter> <reason> <desc> — through the call shape: blocked with
# <reason>, no merge, and nothing asked of gh after the PR read.
gate_case() {
  set_pr "$1"; reset_logs
  out=$(gate_then_merge "no CI configured"); rc=$?
  assert_eq "$rc:$out" "1:blocked: $2" "gate: $3 -> '$2'"
  assert_not_contains "$(logf gh.log)" "pr merge" "gate: $3 -> no pr merge"
  assert_not_contains "$(logf gh.log)" "pr checks" "gate: $3 -> decided before the checks are read"
}

set_pr; set_checks 0 "$GREEN"; reset_logs
out=$(gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: all green -> pass (rc 0 + the verified head oid)"
log=$(logf gh.log)
assert_contains "$log" "pr view 12 -R martinciu/ccpulse --json state,isDraft,headRefOid,headRefName,baseRefName,isCrossRepository,author,createdAt,mergeable" \
  "gate: one 'gh pr view' with every field the PR checks need"
assert_contains "$log" "api repos/martinciu/ccpulse/pulls/12/files --paginate" "gate: the PR's files from REST, every page"
assert_contains "$log" "api repos/martinciu/ccpulse/pulls/12 --jq .changed_files" "gate: ... checked against the PR's changed_files"
assert_contains "$log" "repo view martinciu/ccpulse --json defaultBranchRef --jq .defaultBranchRef.name" \
  "gate: the repo's default branch from 'gh repo view'"
assert_eq "$(grep -c '^pr view' "$SHIM/gh.log")" "1" "gate: ... and only one PR read while mergeable is known"
assert_contains "$log" "pr checks 12 -R martinciu/ccpulse --json bucket" "gate: checks via 'gh pr checks <pr> -R <repo> --json bucket'"
assert_contains "$log" "api repos/martinciu/ccpulse/issues/547/comments --paginate" "gate: re-reads the issue's comments"
assert_contains "$log" "api graphql" "gate: re-reads the issue's edit history"
assert_not_contains "$log" "pr merge" "gate: never merges by itself"

reset_logs
out=$(GREPO=martinciu/gruppo QFF_NO_MERGE="gruppo dotfiles" gate_then_merge); rc=$?
assert_eq "$rc:$out" "1:blocked: no-merge repo" "gate: no-merge repo (martinciu/gruppo) -> 'no-merge repo'"
assert_eq "$(logf gh.log)" "" "gate: no-merge repo -> decided before any gh call (no pr merge)"
out=$(GREPO=Martinciu/Dotfiles QFF_NO_MERGE="gruppo dotfiles" gate); rc=$?
assert_eq "$rc:$out" "1:no-merge repo" "gate: the no-merge list ignores case"

# The gate re-reads the issue itself, first: still open, still a claimed
# quick-fix, not handed to the owner in the meantime.
set_pr; set_checks 0 "$GREEN"; reset_logs
gate >/dev/null
assert_order "gate: reads the issue ('gh issue view <n> -R <repo> --json state,labels') before the PR" \
  "gh issue view 547 -R martinciu/ccpulse --json state,labels" "gh pr view 12"
L_QW='{"name":"quick-fix"},{"name":"factory:working"}'
issue_case() {   # issue_case <issue-view answer> <reason> <desc>
  printf '%s' "$1" >"$SHIM/issue-state-547.json"
  set_pr; set_checks 0 "$GREEN"; reset_logs
  out=$(gate_then_merge "no CI configured"); rc=$?
  assert_eq "$rc:$out" "1:blocked: $2" "gate: $3 -> '$2'"
  assert_not_contains "$(logf gh.log)" "pr merge" "gate: $3 -> no pr merge"
  assert_not_contains "$(logf gh.log)" "pr view" "gate: $3 -> decided before the PR is read"
  rm -f "$SHIM/issue-state-547.json"
}
issue_case "{\"state\":\"CLOSED\",\"labels\":[$L_QW]}" "issue CLOSED" "the issue was closed meanwhile"
issue_case '{"state":"OPEN","labels":[{"name":"factory:working"}]}' "issue not quick-fix" "quick-fix removed"
issue_case '{"state":"OPEN","labels":[{"name":"quick-fix"}]}' "issue not claimed" "factory:working removed"
issue_case "{\"state\":\"OPEN\",\"labels\":[$L_QW,{\"name\":\"factory:needs-you\"}]}" \
  "issue labelled factory:needs-you" "the issue was handed to the owner"
issue_case "{\"state\":\"OPEN\",\"labels\":[$L_QW,{\"name\":\"factory:ready\"}]}" \
  "issue labelled factory:ready" "the issue was marked ready"
issue_case "{\"state\":\"OPEN\",\"labels\":[$L_QW,{\"name\":\"factory:merged\"}]}" \
  "issue labelled factory:merged" "the issue was already merged by the factory"
issue_case '{"state":"OPEN"}' "issue unavailable" "an answer without labels"
issue_case "{\"labels\":[$L_QW]}" "issue unavailable" "an answer without a state"
issue_case 'not json' "issue unavailable" "a garbage answer"
touch "$SHIM/issue-state.fail"
issue_case "{}" "issue unavailable" "gh issue view failing"
rm -f "$SHIM/issue-state.fail"
echo 1 >"$SHIM/issue-state.rc"
issue_case "{\"state\":\"OPEN\",\"labels\":[$L_QW]}" "issue unavailable" "gh issue view answering, then exiting 1"
rm -f "$SHIM/issue-state.rc"

# The PR must belong to this run (the model's PR number is untrusted).
gate_case '.headRefName = "999-other"' "PR head 999-other" "a green PR whose head is another branch (an unrelated PR)"
gate_case '.headRefName = "547-fix-2"' "PR head 547-fix-2" "head must equal the run's branch exactly"
gate_case '.isCrossRepository = true' "PR from fork" "a PR from a fork"
gate_case '.isCrossRepository = null' "PR from fork" "unknown cross-repo state"
gate_case '.author.login = "mallory"' "PR author mallory" "a PR by someone else"
gate_case ".createdAt = \"$(iso $((STARTED - 301)))\"" "PR predates run" "a PR created before the run (beyond the 300 s slack)"
gate_case '.createdAt = "2020-01-01T00:00:00Z"' "PR predates run" "an old PR"
gate_case '.headRefName = "x" | .isCrossRepository = true | .author.login = "m" | .createdAt = "2020-01-01T00:00:00Z" | .state = "CLOSED"' \
  "PR head x" "every identity failure at once (head is checked first)"
gate_case '.isCrossRepository = true | .author.login = "m" | .createdAt = "2020-01-01T00:00:00Z"' "PR from fork" "fork before author"
gate_case '.author.login = "m" | .createdAt = "2020-01-01T00:00:00Z" | .state = "CLOSED"' "PR author m" "author before age"
gate_case '.createdAt = "2020-01-01T00:00:00Z" | .state = "CLOSED"' "PR predates run" "identity before state"

# The PR must merge into the repo's default branch.
gate_case '.baseRefName = "release"' "base release" "a PR into another branch than the default"
gate_case '.baseRefName = null' "base unknown" "a PR without a base"
gate_case '.createdAt = "2020-01-01T00:00:00Z" | .baseRefName = "release"' "PR predates run" "identity before base"
gate_case '.baseRefName = "release" | .state = "CLOSED"' "base release" "base before state"
printf 'trunk\n' >"$SHIM/default-branch"
gate_case '.' "base main" "the repo's default is trunk, the PR goes into main"
set_pr '.baseRefName = "trunk"'; reset_logs
out=$(gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: a PR into the default (trunk) -> pass"
# The run writes the code CI runs; it must not touch CI config: no path under
# .github/ (or .github itself), by new name or old — renames and deletions count.
rm -f "$SHIM/default-branch"
pf() {   # pf <filename> [<previous_filename>] [<status>] → one REST file entry
  jq -nc --arg f "$1" --arg p "${2-}" --arg s "${3:-modified}" \
    '{filename:$f, previous_filename:(if $p == "" then null else $p end), status:$s}'
}
# files_case <pages> <reason> <desc> [set_pr filter] — through the call shape.
files_case() {
  set_pr "${4:-.}"; printf '%s' "$1" >"$SHIM/pr-files.json"; reset_logs
  out=$(gate_then_merge "no CI configured"); rc=$?
  assert_eq "$rc:$out" "1:blocked: $2" "gate: $3 -> '$2'"
  assert_not_contains "$(logf gh.log)" "pr merge" "gate: $3 -> no pr merge"
  assert_not_contains "$(logf gh.log)" "pr checks" "gate: $3 -> decided before the checks are read"
}
files_case "[$(pf src/ci.yml .github/workflows/ci.yml renamed)]" "ci config changed: .github/workflows/ci.yml" \
  "a rename whose OLD path is .github/workflows/ci.yml"
files_case "[$(pf .github/workflows/ci.yml "" removed)]" "ci config changed: .github/workflows/ci.yml" "a deleted workflow"
files_case "[$(pf .github/workflows/new.yaml "" added)]" "ci config changed: .github/workflows/new.yaml" "an added workflow"
files_case "[$(pf cmd/main.go),$(pf .github/actions/x/action.yml)]" "ci config changed: .github/actions/x/action.yml" \
  "a modified composite action"
files_case "[$(pf .github/CODEOWNERS "" added)]" "ci config changed: .github/CODEOWNERS" "CODEOWNERS"
files_case "[$(pf .github "" added)]" "ci config changed: .github" "a file named .github"
files_case "[$(pf .github/x.yml .github/y.yml copied)]" "ci config changed: .github/x.yml" "a copy inside .github"
files_case "[$(pf a.go)][$(pf b.go),$(pf .github/dependabot.yml)]" "ci config changed: .github/dependabot.yml" \
  "on the second page"
files_case "[$(pf $'.github/a\nb')]" "ci config changed: .github/a?b" "a path with a line break (shown defused)"
files_case "[$(pf .github/workflows/ci.yml)]" "base release" "base before ci config" '.baseRefName = "release"'
files_case "[$(pf .github/workflows/ci.yml)]" "ci config changed: .github/workflows/ci.yml" "ci config before state" '.state = "CLOSED"'
printf '2' >"$SHIM/pr-changed-files"
files_case "[$(pf a.go)]" "ci config check failed" "changed_files 2 but one entry read (an incomplete list)"
printf '0' >"$SHIM/pr-changed-files"
files_case "[$(pf a.go)]" "ci config check failed" "changed_files 0 but one entry read"
printf 'abc' >"$SHIM/pr-changed-files"
files_case "[$(pf a.go)]" "ci config check failed" "changed_files not a number"
rm -f "$SHIM/pr-changed-files"
touch "$SHIM/pr-changed.fail"
files_case "[$(pf a.go)]" "ci config check failed" "changed_files unreadable"
rm -f "$SHIM/pr-changed.fail"
touch "$SHIM/pr-files.fail"
files_case "[$(pf a.go)]" "ci config check failed" "the files API fails"
rm -f "$SHIM/pr-files.fail"
for bad in '' 'garbage' '{"message":"Not Found"}' "[$(pf a.go)]{}" '[1]' '[{"previous_filename":null}]' \
           '[{"filename":"a.go","previous_filename":7}]'; do
  printf '1' >"$SHIM/pr-changed-files"
  files_case "$bad" "ci config check failed" "files answer '${bad:-<empty>}'"
done
rm -f "$SHIM/pr-changed-files"
printf '%s' "[$(pf docs/.github-notes.md),$(pf .githubx/a.yml),$(pf src/.github/workflows/x.yml),$(pf .github-ci.yml),$(pf b.go .github-old.go renamed)]" \
  >"$SHIM/pr-files.json"
set_pr; reset_logs
out=$(gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: .github look-alikes (docs/.github-notes.md, .githubx/, src/.github/, .github-ci.yml) -> pass"
printf '%s' "[$(pf a.go)][$(pf b.go)][]" >"$SHIM/pr-files.json"
out=$(gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: several pages, changed_files = every entry -> pass"
rm -f "$SHIM/pr-files.json"
set_pr

for bad in '' 'null' $'main\nx' 'ma in'; do
  printf '%s' "$bad" >"$SHIM/default-branch"
  set_pr; reset_logs
  out=$(gate_then_merge "no CI configured"); rc=$?
  assert_eq "$rc:$out" "1:blocked: base unavailable" "gate: default branch answer '${bad:-<empty>}' -> 'base unavailable'"
  assert_not_contains "$(logf gh.log)" "pr merge" "gate: ... ('${bad:-<empty>}') -> no pr merge"
done
rm -f "$SHIM/default-branch"
touch "$SHIM/repo-view.fail"; set_pr; reset_logs
out=$(gate_then_merge "no CI configured"); rc=$?
assert_eq "$rc:$out" "1:blocked: base unavailable" "gate: gh repo view fails -> 'base unavailable'"
assert_not_contains "$(logf gh.log)" "pr merge" "gate: gh repo view fails -> no pr merge"
assert_not_contains "$(logf gh.log)" "pr checks" "gate: ... decided before the checks are read"
rm -f "$SHIM/repo-view.fail"
set_pr ".createdAt = \"$(iso $((STARTED - 299)))\""; reset_logs
out=$(gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: created within the 300 s clock-skew slack -> pass"

gate_case '.state = "MERGED"' "PR not open" "a merged PR"
gate_case '.state = "CLOSED"' "PR not open" "a closed PR"
gate_case '.isDraft = true' "draft" "a draft"
gate_case '.isDraft = null' "draft" "unknown draft state"
gate_case '.state = "CLOSED" | .isDraft = true' "PR not open" "not-open before draft"
gate_case '.headRefOid = "0000000000000000000000000000000000000000"' "head moved" "the PR head is not the worktree's HEAD"
gate_case '.isDraft = true | .headRefOid = "0000000000000000000000000000000000000000"' "draft" "draft before head"
set_pr; reset_logs
out=$(GWT="$T/notarepo" gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "1:head moved" "gate: the worktree's HEAD can't be read -> 'head moved'"
for shape in '.headRefOid = null' '.headRefOid = "'"${GSHA^^}"'"' '.headRefOid = "'"${GSHA:0:39}"'"' '.headRefOid = "'"$GSHA$GSHA"'"'; do
  set_pr "$shape"
  out=$(gate "no CI configured"); rc=$?
  assert_eq "$rc:$out" "1:PR unavailable" "gate: a head oid that isn't 40 lowercase hex ($shape) -> 'PR unavailable'"
done
set_pr

set_pr
for c in \
  "1|[{\"bucket\":\"pass\"},{\"bucket\":\"fail\"}]||checks fail|a failing check (rc 1 + JSON, like gh)" \
  "0|[{\"bucket\":\"pass\"},{\"bucket\":\"cancel\"}]||checks cancel|a cancelled check" \
  "8|[{\"bucket\":\"pass\"},{\"bucket\":\"pending\"}]||checks pending|pending (rc 8 + JSON)" \
  "0|[{\"bucket\":\"pending\"}]||checks pending|pending (rc 0 + JSON)" \
  "8|||checks pending|pending (rc 8, nothing on stdout)" \
  "1||HTTP 502: Bad Gateway|checks unavailable|gh pr checks errors" \
  "0|not json||checks unavailable|unparseable answer" \
  "0|{\"bucket\":\"pass\"}||checks unavailable|an answer that is not a list" \
  "0|[1]||checks unavailable|a list of non-objects" \
  "4|$GREEN||checks unavailable|all green but an odd exit code" \
  "0|[{\"name\":\"ci\"}]||checks unknown|a check without a bucket"; do
  IFS='|' read -r crc cout cerr want desc <<<"$c"
  set_checks "$crc" "$cout" "$cerr"; reset_logs
  out=$(gate_then_merge "no CI configured"); rc=$?
  assert_eq "$rc:$out" "1:blocked: $want" "gate: $desc -> '$want'"
  assert_not_contains "$(logf gh.log)" "pr merge" "gate: $desc -> no pr merge"
done

set_checks 0 '[]'
out=$(gate ""); rc=$?
assert_eq "$rc:$out" "1:checks none" "gate: an empty check list and a silent result -> 'checks none'"
out=$(gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: an empty check list + 'no CI configured' -> pass"
no_checks
out=$(gate $'## Autopilot finished\n- CI: no CI configured\nFACTORY: merge-ready PR #12'); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: no checks + 'no CI configured' in the result -> pass"
out=$(gate "CI: no CI for this PR"); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: no checks + 'no CI for this PR' -> pass"
out=$(gate ""); rc=$?
assert_eq "$rc:$out" "1:checks none" "gate: no checks, result silent -> 'checks none'"
out=$(gate "all good, CI green"); rc=$?
assert_eq "$rc:$out" "1:checks none" "gate: no checks, result claims green -> 'checks none'"
mkdir -p "$GW/.github/workflows"
printf 'on: pull_request\n' >"$GW/.github/workflows/ci.yml"
out=$(gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "1:checks none" "gate: no checks + 'no CI configured' but .github/workflows/ci.yml exists -> 'checks none'"
mv "$GW/.github/workflows/ci.yml" "$GW/.github/workflows/ci.yaml"
out=$(gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "1:checks none" "gate: ... also for a .yaml workflow"
mv "$GW/.github/workflows/ci.yaml" "$GW/.github/workflows/notes.txt"
out=$(gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: a non-workflow file under .github/workflows doesn't count"
rm -rf "${GW:?}/.github"
assert_contains "$(logf gh.log)" "api repos/martinciu/ccpulse/actions/workflows --jq .total_count" \
  "gate: no checks -> asks the API how many workflows the repo has"
# The run's text can only refuse: the repo must have no workflow on GitHub.
for c in "9|checks none|the repo has 9 workflows" "1|checks none|the repo has 1 workflow" \
         "00|checks none|a count that isn't exactly 0" \
         "|checks unavailable|an empty count" "null|checks unavailable|a null count" \
         "abc|checks unavailable|a non-numeric count" "-1|checks unavailable|a negative count" \
         "0 0|checks unavailable|two counts"; do
  IFS='|' read -r cnt want desc <<<"$c"
  printf '%s' "$cnt" >"$SHIM/workflows-count"; reset_logs
  out=$(gate_then_merge "no CI configured"); rc=$?
  assert_eq "$rc:$out" "1:blocked: $want" "gate: no checks + 'no CI configured', $desc -> '$want'"
  assert_not_contains "$(logf gh.log)" "pr merge" "gate: ... ($desc) -> no pr merge"
done
printf '9' >"$SHIM/workflows-count"
set_checks 0 '[]'
out=$(gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "1:checks none" "gate: an empty check list + 'no CI configured', 9 workflows -> 'checks none'"
no_checks
rm -f "$SHIM/workflows-count"
touch "$SHIM/workflows.fail"; reset_logs
out=$(gate_then_merge "no CI configured"); rc=$?
assert_eq "$rc:$out" "1:blocked: checks unavailable" "gate: no checks, the workflows API fails -> 'checks unavailable'"
assert_not_contains "$(logf gh.log)" "pr merge" "gate: ... -> no pr merge"
rm -f "$SHIM/workflows.fail"
printf '0' >"$SHIM/workflows-count"
out=$(gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: no checks, 0 workflows, no workflow file, 'no CI configured' -> pass"
out=$(gate "CI passed"); rc=$?
assert_eq "$rc:$out" "1:checks none" "gate: no checks, 0 workflows, but the run doesn't say 'no CI configured' -> 'checks none'"
rm -f "$SHIM/workflows-count"
# A workflow committed at the PR's head but missing from the working tree still counts.
GWW=$(mk_repo "$T/gatewf" martinciu/ccpulse)
git -C "$GWW" switch -q -c 547-fix
mkdir -p "$GWW/.github/workflows"; printf 'on: pull_request\n' >"$GWW/.github/workflows/ci.yml"
git -C "$GWW" add .github
git -C "$GWW" -c user.name=t -c user.email=t@t commit -q -m ci
rm -rf "${GWW:?}/.github"
GSHA_SAVE=$GSHA; GSHA=$(git -C "$GWW" rev-parse HEAD); set_pr
out=$(GWT="$GWW" gate "no CI configured"); rc=$?
assert_eq "$rc:$out" "1:checks none" "gate: a workflow committed at the PR head (deleted from the working tree) -> 'checks none'"
GSHA=$GSHA_SAVE; set_pr

set_checks 0 "$GREEN"
gate_mergeable() { set_pr ".mergeable = \"$1\""; reset_logs; out=$(gate_then_merge); rc=$?; }
gate_mergeable CONFLICTING
assert_eq "$rc:$out" "1:blocked: mergeable CONFLICTING" "gate: not mergeable -> 'mergeable CONFLICTING'"
assert_not_contains "$(logf gh.log)" "pr merge" "gate: not mergeable -> no pr merge"
set_pr '.mergeable = null'; out=$(gate); rc=$?
assert_eq "$rc:$out" "1:mergeable unknown" "gate: mergeable missing -> fails"
set_pr '.mergeable = "UNKNOWN"'; printf 'UNKNOWN\nMERGEABLE\n' >"$SHIM/mergeable.queue"; reset_logs
out=$(gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: mergeable UNKNOWN, then MERGEABLE on a re-query -> pass"
assert_eq "$(grep -c -- '--json mergeable$' "$SHIM/gh.log")" "2" "gate: ... re-queried until known"
printf 'UNKNOWN\nUNKNOWN\nUNKNOWN\nUNKNOWN\nUNKNOWN\n' >"$SHIM/mergeable.queue"; reset_logs
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:mergeable UNKNOWN" "gate: mergeable stays UNKNOWN -> 'mergeable UNKNOWN'"
assert_eq "$(grep -c -- '--json mergeable$' "$SHIM/gh.log")" "3" "gate: ... after exactly 3 re-queries"
printf 'CONFLICTING\n' >"$SHIM/mergeable.queue"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:mergeable CONFLICTING" "gate: UNKNOWN that resolves to CONFLICTING -> fails"
rm -f "$SHIM/mergeable.queue"
set_pr '.mergeable = "CONFLICTING"'; set_checks 1 '[{"bucket":"fail"}]'
out=$(gate); assert_eq "$out" "checks fail" "gate: checks before mergeable"
set_pr; set_checks 0 "$GREEN"

# The issue must still be locked (the pass locked it before the run): the lock
# is confirmed right before the thread is read again.
echo false >"$SHIM/locked-547"; out=$(gate); rc=$?
assert_eq "$rc:$out" "1:issue unlocked" "gate: the issue is no longer locked -> 'issue unlocked'"
rm -f "$SHIM/locked-547"; touch "$SHIM/locked.fail"; out=$(gate); rc=$?
assert_eq "$rc:$out" "1:lock unavailable" "gate: the lock state can't be read -> 'lock unavailable'"
rm -f "$SHIM/locked.fail"; reset_logs; out=$(gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: a locked issue passes"
assert_order "gate: the lock is confirmed before the thread is read again" \
  "api repos/martinciu/ccpulse/issues/547 --jq .locked" "api repos/martinciu/ccpulse/issues/547/comments --paginate"

set_comments 547 martinciu "claude[bot]"
out=$(gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: claude[bot] comment -> not a failure"
set_comments 547 martinciu bob; reset_logs
out=$(gate_then_merge); rc=$?
assert_eq "$rc:$out" "1:blocked: comment by bob" "gate: bob comment -> 'comment by bob'"
assert_not_contains "$(logf gh.log)" "pr merge" "gate: bob comment -> no pr merge"
set_comments 547 martinciu ""
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:comment by unknown" "gate: a comment with an empty login -> 'comment by unknown'"
set_pr '.mergeable = "CONFLICTING"'; set_comments 547 bob
out=$(gate); assert_eq "$out" "mergeable CONFLICTING" "gate: mergeable before comments"
echo false >"$SHIM/locked-547"
out=$(gate); assert_eq "$out" "mergeable CONFLICTING" "gate: mergeable before the lock"
rm -f "$SHIM/locked-547"
set_pr
touch "$SHIM/comments.fail"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:comments unavailable" "gate: comments unreadable -> 'comments unavailable'"
rm -f "$SHIM/comments.fail" "$SHIM/comments-547.json"
set_graphql ".editor = $(actor mallory)"; reset_logs
out=$(gate_then_merge); rc=$?
assert_eq "$rc:$out" "1:blocked: edited by mallory" "gate: issue edited by mallory since the claim -> 'edited by mallory'"
assert_not_contains "$(logf gh.log)" "pr merge" "gate: edited by mallory -> no pr merge"
set_graphql ".comments.nodes[0].editor = $(actor mallory)"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:comment edited by mallory" "gate: a comment edited by mallory -> 'comment edited by mallory'"
set_comments 547 bob
out=$(gate); assert_eq "$out" "comment by bob" "gate: comments before edits"
rm -f "$SHIM/comments-547.json" "$SHIM/graphql.json"
touch "$SHIM/graphql.fail"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "gate: edit history unreadable -> 'edit check failed'"
rm -f "$SHIM/graphql.fail"

# The PR's own thread (qff_pr_comment_reason), checked last.
set_pr; set_checks 0 "$GREEN"; reset_logs
out=$(gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: nobody else on the PR -> pass"
log=$(logf gh.log)
assert_contains "$log" "repo view martinciu/ccpulse --json visibility --jq .visibility" "gate: reads the repo's visibility for the PR check"
assert_contains "$log" "api repos/martinciu/ccpulse/issues/12/comments --paginate" "gate: re-reads the PR's conversation"
assert_contains "$log" "api repos/martinciu/ccpulse/pulls/12/comments --paginate" "gate: re-reads the PR's review comments"
assert_contains "$log" "api repos/martinciu/ccpulse/pulls/12/reviews --paginate" "gate: re-reads the PR's reviews"
set_pr_thread reviews 12 bob; reset_logs
out=$(gate_then_merge); rc=$?
assert_eq "$rc:$out" "1:blocked: PR review by bob" "gate: bob reviewed the PR -> 'PR review by bob'"
assert_not_contains "$(logf gh.log)" "pr merge" "gate: bob reviewed the PR -> no pr merge"
rm -f "$SHIM/reviews-12.json"; set_comments 12 bob
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR comment by bob" "gate: bob commented on the PR -> 'PR comment by bob'"
rm -f "$SHIM/comments-12.json"
set_pr_thread reviews 12 mallory; set_comments 547 bob
out=$(gate); assert_eq "$out" "comment by bob" "gate: the issue's comments before the PR's"
rm -f "$SHIM/comments-547.json"
set_pr_thread reviews 12 bob; set_graphql ".editor = $(actor mallory)"
out=$(gate); assert_eq "$out" "edited by mallory" "gate: the issue's edits before the PR's thread"
rm -f "$SHIM/graphql.json"
set_pr '.mergeable = "CONFLICTING"'
out=$(gate); assert_eq "$out" "mergeable CONFLICTING" "gate: the PR thread is the last check"
set_pr; echo PRIVATE >"$SHIM/visibility"
out=$(gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: a private repo -> the PR thread is not a failure"
rm -f "$SHIM/visibility" "$SHIM/reviews-12.json"; touch "$SHIM/reviews.fail"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR comments unavailable" "gate: the PR's reviews unreadable -> 'PR comments unavailable'"
rm -f "$SHIM/reviews.fail"

# The PR's lock, from GitHub's history (qff_pr_lock_reason), and before it what
# the watcher read on the PR under that lock (the run record's pr_finding).
# Both come after the issue's own checks and before the PR's thread as it is
# now: a thread somebody cleaned up since can't vouch for a PR that wasn't
# locked in time, or for one a stranger was seen on.
GREC="$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json"
PR_HIST_Q="api graphql -f owner=martinciu -f name=ccpulse -F number=12 -f query="
set_pr; set_checks 0 "$GREEN"; reset_logs
out=$(gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: a PR locked 2 s after it was opened, still locked -> pass"
assert_contains "$(logf gh.log)" "$PR_HIST_Q" "gate: reads the PR's lock history (one graphql query naming the PR)"
assert_order "gate: ... after the issue's edit history, before the PR's thread" \
  "-F number=547 -f query=" "$PR_HIST_Q" "api repos/martinciu/ccpulse/issues/12/comments --paginate"
pr_hist 12 100; echo false >"$SHIM/locked-12"; reset_logs
out=$(gate_then_merge); rc=$?
assert_eq "$rc:$out" "1:blocked: PR unlocked" "gate: a PR that was never locked -> no merge"
assert_not_contains "$(logf gh.log)" "pr merge" "gate: a PR that was never locked -> no pr merge"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR unlocked" "gate: a PR that was never locked"
pr_hist 12 100 LockedEvent 40; echo true >"$SHIM/locked-12"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR locked late (60 s)" "gate: a PR locked a minute after it was opened"
out=$(QFF_PR_LOCK_MAX_GAP=60 gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: ... which QFF_PR_LOCK_MAX_GAP=60 lets through (the knob is the check's)"
pr_hist 12 100 LockedEvent 98 UnlockedEvent 50 LockedEvent 40
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR lock lifted" "gate: a lock that was taken off"
pr_locked_in_time 12; touch "$SHIM/pr-lock.fail"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR lock unavailable" "gate: a lock history that can't be read"
rm -f "$SHIM/pr-lock.fail"
pr_hist 12 100; echo true >"$SHIM/locked-12"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR lock unavailable" "gate: a PR that reads locked with no lock event in its history"
# The order around the lock check.
pr_hist 12 100; echo false >"$SHIM/locked-12"; set_pr_thread reviews 12 bob
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR unlocked" "gate: the lock is checked before the thread"
rm -f "$SHIM/reviews-12.json"; set_graphql ".editor = $(actor mallory)"
out=$(gate); assert_eq "$out" "edited by mallory" "gate: the issue's edits before the PR's lock"
rm -f "$SHIM/graphql.json"; set_pr '.mergeable = "CONFLICTING"'
out=$(gate); assert_eq "$out" "mergeable CONFLICTING" "gate: mergeable before the PR's lock"
set_pr
# A private repo: no lock was ever asked of the PR, and none is checked.
echo PRIVATE >"$SHIM/visibility"; reset_logs
out=$(gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: a private repo -> a PR that was never locked passes"
assert_not_contains "$(logf gh.log)" "number=12" "gate: a private repo -> no graphql call for the PR"
assert_contains "$(logf gh.log)" "-F number=547 -f query=" "gate: a private repo -> (the issue's edit history is still read)"
rm -f "$SHIM/visibility"
pr_locked_in_time 12

# What the watcher found under the lock stays found: the stranger's review is
# gone from the thread by now, the PR is locked in time, and the gate refuses.
qff_record_write martinciu/ccpulse 547 outcome=running pr=12 pr_locked=12; reset_logs
out=$(gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: a run record without a finding -> pass"
qff_record_write martinciu/ccpulse 547 pr_finding="PR review by bob"; reset_logs
out=$(gate_then_merge); rc=$?
assert_eq "$rc:$out" "1:blocked: PR review by bob" "gate: what the watcher found under the lock -> no merge"
assert_not_contains "$(logf gh.log)" "pr merge" "gate: what the watcher found under the lock -> no pr merge"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR review by bob" "gate: what the watcher found under the lock"
assert_not_contains "$(logf gh.log)" "number=12" "gate: ... decided before the PR's lock history is read"
pr_hist 12 100; echo false >"$SHIM/locked-12"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR review by bob" "gate: the finding is the reason before the lock's"
pr_locked_in_time 12; set_graphql ".editor = $(actor mallory)"
out=$(gate); assert_eq "$out" "edited by mallory" "gate: the issue's edits before the finding"
rm -f "$SHIM/graphql.json"
qff_record_write martinciu/ccpulse 547 pr_finding="PR comments unavailable"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR comments unavailable" "gate: a thread the watcher couldn't read under the lock is a finding too"
# A record that exists but can't be read may hide a finding: never a pass.
for bad in 'garbage' '[]' ''; do
  printf '%s' "$bad" >"$GREC"
  out=$(gate 2>&1); rc=$?
  assert_eq "$rc:$out" "1:run record unreadable" "gate: a run record that can't be read ('${bad:-<empty>}') -> 'run record unreadable'"
done
rm -f "$GREC"; mkdir "$GREC"
out=$(gate 2>&1); rc=$?
assert_eq "$rc:$out" "1:run record unreadable" "gate: a run record that is no file -> 'run record unreadable'"
rmdir "$GREC"; reset_logs
out=$(gate); rc=$?
assert_eq "$rc:$out" "0:$GSHA" "gate: no run record -> no finding, pass"
rm -rf "${QFF_STATE_DIR:?}"

touch "$SHIM/pr-view.fail"
out=$(gate 2>&1); rc=$?
assert_eq "$rc:$out" "1:PR unavailable" "gate: gh pr view fails -> 'PR unavailable'"
rm -f "$SHIM/pr-view.fail"
for shape in 'del(.createdAt)' '.createdAt = "yesterday"' '.author = "martinciu"' '. = [.]' '.state = "OPEN\nX"'; do
  set_pr "$shape"
  out=$(gate); rc=$?
  assert_eq "$rc:$out" "1:PR unavailable" "gate: PR answer ($shape) -> 'PR unavailable'"
done
printf 'garbage' >"$SHIM/pr-view.json"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR unavailable" "gate: unparseable PR answer -> 'PR unavailable'"
: >"$SHIM/pr-view.json"
out=$(gate); rc=$?
assert_eq "$rc:$out" "1:PR unavailable" "gate: empty PR answer -> 'PR unavailable'"
set_pr

reset_logs
for args in "547 12x $GW 547-fix $STARTED" "5x 12 $GW 547-fix $STARTED" "547 12 $GW - $STARTED" \
            "547 12 $GW 999-other $STARTED" "547 12 $GW 547-fix abc" "547 12 $T/nonexistent 547-fix $STARTED" \
            "547 12 $GW 547-fix 0" "547 12 $GW 547-fix 0$STARTED" "547 12 $GW 547-fix 09999" \
            "547 12 $GW 547-fix 99999999999999999999"; do
  # shellcheck disable=SC2086
  out=$(qff_merge_gate martinciu/ccpulse $args "no CI configured"); rc=$?
  assert_eq "$rc:$out" "1:bad gate arguments" "gate: arguments '$args' -> 'bad gate arguments'"
done
assert_eq "$(logf gh.log)" "" "gate: bad arguments -> no gh call"
unset GSHA_SAVE

# ─── section: qff_merge ─────────────────────
echo
echo "qff_merge"

new_world
MR=0
# fresh_primary → a new primary checkout $PCO on main, tracking origin/main,
# origin/HEAD → main, with the issue branch 547-fix locally and on origin.
fresh_primary() {
  MR=$((MR+1))
  clear_fixtures
  PCO=$(mk_repo "$T/m$MR" martinciu/ccpulse)
  PORIGIN="$T/m$MR/github.com/martinciu/ccpulse.git"
  git -C "$PCO" branch -q --set-upstream-to=origin/main main
  git -C "$PCO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$PCO" branch -q 547-fix
  git -C "$PCO" push -q origin 547-fix
  MOID=$(git -C "$PCO" rev-parse 547-fix)   # the head the gate verified
}
# advance_origin → origin/main gains a commit the primary doesn't have yet.
advance_origin() {
  local other="$T/m$MR/other"
  git clone -q "$PORIGIN" "$other"
  git -C "$other" -c user.name=t -c user.email=t@t commit -q --allow-empty -m upstream
  git -C "$other" push -q origin main
  ORIGIN_MAIN=$(git -C "$other" rev-parse HEAD)
}
remote_branch() { git --git-dir="$PORIGIN" for-each-ref --format='%(refname:short)' refs/heads/547-fix; }
merge() { qff_merge martinciu/ccpulse 547 12 "$PCO" "${1-547-fix}" "${2-ccpulse-547}" "${3-$MOID}"; }
note_text() { sed -n 2p "$SHIM/osascript.args" 2>/dev/null; }

fresh_primary; advance_origin; reset_logs
out=$(merge); rc=$?
assert_eq "$rc:$out" "0:" "merge: success -> rc 0, nothing on stdout"
assert_order "merge: order — pr merge --squash --match-head-commit, pull --ff-only, bd close, wt remove, push --delete, issue close" \
  "gh pr merge 12 -R martinciu/ccpulse --squash --match-head-commit $MOID" "gh pr view 12 -R martinciu/ccpulse --json state" "git -C $PCO pull --ff-only" "bd -C $PCO close ccpulse-547" \
  "wt -C $PCO remove --yes --foreground --force-delete 547-fix" "git -C $PCO push origin --delete 547-fix" \
  "gh issue close 547 -R martinciu/ccpulse"
assert_eq "$(git -C "$PCO" rev-parse HEAD)" "$ORIGIN_MAIN" "merge: the primary checkout is fast-forwarded to origin/main"
assert_eq "$(remote_branch)" "" "merge: the remote branch is deleted"
assert_eq "$(logf bd-closed)" "ccpulse-547" "merge: the bead is closed"
assert_eq "$(logf wt.log)" "-C $PCO remove --yes --foreground --force-delete 547-fix" "merge: wt remove uses --yes --foreground --force-delete (a squash merge is no ancestor; rc 0 = the worktree is gone)"
assert_contains "$(logf gh.log)" "issue view 547 -R martinciu/ccpulse --json state" "merge: closes the issue only after checking it is still open"
assert_eq "$(logf osascript.argv)" "" "merge: a clean merge sends no notification"
assert_order "merge: factory:merged right after the MERGED read-back, before any cleanup" \
  "gh pr view 12 -R martinciu/ccpulse --json state" "gh issue edit 547 -R martinciu/ccpulse --add-label factory:merged" \
  "git -C $PCO pull --ff-only"
assert_not_contains "$(logf gh.log)" "--remove-label" "merge: factory:working is left to the caller"

# factory:merged can't be added: logged and notified, never undoes or blocks
# the merge and its cleanup.
fresh_primary; advance_origin; touch "$SHIM/add-label.factory:merged.fail"; reset_logs
out=$(merge); rc=$?
assert_eq "$rc:$out" "0:" "merge: factory:merged can't be added -> still rc 0 (the merge happened)"
assert_contains "$(flog)" "cleanup: label factory:merged not added (martinciu/ccpulse#547)" "merge: ... logged"
assert_eq "$(logf bd-closed)" "ccpulse-547" "merge: ... the bead is still closed"
assert_contains "$(logf wt.log)" "remove --yes --foreground --force-delete 547-fix" "merge: ... the worktree is still removed"
assert_eq "$(remote_branch)" "" "merge: ... the remote branch is still deleted"
assert_contains "$(logf gh.log)" "issue close 547 -R martinciu/ccpulse" "merge: ... the issue is still closed"
assert_eq "$(note_text)" "martinciu/ccpulse#547: merged #12, cleanup incomplete: factory:merged label" \
  "merge: ... and named in the cleanup-incomplete notification"
rm -f "$SHIM/add-label.factory:merged.fail"

fresh_primary; advance_origin; printf 'x\n' >"$PCO/dirty.txt"; reset_logs
out=$(merge); rc=$?
assert_eq "$rc:$out" "0:" "merge: dirty primary -> rc 0"
assert_not_contains "$(logf calls.log)" " pull" "merge: dirty primary -> no pull"
assert_contains "$(flog)" "primary not fast-forwarded: dirty" "merge: ... logged"
assert_contains "$(logf wt.log)" "remove --yes --foreground --force-delete 547-fix" "merge: ... the rest of the cleanup still runs"
assert_eq "$(logf osascript.argv)" "" "merge: a skipped fast-forward is not a cleanup failure"

fresh_primary; advance_origin; git -C "$PCO" switch -q -c side; reset_logs
merge >/dev/null
assert_not_contains "$(logf calls.log)" " pull" "merge: primary on another branch -> no pull"
assert_contains "$(flog)" "primary not fast-forwarded: on side, not main" "merge: ... logged"

fresh_primary; git -C "$PCO" push -q origin main:trunk
git -C "$PCO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk; reset_logs
merge >/dev/null
assert_not_contains "$(logf calls.log)" " pull" "merge: origin/HEAD names the default branch (trunk), primary on main -> no pull"

fresh_primary; advance_origin; git -C "$PCO" symbolic-ref --delete refs/remotes/origin/HEAD; reset_logs
merge >/dev/null
assert_eq "$(git -C "$PCO" rev-parse HEAD)" "$ORIGIN_MAIN" "merge: no origin/HEAD -> the default falls back to main"

fresh_primary; git -C "$PCO" symbolic-ref --delete refs/remotes/origin/HEAD; git -C "$PCO" branch -q -m main trunk; reset_logs
merge >/dev/null
assert_not_contains "$(logf calls.log)" " pull" "merge: no origin/HEAD and no main -> no pull"
assert_contains "$(flog)" "primary not fast-forwarded: no default branch" "merge: ... logged"

fresh_primary; advance_origin
git -C "$PCO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m local; reset_logs
out=$(merge); rc=$?
assert_eq "$rc:$out" "0:" "merge: the pull fails (diverged) -> still rc 0"
assert_contains "$(flog)" "cleanup: pull failed" "merge: ... 'cleanup: pull failed' logged"
assert_eq "$(note_text)" "martinciu/ccpulse#547: merged #12, cleanup incomplete: pull" "merge: ... one notification 'merged #<pr>, cleanup incomplete: <steps>'"
assert_eq "$(logf osascript.args | head -n1)" "$NOTE_TITLE" "merge: ... titled '$NOTE_TITLE'"

fresh_primary; advance_origin; touch "$SHIM/pr-merge.fail"; head_before=$(git -C "$PCO" rev-parse HEAD); reset_logs
out=$(merge); rc=$?
assert_eq "$rc:$out" "1:merge failed: X Pull request martinciu/ccpulse#12 is not mergeable: the merge commit cannot be cleanly created." \
  "merge: gh pr merge fails -> rc 1, 'merge failed: <first stderr line>'"
assert_eq "$(logf bd.log)" "" "merge: gh pr merge fails -> no bd call"
assert_eq "$(logf wt.log)" "" "merge: gh pr merge fails -> no wt call"
assert_not_contains "$(logf calls.log)" "push origin --delete" "merge: gh pr merge fails -> no remote branch delete"
assert_not_contains "$(logf calls.log)" " pull" "merge: gh pr merge fails -> no pull"
assert_not_contains "$(logf gh.log)" "issue close" "merge: gh pr merge fails -> no issue close"
assert_not_contains "$(logf gh.log)" "factory:merged" "merge: gh pr merge fails -> no factory:merged"
assert_eq "$(grep -vc '^pr merge' "$SHIM/gh.log")" "0" "merge: gh pr merge fails -> no gh call after it"
assert_eq "$(remote_branch):$(git -C "$PCO" rev-parse HEAD)" "547-fix:$head_before" "merge: ... remote branch and primary untouched"
assert_eq "$(logf osascript.argv)" "" "merge: ... and no notification (the caller turns it into needs-you)"

# The merge must have landed before anything is cleaned up (a merge queue or
# auto-merge leaves the PR open with gh exiting 0).
for c in 'OPEN|{"state":"OPEN"}' 'CLOSED|{"state":"CLOSED"}' 'unknown|{}' 'unavailable|garbage' 'unavailable|'; do
  want=${c%%|*}; ans=${c#*|}
  fresh_primary; advance_origin; printf '%s' "$ans" >"$SHIM/pr-state.json"
  head_before=$(git -C "$PCO" rev-parse HEAD); reset_logs
  out=$(merge); rc=$?
  assert_eq "$rc:$out" "1:merge failed: not merged after merge call ($want)" \
    "merge: gh pr merge exits 0 but the PR reads '${ans:-<empty>}' -> rc 1, nothing cleaned up"
  assert_eq "$(logf bd.log):$(logf wt.log):$(logf osascript.argv)" "::" "merge: ... ('${ans:-<empty>}') no bd / wt / notification"
  assert_eq "$(grep -vc -e '^pr merge' -e '^pr view 12 -R martinciu/ccpulse --json state$' "$SHIM/gh.log")" "0" \
    "merge: ... ('${ans:-<empty>}') no gh call after the read-back"
  assert_eq "$(remote_branch):$(git -C "$PCO" rev-parse HEAD)" "547-fix:$head_before" "merge: ... ('${ans:-<empty>}') remote branch and primary untouched"
done
touch "$SHIM/pr-view.fail"; reset_logs
out=$(merge); rc=$?
assert_eq "$rc:$out:$(logf wt.log)" "1:merge failed: not merged after merge call (unavailable):" "merge: the read-back fails -> rc 1, nothing cleaned up"
rm -f "$SHIM/pr-view.fail"

# Only the gate-verified head is merged: GitHub refuses once the head moved.
fresh_primary; advance_origin; printf '%s\n' "$MOID" >"$SHIM/pr-head"; reset_logs
out=$(merge); rc=$?
assert_eq "$rc:$out" "0:" "merge: the PR head is still the verified one -> merged"
fresh_primary; advance_origin; printf '%s\n' 0123456789abcdef0123456789abcdef01234567 >"$SHIM/pr-head"
head_before=$(git -C "$PCO" rev-parse HEAD); reset_logs
out=$(merge); rc=$?
assert_eq "$rc:$out" "1:merge failed: GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)" \
  "merge: the PR head moved after the gate -> GitHub refuses, rc 1 'merge failed: …'"
assert_eq "$(logf bd.log):$(logf wt.log)" ":" "merge: ... no bd / wt call"
assert_not_contains "$(logf calls.log)" " pull" "merge: ... no pull"
assert_not_contains "$(logf calls.log)" "push origin --delete" "merge: ... no remote branch delete"
assert_eq "$(grep -vc '^pr merge' "$SHIM/gh.log")" "0" "merge: ... no gh call after it"
assert_eq "$(remote_branch):$(git -C "$PCO" rev-parse HEAD):$(logf osascript.argv)" "547-fix:$head_before:" \
  "merge: ... remote branch and primary untouched, no notification"
rm -f "$SHIM/pr-head"
for oid in "" - "${MOID^^}" "${MOID:0:39}" "${MOID}0" "$MOID$MOID" "$MOID"$'\n' "g${MOID:1}" " $MOID"; do
  fresh_primary; reset_logs
  out=$(merge 547-fix ccpulse-547 "$oid"); rc=$?
  assert_eq "$rc:$out:$(logf gh.log)" "1:merge failed: no verified head:" "merge: head oid '${oid:-<empty>}' -> refused before any gh call"
done
assert_eq "$(logf calls.log)" "" "merge: ... and nothing else runs"

for b in - "" 999-other main; do
  fresh_primary; reset_logs
  out=$(merge "$b"); rc=$?
  assert_eq "$rc:$out" "0:" "merge: branch '$b' -> rc 0"
  assert_eq "$(logf wt.log)" "" "merge: branch '$b' -> no wt remove"
  assert_not_contains "$(logf calls.log)" "push origin --delete" "merge: branch '$b' -> no remote branch delete"
  assert_eq "$(remote_branch)" "547-fix" "merge: branch '$b' -> the remote branch survives"
done
assert_eq "$(logf bd-closed)" "ccpulse-547" "merge: no branch -> the bead is still closed"
assert_contains "$(flog)" "no branch" "merge: no branch -> logged"

fresh_primary; printf '%s' '{"state":"CLOSED"}' >"$SHIM/issue-state-547.json"; reset_logs
merge >/dev/null
assert_not_contains "$(logf gh.log)" "issue close" "merge: issue already closed (by the PR) -> no issue close"
assert_eq "$(logf osascript.argv)" "" "merge: ... and that is not a failure"
for bad in '' 'garbage'; do
  fresh_primary; printf '%s' "$bad" >"$SHIM/issue-state-547.json"; reset_logs
  merge >/dev/null
  assert_eq "$(note_text)" "martinciu/ccpulse#547: merged #12, cleanup incomplete: issue close" \
    "merge: issue state answer '${bad:-<empty>}' -> reported as an incomplete cleanup (never assumed closed)"
done

fresh_primary; touch "$SHIM/wt.fail"; reset_logs
out=$(merge); rc=$?
assert_eq "$rc:$out" "0:" "merge: wt remove fails -> rc 0 (the merge happened)"
assert_contains "$(flog)" "cleanup: wt remove failed" "merge: ... 'cleanup: wt remove failed' logged"
assert_eq "$(note_text)" "martinciu/ccpulse#547: merged #12, cleanup incomplete: wt remove" "merge: ... notification names the step"
assert_contains "$(logf gh.log)" "issue close" "merge: ... later steps still run"

fresh_primary; touch "$SHIM/wt.fail" "$SHIM/bd-close.fail" "$SHIM/issue-close.fail"; reset_logs
merge >/dev/null
assert_eq "$(grep -c -- '--- call' "$SHIM/osascript.argv")" "1" "merge: several cleanup failures -> one notification"
assert_eq "$(note_text)" "martinciu/ccpulse#547: merged #12, cleanup incomplete: bd close, wt remove, issue close" \
  "merge: ... listing every failed step"

fresh_primary; git -C "$PCO" push -q origin --delete 547-fix; reset_logs
out=$(merge); rc=$?
assert_eq "$rc:$(logf osascript.argv)" "0:" "merge: remote branch already gone (GitHub deleted it) -> tolerated, no notification"

fresh_primary; reset_logs
merge 547-fix "" >/dev/null
assert_contains "$(logf bd.log)" "-C $PCO config get issue_prefix" "merge: no bead id -> read the checkout's issue_prefix"
assert_eq "$(logf bd-closed)" "ccpulse-547" "merge: ... and close <prefix>-<n>"
fresh_primary; : >"$SHIM/bd-prefix"; reset_logs
merge 547-fix "" >/dev/null
assert_not_contains "$(logf bd.log)" " close" "merge: no bead id and no issue_prefix -> bd close is never run without an id"
assert_contains "$(flog)" "no bead id" "merge: ... logged"
assert_eq "$(note_text)" "martinciu/ccpulse#547: merged #12, cleanup incomplete: bd close" "merge: ... and reported"
fresh_primary; reset_logs
merge 547-fix ccpulse-999 >/dev/null
assert_not_contains "$(logf bd.log)" " close" "merge: a bead id for another issue -> not closed"
fresh_primary; printf 'ccpulse-547\n' >"$SHIM/bd-closed"; reset_logs
merge >/dev/null
assert_not_contains "$(logf bd.log)" " close" "merge: bead already closed -> left alone"
assert_eq "$(logf osascript.argv)" "" "merge: ... and that is not a failure"

fresh_primary; reset_logs
out=$(QFF_NO_MERGE="gruppo dotfiles" qff_merge martinciu/dotfiles 547 12 "$PCO" 547-fix ccpulse-547 "$MOID"); rc=$?
assert_eq "$rc:$out:$(logf gh.log)" "1:merge failed: no-merge repo:" "merge: a no-merge repo is refused before any gh call"
out=$(qff_merge martinciu/ccpulse 547 12x "$PCO" 547-fix ccpulse-547 "$MOID"); rc=$?
assert_eq "$rc:$out:$(logf gh.log)" "1:merge failed: bad arguments:" "merge: a non-numeric PR is refused before any gh call"
out=$(qff_merge martinciu/ccpulse 547 12 "$T/nonexistent" 547-fix ccpulse-547 "$MOID"); rc=$?
assert_eq "$rc:$out:$(logf gh.log)" "1:merge failed: bad arguments:" "merge: a missing checkout is refused before any gh call"

# ─── section: qff_janitor ───────────────────
echo
echo "qff_janitor"

new_world
JR=0
JREC="$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json"
# fresh_jan → checkout $JCO (branch 547-fix), a needs-you record whose PR #12
# is merged with head 547-fix, tmux sessions ccpulse/547-fix + ccpulse/other.
fresh_jan() {
  JR=$((JR+1))
  rm -rf "${QFF_STATE_DIR:?}"
  clear_fixtures
  JCO=$(mk_repo "$T/j$JR" martinciu/ccpulse)
  git -C "$JCO" branch -q --set-upstream-to=origin/main main
  git -C "$JCO" branch -q 547-fix
  set_sesh ccpulse "$JCO"
  qff_record_write martinciu/ccpulse 547 checkout="$JCO" project=ccpulse branch=547-fix worktree="$JCO.547-fix" \
    session_id="$SID" pr=12 started=1764800000 outcome=needs-you bead=ccpulse-547
  JTIP=$(git -C "$JCO" rev-parse 547-fix)
  merged_pr 12 547-fix "$JTIP"
  printf 'ccpulse/547-fix\nccpulse/other\n' >"$SHIM/tmux-sessions"
  reset_logs
}
# merged_pr <pr> <head> <oid> [isCrossRepository] → pr-view-<pr>.json: merged
merged_pr() {
  jq -nc --arg h "$2" --arg o "$3" --argjson x "${4:-false}" \
    '{state:"MERGED", headRefName:$h, headRefOid:$o, isCrossRepository:$x}' >"$SHIM/pr-view-$1.json"
}
# merged_list <number> <head> <oid> <isCrossRepository> … → prs-merged.json
merged_list() {
  jq -nc '[$ARGS.positional as $p | range(0; $p|length; 4)
           | {number:($p[.]|tonumber), headRefName:$p[.+1], headRefOid:$p[.+2], isCrossRepository:($p[.+3] == "true")}]' \
    --args "$@" >"$SHIM/prs-merged.json"
}
attach() { echo "/dev/ttys003: $1 [200x50 xterm-256color] (utf8)" >"$SHIM/tmux-clients-${1//\//_}"; }
untouched() {   # untouched <desc>
  assert_not_contains "$(logf tmux.log)" "kill-session" "janitor: $1 -> no kill-session"
  assert_eq "$(logf wt.log)" "" "janitor: $1 -> no wt remove"
  assert_not_contains "$(logf bd.log)" " close" "janitor: $1 -> no bd close"
  assert_true "janitor: $1 -> the record stays" [ -f "$JREC" ]
}

fresh_jan; attach ccpulse/547-fix
out=$(qff_janitor); rc=$?
assert_eq "$rc:$out" "0:" "janitor: rc 0, silent"
assert_contains "$(logf tmux.log)" "list-clients -t =ccpulse/547-fix:" "janitor: asks tmux for the session's clients (exact target =<session>:)"
untouched "client attached"
assert_contains "$(logf tmux-sessions)" "ccpulse/547-fix" "janitor: client attached -> the session lives on"

fresh_jan
out=$(qff_janitor); rc=$?
assert_eq "$rc:$out" "0:" "janitor: no client -> rc 0, silent"
assert_contains "$(logf tmux.log)" "kill-session -t =ccpulse/547-fix:" "janitor: no client -> kill-session"
assert_eq "$(logf tmux-sessions)" "ccpulse/other" "janitor: ... only that session is gone"
assert_eq "$(logf wt.log)" "-C $JCO remove --yes --foreground --force-delete 547-fix" "janitor: no client -> wt remove --yes --foreground --force-delete <branch>"
assert_eq "$(logf bd-closed)" "ccpulse-547" "janitor: no client -> bd close <the record's bead>"
assert_true "janitor: ... and the record is deleted" [ ! -e "$JREC" ]
assert_eq "$(grep -c '^list-clients -t =ccpulse/547-fix:$' "$SHIM/tmux.log")" "2" \
  "janitor: no client -> asked twice (again right before the kill)"
assert_eq "$(awk '/^tmux list-clients/ {print "L"} /^git -C .* show-ref/ {print "G"} /^tmux kill-session/ {print "K"}' \
  "$SHIM/calls.log" | uniq | tr -d '\n' | cut -c1-4)" "LGLK" \
  "janitor: list-clients, the branch checks, list-clients again, then kill-session"
assert_order "janitor: kill-session, wt remove, bd close, pull" \
  "tmux kill-session" "wt -C $JCO remove" "bd -C $JCO close" "git -C $JCO pull --ff-only"
assert_eq "$(grep -- '-t ' "$SHIM/tmux.log" | grep -Evc -- '-t =[^ ]+:$')" "0" "janitor: every tmux target is exact (-t =<session>:)"

# A waiting retry is not the janitor's: its record is left alone.
fresh_jan
qff_record_write martinciu/ccpulse 547 outcome=retry attempts=1 retry_at=100
out=$(qff_janitor); rc=$?
assert_eq "$rc:$out" "0:" "janitor: outcome retry -> rc 0, silent"
untouched "outcome retry"

# Exact targets matter: branch 547's session must not resolve to ccpulse/5470-other.
fresh_jan
git -C "$JCO" branch -q 547
qff_record_write martinciu/ccpulse 547 branch=547 pr=
merged_list 12 547 "$JTIP" false
printf 'ccpulse/5470-other\n' >"$SHIM/tmux-sessions"; attach ccpulse/5470-other
qff_janitor >/dev/null
assert_eq "$(logf tmux-sessions)" "ccpulse/5470-other" "janitor: session ccpulse/547 is matched exactly — ccpulse/5470-other survives"
assert_contains "$(logf wt.log)" "remove --yes --foreground --force-delete 547" "janitor: ... and a client on a look-alike session doesn't hold the cleanup back"

# A "." in the session name (sesh project ciunelis.pl): "=<name>" alone would
# read it as a window and every tmux call would fail. A failing tmux call must
# never pass for "no client attached".
fresh_jan_dot() {
  fresh_jan
  set_sesh ciunelis.pl "$JCO"
  qff_record_write martinciu/ccpulse 547 project=ciunelis.pl
  printf 'ciunelis.pl/547-fix\nciunelis.pl/547-fix-b\n' >"$SHIM/tmux-sessions"
  reset_logs
}
fresh_jan_dot; attach ciunelis.pl/547-fix
qff_janitor >/dev/null
untouched "dotted project, client attached"
assert_contains "$(logf tmux.log)" "list-clients -t =ciunelis.pl/547-fix:" "janitor: dotted project -> list-clients on =<session>:"
assert_contains "$(logf tmux-sessions)" "ciunelis.pl/547-fix" "janitor: ... and the session lives on"
fresh_jan_dot
qff_janitor >/dev/null
assert_contains "$(logf tmux.log)" "kill-session -t =ciunelis.pl/547-fix:" "janitor: dotted project, no client -> kill-session =<session>:"
assert_eq "$(logf tmux-sessions)" "ciunelis.pl/547-fix-b" "janitor: ... only that session is gone (not the look-alike)"
assert_contains "$(logf wt.log)" "remove --yes --foreground --force-delete 547-fix" "janitor: ... then wt remove"
assert_true "janitor: ... and the record is deleted" [ ! -e "$JREC" ]
fresh_jan_dot; touch "$SHIM/tmux-list-clients.fail"
qff_janitor >/dev/null
untouched "dotted project, list-clients fails"
assert_contains "$(flog)" "list-clients failed" "janitor: ... logged"
fresh_jan_dot; printf 'ciunelis.pl/547-fix-b\n' >"$SHIM/tmux-sessions"
qff_janitor >/dev/null
assert_not_contains "$(logf tmux.log)" "kill-session" "janitor: dotted project, no session -> nothing to kill"
assert_eq "$(logf tmux-sessions)" "ciunelis.pl/547-fix-b" "janitor: ... the look-alike survives"
assert_contains "$(logf wt.log)" "remove --yes --foreground --force-delete 547-fix" "janitor: ... and the cleanup proceeds"
for c in "down|proceeds|no tmux server (stale socket)" "nosocket|proceeds|no tmux server (no socket)" \
         "broken|untouched|tmux can't be reached (permission denied)"; do
  IFS='|' read -r mode want desc <<<"$c"
  fresh_jan; printf '%s\n' "$mode" >"$SHIM/tmux-server"
  qff_janitor >/dev/null
  if [ "$want" = proceeds ]; then
    assert_contains "$(logf wt.log)" "remove --yes --foreground --force-delete 547-fix" "janitor: $desc -> no session can be live: cleanup proceeds"
  else
    untouched "$desc"
    assert_contains "$(flog)" "tmux unavailable" "janitor: ... ($desc) logged"
  fi
done
# A client that attaches after the first check is seen by the second one.
fresh_jan; printf -- '-\n/dev/ttys004: ccpulse/547-fix [80x24 xterm-256color] (utf8)\n' >"$SHIM/tmux-list-clients.queue"
qff_janitor >/dev/null
untouched "no client at the first check, one attached before the kill"
assert_eq "$(grep -c '^list-clients' "$SHIM/tmux.log")" "2" "janitor: ... seen by the second list-clients"
assert_contains "$(logf tmux-sessions)" "ccpulse/547-fix" "janitor: ... and the session lives on"
assert_contains "$(flog)" "ccpulse/547-fix has a client attached" "janitor: ... logged"
fresh_jan; touch "$SHIM/tmux-kill.fail"
qff_janitor >/dev/null
assert_eq "$(logf wt.log):$(logf bd-closed)" ":" "janitor: kill-session fails -> no wt remove, no bd close (the session may still run there)"
assert_true "janitor: ... the record stays" [ -f "$JREC" ]
assert_contains "$(flog)" "kill-session ccpulse/547-fix failed" "janitor: ... logged"
fresh_jan; qff_record_write martinciu/ccpulse 547 project=a:b
qff_janitor >/dev/null
untouched "a ':' in the session name (no exact tmux target exists)"

# The record's PR number is only trusted once its head matches the branch.
fresh_jan
merged_pr 12 999-other "$JTIP"
qff_janitor >/dev/null
untouched "record pr -> a merged PR with another head"
assert_contains "$(flog)" "pr #12 ignored: head 999-other" "janitor: ... logged"
assert_contains "$(logf gh.log)" "pr list -R martinciu/ccpulse --head 547-fix --state merged --json number,headRefName,isCrossRepository,headRefOid" \
  "janitor: ... falls back to the branch's merged PRs"
fresh_jan
merged_pr 12 547-fix "$JTIP" true
qff_janitor >/dev/null
untouched "record pr -> a merged PR from a fork"

fresh_jan; qff_record_write martinciu/ccpulse 547 pr=
merged_list 13 547-fix "$JTIP" false
qff_janitor >/dev/null
assert_eq "$(logf wt.log)" "-C $JCO remove --yes --foreground --force-delete 547-fix" "janitor: no record pr -> a merged same-repo PR with the exact head counts"
assert_true "janitor: ... record deleted" [ ! -e "$JREC" ]
fresh_jan; qff_record_write martinciu/ccpulse 547 pr=
merged_list 14 547-fix-x "$JTIP" false 15 547-fix "$JTIP" true
qff_janitor >/dev/null
untouched "only look-alike heads / fork PRs merged"

for b in - ""; do
  fresh_jan; qff_record_write martinciu/ccpulse 547 branch="$b" pr=
  qff_janitor >/dev/null
  assert_eq "$(logf gh.log)" "" "janitor: branch '$b' and no PR -> no gh call (no 'pr list --head')"
  untouched "branch '$b'"
  assert_contains "$(flog)" "no branch" "janitor: branch '$b' -> logged"
done
fresh_jan; qff_record_write martinciu/ccpulse 547 branch=-
qff_janitor >/dev/null
untouched "branch '-' with a record pr (unverifiable)"

for oc in running merged; do
  fresh_jan; qff_record_write martinciu/ccpulse 547 outcome="$oc"
  qff_janitor >/dev/null
  assert_eq "$(logf gh.log)" "" "janitor: outcome '$oc' -> not the janitor's (no gh call)"
done

fresh_jan
printf '%s\n' '{"state":"OPEN","headRefName":"547-fix","isCrossRepository":false}' >"$SHIM/pr-view-12.json"
qff_janitor >/dev/null
untouched "the record's PR is still open"
assert_not_contains "$(logf gh.log)" "pr list" "janitor: a verified open PR -> no fallback lookup"

fresh_jan; touch "$SHIM/pr-view.fail"
qff_janitor >/dev/null
untouched "gh pr view fails"
fresh_jan; : >"$SHIM/pr-view-12.json"
qff_janitor >/dev/null
untouched "gh pr view answers nothing"
fresh_jan; qff_record_write martinciu/ccpulse 547 pr=; touch "$SHIM/prs-merged.fail"
qff_janitor >/dev/null
untouched "gh pr list fails"

fresh_jan; qff_record_write martinciu/ccpulse 547 project=; set_sesh
qff_janitor >/dev/null
untouched "no sesh project for the checkout"
fresh_jan; qff_record_write martinciu/ccpulse 547 project=
qff_janitor >/dev/null
assert_contains "$(logf tmux.log)" "kill-session -t =ccpulse/547-fix" "janitor: no project in the record -> from the checkout's sesh entry"

fresh_jan; qff_record_write martinciu/ccpulse 547 bead=
qff_janitor >/dev/null
assert_eq "$(logf bd-closed)" "ccpulse-547" "janitor: no bead in the record -> <issue_prefix>-<n>"
fresh_jan; qff_record_write martinciu/ccpulse 547 bead=; : >"$SHIM/bd-prefix"
qff_janitor >/dev/null
assert_not_contains "$(logf bd.log)" " close" "janitor: no bead and no issue_prefix -> bd close never runs without an id"

fresh_jan; git -C "$JCO" branch -q -D 547-fix
qff_janitor >/dev/null
assert_eq "$(logf wt.log)" "" "janitor: branch already gone (the owner removed it) -> no wt remove"
assert_true "janitor: ... record deleted" [ ! -e "$JREC" ]

fresh_jan; touch "$SHIM/wt.fail"
qff_janitor >/dev/null
assert_true "janitor: wt remove fails -> the record stays for the next pass" [ -f "$JREC" ]
assert_contains "$(flog)" "wt remove failed" "janitor: ... logged"

# The local branch must hold nothing the merge didn't take.
fresh_jan
git -C "$JCO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m wip
git -C "$JCO" branch -q -f 547-fix HEAD; git -C "$JCO" reset -q --hard "$JTIP"
qff_janitor >/dev/null
untouched "the local branch has a commit the merged PR doesn't"
assert_contains "$(logf tmux-sessions)" "ccpulse/547-fix" "janitor: ... and the session lives on"
assert_contains "$(flog)" "547-fix has commits PR #12 didn't merge" "janitor: ... logged"
fresh_jan
git -C "$JCO" switch -q 547-fix
git -C "$JCO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m pushed-later
merged_pr 12 547-fix "$(git -C "$JCO" rev-parse HEAD)"
git -C "$JCO" reset -q --hard "$JTIP"; git -C "$JCO" switch -q main
qff_janitor >/dev/null
assert_eq "$(logf wt.log)" "-C $JCO remove --yes --foreground --force-delete 547-fix" "janitor: a local branch behind the merged head -> cleaned up"
fresh_jan; merged_pr 12 547-fix ""
qff_janitor >/dev/null
untouched "the merged PR's head commit is unknown"
fresh_jan; merged_pr 12 547-fix 0123456789abcdef0123456789abcdef01234567
qff_janitor >/dev/null
untouched "the merged head isn't in the checkout (can't prove the branch is behind it)"

# A worktree with uncommitted work: wt would refuse it, so nothing starts.
fresh_jan
JWT="$T/j$JR.547-fix"
git -C "$JCO" worktree add -q "$JWT" 547-fix
printf 'wip\n' >"$JWT/wip.txt"
qff_janitor >/dev/null
untouched "the branch's worktree has uncommitted changes"
assert_contains "$(logf tmux-sessions)" "ccpulse/547-fix" "janitor: ... and the session lives on"
assert_contains "$(flog)" "uncommitted changes" "janitor: ... logged"
rm -f "$JWT/wip.txt"; reset_logs
qff_janitor >/dev/null
assert_eq "$(logf wt.log)" "-C $JCO remove --yes --foreground --force-delete 547-fix" "janitor: a clean worktree -> cleaned up"

fresh_jan
qff_record_write martinciu/fitcat 9 checkout="$JCO" project=ccpulse branch=9-x pr= outcome=ready
printf 'not json' >"$QFF_STATE_DIR/runs/martinciu__broken__1.json"
qff_janitor >/dev/null; rc=$?
assert_eq "$rc" "0" "janitor: several records, one unreadable -> rc 0"
assert_true "janitor: ... the merged one is cleaned up" [ ! -e "$JREC" ]
assert_contains "$(flog)" "unreadable record" "janitor: ... the unreadable one is logged"

# The factory's own lock comes off before the record goes.
JDEL="api repos/martinciu/ccpulse/issues/547/lock -X DELETE"
fresh_jan; qff_janitor
assert_not_contains "$(logf gh.log)" "/lock" "janitor: a record without locked=1 -> no unlock"
fresh_jan; qff_record_write martinciu/ccpulse 547 locked=1; echo true >"$SHIM/locked-547"; reset_logs; qff_janitor
assert_contains "$(logf gh.log)" "$JDEL" "janitor: a record that still says locked=1 -> unlocked before it is deleted"
assert_eq "$(cat "$SHIM/locked-547")" "false" "janitor: ... the issue is unlocked"
assert_true "janitor: ... and the record is gone" test ! -e "$JREC"
# The unlock keeps failing.
fresh_jan; qff_record_write martinciu/ccpulse 547 locked=1; echo true >"$SHIM/locked-547"; touch "$SHIM/unlock.fail"; reset_logs; qff_janitor
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 — unlock failed" "janitor: the unlock fails -> logged"
assert_true "janitor: ... the record is deleted all the same (never stuck)" test ! -e "$JREC"

# A leftover lock is retried from the record, before anything else.
jan_locked() {   # jan_locked <outcome> → fresh_jan's record at <outcome>, still saying locked=1, on a locked issue
  fresh_jan; qff_record_write martinciu/ccpulse 547 outcome="$1" locked=1; echo true >"$SHIM/locked-547"; reset_logs
}

# needs-you / ready: the owner was told, so the lock should be off, also when
# the janitor otherwise leaves the record (here: a client is attached).
jan_locked needs-you; attach ccpulse/547-fix; qff_janitor
assert_eq "$(cat "$SHIM/locked-547")|$(qff_record_get martinciu/ccpulse 547 locked)" "false|" \
  "janitor: a needs-you record that still says locked=1 -> unlocked, locked cleared"
untouched "leftover lock + client attached"
jan_locked ready; attach ccpulse/547-fix; qff_janitor
assert_eq "$(cat "$SHIM/locked-547")" "false" "janitor: a ready record that still says locked=1 -> unlocked"
jan_locked needs-you; attach ccpulse/547-fix; touch "$SHIM/unlock.fail"; qff_janitor
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 — unlock failed" "janitor: the unlock of a leftover lock fails -> logged"
assert_eq "$(qff_record_get martinciu/ccpulse 547 locked)" "1" "janitor: ... locked=1 stays for the next pass"
jan_locked needs-you; touch "$SHIM/unlock.fail"; qff_janitor
assert_eq "$(grep -c -- "$JDEL" "$SHIM/gh.log")" "1" "janitor: one unlock attempt per record per pass, also on the way to the delete"
assert_true "janitor: ... and the record is still deleted" test ! -e "$JREC"

# A pass died after the merge. The record is still "running", the issue closed
# and locked, and nothing else looks at a closed issue.
jan_locked running
printf '%s' '{"state":"CLOSED","labels":[{"name":"factory:working"},{"name":"factory:merged"}]}' >"$SHIM/issue-state-547.json"
qff_janitor
assert_eq "$(cat "$SHIM/locked-547")|$(qff_record_get martinciu/ccpulse 547 locked)" "false|" \
  "janitor: a dead pass's record on a closed issue -> unlocked, locked cleared"
untouched "dead pass, closed issue"
reset_logs; qff_janitor
assert_not_contains "$(logf gh.log)" "issue view 547" "janitor: ... and the issue is never asked about again"

# Locks that aren't the janitor's to remove.
jan_locked running
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"}]}' >"$SHIM/issue-state-547.json"
qff_janitor
assert_not_contains "$(logf gh.log)" "/lock" "janitor: a dead pass's record on an open issue -> left to orphan recovery"
assert_eq "$(cat "$SHIM/locked-547")" "true" "janitor: ... it stays locked"
jan_locked retry; qff_record_write martinciu/ccpulse 547 attempts=1 retry_at=100; reset_logs; qff_janitor
assert_not_contains "$(logf gh.log)" "/lock" "janitor: a waiting retry keeps its lock"
assert_not_contains "$(logf gh.log)" "issue view 547" "janitor: ... its issue isn't even read"
assert_eq "$(cat "$SHIM/locked-547")|$(qff_record_get martinciu/ccpulse 547 locked)" "true|1" "janitor: ... locked on GitHub and in the record"
jan_locked running; touch "$SHIM/issue-state.fail"; qff_janitor; rm -f "$SHIM/issue-state.fail"
assert_not_contains "$(logf gh.log)" "/lock" "janitor: the issue can't be read -> nothing unlocked blind"
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 — issue unreadable, lock left for the next pass" "janitor: ... logged"
# A state that is neither OPEN nor CLOSED is no answer either: fail closed.
jan_locked running
printf '%s' '{"state":"open","labels":[]}' >"$SHIM/issue-state-547.json"
qff_janitor
assert_not_contains "$(logf gh.log)" "/lock" "janitor: an issue state that is neither OPEN nor CLOSED -> nothing unlocked"
assert_eq "$(cat "$SHIM/locked-547")|$(qff_record_get martinciu/ccpulse 547 locked)" "true|1" \
  "janitor: ... still locked on GitHub and in the record"
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 — issue unreadable, lock left for the next pass" \
  "janitor: ... logged as unreadable"
fresh_jan; qff_record_write martinciu/ccpulse 547 outcome=running; reset_logs; qff_janitor
assert_not_contains "$(logf gh.log)" "issue view 547" "janitor: a dead pass's record without locked=1 -> the issue isn't read"

# A hand-over that still owes its label (#490): a waiting retry went to the
# owner, and factory:needs-you couldn't be added (factory:retry stayed) or
# factory:retry didn't come off. The record says owed=factory:needs-you, and
# the janitor finishes the labels from what the issue shows now: one try per
# record per pass, no comment, no notification, no tmux.
L_RETRY='{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:retry"}]}'
L_BOTH='{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:needs-you"},{"name":"factory:retry"}]}'
JVIEW="issue view 547 -R martinciu/ccpulse --json state,labels"
JOW="janitor: martinciu/ccpulse#547 $EM"
# jan_owed [<issue JSON>] → fresh_jan's needs-you record owing the label, its
# PR not merged (so the cleanup leaves the record), the issue as given.
jan_owed() {
  fresh_jan; qff_record_write martinciu/ccpulse 547 owed=factory:needs-you
  printf '%s\n' '{"state":"OPEN","headRefName":"547-fix","isCrossRepository":false}' >"$SHIM/pr-view-12.json"
  if [ $# -gt 0 ]; then printf '%s' "$1" >"$SHIM/issue-state-547.json"; fi
  reset_logs
}
jowed() { qff_record_get martinciu/ccpulse 547 owed; }
ghc() { local c; c=$(grep -c -F -- "$1" "$SHIM/gh.log" 2>/dev/null) || true; echo "${c:-0}"; }   # ghc <needle> → gh calls with it

fresh_jan; qff_record_write martinciu/ccpulse 547 owed=factory:needs-you
printf '%s\n' '{"state":"OPEN","headRefName":"547-fix","isCrossRepository":false}' >"$SHIM/pr-view-12.json"
printf '%s' "$L_RETRY" >"$SHIM/issue-state-547.json"; reset_logs; qff_janitor
assert_order "janitor owed: read, then the label on, then factory:retry off" \
  "issue view 547 -R martinciu/ccpulse --json state,labels" "--add-label factory:needs-you" "--remove-label factory:retry"
assert_eq "$(qff_record_get martinciu/ccpulse 547 owed)" "" "janitor owed: the marker is cleared"
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 $EM hand-over finished" "janitor owed: logged"
assert_not_contains "$(logf gh.log)" "issue comment" "janitor owed: no comment"
assert_eq "$(logf osascript.argv)" "" "janitor owed: no notification"
assert_eq "$(logf s.log)" "" "janitor owed: no tmux session"
assert_eq "$(ghc "$JVIEW")|$(ghc "issue edit")" "1|2" "janitor owed: one try per pass (one read of the labels, the two edits)"
assert_true "janitor owed: the record stays (its PR isn't merged)" test -f "$JREC"
reset_logs; qff_janitor
assert_eq "$(ghc "issue view")|$(ghc "issue edit")" "0|0" "janitor owed: once finished, a later pass doesn't ask about the issue again"
jan_owed "$L_RETRY"; out=$(qff_janitor 2>&1); rc=$?
assert_eq "$rc:$out" "0:" "janitor owed: rc 0, silent"

# Review Focus 1: the owner took factory:retry off by hand.
jan_owed '{"state":"OPEN","labels":[{"name":"quick-fix"}]}'; qff_janitor
assert_eq "$(ghc "--add-label factory:needs-you")|$(ghc "--remove-label")|$(jowed)" "1|0|" \
  "janitor owed, RF1: factory:retry taken off by hand -> the label is added, nothing removed, the marker cleared"
jan_owed "$L_BOTH"; qff_janitor
assert_eq "$(ghc "--add-label")|$(ghc "--remove-label factory:retry")|$(jowed)" "0|1|" \
  "janitor owed: factory:needs-you already on -> not added again, factory:retry off, the marker cleared"
jan_owed '{"state":"OPEN","labels":[{"name":"factory:needs-you"}]}'; qff_janitor
assert_eq "$(ghc "issue edit")|$(jowed)" "0|" "janitor owed: both labels already as they should be -> no edit, the marker cleared"
assert_contains "$(flog)" "$JOW hand-over finished" "janitor owed: ... logged as finished"
# The issue's state doesn't matter.
jan_owed '{"state":"CLOSED","labels":[{"name":"factory:retry"}]}'; qff_janitor
assert_eq "$(ghc "--add-label factory:needs-you")|$(ghc "--remove-label factory:retry")|$(jowed)" "1|1|" \
  "janitor owed: a closed issue is finished the same way"
# Label entries that aren't {name: …} are no label, not an unreadable answer.
jan_owed '{"labels":[{}, "factory:needs-you", {"name":"factory:retry"}]}'; qff_janitor
assert_eq "$(ghc "--add-label factory:needs-you")|$(ghc "--remove-label factory:retry")|$(jowed)" "1|1|" \
  "janitor owed: label entries without a name are skipped"

# The labels can't be read: nothing is edited blind.
jan_owed "$L_RETRY"; touch "$SHIM/issue-state.fail"; qff_janitor
assert_eq "$(ghc "$JVIEW")|$(ghc "issue edit")|$(jowed)" "1|0|factory:needs-you" \
  "janitor owed: the read fails -> one try, no edit, still owed"
assert_contains "$(flog)" "$JOW hand-over labels unreadable, retried next pass" "janitor owed: ... logged"
assert_not_contains "$(flog)" "hand-over finished" "janitor owed: ... and not as finished"
for a in '' '[]' '"x"' '{"state":"OPEN"}' '{"state":"OPEN","labels":"factory:retry"}' '{"state":"OPEN","labels":null}'; do
  jan_owed "$a"; qff_janitor
  assert_eq "$(ghc "issue edit")|$(jowed)" "0|factory:needs-you" "janitor owed: the answer '$a' has no list of labels -> no edit, still owed"
  assert_contains "$(flog)" "$JOW hand-over labels unreadable, retried next pass" "janitor owed: ... ('$a') logged"
done
jan_owed "$L_RETRY"; echo 1 >"$SHIM/issue-state.rc"; qff_janitor
assert_eq "$(ghc "issue edit")|$(jowed)" "0|factory:needs-you" "janitor owed: gh answers and fails -> the answer isn't trusted (no edit, still owed)"
assert_contains "$(flog)" "$JOW hand-over labels unreadable, retried next pass" "janitor owed: ... logged"

# The add fails: factory:retry stays (the issue must not look unclaimed).
jan_owed "$L_RETRY"; touch "$SHIM/add-label.factory:needs-you.fail"; qff_janitor
assert_eq "$(ghc "--add-label factory:needs-you")|$(ghc "--remove-label")|$(jowed)" "1|0|factory:needs-you" \
  "janitor owed: the add fails -> one try, factory:retry not removed, still owed"
assert_contains "$(flog)" "$JOW adding factory:needs-you failed, retried next pass" "janitor owed: ... logged"
rm -f "$SHIM/add-label.factory:needs-you.fail"; reset_logs; qff_janitor
assert_eq "$(ghc "--add-label factory:needs-you")|$(ghc "--remove-label factory:retry")|$(jowed)" "1|1|" \
  "janitor owed: ... the next pass finishes it"
assert_contains "$(flog)" "$JOW hand-over finished" "janitor owed: ... logged as finished then"

# The removal fails: tried again next pass, when the issue shows the label on.
jan_owed "$L_RETRY"; touch "$SHIM/remove-label.fail"; qff_janitor
assert_eq "$(ghc "--add-label factory:needs-you")|$(ghc "--remove-label factory:retry")|$(jowed)" "1|1|factory:needs-you" \
  "janitor owed: the removal fails -> still owed"
assert_contains "$(flog)" "$JOW removing factory:retry failed, retried next pass" "janitor owed: ... logged"
assert_not_contains "$(flog)" "hand-over finished" "janitor owed: ... and not as finished"
rm -f "$SHIM/remove-label.fail"; printf '%s' "$L_BOTH" >"$SHIM/issue-state-547.json"; reset_logs; qff_janitor
assert_eq "$(ghc "--add-label")|$(ghc "--remove-label factory:retry")|$(jowed)" "0|1|" \
  "janitor owed: ... the next pass adds nothing, takes factory:retry off and clears the marker"

# The marker can't be cleared: logged, nothing on stderr; the labels are done.
jan_owed "$L_RETRY"; chmod 555 "$QFF_STATE_DIR/runs"; out=$(qff_janitor 2>&1); rc=$?; chmod 755 "$QFF_STATE_DIR/runs"
assert_eq "$rc:$out" "0:" "janitor owed: the record can't be written -> rc 0, silent"
assert_contains "$(flog)" "$JOW record update failed" "janitor owed: ... logged"
assert_eq "$(ghc "--add-label factory:needs-you")|$(ghc "--remove-label factory:retry")|$(jowed)" "1|1|factory:needs-you" \
  "janitor owed: ... the labels are finished, the marker stays for the next pass"

# Not the janitor's to finish: any other outcome, no marker, a bad record id.
for oc in retry running ready merged; do
  jan_owed "$L_RETRY"; qff_record_write martinciu/ccpulse 547 outcome="$oc" attempts=1 retry_at=100; reset_logs; qff_janitor
  assert_eq "$(ghc "issue view")|$(ghc "issue edit")|$(jowed)" "0|0|factory:needs-you" \
    "janitor owed: a record at outcome '$oc' -> the issue isn't read or edited, the marker untouched"
done
jan_owed "$L_RETRY"; qff_record_write martinciu/ccpulse 547 owed=; reset_logs; qff_janitor
assert_eq "$(ghc "issue view")|$(ghc "issue edit")" "0|0" "janitor owed: a needs-you record that owes nothing -> no gh call for its labels"
fresh_jan; rm -f "$JREC"
printf '%s' '{"repo":"martinciu/ccpulse","n":"5x","outcome":"needs-you","owed":"factory:needs-you"}' >"$QFF_STATE_DIR/runs/martinciu__ccpulse__5x.json"
reset_logs; qff_janitor
assert_eq "$(logf gh.log)" "" "janitor owed: a record with a bad issue number -> no gh call at all"

# The factory's own lock is retried first, then the labels.
jan_owed "$L_RETRY"; qff_record_write martinciu/ccpulse 547 locked=1; echo true >"$SHIM/locked-547"; reset_logs; qff_janitor
assert_order "janitor owed: the lock comes off first, then the labels are finished" \
  "$JDEL" "$JVIEW" "--add-label factory:needs-you" "--remove-label factory:retry"
assert_eq "$(cat "$SHIM/locked-547")|$(qff_record_get martinciu/ccpulse 547 locked)|$(jowed)" "false||" \
  "janitor owed: ... unlocked, locked and the marker both cleared"

# The record goes on as it would have: a merged PR is cleaned up all the same.
fresh_jan; qff_record_write martinciu/ccpulse 547 owed=factory:needs-you
printf '%s' "$L_RETRY" >"$SHIM/issue-state-547.json"; reset_logs; qff_janitor
assert_order "janitor owed: the labels are finished, then the merged PR is cleaned up" \
  "--add-label factory:needs-you" "--remove-label factory:retry" "tmux kill-session" "wt -C $JCO remove"
assert_true "janitor owed: ... and the record is deleted as before" test ! -e "$JREC"
assert_contains "$(flog)" "$JOW cleaned up after PR #12" "janitor owed: ... logged as cleaned up"
fresh_jan; qff_record_write martinciu/ccpulse 547 owed=factory:needs-you; touch "$SHIM/issue-state.fail"; reset_logs; qff_janitor
assert_contains "$(flog)" "$JOW hand-over labels unreadable, retried next pass" "janitor owed: the read fails on a record whose PR is merged -> logged"
assert_true "janitor owed: ... and the cleanup still deletes the record" test ! -e "$JREC"

# ─── section: strict mode for the outcome functions ──
echo
echo "strict mode / call shapes (gate, merge, outcomes, janitor)"

cat >"$T/strict-ops.sh" <<'CHILD'
set -euo pipefail
source "$1"
gw=$2 co=$3 sid=$4 started=$5 mode=$6 oid=${7-}
case $mode in
  gate)
    # `gh pr checks` exits 1 inside (no check registered): a plain call survives and passes.
    qff_merge_gate martinciu/ccpulse 547 12 "$gw" 547-fix "$started" "no CI configured" >/dev/null
    echo "gate-plain=pass"
    r=$(qff_merge_gate martinciu/ccpulse 547 12 "$gw" 547-fix "$started" "no CI configured") && echo "gate-oid=$r"
    if r=$(qff_merge_gate martinciu/ccpulse 547 12 "$gw" 547-fix "$started" ""); then echo "gate=pass"; else echo "gate=$r"; fi
    r=$(qff_merge_gate martinciu/gruppo 547 12 "$gw" 547-fix "$started" "") || echo "gate-or=$r"
    ;;
  outcomes)
    qff_record_write martinciu/ccpulse 547 checkout="$co" branch=547-fix outcome=running
    v=$(qff_record_get martinciu/ccpulse 547 branch); echo "get=$v"
    v=$(qff_record_get martinciu/ccpulse 547 pr); echo "get-empty=[$v]"
    v=$(qff_record_get martinciu/ccpulse 999 branch) || echo "get-missing=rc$?"
    qff_notify t x; echo "notify=ok"
    qff_needs_you martinciu/ccpulse 547 factory:needs-you r "$co" 547-fix "$sid" 12; echo "ny-plain=ok"
    r=0; qff_needs_you martinciu/ccpulse 547 factory:bogus r "$co" 547-fix "$sid" 12 2>/dev/null || r=$?; echo "ny-bad=rc$r"
    m=$(qff_merge martinciu/ccpulse 547 12 "$co" 547-fix ccpulse-547 "$oid") && echo "merge=ok" || echo "merge=rc$?:$m"
    m=$(qff_merge martinciu/ccpulse 547 12 "$co" 547-fix ccpulse-547 "") && echo "merge-nooid=ok" || echo "merge-nooid=rc$?:$m"
    qff_recover_orphans && echo "orphans=ok" || echo "orphans=rc$?"
    ;;
  cleanup)
    qff_merge martinciu/ccpulse 547 12 "$co" 547-fix ccpulse-547 "$oid"; echo "merge-plain=ok"
    qff_janitor; echo "janitor-plain=ok"
    ;;
  pr)
    # The PR lock and the watcher, every call against a failing fixture.
    if ! r=$(qff_pr_lock_reason martinciu/ccpulse 12); then echo "lock-reason-if=$r"; fi
    r=$(qff_pr_lock_reason martinciu/ccpulse 12) || echo "lock-reason-or=$r"
    if ! r=$(qff_pr_lock martinciu/ccpulse 547 12); then echo "pr-lock-if=$r"; fi
    r=$(qff_pr_lock martinciu/ccpulse 547 12) || echo "pr-lock-or=$r"
    qff_pr_unlock martinciu/ccpulse 547 || echo "pr-unlock-or=rc$?"
    if ! qff_pr_unlock martinciu/ccpulse 547; then echo "pr-unlock-if=rc1"; fi
    p=$(qff_pr_find martinciu/ccpulse 547) || echo "find-or=rc$?:[$p]"
    if ! p=$(qff_pr_find martinciu/ccpulse 547); then echo "find-if=[$p]"; fi
    qff_pr_watch_round martinciu/ccpulse 547 547 || echo "round-or=rc$?"
    if ! qff_pr_watch_round martinciu/ccpulse 547 547; then echo "round-if=rc1"; fi
    QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_PUSHED=1 QFF_TIMEOUT=3
    qff_pr_watch martinciu/ccpulse 547 547 "$gw" "$$"; echo "watch-plain=rc$?"
    ;;
  pr-ok)
    # The same calls on their way through: the loop finds, locks, reads and records.
    QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_PUSHED=1 QFF_TIMEOUT=10
    qff_pr_watch martinciu/ccpulse 547 547 "$gw" "$$"; echo "watch-plain=rc$?"
    qff_pr_watch_round martinciu/ccpulse 547 547; echo "round-plain=ok"
    p=$(qff_pr_find martinciu/ccpulse 547); echo "find=$p"
    if ! r=$(qff_pr_lock_reason martinciu/ccpulse 12); then echo "lock-reason=$r"; else echo "lock-reason=clean"; fi
    qff_pr_unlock martinciu/ccpulse 547; echo "pr-unlock-plain=ok"
    ;;
esac
echo end
CHILD

new_world
echo true >"$SHIM/locked"   # the pass locked the issue before the run; clear_fixtures keeps this
claimed_issue
pr_locked_in_time 12        # ... and the watcher locked the run's PR in time: the gate's passing world
QFF_MERGEABLE_WAIT=0
SW=$(mk_repo "$T/strictops" martinciu/ccpulse)
git -C "$SW" switch -q -c 547-fix
GSHA=$(git -C "$SW" rev-parse HEAD)
SCO=$(mk_repo "$T/strictops-co" martinciu/ccpulse)
git -C "$SCO" branch -q 547-fix
set_sesh ccpulse "$SCO"
set_pr
run_strict_ops() {
  PATH="$SHIM:$ORIG_PATH" QFF_BIN_DIR="$SHIM/bin" QFF_MERGEABLE_WAIT=0 QFF_NO_MERGE="gruppo dotfiles" \
    "$BASH" "$T/strict-ops.sh" "$LIB" "$SW" "$SCO" "$SID" "$STARTED" "$1" "$GSHA" 2>&1
}

out=$(run_strict_ops gate)
assert_contains "$out" "gate-plain=pass" "strict: gate passes in a plain call although gh pr checks exits 1 inside"
assert_contains "$out" "gate-oid=$GSHA" "strict: a passing gate prints the verified head oid via \$(…) && …"
assert_contains "$out" "gate=checks none" "strict: gate failure under 'if r=\$(…)' -> reason"
assert_contains "$out" "gate-or=no-merge repo" "strict: gate failure under '\$(…) || …' -> reason"
assert_contains "$out" "end" "strict: gate — the script survives"

touch "$SHIM/s.fail" "$SHIM/comment.fail" "$SHIM/osascript.fail" "$SHIM/pr-merge.fail" "$SHIM/working.fail"
out=$(run_strict_ops outcomes)
assert_contains "$out" "get=547-fix" "strict: record write + get"
assert_contains "$out" "get-empty=[]" "strict: record get of an empty field doesn't trip errexit"
assert_contains "$out" "get-missing=rc1" "strict: record get of a missing record -> rc 1, catchable"
assert_contains "$out" "notify=ok" "strict: notify survives osascript failing"
assert_contains "$out" "ny-plain=ok" "strict: needs-you survives s / comment / osascript failing in a plain call"
assert_contains "$out" "ny-bad=rc1" "strict: needs-you with a bad label -> rc 1, catchable"
assert_contains "$out" "merge=rc1:merge failed: X Pull request" "strict: a failed merge -> rc 1 + message via \$(…) && … || …"
assert_contains "$out" "merge-nooid=rc1:merge failed: no verified head" "strict: a merge without a verified head -> rc 1, catchable"
assert_contains "$out" "orphans=rc2" "strict: orphan search failing -> rc 2, catchable"
assert_contains "$out" "end" "strict: outcomes — the script survives"
clear_fixtures

touch "$SHIM/wt.fail" "$SHIM/bd-close.fail" "$SHIM/issue-close.fail"
rm -rf "${QFF_STATE_DIR:?}"
qff_record_write martinciu/ccpulse 547 checkout="$SCO" project=ccpulse branch=547-fix pr=12 outcome=needs-you bead=ccpulse-547
printf '%s\n' "{\"state\":\"MERGED\",\"headRefName\":\"547-fix\",\"headRefOid\":\"$(git -C "$SCO" rev-parse 547-fix)\",\"isCrossRepository\":false}" >"$SHIM/pr-view-12.json"
out=$(run_strict_ops cleanup)
assert_contains "$out" "merge-plain=ok" "strict: merge survives failing cleanup steps in a plain call (rc 0)"
assert_contains "$out" "janitor-plain=ok" "strict: janitor survives failing steps in a plain call"
assert_contains "$(logf wt.log)" "remove --yes --foreground --force-delete 547-fix" "strict: ... having reached wt remove"
assert_contains "$out" "end" "strict: cleanup — the script survives"
clear_fixtures

# the PR lock and the watcher: lock check, lock, unlock, lookup, round and loop
strict_pr_world() {   # a running claim without a PR, its branch pushed, PR 12 not locked
  clear_fixtures; reset_logs
  rm -rf "${QFF_STATE_DIR:?}"
  qff_record_write martinciu/ccpulse 547 outcome=running branch=547
  "$REAL_GIT_BIN" -C "$SW" update-ref refs/remotes/origin/547 HEAD
  echo false >"$SHIM/locked-12"   # this world's default says locked (the issue's)
}
strict_pr_world
touch "$SHIM/pr-lock.fail" "$SHIM/lock.fail" "$SHIM/unlock.fail" "$SHIM/pr-lookup.fail"
out=$(run_strict_ops pr)
assert_eq "$out" $'lock-reason-if=PR lock unavailable\nlock-reason-or=PR lock unavailable\npr-lock-if=PR lock failed\npr-lock-or=PR lock failed\npr-unlock-or=rc1\npr-unlock-if=rc1\nfind-or=rc1:[]\nfind-if=[]\nround-or=rc1\nround-if=rc1\nwatch-plain=rc0\nend' \
  "strict: the PR lock check, lock, unlock, lookup and round against failing fixtures, under 'if ! r=\$(…)', '\$(…) || …' and a bare call guarded by ||; the loop in a plain call: each failure is read, the loop returns 0 at QFF_TIMEOUT, the script reaches its last line"
assert_true "strict: ... the loop having run a failing round of its own" test "$(grep -c -- 'pulls?head=' "$SHIM/gh.log")" -ge 5
strict_pr_world
set_pr_lookup 12; touch "$SHIM/reviews.fail"
out=$(run_strict_ops pr-ok)
assert_eq "$out" $'watch-plain=rc0\nround-plain=ok\nfind=12\nlock-reason=clean\npr-unlock-plain=ok\nend' \
  "strict: the loop, a round, the lookup, the lock check and the unlock on their way through, in plain calls"
assert_eq "$(qff_record_get martinciu/ccpulse 547 pr)|$(qff_record_get martinciu/ccpulse 547 pr_finding)|$(cat "$SHIM/locked-12")" \
  "12|PR comments unavailable|false" "strict: ... the PR was found, locked, read (a finding) and recorded, then unlocked"
"$REAL_GIT_BIN" -C "$SW" update-ref -d refs/remotes/origin/547
rm -rf "${QFF_STATE_DIR:?}"
clear_fixtures

# ─── section: the CLI (bin/quickfix-factory) ──
# The real CLI runs as a child process against the same shims, plus claude /
# scutil / launchctl shims written below. The child gets QFF_BIN_DIR (the `s`
# shim) and QFF_MERGEABLE_WAIT explicitly — the harness doesn't export them —
# and XDG_CONFIG_HOME under the temp HOME, so issue_prepare's slug step finds
# no slm and the branch is the bare issue number.
echo
echo "quickfix-factory (CLI)"

CLI="$REPO/bin/quickfix-factory"
new_world
QFF_MERGEABLE_WAIT=0

#   claude: records its argv (one [item] each) in claude.log and `pwd -P` in
#           claude-cwd.log; runs claude.hook when it exists (something that
#           happens on GitHub during the run); prints claude.out, exits with
#           claude.rc (else 0); with claude.sleep it execs `sleep <n>` instead
#           (the alarm test).
#   scutil: `--get LocalHostName` → $SHIM/hostname.
#   launchctl: logs to launchctl.log; `print` succeeds while launchctl.loaded
#           exists (with a "last exit code = <launchctl.lastexit>" line when
#           that file exists); bootout removes it, bootstrap creates it.
write_cli_shims() {
  cat >"$SHIM/claude" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")" && pwd)
{ printf 'argv:'; printf ' [%s]' "$@"; printf '\n'; } >>"$d/claude.log"
pwd -P >>"$d/claude-cwd.log"
echo "claude $*" >>"$d/calls.log"
[ -x "$d/claude.hook" ] && "$d/claude.hook"
[ -f "$d/claude.sleep" ] && exec sleep "$(cat "$d/claude.sleep")"
[ -f "$d/claude.out" ] && cat "$d/claude.out"
[ -f "$d/claude.rc" ] && exit "$(cat "$d/claude.rc")"
exit 0
SHIM
  cat >"$SHIM/scutil" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")" && pwd)
[ "$*" = "--get LocalHostName" ] || { echo "scutil shim: unsupported args: $*" >&2; exit 99; }
cat "$d/hostname"
SHIM
  cat >"$SHIM/launchctl" <<'SHIM'
#!/opt/homebrew/bin/bash
d=$(cd "$(dirname "$0")" && pwd)
echo "$*" >>"$d/launchctl.log"
echo "launchctl $*" >>"$d/calls.log"
case $1 in
  print)     [ -e "$d/launchctl.loaded" ] && {
               echo "service = …"
               [ -f "$d/launchctl.lastexit" ] && printf '\tlast exit code = %s\n' "$(cat "$d/launchctl.lastexit")"
               exit 0; }
             echo "Could not find service" >&2; exit 113 ;;
  bootout)   rm -f "$d/launchctl.loaded" ;;
  bootstrap) [ -e "$d/launchctl-bootstrap.fail" ] && { echo "Bootstrap failed: 5: Input/output error" >&2; exit 5; }
             touch "$d/launchctl.loaded" ;;
  *)         echo "launchctl shim: unsupported args: $*" >&2; exit 99 ;;
esac
SHIM
  chmod +x "$SHIM/claude" "$SHIM/scutil" "$SHIM/launchctl"
}
write_cli_shims

CR="$T/cli"
CCO=$(mk_repo "$CR" martinciu/ccpulse)          # the primary checkouts
GCO=$(mk_repo "$CR" martinciu/gruppo)
set_sesh ccpulse "$CCO" gruppo "$GCO"
# The run's worktree: a separate repo whose HEAD is known up front (the wt
# shim hands its path out), so the checkout never gains branch 547.
CWT=$(mk_repo "$T/cliwt" martinciu/ccpulse)
git -C "$CWT" switch -q -c 547
git -C "$CWT" -c user.name=t -c user.email=t@t commit -q --allow-empty -m fix
CSHA=$(git -C "$CWT" rev-parse HEAD)
CWT_P=$(cd "$CWT" && pwd -P)
CLI_CWD="$T/cli-cwd"
mkdir -p "$CLI_CWD"
CLI_CWD_P=$(cd "$CLI_CWD" && pwd -P)
TODAY=$(date +%F)
YESTERDAY=$(date -r $(($(date +%s) - 86400)) +%F)
RUNJSON="$QFF_LOG_DIR/runs/$TODAY-martinciu__ccpulse-547.json"
CLI_ENV=()

# claude_says <result text> [jq-filter] → what the headless run prints.
claude_says() {
  jq -nc --arg r "$1" '{type:"result", subtype:"success", is_error:false, result:$r,
    session_id:"x"} | '"${2:-.}" >"$SHIM/claude.out"
}
# cli_pr [jq-filter] → PR #12 as `gh pr view` shows it: this run's PR (head
# 547, same repo, by the owner, created now, open, mergeable, head = the
# worktree's HEAD). The filter says what differs.
cli_pr() {
  jq -nc --arg sha "$CSHA" --arg c "$(iso "$(date +%s)")" \
    '{state:"OPEN", isDraft:false, headRefOid:$sha, headRefName:"547", baseRefName:"main",
      isCrossRepository:false, author:{login:"martinciu", is_bot:false}, createdAt:$c,
      mergeable:"MERGEABLE"} | '"${1:-.}" >"$SHIM/pr-view-12.json"
}
# cli_reset → a fresh pass world: ccpulse#547 is the one eligible issue, its
# run says merge-ready PR #12, the PR lookup by head shows that PR (so the
# watcher beside the run has one to lock), and the gate would pass. PR #12 is
# not locked yet; GitHub will date the pass's lock 2 s after the PR was opened
# (pr_lock_gap), whenever the pass gets to it, so the lock check finds a lock
# that came in time however slowly a loaded machine runs the pass.
cli_reset() {
  clear_fixtures; reset_logs
  rm -f "${SHIM:?}"/claude.* "${SHIM:?}/labels.json" "${SHIM:?}/issue-meta.json" \
    "${SHIM:?}/hostname" "${SHIM:?}/launchctl.loaded" "${SHIM:?}/search.json" "${SHIM:?}/issue-view.json" \
    "${SHIM:?}/comments.after" "${SHIM:?}/graphql.after" "${SHIM:?}/reviews.after" "${SHIM:?}/pr-lookup.after"
  rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"
  echo Studio >"$SHIM/hostname"
  claimed_issue
  set_search "$(issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T00:00:00Z quick-fix)"
  printf '%s\n' "$CWT" >"$SHIM/wt-switch.path"
  claude_says $'did the work\nFACTORY: merge-ready PR #12'
  cli_pr
  set_pr_lookup 12
  pr_lock_gap 12 2
  set_checks 0 "$GREEN"
  printf '%s' "$CSHA" >"$SHIM/pr-head"
  CLI_ENV=()
}
# no_pr → the claim has no pull request: the lookup by head answers []. For a
# case whose run opens none of the claim's (it stops before one, or names a PR
# that isn't this run's): cli_reset's lookup would show PR #12 all the same,
# and the watcher would lock and record it.
no_pr() { echo '[]' >"$SHIM/pr-lookup.json"; }
# gruppo_pr → the lookup shows PR #12 as gruppo's: for a case whose claim is
# martinciu/gruppo#547 (cli_reset's lookup is ccpulse's PR, no match there).
gruppo_pr() { set_pr_lookup 12 '.head.repo.full_name = "martinciu/gruppo"'; }
# pr_later → the claim has no PR yet; a hook opens PR #12 during the run by
# copying pr-lookup.after over pr-lookup.json.
pr_later() { set_pr_lookup 12; mv "$SHIM/pr-lookup.json" "$SHIM/pr-lookup.after"; no_pr; }
# run_cli [args…] → out (stdout), rc, and the child's stderr in $SHIM/cli.err.
run_cli() {
  out=$(cd "$CLI_CWD" && env PATH="$SHIM:$ORIG_PATH" QFF_BIN_DIR="$SHIM/bin" QFF_MERGEABLE_WAIT=0 \
    XDG_CONFIG_HOME="$HOME/.config" ${CLI_ENV[@]+"${CLI_ENV[@]}"} "$CLI" "$@" 2>"$SHIM/cli.err")
  rc=$?
}
# run_cli_bare [args…] → run_cli in a bare env: `env -i`, so no LANG/LC_* at
# all, as under launchd (#477). Only the hermetic suite's own variables pass.
run_cli_bare() {
  out=$(cd "$CLI_CWD" && env -i HOME="$HOME" PATH="$SHIM:$ORIG_PATH" \
    QFF_STATE_DIR="$QFF_STATE_DIR" QFF_LOG_DIR="$QFF_LOG_DIR" QFF_BIN_DIR="$SHIM/bin" QFF_MERGEABLE_WAIT=0 \
    XDG_CONFIG_HOME="$HOME/.config" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
    GIT_TERMINAL_PROMPT=0 GIT_CEILING_DIRECTORIES="$T" ${CLI_ENV[@]+"${CLI_ENV[@]}"} "$CLI" "$@" 2>"$SHIM/cli.err")
  rc=$?
}
rec() { qff_record_get martinciu/ccpulse 547 "$1"; }   # the run record's field
comments() { grep '^issue comment' "$SHIM/gh.log" 2>/dev/null; }
summary() { grep 'pass: martinciu/' "$QFF_LOG_DIR/factory.log" 2>/dev/null | tail -n1 | cut -d' ' -f3-; }
# during_run <shell code> → runs inside the claude shim, i.e. after the claim.
during_run() { printf '#!/opt/homebrew/bin/bash\n%s\n' "$1" >"$SHIM/claude.hook"; chmod +x "$SHIM/claude.hook"; }
# stranger_comments_during_run → bob comments on #547 while the run is going.
stranger_comments_during_run() {
  set_comments 547 bob; mv "$SHIM/comments-547.json" "$SHIM/comments.after"
  during_run "cp '$SHIM/comments.after' '$SHIM/comments-547.json'"
}
# stranger_reviews_during_run → bob reviews PR #12 while the run is going.
stranger_reviews_during_run() {
  set_pr_thread reviews 12 bob; mv "$SHIM/reviews-12.json" "$SHIM/reviews.after"
  during_run "cp '$SHIM/reviews.after' '$SHIM/reviews-12.json'"
}
# stranger_edits_during_run → mallory edits #547's body while the run is going.
stranger_edits_during_run() {
  set_graphql ".userContentEdits.nodes = [{editor: $(actor mallory)}]"; mv "$SHIM/graphql.json" "$SHIM/graphql.after"
  during_run "cp '$SHIM/graphql.after' '$SHIM/graphql.json'"
}

# ── files ──
assert_true "cli: bin/quickfix-factory exists and is executable" test -x "$CLI"
assert_true "cli: bin/_quickfix-factory stays non-executable (sourced)" test ! -x "$LIB"
PLT="$REPO/launchd/com.martinciu.quickfix-factory.plist"
assert_eq "$(plutil -lint "$PLT" 2>&1 | sed 's/.*: //')" "OK" "plist: the tracked template passes plutil -lint"
px() { plutil -extract "$1" raw -o - "$2" 2>/dev/null; }
assert_eq "$(px Label "$PLT")" "com.martinciu.quickfix-factory" "plist: Label"
assert_eq "$(px StartInterval "$PLT")" "600" "plist: StartInterval 600"
assert_eq "$(px AbandonProcessGroup "$PLT")" "true" "plist: AbandonProcessGroup true (the tmux server outlives the job)"
assert_eq "$(px RunAtLoad "$PLT")" "false" "plist: RunAtLoad false"
assert_eq "$(px ProgramArguments.0 "$PLT") $(px ProgramArguments.1 "$PLT")" "/bin/sh -c" "plist: runs through /bin/sh -c"
assert_eq "$(px ProgramArguments.2 "$PLT")" \
  'PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:/opt/homebrew/bin:/usr/bin:/bin" exec /usr/bin/perl -e '"'"'alarm shift; exec @ARGV'"'"' 8100 "$HOME/.local/bin/quickfix-factory"' \
  "plist: explicit PATH incl. the mise shims, execs the linked CLI under an 8100 s pass watchdog"
wd=$(px ProgramArguments.2 "$PLT" | sed -E "s/.*'alarm shift; exec @ARGV' ([0-9]+) .*/\1/")
to=$(env -i HOME=/nohome PATH="$ORIG_PATH" "$BASH" -c 'source "$1"; echo "$QFF_TIMEOUT"' _ "$LIB")
wd_margin="n/a (watchdog '$wd', timeout '$to')"   # non-numeric extraction -> FAIL, not an arithmetic abort
[[ $wd =~ ^[0-9]+$ && $to =~ ^[0-9]+$ ]] && wd_margin=$((10#$wd - 10#$to))
assert_eq "$wd_margin" "900" "plist: the pass watchdog sits 900 s above the default QFF_TIMEOUT"
assert_eq "$(px StandardOutPath "$PLT")|$(px StandardErrorPath "$PLT")" \
  "__HOME__/Library/Logs/quickfix-factory/launchd.out.log|__HOME__/Library/Logs/quickfix-factory/launchd.err.log" \
  "plist: stdout / stderr into the log dir (__HOME__ rendered by install)"

# ── usage ──
cli_reset
run_cli --bogus
assert_eq "$rc" "2" "cli: unknown argument -> exit 2"
run_cli --issue
assert_eq "$rc" "2" "cli: --issue without a value -> exit 2"
run_cli --issue ccpulse547
assert_eq "$rc" "2" "cli: --issue not <owner/repo>#<n> -> exit 2"
run_cli --issue ''
assert_eq "$rc" "2" "cli: --issue '' -> exit 2 (never a whole-queue pass)"
assert_eq "$(logf gh.log)" "" "cli: usage errors call no gh"
assert_true "cli: usage errors take no lock" test ! -e "$QFF_STATE_DIR/lock"

# ── brakes ──
cli_reset
mkdir -p "$QFF_STATE_DIR"; touch "$QFF_STATE_DIR/pause"
run_cli
assert_eq "$rc" "0" "pass: pause file -> exit 0"
assert_eq "$(logf gh.log)" "" "pass: pause file -> no gh calls"
assert_contains "$(flog)" "pass: paused" "pass: pause file -> logged"

cli_reset
CLI_ENV=(QFF_DAILY_CAP=5)
mkdir -p "$QFF_LOG_DIR"
for i in 1 2 3 4 5; do echo "$TODAY 0$i:00:00 start martinciu/ccpulse#$i"; done >"$QFF_LOG_DIR/runs.log"
run_cli
assert_eq "$rc" "0" "pass: cap reached -> exit 0 (QFF_DAILY_CAP=5)"
assert_eq "$(logf gh.log)" "" "pass: cap reached -> no gh calls"
assert_contains "$(flog)" "pass: daily cap reached" "pass: cap reached -> logged"

cli_reset
CLI_ENV=(QFF_DAILY_CAP=5)
set_search
mkdir -p "$QFF_LOG_DIR"
{ for i in 1 2 3 4 5 6; do echo "$YESTERDAY 0$i:00:00 start martinciu/ccpulse#$i"; done
  for i in 1 2 3 4; do echo "$TODAY 0$i:00:00 start martinciu/ccpulse#$i"; done
  echo "$TODAY 05:00:00 note martinciu/ccpulse#9"; } >"$QFF_LOG_DIR/runs.log"
run_cli
assert_eq "$rc" "0" "pass: QFF_DAILY_CAP=5, cap counts only today's start lines -> 4 today (+ yesterday's 6) -> not capped"
assert_contains "$(logf gh.log)" "search issues --owner martinciu --label quick-fix" \
  "pass: ... and the pass goes on to the queue"

cli_reset
CLI_ENV=(QFF_DAILY_CAP=abc)
run_cli
assert_eq "$rc" "1" "pass: a non-numeric QFF_DAILY_CAP -> exit 1 (factory failure)"
assert_eq "$(logf gh.log)" "" "pass: ... before any gh call"
CLI_ENV=(QFF_TIMEOUT=0)
run_cli
assert_eq "$rc" "1" "pass: QFF_TIMEOUT 0 (no alarm at all) -> exit 1"
assert_eq "$(logf gh.log)" "" "pass: ... before any gh call"

cli_reset
CLI_ENV=(QFF_DAILY_CAP=0)
run_cli
assert_eq "$rc" "0" "pass: QFF_DAILY_CAP=0 with no runs.log yet -> exit 0 (capped)"
assert_eq "$(logf gh.log)" "" "pass: ... no gh calls"
assert_contains "$(flog)" "pass: daily cap reached" "pass: ... logged"

# A log dir that can't be searched hides runs.log: unreadable (rc 2 of the cap
# check), never "no starts today".
cli_reset
CLI_ENV=(QFF_DAILY_CAP=5)
mkdir -p "$QFF_LOG_DIR"; chmod 000 "$QFF_LOG_DIR"
run_cli
assert_eq "$rc" "1" "pass: an unsearchable log dir -> exit 1 (runs.log unreadable), not a fresh start (with QFF_DAILY_CAP=5)"
assert_eq "$(logf gh.log)" "" "pass: ... before any gh call"
chmod 755 "$QFF_LOG_DIR"

# No cap by default: today's starts don't stop the pass.
cli_reset
set_search
mkdir -p "$QFF_LOG_DIR"
for i in 1 2 3 4 5 6; do echo "$TODAY 0$i:00:00 start martinciu/ccpulse#$i"; done >"$QFF_LOG_DIR/runs.log"
run_cli
assert_contains "$(logf gh.log)" "search issues --owner martinciu --label quick-fix" \
  "pass: QFF_DAILY_CAP unset, 6 starts today -> no cap, the pass goes on to the queue"
assert_not_contains "$(flog)" "daily cap reached" "pass: ... no 'daily cap reached'"

cli_reset
set_search
mkdir -p "$QFF_LOG_DIR"
for i in 1 2 3 4 5 6; do echo "$TODAY 0$i:00:00 start martinciu/ccpulse#$i"; done >"$QFF_LOG_DIR/runs.log"
CLI_ENV=(QFF_DAILY_CAP=)
run_cli
assert_contains "$(logf gh.log)" "search issues --owner martinciu --label quick-fix" \
  "pass: QFF_DAILY_CAP= (set, empty), 6 starts today -> no cap, the pass goes on to the queue"
assert_not_contains "$(flog)" "daily cap reached" "pass: ... no 'daily cap reached'"

cli_reset
mkdir -p "$QFF_LOG_DIR"
for i in 1 2; do echo "$TODAY 0$i:00:00 start martinciu/ccpulse#$i"; done >"$QFF_LOG_DIR/runs.log"
CLI_ENV=(QFF_DAILY_CAP=2)
run_cli
assert_eq "$rc" "0" "pass: QFF_DAILY_CAP=2 with 2 starts today -> exit 0"
assert_eq "$(logf gh.log)" "" "pass: ... no gh calls"
assert_contains "$(flog)" "pass: daily cap reached (2)" "pass: ... 'daily cap reached (2)' logged"

cli_reset
CLI_ENV=("QFF_DAILY_CAP= ")
run_cli
assert_eq "$rc" "1" "pass: QFF_DAILY_CAP=' ' (a space, not empty) -> exit 1 (bad knob)"
assert_eq "$(logf gh.log)" "" "pass: ... before any gh call"

# No cap → runs.log is never read by the brake: an unsearchable log dir
# doesn't stop the pass there. A live lock stops it at the next brake (exit 0),
# so the exit code tells which brake fired: the cap brake reading runs.log
# would exit 1 (runs.log unreadable). The lock, not gh: with the log dir
# unwritable the pass would stop at `mkdir runs` before its first gh call.
cli_reset
mkdir -p "$QFF_STATE_DIR/lock"
sleep 30 & LPID=$!
echo "$LPID" >"$QFF_STATE_DIR/lock/pid"
mkdir -p "$QFF_LOG_DIR"; chmod 000 "$QFF_LOG_DIR"
run_cli
chmod 755 "$QFF_LOG_DIR"
kill "$LPID" 2>/dev/null; wait "$LPID" 2>/dev/null
assert_eq "$rc" "0" "pass: no cap + an unsearchable log dir -> the cap brake doesn't read runs.log (the pass reaches the lock brake: exit 0, not 1)"
assert_eq "$(logf gh.log)" "" "pass: ... no gh calls"

cli_reset
echo Laptop >"$SHIM/hostname"
run_cli
assert_eq "$rc" "1" "pass: not the Studio -> exit 1"
assert_eq "$(logf gh.log)" "" "pass: not the Studio -> no gh calls"
assert_contains "$(flog)" "not the Studio: Laptop" "pass: not the Studio -> logged"
assert_true "pass: not the Studio -> no lock taken" test ! -e "$QFF_STATE_DIR/lock"

# A tool missing from PATH is the factory failing, never an issue failing.
# The PATH is the shims plus a farm of links to named system tools, never a
# system directory: a real claude installed there must not be reachable.
cli_reset
NOCLAUDE="$T/no-claude-bin"
rm -rf "$NOCLAUDE"; mkdir -p "$NOCLAUDE"
for tool in jq git perl uuidgen readlink dirname mkdir rm date awk cat mktemp stat tr head tail grep sed sleep id; do
  if p=$(PATH="$ORIG_PATH" command -v "$tool"); then ln -s "$p" "$NOCLAUDE/$tool"; fi
done
mv "$SHIM/claude" "$SHIM/claude.off"
if PATH="$SHIM:$NOCLAUDE" command -v claude >/dev/null 2>&1; then
  rc=refused; echo "  (a claude is reachable without the shim; the CLI was not run)"
else
  CLI_ENV=(PATH="$SHIM:$NOCLAUDE")
  run_cli
fi
mv "$SHIM/claude.off" "$SHIM/claude"
assert_eq "$rc" "1" "pass: claude missing from PATH -> exit 1"
assert_eq "$(logf gh.log)" "" "pass: claude missing -> no gh call, no claim"
assert_contains "$(flog)" "missing tool: claude" "pass: claude missing -> logged 'missing tool: <names>'"
assert_eq "$(flog | grep -c 'missing tool:')" "1" "pass: claude missing -> one missing-tool line"
assert_not_contains "$(flog)" "missing tool: claude " "pass: claude missing -> claude is the only tool missing"
assert_true "pass: claude missing -> the lock is released" test ! -e "$QFF_STATE_DIR/lock"

cli_reset
mkdir -p "$QFF_STATE_DIR/lock"
sleep 30 &
LPID=$!
echo "$LPID" >"$QFF_STATE_DIR/lock/pid"
run_cli
assert_eq "$rc" "0" "pass: lock held by a live pid -> exit 0"
assert_eq "$(logf gh.log)" "" "pass: lock held by a live pid -> no gh calls"
assert_eq "$(cat "$QFF_STATE_DIR/lock/pid" 2>/dev/null)" "$LPID" "pass: lock held -> the other pass's lock is left in place"
# A live pid written before the last boot belongs to some other process now.
touch -t 200001010000 "$QFF_STATE_DIR/lock/pid"
set_search
run_cli
assert_eq "$rc" "0" "pass: a lock from before the last boot is stale (live but recycled pid) -> exit 0"
assert_contains "$(logf gh.log)" "search issues --owner martinciu --label quick-fix" \
  "pass: ... the pass took the lock and went on"
kill "$LPID" 2>/dev/null; wait "$LPID" 2>/dev/null

cli_reset
set_search
sleep 0 &
DPID=$!
wait "$DPID"
mkdir -p "$QFF_STATE_DIR/lock"; echo "$DPID" >"$QFF_STATE_DIR/lock/pid"
run_cli
assert_eq "$rc" "0" "pass: stale lock -> exit 0"
assert_contains "$(logf gh.log)" "search issues --owner martinciu --label quick-fix" \
  "pass: stale lock -> removed, pass continues (gh search called)"
assert_contains "$(flog)" "stale lock" "pass: stale lock -> logged"
assert_true "pass: the pass releases its lock on exit" test ! -e "$QFF_STATE_DIR/lock"

cli_reset
mkdir -p "$QFF_STATE_DIR/lock"
set_search
run_cli
assert_eq "$rc" "0" "pass: a lock dir without a pid file is stale -> exit 0"
assert_contains "$(logf gh.log)" "search issues --owner martinciu --label quick-fix" "pass: ... and the pass goes on"

# The quota check: after the pick, before the claim. A skip claims nothing.
cli_reset
set_quota '.percent_7d = 96 | .minutes_to_reset_7d = 600'      # limit 95
run_cli
assert_eq "$rc" "0" "pass: over the quota line -> exit 0"
assert_contains "$(flog)" "pass: quota 96% ≥ 95% (10h to reset) $EM skipping martinciu/ccpulse#547" \
  "pass: ... logged with the picked issue"
assert_not_contains "$(logf gh.log)" "issue edit" "pass: ... no claim, no label"
assert_not_contains "$(logf gh.log)" "label list" "pass: ... no label list either"
assert_true "pass: ... no runs.log start line (no start counted)" test ! -s "$QFF_LOG_DIR/runs.log"
assert_true "pass: ... no run record" test ! -e "$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json"
assert_eq "$(logf claude.log)" "" "pass: ... no headless run"
assert_eq "$(summary)" "" "pass: ... no pass summary line"
assert_eq "$(_qff_last_pass_json)" "null" "pass: ... and status's last_pass doesn't take the skip line for a pass"
assert_true "pass: ... the lock is released" test ! -e "$QFF_STATE_DIR/lock"

cli_reset
set_quota '.minutes_to_reset_7d = 0'
run_cli
assert_eq "$rc" "0" "pass: quota data from before the weekly reset -> exit 0"
assert_contains "$(flog)" "pass: quota data predates the weekly reset $EM skipping martinciu/ccpulse#547" "pass: ... logged"
assert_not_contains "$(logf gh.log)" "issue edit" "pass: ... no claim"

cli_reset
set_quota ".quota_updated_at = \"$(ago 18000)\""
run_cli
assert_eq "$rc" "0" "pass: quota data 5 h old -> exit 0"
assert_contains "$(flog)" "pass: quota data 5h old (max 4h) $EM skipping martinciu/ccpulse#547" "pass: ... logged"
assert_not_contains "$(logf gh.log)" "issue edit" "pass: ... no claim"

cli_reset
touch "$SHIM/ccpulse.fail"
run_cli
assert_eq "$rc" "1" "pass: ccpulse failing -> exit 1 (the factory can't see its own brake)"
assert_contains "$(flog)" "pass: quota unavailable (ccpulse failed: rc 1) $EM skipping martinciu/ccpulse#547" "pass: ... logged"
assert_not_contains "$(logf gh.log)" "issue edit" "pass: ... no claim"
assert_contains "$(logf gh.log)" "search issues --owner martinciu --label factory:working" \
  "pass: ... orphan recovery still ran (ccpulse gates only the claim)"
assert_true "pass: ... the lock is released" test ! -e "$QFF_STATE_DIR/lock"

cli_reset
run_cli
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --add-label factory:working" \
  "pass: under the quota line -> the pass claims as before"
assert_order "pass: the quota check runs after the queue pick, before the labels and the claim" \
  "gh search issues --owner martinciu --label quick-fix" "ccpulse status --json" "gh label list" \
  "gh issue edit 547 -R martinciu/ccpulse --add-label factory:working"
assert_eq "$(grep -c '^ccpulse ' "$SHIM/calls.log")" "1" "pass: ... ccpulse is asked once per pass"

cli_reset
set_quota '.percent_7d = 96 | .minutes_to_reset_7d = 600'
issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T00:00:00Z quick-fix >"$SHIM/issue-view.json"
run_cli --issue martinciu/ccpulse#547
assert_eq "$rc" "0" "pass: --issue over the quota line -> exit 0"
assert_contains "$(flog)" "pass: quota 96% ≥ 95% (10h to reset) $EM skipping martinciu/ccpulse#547" \
  "pass: --issue is gated like a queue pass"
assert_not_contains "$(logf gh.log)" "issue edit" "pass: --issue ... no claim"

cli_reset
set_search
run_cli
assert_eq "$rc" "0" "pass: empty queue -> exit 0"
assert_not_contains "$(logf calls.log)" "ccpulse" "pass: empty queue -> ccpulse is never asked"

# A bad QFF_QUOTA_* knob stops only the claim. It is not a brake before the
# lock: that would silently stop orphan recovery and the janitor too.
cli_reset
CLI_ENV=(QFF_QUOTA_HEADROOM=abc)
run_cli
assert_eq "$rc" "1" "pass: a bad QFF_QUOTA_HEADROOM -> exit 1"
assert_contains "$(flog)" "pass: quota unavailable (bad QFF_QUOTA_HEADROOM (abc)) $EM skipping martinciu/ccpulse#547" \
  "pass: ... logged as quota unavailable, with the picked issue"
assert_contains "$(logf gh.log)" "search issues --owner martinciu --label factory:working" \
  "pass: ... orphan recovery still ran"
assert_not_contains "$(logf gh.log)" "issue edit" "pass: ... no claim"
assert_eq "$(logf ccpulse.log)" "" "pass: ... ccpulse is not called on a bad knob"
assert_true "pass: ... the lock is released" test ! -e "$QFF_STATE_DIR/lock"

# ── queue ──
cli_reset
set_search
run_cli
assert_eq "$rc" "0" "pass: nothing eligible -> exit 0"
assert_not_contains "$(logf gh.log)" "--add-label" "pass: nothing eligible -> no claim"
assert_contains "$(flog)" "pass: nothing eligible" "pass: nothing eligible -> logged"
assert_true "pass: nothing eligible -> no runs.log start line" test ! -s "$QFF_LOG_DIR/runs.log"

# The janitor runs every pass, between orphan recovery and the queue: a
# handed-off record makes it ask for that branch's merged PR.
cli_reset
set_search
qff_record_write martinciu/ccpulse 500 checkout="$CCO" project=ccpulse branch=500-fix outcome=ready
run_cli
assert_order "pass: orphan recovery, then the janitor, then the queue" \
  "gh search issues --owner martinciu --label factory:working" \
  "gh pr list -R martinciu/ccpulse --head 500-fix --state merged" \
  "gh search issues --owner martinciu --label quick-fix"

cli_reset
touch "$SHIM/search.fail"
run_cli
assert_eq "$rc" "1" "pass: the queue search failing -> exit 1 (factory failure)"
assert_not_contains "$(logf gh.log)" "--add-label" "pass: search failing -> no claim"

cli_reset
touch "$SHIM/working.fail"
qff_record_write martinciu/ccpulse 500 checkout="$CCO" project=ccpulse branch=500-fix outcome=ready
run_cli
assert_eq "$rc" "1" "pass: the orphan search failing -> exit 1 (factory failure: gh outage / expired auth)"
assert_contains "$(flog)" "pass: orphan search failed" "pass: orphan search failing -> logged"
assert_contains "$(logf gh.log)" "pr list -R martinciu/ccpulse --head 500-fix --state merged" \
  "pass: orphan search failing -> the janitor still runs"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "pass: orphan search failing -> no new issue this pass"
assert_not_contains "$(logf gh.log)" "--add-label" "pass: orphan search failing -> no claim"

# ── merge-ready, may merge ──
cli_reset
run_cli
assert_eq "$rc" "0" "pass: merge-ready in ccpulse -> exit 0"
assert_order "pass: merge-ready in ccpulse -> claim, then pr merge, then factory:working removed" \
  "gh issue edit 547 -R martinciu/ccpulse --add-label factory:working" \
  "gh pr merge 12" \
  "gh issue edit 547 -R martinciu/ccpulse --remove-label factory:working"
assert_order "pass: ... with the claude run between the claim and the merge" \
  "gh issue edit 547 -R martinciu/ccpulse --add-label factory:working" "claude -p" "gh pr merge 12"
assert_contains "$(logf gh.log)" "pr merge 12 -R martinciu/ccpulse --squash --match-head-commit $CSHA" \
  "pass: the merge pins the head the gate verified (--match-head-commit <oid>)"
cl=$(logf claude.log)
CSID=$(printf '%s' "$cl" | sed -nE 's/.*\[--session-id\] \[([^]]*)\].*/\1/p')
assert_true "pass: the session id is a lowercase UUID" \
  bash -c '[[ $1 =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]' _ "$CSID"
assert_eq "$cl" "argv: [-p] [/mc:factory 547] [--session-id] [$CSID] [--permission-mode] [auto] [--output-format] [json]" \
  "pass: claude got -p '/mc:factory 547' --session-id <uuid> --permission-mode auto --output-format json"
assert_eq "$(logf claude-cwd.log)" "$CWT_P" "pass: claude runs in the worktree"
assert_eq "$(grep -sF 'pr merge' "$SHIM/gh-cwd.log" | cut -f1)" "$CLI_CWD_P" \
  "pass: the pass itself never leaves its cwd (pr merge from the launch dir)"
assert_eq "$(grep -sF ' remove ' "$SHIM/wt-cwd.log" | cut -f1)" "$CLI_CWD_P" \
  "pass: ... nor does wt remove run from inside the worktree"
assert_eq "$(grep -sF -- '--remove-label factory:working' "$SHIM/gh-cwd.log" | cut -f1)" "$CLI_CWD_P" \
  "pass: ... nor the label removal"
assert_eq "$(grep -c " start " "$QFF_LOG_DIR/runs.log" 2>/dev/null)" "1" "pass: runs.log gained one start line"
assert_true "pass: ... '<date> <time> start <owner/repo>#<n>' dated today" \
  grep -sEq "^$TODAY [0-9]{2}:[0-9]{2}:[0-9]{2} start martinciu/ccpulse#547\$" "$QFF_LOG_DIR/runs.log"
assert_contains "$(logf wt.log)" "-C $CCO switch --create --no-cd --format=json 547" \
  "pass: the worktree via wt switch --create --no-cd --format=json <branch>"
assert_contains "$(logf gh.log)" "label list -R martinciu/ccpulse --json name --limit 200" "pass: labels listed in the claimed repo"
assert_eq "$(grep -sc '^label create' "$SHIM/gh.log")" "5" "pass: the five missing labels created"
assert_contains "$(logf gh.log)" "label create factory:merged -R martinciu/ccpulse --color 6f42c1 --description quickfix-factory merged the PR itself" \
  "pass: factory:merged created (purple, like GitHub's merged)"
assert_contains "$(logf gh.log)" "label create factory:retry -R martinciu/ccpulse --color c5def5 --description quickfix-factory: infrastructure failure $EM resumes after a cooldown" \
  "pass: factory:retry created (light blue)"
assert_not_contains "$(logf gh.log)" "label edit" "pass: never edits a label"
assert_true "pass: the run's JSON saved under runs/<date>-<owner>__<repo>-<n>.json" cmp -s "$RUNJSON" "$SHIM/claude.out"
assert_true "pass: ... and its stderr beside it (.err)" test -f "${RUNJSON%.json}.err"
rec outcome >/dev/null 2>&1; assert_eq "$?" "1" "pass: merged -> the run record is deleted"
assert_contains "$(logf bd-closed)" "ccpulse-547" "pass: merged -> the bead is closed (qff_merge ran its cleanup)"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=merged rc=0 reason=merged PR #12" \
  "pass: one summary line in factory.log"
assert_order "pass: merged -> factory:merged added, then factory:working removed" \
  "gh pr merge 12" "gh issue edit 547 -R martinciu/ccpulse --add-label factory:merged" \
  "gh issue edit 547 -R martinciu/ccpulse --remove-label factory:working"
assert_not_contains "$(logf gh.log)" "--add-label factory:ready" "pass: merged -> no factory:ready"
assert_not_contains "$(logf gh.log)" "--add-label factory:needs-you" "pass: merged -> no factory:needs-you"
assert_true "pass: the lock is released" test ! -e "$QFF_STATE_DIR/lock"
assert_eq "$(logf s.log)" "" "pass: merged -> no tmux session"
assert_eq "$(cat "$SHIM/cli.err")" "" "pass: merged -> nothing on stderr"

# factory:merged can't be added: the merge and its cleanup stand, the issue
# is closed, factory:working still comes off.
cli_reset
touch "$SHIM/add-label.factory:merged.fail"
run_cli
assert_eq "$rc" "0" "pass: factory:merged failing -> still exit 0"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=merged rc=0 reason=merged PR #12" \
  "pass: factory:merged failing -> still outcome=merged"
assert_contains "$(flog)" "cleanup: label factory:merged not added" "pass: factory:merged failing -> logged"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --remove-label factory:working" \
  "pass: factory:merged failing -> factory:working still removed (the issue is closed)"
assert_contains "$(logf bd-closed)" "ccpulse-547" "pass: factory:merged failing -> the cleanup still ran"
rec outcome >/dev/null 2>&1; assert_eq "$?" "1" "pass: factory:merged failing -> the run record is still deleted"

# Labels: only the missing ones are created.
cli_reset
echo '[{"name":"factory:working"},{"name":"bug"},{"name":"factory:ready"}]' >"$SHIM/labels.json"
run_cli
assert_eq "$(grep -s '^label create' "$SHIM/gh.log" | cut -d' ' -f3 | tr '\n' ' ')" "factory:needs-you factory:merged factory:retry " \
  "pass: labels -> only the missing ones are created"
cli_reset
touch "$SHIM/label-list.fail"
run_cli
assert_eq "$rc" "1" "pass: labels unreadable -> exit 1"
assert_not_contains "$(logf gh.log)" "--add-label" "pass: labels unreadable -> nothing claimed"
cli_reset
touch "$SHIM/label-create.fail"
run_cli
assert_eq "$rc" "1" "pass: a label can't be created -> exit 1"
assert_not_contains "$(logf gh.log)" "--add-label" "pass: label create failing -> nothing claimed"

# The claim failing ends the pass with nothing else done.
cli_reset
touch "$SHIM/add-label.factory:working.fail"
run_cli
assert_eq "$rc" "1" "pass: the claim failing -> exit 1"
assert_true "pass: claim failing -> no runs.log start line" test ! -s "$QFF_LOG_DIR/runs.log"
rec outcome >/dev/null 2>&1; assert_eq "$?" "1" "pass: claim failing -> no run record"
assert_eq "$(logf claude.log)" "" "pass: claim failing -> no run"
assert_not_contains "$(logf gh.log)" "--remove-label" "pass: claim failing -> no label removal"

# The claim-time run record can't be written (a file where the runs dir should
# be): the headless run never starts, the issue goes to the owner as it is.
cli_reset
mkdir -p "$QFF_STATE_DIR"; : >"$QFF_STATE_DIR/runs"
run_cli
assert_eq "$rc" "1" "pass: the claim-time run record can't be written -> exit 1 (factory failure)"
assert_eq "$(logf claude.log)" "" "pass: run record unavailable -> no claude run"
assert_not_contains "$(logf wt.log)" "switch" "pass: run record unavailable -> no worktree"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --add-label factory:working" "pass: run record unavailable -> the issue was claimed"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --add-label factory:needs-you" "pass: run record unavailable -> factory:needs-you"
assert_contains "$(comments)" "quickfix-factory: run record unavailable" "pass: run record unavailable -> one comment with that reason"
assert_not_contains "$(comments)" "/pull/" "pass: run record unavailable -> the comment links no PR"
assert_eq "$(logf s.log)" "" "pass: run record unavailable -> no tmux (no session to resume)"
assert_order "pass: run record unavailable -> claim, then needs-you, then factory:working removed" \
  "gh issue edit 547 -R martinciu/ccpulse --add-label factory:working" \
  "gh issue edit 547 -R martinciu/ccpulse --add-label factory:needs-you" \
  "gh issue edit 547 -R martinciu/ccpulse --remove-label factory:working"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=needs-you rc=- reason=run record unavailable" \
  "pass: run record unavailable -> summary line (no run: rc=-)"
assert_true "pass: run record unavailable -> the lock is released" test ! -e "$QFF_STATE_DIR/lock"

# ── merge-ready, not merged ──
cli_reset
run_cli --no-merge
assert_eq "$rc" "0" "pass: --no-merge -> exit 0"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --add-label factory:ready" "pass: --no-merge -> factory:ready"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: --no-merge -> no pr merge"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --remove-label factory:working" "pass: --no-merge -> factory:working removed"
CSID=$(sed -nE 's/.*\[--session-id\] \[([^]]*)\].*/\1/p' "$SHIM/claude.log" 2>/dev/null)
assert_eq "$(rec outcome)|$(rec pr)|$(rec branch)|$(rec worktree)|$(rec session_id)|$(rec bead)|$(rec project)|$(rec checkout)" \
  "ready|12|547|$CWT|$CSID|ccpulse-547|ccpulse|$CCO" "pass: --no-merge -> the record holds outcome ready and everything known"
assert_true "pass: ... and its start epoch" bash -c '[[ $1 =~ ^[1-9][0-9]+$ ]]' _ "$(rec started)"
assert_contains "$(logf s.log)" "S_CLAUDE_CMD=claude --resume $CSID" "pass: ready -> tmux resumes the run's session"
assert_eq "$(comments)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: ready to merge $EM https://github.com/martinciu/ccpulse/pull/12" \
  "pass: ready -> one issue comment '🏭 quickfix-factory: <reason> — <PR link>'"
assert_contains "$(logf osascript.args)" "martinciu/ccpulse#547: ready to merge $EM tmux ccpulse/547" "pass: ready -> notified 'ready to merge'"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=ready rc=0 reason=ready to merge" "pass: --no-merge -> summary line"

cli_reset
set_search "$(issue_obj martinciu/gruppo 547 martinciu 2026-11-01T00:00:00Z quick-fix)"; gruppo_pr
CLI_ENV=(QFF_NO_MERGE="gruppo dotfiles")
run_cli
assert_eq "$rc" "0" "pass: merge-ready in gruppo (on QFF_NO_MERGE) -> exit 0"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/gruppo --add-label factory:ready" "pass: merge-ready in gruppo (on QFF_NO_MERGE) -> factory:ready"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: merge-ready in gruppo (on QFF_NO_MERGE) -> no pr merge"
assert_not_contains "$(logf gh.log)" "pr checks" "pass: merge-ready in gruppo (on QFF_NO_MERGE) -> no gate either"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/gruppo --remove-label factory:working" "pass: gruppo (on QFF_NO_MERGE) -> factory:working removed"
assert_eq "$(comments)" "issue comment 547 -R martinciu/gruppo --body 🏭 quickfix-factory: ready to merge $EM https://github.com/martinciu/gruppo/pull/12" \
  "pass: merge-ready in gruppo (on QFF_NO_MERGE) -> one issue comment with the reason and the PR link"
assert_not_contains "$(logf gh.log)" "git/trees" "pass: merge-ready in gruppo (on QFF_NO_MERGE) -> the hold is not evaluated"
cli_reset
set_search "$(issue_obj martinciu/gruppo 547 martinciu 2026-11-01T00:00:00Z quick-fix)"; gruppo_pr
run_cli
assert_eq "$rc" "0" "pass: merge-ready in gruppo, default QFF_NO_MERGE -> exit 0"
assert_not_contains "$(logf gh.log)" "--add-label factory:ready" "pass: merge-ready in gruppo, default QFF_NO_MERGE -> not factory:ready (the gate decides)"
assert_contains "$(logf gh.log)" "pr checks 12 -R martinciu/gruppo" "pass: merge-ready in gruppo, default QFF_NO_MERGE -> the gate runs"
assert_contains "$(logf gh.log)" "pr merge 12 -R martinciu/gruppo --squash" "pass: ... merged through the gate"
assert_eq "$(summary)" "pass: martinciu/gruppo#547 outcome=merged rc=0 reason=merged PR #12" "pass: ... summary: merged, no no-merge short-circuit"

# The run's PR number is untrusted: a PR whose head isn't this run's branch
# drives nothing.
cli_reset
cli_pr '.headRefName = "999-other"'; no_pr
stranger_reviews_during_run
run_cli
assert_eq "$rc" "0" "pass: merge-ready naming someone else's PR -> exit 0"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: ... no pr merge"
assert_not_contains "$(logf gh.log)" "pr checks" "pass: ... never reaches the gate"
assert_contains "$(logf gh.log)" "--add-label factory:needs-you" "pass: ... needs-you"
assert_contains "$(flog)" "pr #12 ignored: head 999-other" "pass: ... logged 'pr #<N> ignored: head <x>'"
assert_eq "$(rec pr)" "" "pass: ... the record keeps no pr"
assert_not_contains "$(comments)" "/pull/12" "pass: ... the comment links no PR"
assert_not_contains "$(logf gh.log)" "pulls/12/" "pass: ... a PR the run merely named is never read (no pulls/12/ call)"
assert_not_contains "$(logf gh.log)" "issues/12/comments" "pass: ... nor its issue-comment thread"
assert_not_contains "$(comments)" "PR review by" "pass: ... a stranger's review on it is not the reason"
assert_not_contains "$(comments)" "PR comments unavailable" "pass: ... and the PR thread is not reported unavailable"
cli_reset
cli_pr '.isCrossRepository = true'; no_pr
run_cli
assert_not_contains "$(logf gh.log)" "pr merge" "pass: merge-ready naming a fork PR -> no pr merge"
assert_eq "$(rec pr)" "" "pass: fork PR -> the record keeps no pr"
cli_reset
cli_pr '.headRefName = "999-other"'; no_pr
run_cli --no-merge
assert_contains "$(logf gh.log)" "--add-label factory:needs-you" "pass: --no-merge with someone else's PR -> needs-you, not ready"
assert_not_contains "$(logf gh.log)" "--add-label factory:ready" "pass: ... never factory:ready"

# Gate and merge failures become needs-you.
cli_reset
set_checks 0 '[{"bucket":"fail"}]'
run_cli
assert_eq "$rc" "0" "pass: gate fails -> exit 0"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: gate fails -> no pr merge"
assert_contains "$(comments)" "quickfix-factory: gate: checks fail" "pass: gate fails -> needs-you naming the failed condition"
assert_eq "$(rec outcome)" "needs-you" "pass: gate fails -> record outcome needs-you"
cli_reset
touch "$SHIM/pr-merge.fail"
run_cli
assert_eq "$rc" "0" "pass: the merge fails -> exit 0"
assert_contains "$(comments)" "merge failed: X Pull request martinciu/ccpulse#12 is not mergeable" \
  "pass: the merge fails -> needs-you with 'merge failed: <first stderr line>'"
assert_eq "$(logf bd-closed)" "" "pass: the merge fails -> no cleanup (bead open)"
assert_eq "$(rec outcome)" "needs-you" "pass: the merge fails -> record kept, outcome needs-you"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "pass: the merge fails -> factory:working removed"

# Strangers' input since the claim: re-checked after every run, before any
# outcome. It overrides merge-ready (no gate, no factory:ready).
cli_reset
set_search "$(issue_obj martinciu/gruppo 547 martinciu 2026-11-01T00:00:00Z quick-fix)"; gruppo_pr
CLI_ENV=(QFF_NO_MERGE="gruppo dotfiles")
stranger_comments_during_run
run_cli
assert_eq "$rc" "0" "pass: a foreign comment during the run (no-merge repo, merge-ready) -> exit 0"
assert_contains "$(comments)" "quickfix-factory: untrusted input since claim: comment by bob" \
  "pass: ... needs-you 'untrusted input since claim: comment by bob'"
assert_not_contains "$(logf gh.log)" "--add-label factory:ready" "pass: ... never factory:ready"
assert_eq "$(qff_record_get martinciu/gruppo 547 outcome)" "needs-you" "pass: ... record outcome needs-you"
cli_reset
set_search "$(issue_obj martinciu/gruppo 547 martinciu 2026-11-01T00:00:00Z quick-fix)"; gruppo_pr
CLI_ENV=(QFF_NO_MERGE="gruppo dotfiles")
stranger_edits_during_run
run_cli
assert_contains "$(comments)" "quickfix-factory: untrusted input since claim: edited by mallory" \
  "pass: an edit by a stranger during the run -> needs-you 'untrusted input since claim: edited by mallory'"
assert_not_contains "$(logf gh.log)" "--add-label factory:ready" "pass: ... never factory:ready"
cli_reset
stranger_comments_during_run
run_cli --no-merge
assert_contains "$(comments)" "untrusted input since claim: comment by bob" "pass: --no-merge + a foreign comment -> needs-you"
assert_not_contains "$(logf gh.log)" "--add-label factory:ready" "pass: --no-merge + a foreign comment -> never factory:ready"
cli_reset
stranger_comments_during_run
run_cli
assert_contains "$(comments)" "untrusted input since claim: comment by bob" "pass: may-merge repo + a foreign comment -> needs-you"
assert_not_contains "$(logf gh.log)" "pr checks" "pass: ... the gate is never reached"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: ... no pr merge"
cli_reset; no_pr
claude_says "FACTORY: stopped $EM Step 1: x"
stranger_comments_during_run
run_cli
assert_contains "$(comments)" "untrusted input since claim: comment by bob" "pass: a stopped run + a foreign comment -> the owner is told about the stranger"
cli_reset
during_run "touch '$SHIM/comments.fail'"
run_cli
assert_contains "$(comments)" "untrusted input since claim: comments unavailable" \
  "pass: the re-check can't read the comments -> needs-you (fails closed)"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: ... no pr merge"

# The run's verified PR is re-checked too (public repos): a stranger's comment
# or review on it hands the issue to the owner, whatever the run said.
cli_reset
stranger_reviews_during_run
run_cli
assert_eq "$rc" "0" "pass: a foreign review on the run's PR -> exit 0"
assert_contains "$(comments)" "quickfix-factory: untrusted input since claim: PR review by bob" \
  "pass: ... needs-you 'untrusted input since claim: PR review by bob'"
assert_not_contains "$(logf gh.log)" "pr checks" "pass: ... the gate is never reached"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: ... no pr merge"
assert_eq "$(rec outcome)" "needs-you" "pass: ... record outcome needs-you"
cli_reset
claude_says "FACTORY: needs-you PR #12 $EM x"
stranger_reviews_during_run
run_cli
assert_contains "$(comments)" "untrusted input since claim: PR review by bob" \
  "pass: a needs-you run + a foreign review on its PR -> the owner is told about the stranger"
cli_reset; no_pr
claude_says "FACTORY: stopped $EM Step 1: x"
stranger_reviews_during_run
run_cli
assert_not_contains "$(logf gh.log)" "pulls/12/reviews" "pass: a run that named no PR -> no PR thread read"
assert_not_contains "$(comments)" "PR review by" "pass: ... and the reason says nothing about a PR"
assert_not_contains "$(comments)" "PR comments unavailable" "pass: ... nor that PR comments were unavailable"
cli_reset
set_pr_thread reviews 12 mallory
stranger_comments_during_run
run_cli
assert_contains "$(comments)" "untrusted input since claim: comment by bob" \
  "pass: a foreign comment on the issue + a foreign review on the PR -> the issue is checked first"
cli_reset
echo PRIVATE >"$SHIM/visibility"
stranger_reviews_during_run
run_cli
assert_contains "$(logf gh.log)" "pr merge" "pass: a private repo + a review by bob -> merged all the same"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=merged rc=0 reason=merged PR #12" \
  "pass: ... summary: outcome=merged"

# A pause that lands while the gate runs stops the merge.
cli_reset
printf '#!/opt/homebrew/bin/bash\ncase " $* " in *" defaultBranchRef "*) mkdir -p "%s"; touch "%s/pause" ;; esac\n' \
  "$QFF_STATE_DIR" "$QFF_STATE_DIR" >"$SHIM/gh.hook"
chmod +x "$SHIM/gh.hook"
run_cli
assert_eq "$rc" "0" "pass: paused while the gate ran -> exit 0"
assert_contains "$(logf gh.log)" "repo view martinciu/ccpulse --json defaultBranchRef" "pass: ... (the gate did run)"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: paused before the merge -> no pr merge"
assert_contains "$(logf gh.log)" "--add-label factory:ready" "pass: paused before the merge -> factory:ready"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=ready rc=0 reason=paused before merge" "pass: ... reason 'paused before merge'"
assert_eq "$(comments)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: paused before merge $EM https://github.com/martinciu/ccpulse/pull/12" \
  "pass: paused before the merge -> one issue comment with the reason and the PR link"
rm -f "$SHIM/gh.hook"

# ── merge-ready, held by the repo's hold rules ──
# A PR that passes the whole gate but touches a path on the base branch's
# .quickfix-factory-hold needs a step after the merge only the owner runs: no
# merge, factory:ready, and the hand-off names the step.
HELD="ready to merge $EM after the merge run: bootstrap.sh (bin/ap)"
cli_reset; set_hold 'new bin/ bootstrap.sh'
printf '%s' "[$(pf cmd/main.go),$(pf bin/ap "" added)]" >"$SHIM/pr-files.json"
run_cli
assert_eq "$rc" "0" "pass: held -> exit 0"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --add-label factory:ready" "pass: held -> factory:ready"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: held -> no pr merge"
assert_not_contains "$(logf gh.log)" "--add-label factory:needs-you" "pass: held -> never factory:needs-you"
assert_order "pass: held -> the whole gate ran first" "gh pr checks 12" "gh api repos/martinciu/ccpulse/git/trees/main"
assert_eq "$(comments)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: $HELD $EM https://github.com/martinciu/ccpulse/pull/12" \
  "pass: held -> the comment names the step and the PR"
assert_contains "$(logf osascript.args)" "martinciu/ccpulse#547: $HELD" "pass: held -> the notification names the step"
assert_eq "$(rec outcome)" "ready" "pass: held -> the record says ready"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=ready rc=0 reason=$HELD" "pass: held -> summary line"

cli_reset; set_hold 'new bin/ bootstrap.sh'; touch "$SHIM/tree.fail"
run_cli
assert_contains "$(logf gh.log)" "--add-label factory:needs-you" "pass: hold rules unavailable -> factory:needs-you"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: ... no pr merge"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=needs-you rc=0 reason=gate: hold rules unavailable" "pass: ... 'gate: hold rules unavailable'"

cli_reset; set_hold 'bogus bin/'
run_cli
assert_not_contains "$(logf gh.log)" "pr merge" "pass: hold rules unreadable -> no pr merge"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=needs-you rc=0 reason=gate: hold rules unreadable" "pass: ... 'gate: hold rules unreadable'"

cli_reset; set_hold 'new bin/ bootstrap.sh'; set_checks 0 '[{"bucket":"fail"}]'
printf '%s' "[$(pf bin/ap "" added)]" >"$SHIM/pr-files.json"
run_cli
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=needs-you rc=0 reason=gate: checks fail" "pass: a gate refusal wins over a hold"
assert_not_contains "$(logf gh.log)" "git/trees" "pass: ... the hold is not evaluated"

cli_reset; set_hold 'new bin/ bootstrap.sh'
printf '%s' "[$(pf bin/ap "" added)]" >"$SHIM/pr-files.json"
run_cli --no-merge
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=ready rc=0 reason=ready to merge" "pass: --no-merge -> reason unchanged"
assert_not_contains "$(logf gh.log)" "git/trees" "pass: --no-merge -> the hold is not evaluated"

cli_reset
run_cli
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=merged rc=0 reason=merged PR #12" "pass: no rule file -> merged as before"
assert_eq "$(grep -c 'git/trees/main' "$SHIM/gh.log")" "1" "pass: ... after one look for the rule file"
assert_order "pass: ... between the gate and the merge" "gh pr checks 12" "gh api repos/martinciu/ccpulse/git/trees/main" "gh pr merge 12"

# The hold is decided before the pause is looked at: a held PR says what to
# run after the merge, paused or not.
cli_reset; set_hold 'new bin/ bootstrap.sh'
printf '%s' "[$(pf cmd/main.go),$(pf bin/ap "" added)]" >"$SHIM/pr-files.json"
printf '#!/opt/homebrew/bin/bash\ncase " $* " in *" defaultBranchRef "*) mkdir -p "%s"; touch "%s/pause" ;; esac\n' \
  "$QFF_STATE_DIR" "$QFF_STATE_DIR" >"$SHIM/gh.hook"
chmod +x "$SHIM/gh.hook"
run_cli
assert_true "pass: held + paused while the gate ran -> (the pause did land)" test -e "$QFF_STATE_DIR/pause"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: held + paused -> no pr merge"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=ready rc=0 reason=$HELD" "pass: held + paused -> the hold's reason, not 'paused before merge'"
rm -f "$SHIM/gh.hook"

# ── the issue lock ──
# between <a> <b> → the calls logged after the first line containing <a>, up
# to the first later line containing <b>.
between() { awk -v a="$1" -v b="$2" 'on && index($0, b) {exit} on {print} !on && index($0, a) {on=1}' "$SHIM/calls.log"; }
LOCK_PUT="api repos/martinciu/ccpulse/issues/547/lock -X PUT"
LOCK_DEL="api repos/martinciu/ccpulse/issues/547/lock -X DELETE"
PR_PUT="api repos/martinciu/ccpulse/issues/12/lock -X PUT"   # the watcher's lock on the run's PR
PR_DEL="api repos/martinciu/ccpulse/issues/12/lock -X DELETE"   # the pass's unlock of it
# after_claim <shell code> → runs once, right after the claim's label call.
after_claim() {
  printf '#!/opt/homebrew/bin/bash\ncase " $* " in *" --add-label factory:working "*) %s ;; esac\n' "$1" >"$SHIM/gh.hook"
  chmod +x "$SHIM/gh.hook"
}

cli_reset
run_cli
assert_eq "$rc" "0" "lock: a clean merge-ready pass -> exit 0"
assert_order "lock: the claim, then the lock, then the run" \
  "--add-label factory:working" "$LOCK_PUT" "claude -p"
mid=$(between "$LOCK_PUT" "claude -p")
assert_contains "$mid" "api repos/martinciu/ccpulse/issues/547/comments --paginate" "lock: the comments are checked again with the lock on, before the run"
assert_contains "$mid" "api graphql" "lock: ... and the edit history"
assert_not_contains "$(between "--add-label factory:working" "$LOCK_PUT")" "issue view 547 --json title,body,url" \
  "lock: nothing is prepared before the lock is on"
assert_contains "$(summary)" "outcome=merged" "lock: ... the pass still merges"
assert_eq "$(cat "$SHIM/locked-547")" "false" "lock: after a merge the issue is unlocked again"
assert_order "lock: the unlock comes before factory:working is removed" "$LOCK_DEL" "--remove-label factory:working"

cli_reset
set_comments 547 bob; mv "$SHIM/comments-547.json" "$SHIM/comments.after"
after_claim "cp '$SHIM/comments.after' '$SHIM/comments-547.json'"
run_cli
assert_eq "$rc" "0" "lock: a comment lands between the claim and the lock -> exit 0"
assert_contains "$(comments)" "quickfix-factory: untrusted input since claim: comment by bob" "lock: ... needs-you 'untrusted input since claim: comment by bob'"
assert_eq "$(logf claude.log)" "" "lock: ... a comment before the lock: the run never starts"
assert_not_contains "$(logf gh.log)" "--json title,body,url" "lock: ... no bead, no branch"
assert_eq "$(logf wt.log)" "" "lock: ... no worktree"
assert_eq "$(cat "$SHIM/locked-547")" "false" "lock: ... a comment before the lock: the issue is unlocked again"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "lock: ... a comment before the lock: factory:working removed"

cli_reset
set_graphql ".userContentEdits.nodes = [{editor: $(actor mallory)}]"; mv "$SHIM/graphql.json" "$SHIM/graphql.after"
after_claim "cp '$SHIM/graphql.after' '$SHIM/graphql.json'"
run_cli
assert_contains "$(comments)" "untrusted input since claim: edited by mallory" "lock: an edit between the claim and the lock -> needs-you, no run"
assert_eq "$(logf claude.log)" "" "lock: ... an edit before the lock: the run never starts"

cli_reset; touch "$SHIM/lock.fail"
run_cli
assert_eq "$rc" "0" "lock: the lock call fails -> exit 0"
assert_contains "$(comments)" "quickfix-factory: lock failed" "lock: ... needs-you 'lock failed'"
assert_eq "$(logf claude.log)" "" "lock: ... no run without a lock"
assert_eq "$(cat "$SHIM/locked-547")" "false" "lock: ... the unlock still runs after a failed lock call"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "lock: ... and factory:working comes off after a failed lock"

cli_reset; touch "$SHIM/locked.fail"
run_cli
assert_contains "$(comments)" "quickfix-factory: lock unavailable" "lock: the lock state can't be read -> needs-you 'lock unavailable'"
assert_eq "$(logf claude.log)" "" "lock: ... no run"
assert_not_contains "$(logf gh.log)" "/lock" "lock: ... nothing locked or unlocked blind"

cli_reset; echo true >"$SHIM/locked-547"   # the owner locked it by hand
run_cli
assert_contains "$(summary)" "outcome=merged" "lock: an issue the owner had locked -> the pass runs and merges"
assert_eq "$(grep -F -- '/lock' "$SHIM/gh.log")" "$PR_PUT
$PR_DEL" \
  "lock: ... the factory neither locks nor unlocks it (the pass's only lock calls are on the run's PR: its lock, and its unlock at the merge)"
assert_eq "$(cat "$SHIM/locked-547")" "true" "lock: ... it stays locked"

# A lock an earlier failed unlock left is still the factory's: the claim's
# record line has no locked=, so the leftover locked=1 survives the claim
# and the pass that claims the issue again takes the lock off at its end.
cli_reset
qff_record_write martinciu/ccpulse 547 outcome=running locked=1; echo true >"$SHIM/locked-547"
run_cli
assert_contains "$(summary)" "outcome=merged" "lock: a leftover locked=1 from an earlier claim -> the pass runs and merges"
assert_eq "$(grep -F -- '-X PUT' "$SHIM/gh.log")" "$PR_PUT" \
  "lock: ... it doesn't lock the issue again (the pass's one lock call is on the run's PR)"
assert_eq "$(cat "$SHIM/locked-547")" "false" "lock: ... and takes the leftover lock off at its end"

cli_reset; no_pr; claude_says $'stuck\nFACTORY: stopped — Step 3: no idea'; touch "$SHIM/unlock.fail"
run_cli
assert_eq "$rc" "0" "lock: the unlock fails on a needs-you hand-off -> exit 0"
assert_contains "$(logf gh.log)" "--add-label factory:needs-you" "lock: ... the owner is still told"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "lock: ... factory:working stays, so the next pass retries the unlock"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 — unlock failed; factory:working kept for the next pass" "lock: ... and it is logged"
assert_not_contains "$(flog)" "not added; factory:working kept" "lock: ... not as a failed label"
assert_eq "$(rec locked)" "1" "lock: ... the record still says locked=1"

# The unlock doesn't wait for the hand-off label: when factory:needs-you
# can't be added, the issue is unlocked all the same, and factory:working
# stays for the label's sake only.
cli_reset; no_pr; claude_says $'stuck\nFACTORY: stopped — Step 3: no idea'; touch "$SHIM/add-label.factory:needs-you.fail"
run_cli
assert_eq "$(cat "$SHIM/locked-547")|$(rec locked)" "false|" "lock: the hand-off label can't be added -> unlocked all the same, locked cleared"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "lock: ... factory:working stays for the label"
assert_contains "$(flog)" "factory:needs-you not added; factory:working kept for the next pass" "lock: ... logged as a failed label"
assert_not_contains "$(flog)" "unlock failed" "lock: ... and not as a failed unlock"
cli_reset; no_pr; claude_says $'stuck\nFACTORY: stopped — Step 3: no idea'
touch "$SHIM/add-label.factory:needs-you.fail" "$SHIM/unlock.fail"
run_cli
assert_contains "$(flog)" "factory:needs-you not added; factory:working kept for the next pass" "lock: the hand-off label and the unlock both fail -> the failed label is logged"
assert_contains "$(flog)" "unlock failed; factory:working kept for the next pass" "lock: ... and so is the failed unlock"
assert_eq "$(rec locked)" "1" "lock: ... and the record keeps locked=1"

# A ready hand-off ends unlocked too.
cli_reset
run_cli --no-merge
assert_contains "$(summary)" "outcome=ready" "lock: --no-merge -> a ready hand-off"
assert_eq "$(cat "$SHIM/locked-547")|$(rec locked)" "false|" "lock: ... the issue is unlocked, locked cleared"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "lock: ... and factory:working comes off after a ready hand-off"

cli_reset; touch "$SHIM/unlock.fail"
run_cli
assert_eq "$rc" "0" "lock: the unlock fails after a merge -> exit 0"
assert_contains "$(summary)" "outcome=merged" "lock: ... the merge stands"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 — unlock failed after the merge" "lock: ... logged"
assert_contains "$(logf osascript.args)" "merged, but the issue is still locked — unlock it by hand" "lock: ... and the owner is notified"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "lock: ... factory:working comes off"
assert_order "lock: after a merge the unlock is tried before the record is deleted" "$LOCK_DEL" "--remove-label factory:working"

# A step after the lock that would end the pass leaves the issue locked: the
# worktree's temp file is the one that can fail (an unwritable TMPDIR).
cli_reset; CLI_ENV=(TMPDIR="$T/no-such-dir")
run_cli
assert_eq "$rc" "0" "lock: the worktree's temp file can't be made -> exit 0"
assert_contains "$(comments)" "quickfix-factory: worktree failed: no temp file" "lock: ... needs-you 'worktree failed: no temp file'"
assert_eq "$(logf claude.log)" "" "lock: ... no temp file: the run never starts"
assert_eq "$(cat "$SHIM/locked-547")" "false" "lock: ... no temp file: the issue is unlocked again"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "lock: ... no temp file: factory:working removed"

# The lock is confirmed once more after the run, whatever the run said.
cli_reset; during_run "echo false >'$SHIM/locked-547'"   # someone unlocks it mid-run
run_cli
assert_eq "$rc" "0" "lock: the issue is unlocked during the run -> exit 0"
assert_contains "$(comments)" "quickfix-factory: untrusted input since claim: issue unlocked" "lock: ... needs-you 'untrusted input since claim: issue unlocked'"
assert_not_contains "$(logf gh.log)" "pr merge" "lock: ... never merged, whatever the run said"

cli_reset; during_run "touch '$SHIM/locked.fail'"
run_cli
assert_contains "$(comments)" "untrusted input since claim: lock unavailable" "lock: the lock can't be confirmed after the run -> needs-you"
assert_not_contains "$(logf gh.log)" "pr merge" "lock: ... never merged"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "lock: ... and the unlock can't be confirmed either: factory:working stays"

# ── the run stops ──
cli_reset; no_pr
claude_says "FACTORY: stopped $EM Step 1: no usable sketch"
run_cli
assert_eq "$rc" "0" "pass: stopped -> exit 0"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --add-label factory:needs-you" "pass: stopped -> factory:needs-you"
assert_contains "$(comments)" "quickfix-factory: stopped $EM Step 1: no usable sketch" "pass: stopped -> one comment with the reason"
CSID=$(sed -nE 's/.*\[--session-id\] \[([^]]*)\].*/\1/p' "$SHIM/claude.log" 2>/dev/null)
assert_contains "$(logf s.log)" "argv: [ccpulse] [547]" "pass: stopped -> tmux session <project>/<branch>"
assert_contains "$(logf s.log)" "S_CLAUDE_CMD=claude --resume $CSID" "pass: stopped -> ... resuming the run's session"
assert_contains "$(logf osascript.args)" "martinciu/ccpulse#547: stopped $EM Step 1: no usable sketch $EM tmux ccpulse/547" \
  "pass: stopped -> notified"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "pass: stopped -> factory:working removed"
assert_eq "$(rec outcome)" "needs-you" "pass: stopped -> record outcome needs-you"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=needs-you rc=0 reason=stopped $EM Step 1: no usable sketch" \
  "pass: stopped -> summary line"
cli_reset; no_pr
claude_says "FACTORY: stopped $EM Step 1: no usable sketch"
CLI_ENV=(LC_ALL=C LANG=)
run_cli
assert_contains "$(comments)" "quickfix-factory: stopped $EM Step 1: no usable sketch" \
  "pass: stopped -> same reason in the C locale (launchd has no LANG)"

cli_reset
claude_says "FACTORY: needs-you PR #12 $EM smoke test not run"
run_cli
assert_contains "$(comments)" "quickfix-factory: needs-you $EM smoke test not run $EM https://github.com/martinciu/ccpulse/pull/12" \
  "pass: needs-you with this run's PR -> the comment links it"
assert_eq "$(rec pr)" "12" "pass: needs-you with this run's PR -> recorded"

cli_reset
printf 30 >"$SHIM/claude.sleep"
CLI_ENV=(QFF_TIMEOUT=1)
t0=$(date +%s)
run_cli
t1=$(date +%s)
assert_eq "$rc" "142" "pass: claude killed by alarm -> exit 142"
assert_true "pass: ... after about QFF_TIMEOUT, not the 30 s sleep" test $((t1 - t0)) -lt 30
assert_contains "$(comments)" "quickfix-factory: run timed out" "pass: alarm -> needs-you 'run timed out'"
assert_contains "$(logf s.log)" "S_CLAUDE_CMD=claude --resume" "pass: alarm -> tmux resume"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "pass: alarm -> factory:working removed"
assert_eq "$(summary | sed 's/ reason=.*//')" "pass: martinciu/ccpulse#547 outcome=needs-you rc=142" "pass: alarm -> summary rc=142"

cli_reset; no_pr
: >"$SHIM/claude.out"
run_cli
assert_eq "$rc" "0" "pass: the run printed nothing -> exit 0"
assert_contains "$(comments)" "quickfix-factory: run failed: no output" "pass: empty run output -> needs-you 'run failed: no output'"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: empty run output -> no merge"
cli_reset; no_pr
printf 'this is not json\n' >"$SHIM/claude.out"
run_cli
assert_eq "$rc" "0" "pass: invalid JSON -> exit 0"
assert_contains "$(comments)" "quickfix-factory: run failed: invalid JSON" "pass: invalid JSON -> needs-you"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: invalid JSON -> no merge"
cli_reset
printf '%s\n%s\n' "$(cat "$SHIM/claude.out")" "$(cat "$SHIM/claude.out")" >"$SHIM/claude.out.2"
mv "$SHIM/claude.out.2" "$SHIM/claude.out"
run_cli
assert_contains "$(comments)" "run failed: invalid JSON" "pass: two JSON documents -> invalid JSON, no merge"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: two JSON documents -> no merge"
cli_reset
claude_says 'FACTORY: merge-ready PR #12' '.is_error = true'
run_cli
assert_contains "$(comments)" "run failed: error result" "pass: is_error true -> needs-you, even with a merge-ready line"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: is_error -> no merge"
cli_reset
printf 3 >"$SHIM/claude.rc"
run_cli
assert_contains "$(comments)" "run failed: rc 3" "pass: claude rc 3 -> needs-you 'run failed: rc 3'"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: rc 3 (merge-ready printed) -> no merge"

# ── a failed run still reports its denials and its verified PR (#453) ──
P='pass: martinciu/ccpulse#547'
# Plain denials (no auto-mode marker): at rc 1 that is no infrastructure
# signal, so these runs still end needs-you (#454's marker cases are below).
DENY_PLAIN='.is_error = true | .permission_denials = [
  {tool_name:"Bash", tool_use_id:"toolu_1", tool_input:{command:"rm -rf build"}},
  {tool_name:"Edit", tool_use_id:"toolu_2", tool_input:{file_path:"x"}},
  {tool_name:"Bash", tool_use_id:"toolu_3", tool_input:{command:"git push"}}]'
ONE='.permission_denials = [{tool_name:"Bash", tool_use_id:"toolu_1", tool_input:{command:"rm x"}}]'
F1R="run failed: rc 1 $EM 3 action(s) not run: Bash, Edit"

cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'gave up' "$DENY_PLAIN"
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=$F1R" \
  "pass: rc 1 + is_error + plain denials -> reason names the tools"
assert_contains "$(comments)" "quickfix-factory: $F1R" \
  "pass: rc 1 + is_error + denials -> the needs-you comment names the tools"

cli_reset
printf 1 >"$SHIM/claude.rc"
claude_says $'did the work\nFACTORY: merge-ready PR #12' "$DENY_PLAIN"
run_cli
assert_eq "$(rec pr)" "12" "pass: failed run naming its PR -> record pr = the verified PR"
assert_eq "$(rec outcome)" "needs-you" "pass: failed run naming its PR -> still needs-you"
assert_contains "$(comments)" "https://github.com/martinciu/ccpulse/pull/12" \
  "pass: failed run naming its PR -> the needs-you comment links the PR"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: failed run naming its PR -> no merge"
assert_not_contains "$(logf gh.log)" "pr checks" "pass: failed run naming its PR -> the gate never runs"
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=$F1R" \
  "pass: failed run naming its PR -> reason stays run failed + denials"

cli_reset
printf 1 >"$SHIM/claude.rc"
claude_says $'did the work\nFACTORY: merge-ready PR #12' "$DENY_PLAIN"
cli_pr '.headRefName = "999-other"'; no_pr
run_cli
assert_eq "$(rec pr)" "" "pass: failed run naming a PR that isn't its own -> record pr empty"
assert_contains "$(flog)" "pr #12 ignored: head 999-other" "pass: failed run naming a foreign PR -> logged as ignored"
assert_not_contains "$(logf gh.log)" "pr merge" "pass: failed run naming a foreign PR -> no merge"
assert_not_contains "$(comments)" "/pull/12" "pass: failed run naming a foreign PR -> the comment doesn't link it"

cli_reset
claude_says $'did the work\nFACTORY: merge-ready PR #12' "$ONE"
run_cli
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12 (1 permission denial(s): Bash)" \
  "pass: rc 0 + denials + merge-ready -> merged, the final reason carries the denial note"

cli_reset; no_pr
claude_says "FACTORY: stopped $EM Step 1: no usable sketch" "$ONE"
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=stopped $EM Step 1: no usable sketch (1 permission denial(s): Bash)" \
  "pass: rc 0 + denials + stopped -> the stopped reason plus the denial note"

cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
: >"$SHIM/claude.out"
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=run failed: rc 1" \
  "pass: rc 1 + empty output -> exactly run failed: rc 1"
cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
printf 'this is not json\n' >"$SHIM/claude.out"
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=run failed: rc 1" \
  "pass: rc 1 + invalid JSON -> exactly run failed: rc 1"

cli_reset
printf 1 >"$SHIM/claude.rc"
claude_says $'x\nFACTORY: merge-ready PR #12' '.permission_denials = null'
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=run failed: rc 1" \
  "pass: rc 1 + null permission_denials -> exactly run failed: rc 1"
cli_reset; no_pr
claude_says 'x' '.is_error = true | '"$ONE"
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=run failed: error result $EM 1 action(s) not run: Bash" \
  "pass: rc 0 + is_error + a denial -> the failure suffix"
assert_not_contains "$(summary)" "permission denial" "pass: rc 0 + is_error + a denial -> no rc-0 denial note as well"

cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'x' "$DENY_PLAIN"' | .result = null'
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=$F1R" \
  "pass: rc 1 + denials + null result -> run failed + denials, never invalid JSON"
assert_eq "$(rec pr)" "" "pass: rc 1 + null result -> no PR"

cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'x' '.permission_denials = "nope"'
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=run failed: rc 1" \
  "pass: rc 1 + permission_denials not an array -> exactly run failed: rc 1"

cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'x' '.permission_denials = [{tool_use_id:"t"}, "garbage"]'
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=run failed: rc 1 $EM 2 action(s) not run: ?" \
  "pass: rc 1 + denials without a string tool_name -> counted, shown as ?"

cli_reset
printf 1 >"$SHIM/claude.rc"
claude_says "FACTORY: needs-you PR #12 $EM smoke test not run" "$ONE"
run_cli
assert_eq "$(rec pr)" "12" "pass: failed run ending needs-you PR #12 -> record pr = 12"
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=run failed: rc 1 $EM 1 action(s) not run: Bash" \
  "pass: failed run ending needs-you -> reason stays run failed, never the run's own text"

cli_reset
claude_says $'did the work\nFACTORY: merge-ready PR #12' '.permission_denials = []'
run_cli
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" \
  "pass: rc 0 + empty permission_denials -> no denial note"

cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'x' '.permission_denials = [{tool_name:"Ba\nsh"},{tool_name:"Ed\tit"}]'
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=run failed: rc 1 $EM 2 action(s) not run: Ba sh, Ed it" \
  "pass: rc 1 + control characters in a tool name -> spaces, the reason stays one line"

# ── merge-ready with undecided denials ends factory:ready (#454) ──
cli_reset; claude_says $'did the work\nFACTORY: merge-ready PR #12' '.permission_denials = [{tool_name:"Bash", decision_reason_type:"auto_mode_unchecked"}]'
run_cli
assert_eq "$(rec outcome)" "ready" "undecided denial: merge-ready -> ready"
assert_contains "$(summary)" "reason=ready to merge $EM auto mode couldn't check 1 action(s) (1 permission denial(s): Bash)" "undecided denial: reason + note"
assert_not_contains "$(logf gh.log)" "pr merge" "undecided denial: no merge"
assert_not_contains "$(logf gh.log)" "pr checks" "undecided denial: the gate is skipped"
assert_eq "$(comments)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: ready to merge $EM auto mode couldn't check 1 action(s) (1 permission denial(s): Bash) $EM https://github.com/martinciu/ccpulse/pull/12" \
  "undecided denial: one issue comment with the reason, the note and the PR link"
assert_not_contains "$(logf gh.log)" "git/trees" "undecided denial: the hold is not evaluated"
cli_reset; claude_says $'did the work\nFACTORY: merge-ready PR #12' "$ONE"; run_cli
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12 (1 permission denial(s): Bash)" "classifier refusal: the gate as today"
cli_reset; claude_says $'did the work\nFACTORY: merge-ready PR #12' '.permission_denials = [{tool_name:"Bash"},{tool_name:"Edit"},{tool_name:"Bash"}]'; run_cli
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12 (3 permission denial(s): Bash, Edit)" "clean merge-ready past QFF_INFRA_DENIALS plain denials: never infrastructure"

# ── an infrastructure failure releases the claim into factory:retry (#454) ──
UNCH='.is_error = true | .permission_denials = [{tool_name:"Bash", decision_reason_type:"auto_mode_unchecked"}]'
IR="infrastructure $EM auto mode couldn't check 1 action(s): Bash"

cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'gave up' "$UNCH"
run_cli
ra=$(rec retry_at); now=$(date +%s)
hm=none; if [[ $ra =~ ^[0-9]+$ ]]; then hm=$(date -r "$ra" +%H:%M); fi
assert_eq "$rc" "0" "retry: exit 0"
assert_eq "$(rec outcome)|$(rec attempts)|$(rec infra)" "retry|1|$IR" "retry: record outcome retry, attempt 1, infra = the reason"
assert_true "retry: retry_at = now + 1800 (the first delay)" \
  bash -c '[[ $1 =~ ^[0-9]+$ ]] && (( $1 - $2 >= 1790 && $1 - $2 <= 1800 ))' _ "$ra" "$now"
assert_contains "$(logf gh.log)" "issue edit 547 -R martinciu/ccpulse --add-label factory:retry" "retry: factory:retry added"
assert_order "retry: added before working comes off" "--add-label factory:retry" "--remove-label factory:working"
assert_not_contains "$(logf gh.log)" "--add-label factory:needs-you" "retry: no factory:needs-you"
assert_eq "$(comments)" "" "retry: no comment"
assert_eq "$(logf osascript.args)" "" "retry: no notification"
assert_eq "$(logf s.log)" "" "retry: no tmux session"
assert_true "retry: no pause file" test ! -e "$QFF_STATE_DIR/pause"
assert_eq "$(cat "$SHIM/cli.err")" "" "retry: nothing on stderr"
assert_contains "$(summary)" "$P outcome=retry rc=1 reason=$IR; resume at " "retry: summary"
assert_contains "$(summary)" "; resume at $hm (attempt 1 of 3)" "retry: resume at retry_at's HH:MM (attempt 1 of 3)"
assert_contains "$out" "$P outcome=retry rc=1 reason=$IR; resume at $hm (attempt 1 of 3)" "retry: ... the summary on stdout too"

cli_reset; no_pr
claude_says 'x' '.is_error = true | .api_error_status = 529'
run_cli
assert_eq "$(rec outcome)|$(rec infra)" "retry|infrastructure $EM API error 529" "retry: API error at rc 0 + is_error"

# A Manual-mode start (rc 0, 3 plain denials, a stopped line): the infra
# reason names no tools, so the pass's denial note is appended as for any
# outcome, and the record's infra carries it too.
MANUAL="infrastructure $EM 3 actions denied (auto mode unavailable?) (3 permission denial(s): Bash, Edit)"
cli_reset; no_pr
claude_says "FACTORY: stopped $EM Step 3: x" '.permission_denials = [{tool_name:"Bash"},{tool_name:"Edit"},{tool_name:"Bash"}]'
run_cli
assert_eq "$(summary | sed 's/; resume at .*//')" "$P outcome=retry rc=0 reason=$MANUAL" \
  "retry: Manual-mode start -> the infra reason plus the denial note"
assert_eq "$(rec outcome)|$(rec infra)" "retry|$MANUAL" "retry: ... and the record's infra carries the note"

# Untrusted input since the claim still wins over an infrastructure failure.
cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'gave up' "$UNCH"
stranger_comments_during_run
run_cli
assert_contains "$(comments)" "untrusted input since claim: comment by bob" "retry: a foreign comment during the run -> needs-you, not a retry"
assert_not_contains "$(logf gh.log)" "--add-label factory:retry" "retry: ... no factory:retry"
assert_eq "$(rec outcome)" "needs-you" "retry: ... record needs-you"

cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'gave up' "$UNCH"
touch "$SHIM/add-label.factory:retry.fail"
run_cli
assert_eq "$rc" "0" "retry: factory:retry can't be added -> exit 0"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "retry: label failed -> factory:working kept"
assert_eq "$(rec outcome)" "retry" "retry: label failed -> the record was written first (orphan recovery hands it over)"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM factory:retry not added; factory:working kept for the next pass" \
  "retry: label failed -> logged"
assert_eq "$(summary)" "$P outcome=retry rc=1 reason=$IR; factory:retry not added $EM the next pass hands it over (attempt 1 of 3)" \
  "retry: label failed -> the summary promises no resume"
assert_eq "$(logf osascript.args)" "" "retry: label failed (not the ladder's end) -> no notification"

# A record whose attempts isn't a plain number. A first run can't reach this
# (the claim resets attempts), so the record is changed during the run.
RECF="$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json"
cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'gave up' "$UNCH"
during_run "jq -c '.attempts = \"x\"' '$RECF' >'$RECF.t' && mv '$RECF.t' '$RECF'"
run_cli
assert_eq "$rc|$(rec outcome)|$(rec attempts)" "0|retry|1" "retry: a non-numeric attempts on record counts as 0 -> attempt 1"
cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'gave up' "$UNCH"
during_run "jq -c '.attempts = \"08\"' '$RECF' >'$RECF.t' && mv '$RECF.t' '$RECF'"
run_cli
assert_eq "$rc|$(rec outcome)|$(rec attempts)" "0|retry|9" "retry: attempts 08 on record is decimal 8 (not octal) -> attempt 9"
assert_contains "$(summary)" "; factory paused (attempt 9 of 3)" "retry: ... past the ladder's end -> paused"

# The retry can't be recorded: no factory:retry (nothing would ever resume it);
# factory:working stays for orphan recovery, the factory failed (exit 1). The
# record is still readable (an unreadable one is "run record unreadable" at the
# trust check, before any retry is thought of): its directory stops taking
# writes during the run.
cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"
claude_says 'gave up' "$UNCH"
during_run "chmod 555 '$QFF_STATE_DIR/runs'"
run_cli
chmod 755 "$QFF_STATE_DIR/runs"
assert_eq "$rc" "1" "retry: the record can't be written -> exit 1"
assert_not_contains "$(logf gh.log)" "--add-label factory:retry" "retry: record failed -> no factory:retry"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "retry: record failed -> factory:working kept"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM run record update failed" "retry: record failed -> logged"
assert_eq "$(logf osascript.args)" "" "retry: record failed -> no notification"
assert_eq "$(summary)" "$P outcome=retry rc=1 reason=$IR; retry not recorded $EM the next pass hands it over" \
  "retry: record failed -> the summary says the retry wasn't recorded"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM retry not recorded; factory:working kept for the next pass" \
  "retry: record failed -> the kept line names the record, not a label"

# Ladder end on a first run: an empty QFF_RETRY_DELAYS makes the ladder 1 long
# (the resumes that reach the default ladder's end come with the waiting step).
cli_reset; no_pr
CLI_ENV=(QFF_RETRY_DELAYS=)
printf 1 >"$SHIM/claude.rc"
claude_says 'gave up' "$UNCH"
run_cli
ra=$(rec retry_at); now=$(date +%s)
assert_eq "$rc" "0" "ladder end: exit 0"
assert_true "ladder end: pause file written" test -s "$QFF_STATE_DIR/pause"
assert_eq "$(wc -l <"$QFF_STATE_DIR/pause" 2>/dev/null | tr -d ' ')" "1" "ladder end: the pause file is one line"
assert_contains "$(cat "$QFF_STATE_DIR/pause" 2>/dev/null)" "$IR (martinciu/ccpulse#547)" "ladder end: pause line"
assert_true "ladder end: the pause line starts with a stamp" \
  grep -sEq "^$TODAY [0-9]{2}:[0-9]{2}:[0-9]{2} " "$QFF_STATE_DIR/pause"
assert_eq "$(sed -n 1p "$SHIM/osascript.args" 2>/dev/null)" "quick-fix factory paused" "ladder end: notification title"
assert_eq "$(note_text)" "infrastructure failing $EM $IR. martinciu/ccpulse#547 resumes when you remove $QFF_STATE_DIR/pause." \
  "ladder end: notification text"
assert_eq "$(grep -c . "$SHIM/osascript.args" 2>/dev/null)" "2" "ladder end: one notification"
assert_eq "$(comments)" "" "ladder end: no comment"
assert_eq "$(logf s.log)" "" "ladder end: no tmux session"
assert_eq "$(rec outcome)|$(rec attempts)|$(rec infra)" "retry|1|$IR" "ladder end: the issue keeps waiting (record retry)"
assert_true "ladder end: retry_at = now" bash -c '[[ $1 =~ ^[0-9]+$ ]] && (( $2 - $1 >= 0 && $2 - $1 <= 10 ))' _ "$ra" "$now"
assert_order "ladder end: factory:retry added, then factory:working comes off" \
  "--add-label factory:retry" "--remove-label factory:working"
assert_contains "$(summary)" "$P outcome=retry rc=1 reason=$IR; factory paused (attempt 1 of 1)" "ladder end: summary"
# Ladder end and factory:retry can't be added: the factory still pauses, but
# the notification says the issue goes to the owner (orphan recovery hands it
# over), never that it resumes.
cli_reset; no_pr
CLI_ENV=(QFF_RETRY_DELAYS=)
printf 1 >"$SHIM/claude.rc"
claude_says 'gave up' "$UNCH"
touch "$SHIM/add-label.factory:retry.fail"
run_cli
assert_eq "$rc" "0" "ladder end + label failed: exit 0"
assert_true "ladder end + label failed: pause file written" test -s "$QFF_STATE_DIR/pause"
assert_eq "$(sed -n 1p "$SHIM/osascript.args" 2>/dev/null)" "quick-fix factory paused" "ladder end + label failed: notification title"
assert_eq "$(note_text)" "infrastructure failing $EM $IR. martinciu/ccpulse#547 goes to you once you remove $QFF_STATE_DIR/pause (factory:retry couldn't be added)." \
  "ladder end + label failed: the notification says it goes to you once the pause is removed"
assert_not_contains "$(note_text)" "resumes" "ladder end + label failed: ... no resume promised"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "ladder end + label failed: factory:working kept"
assert_contains "$(summary)" "$P outcome=retry rc=1 reason=$IR; factory paused (attempt 1 of 1)" "ladder end + label failed: summary"
# An owner's pause file created during the run is left as is.
cli_reset; no_pr
CLI_ENV=(QFF_RETRY_DELAYS=)
printf 1 >"$SHIM/claude.rc"
claude_says 'gave up' "$UNCH"
during_run "mkdir -p '$QFF_STATE_DIR'; echo mine >'$QFF_STATE_DIR/pause'"
run_cli
assert_eq "$(cat "$QFF_STATE_DIR/pause" 2>/dev/null)" "mine" "ladder end: owner's pause file untouched"
assert_contains "$(note_text)" "infrastructure failing $EM $IR." "ladder end: ... the notification is sent anyway"
assert_eq "$(cat "$SHIM/cli.err")" "" "ladder end: ... nothing on stderr (the refused overwrite is silent)"

cli_reset
CLI_ENV=(QFF_RETRY_DELAYS="30 x")
run_cli
assert_eq "$rc" "1" "knobs: bad QFF_RETRY_DELAYS -> exit 1"
assert_eq "$(logf calls.log | grep -c 'claude ')" "0" "knobs: nothing claimed"
assert_eq "$(logf gh.log)" "" "knobs: ... before any gh call"
assert_contains "$(flog)" "pass: bad QFF_RETRY_DELAYS (30 x)" "knobs: ... logged"
cli_reset
CLI_ENV=(QFF_INFRA_DENIALS=0)
run_cli
assert_eq "$rc" "1" "knobs: bad QFF_INFRA_DENIALS -> exit 1"
assert_eq "$(logf gh.log)" "" "knobs: ... before any gh call"
cli_reset; CLI_ENV=(QFF_RETRY_MISSES=0); run_cli
assert_eq "$rc" "1" "bad QFF_RETRY_MISSES: exit 1"
assert_contains "$(flog)" "pass: bad QFF_RETRY_MISSES (0)" "bad QFF_RETRY_MISSES: logged"
assert_not_contains "$(logf gh.log)" "--add-label factory:working" "bad QFF_RETRY_MISSES: nothing claimed"
# The PR lock's knobs are a brake too: a pass that couldn't watch or judge its
# run's PR claims nothing.
cli_reset; CLI_ENV=(QFF_PR_LOCK_MAX_GAP=x); run_cli
assert_eq "$rc" "1" "knobs: bad QFF_PR_LOCK_MAX_GAP -> exit 1"
assert_contains "$(flog)" "pass: bad QFF_PR_LOCK_MAX_GAP (x)" "knobs: ... logged"
assert_eq "$(logf gh.log)" "" "knobs: ... before any gh call"
cli_reset; CLI_ENV=(QFF_PR_WATCH_TICK=0); run_cli
assert_eq "$rc|$(logf gh.log)" "1|" "knobs: bad QFF_PR_WATCH_TICK -> exit 1, before any gh call"
assert_contains "$(flog)" "pass: bad QFF_PR_WATCH_TICK (0)" "knobs: ... logged"

# A fresh claim resets the ladder and clears stale resume files (a stopped run
# keeps the record, so the reset fields are visible).
cli_reset; no_pr
qff_record_write martinciu/ccpulse 547 outcome=needs-you attempts=2 retry_at=1 infra=old
mkdir -p "$QFF_LOG_DIR/runs"
: >"$QFF_LOG_DIR/runs/$TODAY-martinciu__ccpulse-547.r1.json"
: >"$QFF_LOG_DIR/runs/$TODAY-martinciu__ccpulse-547.r1.err"
: >"$QFF_LOG_DIR/runs/$TODAY-martinciu__ccpulse-54.r1.json"
claude_says "FACTORY: stopped $EM Step 1: no usable sketch"
run_cli
assert_eq "$(rec outcome)" "needs-you" "fresh claim: the run went ahead (stopped -> needs-you)"
assert_eq "$(rec attempts)|$(rec retry_at)|$(rec infra)" "||" "fresh claim: ladder fields reset"
assert_true "fresh claim: stale .r1.json removed" test ! -e "$QFF_LOG_DIR/runs/$TODAY-martinciu__ccpulse-547.r1.json"
assert_true "fresh claim: stale .r1.err removed" test ! -e "$QFF_LOG_DIR/runs/$TODAY-martinciu__ccpulse-547.r1.err"
assert_true "fresh claim: another issue's resume file stays" test -e "$QFF_LOG_DIR/runs/$TODAY-martinciu__ccpulse-54.r1.json"
assert_true "fresh claim: the run's own JSON is kept" test -s "$RUNJSON"
# A fresh claim starts over: a count and a marker left by an earlier claim go.
# The run ends needs-you, so its record is still there to look at (a merged
# run deletes it, and the case would pass for the wrong reason).
cli_reset; no_pr; qff_record_write martinciu/ccpulse 547 misses=2 owed=factory:needs-you outcome=ready
claude_says "FACTORY: stopped $EM Step 3: x"; run_cli
assert_eq "$(rec outcome)|$(rec misses)|$(rec owed)" "needs-you||" "fresh claim: misses and owed are cleared"

cli_reset; no_pr
claude_says 'all done, no marker'
run_cli
assert_contains "$(comments)" "quickfix-factory: no FACTORY line" "pass: no FACTORY line -> needs-you"
cli_reset; no_pr
claude_says ''
run_cli
assert_contains "$(comments)" "quickfix-factory: no FACTORY line" "pass: empty result -> needs-you"

# ── preparation fails ──
cli_reset
echo ccpulse-547 >"$SHIM/bd-closed"
run_cli
assert_eq "$rc" "0" "pass: issue_prepare fails (closed bead) -> exit 0"
assert_contains "$(comments)" "quickfix-factory: bead ccpulse-547 closed" "pass: closed bead -> needs-you 'bead <id> closed'"
assert_eq "$(logf s.log)" "" "pass: closed bead -> no tmux"
assert_eq "$(logf claude.log)" "" "pass: closed bead -> no run"
assert_not_contains "$(logf wt.log)" "switch" "pass: closed bead -> no worktree"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "pass: closed bead -> factory:working removed"
assert_eq "$(rec outcome)" "needs-you" "pass: closed bead -> record outcome needs-you"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=needs-you rc=- reason=bead ccpulse-547 closed" \
  "pass: closed bead -> summary line (no run: rc=-)"
cli_reset
echo ccpulse-547 >"$SHIM/bd-closed"
CLI_ENV=(LC_ALL=C LANG=)
run_cli
assert_contains "$(comments)" "quickfix-factory: bead ccpulse-547 closed" \
  "pass: closed bead -> same reason in the C locale"

cli_reset
echo "$CCO" >"$SHIM/bd.fail"
# --issue skips only the search: the skip reasons (here: no beads) still apply.
issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T00:00:00Z quick-fix >"$SHIM/issue-view.json"
run_cli --issue martinciu/ccpulse#547
assert_contains "$(flog)" "skip: martinciu/ccpulse#547 $EM no beads" "pass: --issue still applies the skip reasons"
assert_not_contains "$(logf gh.log)" "--add-label" "pass: --issue skipped -> no claim"
rm -f "$SHIM/bd.fail"

cli_reset
touch "$SHIM/wt-switch.fail"
run_cli
assert_eq "$rc" "0" "pass: the worktree can't be made -> exit 0"
assert_contains "$(comments)" "quickfix-factory: worktree failed: wt: branch is checked out elsewhere" \
  "pass: wt switch failing -> needs-you 'worktree failed: <first stderr line>'"
assert_eq "$(logf claude.log)" "" "pass: wt switch failing -> no run"
assert_eq "$(logf s.log)" "" "pass: wt switch failing -> no tmux"

# ── the primary is refreshed before a new worktree ──
# wt switch --create bases the branch on the primary's local default branch, so
# the pass fast-forwards the primary first (a stale base = a fix against code
# already changed on origin). The run stops at step 1 (claude_says) so the
# merge cleanup's own pull never muddies the order. The CLI fixtures' checkout
# has no upstream, so its pull fails unless a test sets one.
cli_reset; no_pr
claude_says "FACTORY: stopped $EM Step 1: x"
git -C "$CCO" branch -q --set-upstream-to=origin/main main
CLI_OTHER="$T/cli-other"
rm -rf "$CLI_OTHER"
git clone -q "$CR/github.com/martinciu/ccpulse.git" "$CLI_OTHER"
git -C "$CLI_OTHER" -c user.name=t -c user.email=t@t commit -q --allow-empty -m upstream
git -C "$CLI_OTHER" push -q origin main
CLI_ORIGIN_MAIN=$(git -C "$CLI_OTHER" rev-parse HEAD)
run_cli
git -C "$CCO" branch -q --unset-upstream
assert_eq "$rc" "0" "pass: a fresh claim -> exit 0"
assert_order "pass: a fresh claim -> the primary's pull --ff-only before wt switch --create"   "gh issue edit 547 -R martinciu/ccpulse --add-label factory:working"   "git -C $CCO pull --ff-only" "wt -C $CCO switch --create" "claude -p"
assert_eq "$(git -C "$CCO" rev-parse HEAD)" "$CLI_ORIGIN_MAIN" "pass: ... and the primary is at origin/main (the new branch's base)"
assert_not_contains "$(flog)" "primary pull failed" "pass: ... nothing logged when the pull works"

cli_reset; no_pr
claude_says "FACTORY: stopped $EM Step 1: x"
run_cli   # no upstream: the pull itself fails
assert_eq "$rc" "0" "pass: the primary's pull fails -> exit 0 (never fails the pass)"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM primary pull failed" "pass: ... logged"
assert_order "pass: ... the pull was tried, then the worktree is made anyway"   "git -C $CCO pull --ff-only" "wt -C $CCO switch --create"
assert_contains "$(logf claude.log)" "[/mc:factory 547]" "pass: ... and the run goes ahead"
assert_eq "$(summary)" "pass: martinciu/ccpulse#547 outcome=needs-you rc=0 reason=stopped $EM Step 1: x"   "pass: ... the issue ends as it would with a good pull"

# The intake skips an issue whose branch already exists, so the branch can only
# appear between the intake and the worktree step: a gh hook makes it at the
# claim. (Passes on the old CLI too: it guards "--create case only".)
cli_reset; no_pr
claude_says "FACTORY: stopped $EM Step 1: x"
printf '#!/opt/homebrew/bin/bash\ncase "$*" in *"--add-label factory:working"*) git -C "%s" branch -q 547 ;; esac\n' "$CCO" >"$SHIM/gh.hook"
chmod +x "$SHIM/gh.hook"
run_cli
git -C "$CCO" branch -q -D 547
assert_eq "$rc" "0" "pass: the branch already exists -> exit 0"
assert_not_contains "$(logf calls.log)" " pull" "pass: ... the worktree is reused, so the primary is left alone (no pull)"
assert_contains "$(logf wt.log)" "-C $CCO switch --no-cd --format=json 547" "pass: ... wt switch without --create"
assert_contains "$(logf claude.log)" "[/mc:factory 547]" "pass: ... and the run goes ahead"

# ── needs-you label can't be added ──
cli_reset; no_pr
claude_says "FACTORY: stopped $EM Step 2: tests red"
touch "$SHIM/add-label.factory:needs-you.fail"
run_cli
assert_eq "$rc" "0" "pass: the needs-you label can't be added -> exit 0"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" \
  "pass: needs-you label failing -> factory:working kept (orphan recovery retries)"
assert_eq "$(rec outcome)" "needs-you" "pass: needs-you label failing -> record outcome needs-you (no second comment later)"

# ── --issue ──
cli_reset; no_pr
issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T00:00:00Z quick-fix >"$SHIM/issue-view.json"
claude_says "FACTORY: stopped $EM Step 1: x"
run_cli --issue martinciu/ccpulse#547
assert_eq "$rc" "0" "pass: --issue -> exit 0"
assert_contains "$(logf gh.log)" "issue view 547 -R martinciu/ccpulse --json number,author,labels,createdAt" "pass: --issue reads that issue"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "pass: --issue skips the search"
assert_contains "$(logf gh.log)" "--add-label factory:working" "pass: --issue claims it"

# ── infrastructure retry (#454): the waiting retry and the resume ──
# A retry waits in its run record (outcome retry) and on the issue
# (factory:retry); every pass looks at it before the queue.
RSID=11111111-2222-3333-4444-555555555555
NSID=22222222-3333-4444-5555-666666666666
WAITING='{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:retry"}]}'
WNOW=$(date +%s)
R1="$QFF_LOG_DIR/runs/$TODAY-martinciu__ccpulse-547.r1.json"
# waiting_retry <attempts> <retry_at> → the record and the issue as a retry
# hand-off leaves them: still locked by the factory (the record says so).
waiting_retry() {
  qff_record_write martinciu/ccpulse 547 checkout="$CCO" project=ccpulse started="$(date +%s)" outcome=retry \
    branch=547 bead=ccpulse-547 worktree="$CWT" session_id="$RSID" pr= attempts="$1" retry_at="$2" infra="$IR" \
    locked=1
  printf '%s' "$WAITING" >"$SHIM/issue-state-547.json"
  echo true >"$SHIM/locked-547"
}
# claimed_during_run → once the resume runs, GitHub shows the re-claim
# (factory:working, factory:retry gone): what the merge gate re-reads.
claimed_during_run() {
  printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"}]}' >"$SHIM/issue-state.claimed"
  during_run "cp '$SHIM/issue-state.claimed' '$SHIM/issue-state-547.json'"
}
# claimed_opens_pr_during_run → claimed_during_run, and the resume opens the
# claim's PR #12 while it runs: until then the lookup by head shows none
# (pr_later). One hook does both: during_run keeps only the last one.
claimed_opens_pr_during_run() {
  claimed_during_run; pr_later
  during_run "cp '$SHIM/issue-state.claimed' '$SHIM/issue-state-547.json'; cp '$SHIM/pr-lookup.after' '$SHIM/pr-lookup.json'"
}
# live_547 <state> [label …] → the queue's live re-read of #547.
live_547() {
  local state=$1
  shift
  issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T00:00:00Z "$@" | jq -c --arg s "$state" '.state = $s' \
    >"$SHIM/issue-live-547.json"
}

# Before retry_at: one cooldown line and the pass ends (the queue isn't read).
cli_reset; waiting_retry 1 $((WNOW + 600)); run_cli
assert_eq "$rc" "0" "cooldown: exit 0"
assert_contains "$(flog)" "pass: cooldown until $(date -r $((WNOW + 600)) +%H:%M) $EM martinciu/ccpulse#547 resumes then (attempt 2 of 3)" \
  "cooldown: retry_at's HH:MM and the next attempt of the ladder"
assert_contains "$(logf gh.log)" "issue view 547 -R martinciu/ccpulse --json state,labels" "cooldown: the issue is re-read"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "cooldown: queue not read"
assert_not_contains "$(logf gh.log)" "issue edit" "cooldown: no label touched"
assert_eq "$(logf claude.log)" "" "cooldown: no run"
assert_eq "$(logf ccpulse.log)" "" "cooldown: no quota check"
assert_eq "$(rec outcome)" "retry" "cooldown: still waiting"
assert_eq "$out" "" "cooldown: no summary"

# Due: the quota, the trust checks, the re-claim, then the resume itself.
cli_reset; waiting_retry 1 $((WNOW - 1)); claimed_opens_pr_during_run
claude_says $'resumed\nFACTORY: merge-ready PR #12'
run_cli
assert_eq "$rc" "0" "resume: exit 0"
assert_eq "$(logf claude.log)" "argv: [-p] [--resume] [$RSID] [/mc:factory 547 resume] [--permission-mode] [auto] [--output-format] [json]" \
  "resume: exact argv"
assert_eq "$(tail -n1 "$SHIM/claude-cwd.log")" "$CWT_P" "resume: runs in the record's worktree"
assert_true "resume: a stamped runs.log resume line" \
  grep -Eqx "$TODAY [0-9]{2}:[0-9]{2}:[0-9]{2} resume martinciu/ccpulse#547" "$QFF_LOG_DIR/runs.log"
assert_not_contains "$(cat "$QFF_LOG_DIR/runs.log" 2>/dev/null)" "start martinciu/ccpulse#547" "resume: no start line (never a cap slot)"
assert_true "resume: .r1.json written" test -s "$R1"
assert_true "resume: no first-run JSON" test ! -e "$RUNJSON"
assert_true "resume: the quota was checked" test -s "$SHIM/ccpulse.log"
assert_order "resume: re-claim order" "--add-label factory:working" "--remove-label factory:retry" "claude -p --resume"
assert_not_contains "$(logf wt.log)" "switch" "resume: no new worktree"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "resume: the queue isn't read"
assert_contains "$(logf gh.log)" "pr merge 12" "resume: merged through the gate"
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "resume: merge-ready -> the gate and merge as today"

# A resume that stops: the usual needs-you, tmux on the recorded session (the
# JSON's session_id "x" is no UUID, so the record keeps its own).
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); claude_says "FACTORY: stopped $EM Step 3: x"; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=stopped $EM Step 3: x" "resume stops: needs-you as today"
assert_contains "$(comments)" "quickfix-factory: stopped $EM Step 3: x" "resume stops: the comment"
assert_contains "$(logf s.log)" "S_CLAUDE_CMD=claude --resume $RSID" "resume stops: tmux resumes the recorded session"
assert_eq "$(rec session_id)" "$RSID" "resume stops: a non-UUID session_id in the JSON is ignored"
assert_order "resume stops: factory:needs-you, then factory:working off" "--add-label factory:needs-you" "--remove-label factory:working"
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); claude_says "FACTORY: stopped $EM Step 3: x" ".session_id = \"$NSID\""; run_cli
assert_eq "$(rec session_id)" "$NSID" "resume: a different session id in the JSON -> recorded"
assert_contains "$(logf s.log)" "S_CLAUDE_CMD=claude --resume $NSID" "resume: ... and the tmux session resumes that one"

# The claim's day names the files, so a resume after midnight writes next to its claim's.
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 started=$((WNOW - 86400))
claude_says "FACTORY: stopped $EM Step 3: x"; run_cli
assert_true "resume: the claim's day names the file (yesterday's .r1.json)" \
  test -s "$QFF_LOG_DIR/runs/$YESTERDAY-martinciu__ccpulse-547.r1.json"
assert_true "resume: ... and its .r1.err" test -e "$QFF_LOG_DIR/runs/$YESTERDAY-martinciu__ccpulse-547.r1.err"
# k counts this claim's resume lines: after its latest start, exact issue only.
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); claude_says "FACTORY: stopped $EM Step 3: x"
mkdir -p "$QFF_LOG_DIR"
printf '%s\n' "$TODAY 08:00:00 start martinciu/ccpulse#547" "$TODAY 08:30:00 resume martinciu/ccpulse#547" \
  "$TODAY 08:40:00 resume martinciu/ccpulse#547" "$TODAY 09:00:00 start martinciu/ccpulse#547" \
  "$TODAY 09:30:00 resume martinciu/ccpulse#547" "$TODAY 09:31:00 resume martinciu/ccpulse#54" \
  "$TODAY 09:32:00 start martinciu/ccpulse#5470" >"$QFF_LOG_DIR/runs.log"
run_cli
assert_true "resume: the 2nd resume of this claim writes .r2.json" test -s "$QFF_LOG_DIR/runs/$TODAY-martinciu__ccpulse-547.r2.json"
assert_true "resume: ... not .r1.json" test ! -e "$R1"
assert_true "resume: ... not .r3.json" test ! -e "$QFF_LOG_DIR/runs/$TODAY-martinciu__ccpulse-547.r3.json"

# The ladder: the 3rd failure pauses the factory, the issue keeps waiting; after
# the unpause it resumes at once, and one more failure pauses again.
cli_reset; no_pr; waiting_retry 2 $((WNOW - 1)); printf 1 >"$SHIM/claude.rc"; claude_says 'x' "$UNCH"; run_cli
assert_eq "$rc" "0" "ladder: the 3rd failure -> exit 0"
assert_true "ladder: 3rd failure pauses" test -e "$QFF_STATE_DIR/pause"
assert_eq "$(rec outcome)|$(rec attempts)" "retry|3" "ladder: issue keeps waiting"
assert_eq "$(summary)" "$P outcome=retry rc=1 reason=$IR; factory paused (attempt 3 of 3)" "ladder: summary"
assert_eq "$(sed -n 1p "$SHIM/osascript.args" 2>/dev/null)" "quick-fix factory paused" "ladder: the pause notification"
assert_order "ladder: factory:retry off at the re-claim, back on, then factory:working off" \
  "--remove-label factory:retry" "--add-label factory:retry" "--remove-label factory:working"
reset_logs; run_cli
assert_eq "$(logf claude.log)" "" "ladder: paused -> no resume"
assert_contains "$(flog)" "pass: paused" "ladder: ... the pause brake"
rm -f "$QFF_STATE_DIR/pause"; reset_logs; run_cli
assert_contains "$(logf claude.log)" "[--resume]" "ladder: unpaused -> resumes at once"
assert_true "ladder: after unpause, one more failure pauses again" test -e "$QFF_STATE_DIR/pause"
assert_eq "$(rec attempts)" "4" "ladder: counter not reset"
assert_contains "$(summary)" "; factory paused (attempt 4 of 3)" "ladder: ... attempt 4"

# Untrusted input before a due resume: the owner takes over, nothing runs.
cli_reset; waiting_retry 1 $((WNOW - 1)); set_comments 547 bob; run_cli
assert_eq "$rc" "0" "untrusted before resume: exit 0"
assert_eq "$(logf claude.log)" "" "untrusted before resume: no run"
assert_contains "$(comments)" "untrusted input since claim: comment by bob" "untrusted before resume: needs-you"
assert_contains "$(logf gh.log)" "--remove-label factory:retry" "untrusted before resume: retry label off"
assert_order "untrusted before resume: factory:needs-you, then factory:retry off" \
  "--add-label factory:needs-you" "--remove-label factory:retry"
assert_not_contains "$(logf gh.log)" "--add-label factory:working" "untrusted before resume: not re-claimed"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "untrusted before resume: factory:working never touched"
assert_contains "$(logf s.log)" "S_CLAUDE_CMD=claude --resume $RSID" "untrusted before resume: tmux resumes the session"
assert_eq "$(rec outcome)" "needs-you" "untrusted before resume: record needs-you"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=untrusted input since claim: comment by bob" \
  "untrusted before resume: summary (no run: rc=-)"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "untrusted before resume: the pass ends there (no queue)"
cli_reset; waiting_retry 1 $((WNOW - 1)); set_graphql ".userContentEdits.nodes = [{editor: $(actor mallory)}]"; run_cli
assert_contains "$(comments)" "untrusted input since claim: edited by mallory" "untrusted edit before resume: needs-you"
assert_eq "$(logf claude.log)" "" "untrusted edit before resume: no run"
# The PR an earlier attempt recorded (verified then, and locked in time by that
# attempt's watcher) is re-checked before the resume too (public repos): a
# stranger's comment or review on it during the cooldown hands the issue to the
# owner, nothing runs.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12; pr_locked_in_time 12
set_comments 12 bob; run_cli
assert_eq "$rc" "0" "untrusted PR comment before resume: exit 0"
assert_eq "$(logf claude.log)" "" "untrusted PR comment before resume: no run"
assert_contains "$(comments)" "quickfix-factory: untrusted input since claim: PR comment by bob" \
  "untrusted PR comment before resume: needs-you 'untrusted input since claim: PR comment by bob'"
assert_contains "$(logf gh.log)" "api repos/martinciu/ccpulse/issues/12/comments --paginate" \
  "untrusted PR comment before resume: the recorded PR's conversation is read"
assert_order "untrusted PR comment before resume: factory:needs-you, then factory:retry off" \
  "--add-label factory:needs-you" "--remove-label factory:retry"
assert_not_contains "$(logf gh.log)" "--add-label factory:working" "untrusted PR comment before resume: not re-claimed"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "untrusted PR comment before resume: factory:working never touched"
assert_contains "$(comments)" "/pull/12" "untrusted PR comment before resume: the hand-off links the recorded PR"
assert_eq "$(rec outcome)" "needs-you" "untrusted PR comment before resume: record needs-you"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=untrusted input since claim: PR comment by bob" \
  "untrusted PR comment before resume: summary (no run: rc=-)"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "untrusted PR comment before resume: the pass ends there (no queue)"
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12; pr_locked_in_time 12
set_pr_thread reviews 12 bob; run_cli
assert_eq "$(logf claude.log)" "" "untrusted PR review before resume: no run"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=untrusted input since claim: PR review by bob" \
  "untrusted PR review before resume: needs-you 'untrusted input since claim: PR review by bob'"
assert_contains "$(logf gh.log)" "--remove-label factory:retry" "untrusted PR review before resume: factory:retry off"
# The issue's own threads come first, as after a run.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12
set_pr_thread reviews 12 mallory; set_comments 547 bob; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=untrusted input since claim: comment by bob" \
  "untrusted PR review + issue comment before resume: the issue is checked first"
# A private repo: the recorded PR's thread is no reason, the resume runs.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12; set_pr_thread reviews 12 bob
echo PRIVATE >"$SHIM/visibility"; run_cli
assert_contains "$(logf claude.log)" "[--resume]" "PR review before resume, private repo: resumes"
assert_not_contains "$(comments)" "PR review by" "PR review before resume, private repo: ... the review is not the reason"
# No PR on record, and the resume names none: the PR thread is never read.
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); claude_says "FACTORY: stopped $EM Step 1: x"; run_cli
assert_contains "$(logf claude.log)" "[--resume]" "no PR on record: resumes"
assert_eq "$(ghc '--json visibility')" "2" "no PR on record: ... no visibility read for a PR thread (the two reads are the lookup's and the watcher's)"
assert_order "no PR on record: ... which comes before the resume" "--json visibility" "claude -p --resume"
assert_not_contains "$(logf gh.log)" "pulls/12/" "no PR on record: ... nor any PR review thread"
assert_not_contains "$(logf gh.log)" "issues/12/comments" "no PR on record: ... nor a PR conversation"
# factory:needs-you can't be added: factory:retry stays (an unlabelled issue
# would be queued again), the record is needs-you all the same.
cli_reset; waiting_retry 1 $((WNOW - 1)); set_comments 547 bob; touch "$SHIM/add-label.factory:needs-you.fail"; run_cli
assert_eq "$rc" "0" "needs-you label fails before resume: exit 0"
assert_not_contains "$(logf gh.log)" "--remove-label factory:retry" "needs-you label fails before resume: factory:retry kept"
assert_eq "$(rec outcome)" "needs-you" "needs-you label fails before resume: record needs-you (no second comment later)"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM factory:needs-you not added; factory:retry kept" \
  "needs-you label fails before resume: logged"

# Closed, or factory:retry removed by hand: the retry is dropped, the queue
# is read the same pass (the live re-read skips #547 itself).
cli_reset; waiting_retry 1 $((WNOW + 600))
printf '%s' '{"state":"CLOSED","labels":[{"name":"factory:retry"}]}' >"$SHIM/issue-state-547.json"
live_547 CLOSED factory:retry
run_cli
assert_eq "$rc" "0" "drop: closed -> exit 0"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 outcome=needs-you rc=- reason=retry dropped: closed" "drop: closed"
assert_contains "$out" "$P outcome=needs-you rc=- reason=retry dropped: closed" "drop: ... the summary on stdout too"
assert_eq "$(rec outcome)" "needs-you" "drop: record needs-you"
assert_contains "$(logf gh.log)" "--label quick-fix" "drop: the queue is read the same pass"
assert_contains "$(flog)" "skip: martinciu/ccpulse#547 $EM issue CLOSED" "drop: ... which skips the closed issue"
assert_contains "$(flog)" "pass: nothing eligible" "drop: ... to its end"
assert_not_contains "$(logf gh.log)" "issue edit" "drop: no label touched"
assert_eq "$(comments)" "" "drop: no comment"
assert_eq "$(logf osascript.args)" "" "drop: no notification"
assert_eq "$(logf s.log)" "" "drop: no tmux"
assert_eq "$(logf claude.log)" "" "drop: no run"
cli_reset; waiting_retry 1 $((WNOW + 600))
printf '%s' '{"state":"OPEN","labels":[]}' >"$SHIM/issue-state-547.json"; live_547 OPEN
run_cli
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 outcome=needs-you rc=- reason=retry dropped: label removed" "drop: label removed"
assert_eq "$(rec outcome)" "needs-you" "drop: label removed -> record needs-you"
assert_not_contains "$(logf gh.log)" "issue edit" "drop: label removed -> nothing claimed"
# Two waiting retries: a drop moves on to the next one, the queue stays unread.
cli_reset; waiting_retry 1 $((WNOW + 600))
printf '%s' '{"state":"CLOSED","labels":[{"name":"factory:retry"}]}' >"$SHIM/issue-state-547.json"
qff_record_write martinciu/ccpulse 548 checkout="$CCO" project=ccpulse started="$(date +%s)" outcome=retry \
  branch=548 bead=ccpulse-548 worktree="$CWT" session_id="$NSID" pr= attempts=1 retry_at=$((WNOW + 900)) infra="$IR"
printf '%s' "$WAITING" >"$SHIM/issue-state-548.json"
run_cli
assert_eq "$rc" "0" "two retries: exit 0"
assert_eq "$(grep -c 'retry dropped: closed' "$QFF_LOG_DIR/factory.log")" "1" "two retries: the closed one is dropped once"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 outcome=needs-you rc=- reason=retry dropped: closed" "two retries: #547 dropped"
assert_contains "$(flog)" "$EM martinciu/ccpulse#548 resumes then" "two retries: the cooldown line names #548"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "two retries: the queue isn't read"
# The drop can't be recorded: the factory failed (exit 1), the queue waits.
cli_reset; waiting_retry 1 $((WNOW + 600))
printf '%s' '{"state":"OPEN","labels":[]}' >"$SHIM/issue-state-547.json"; live_547 OPEN
chmod 555 "$QFF_STATE_DIR/runs"; run_cli; chmod 755 "$QFF_STATE_DIR/runs"
assert_eq "$rc" "1" "drop: the record can't be written -> exit 1"
assert_not_contains "$(flog)" "retry dropped" "drop: ... no summary (the next pass tries again)"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "drop: ... the queue isn't read"

# Still factory:working (factory:retry wasn't added, or factory:working didn't
# come off, and orphan recovery's search lags): neither dropped nor resumed.
cli_reset; waiting_retry 1 $((WNOW - 1))
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"}]}' >"$SHIM/issue-state-547.json"
run_cli
assert_eq "$rc" "0" "still factory:working: exit 0"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 still factory:working $EM left to orphan recovery" "still factory:working: logged"
assert_eq "$(logf claude.log)" "" "still factory:working: no resume"
assert_eq "$(rec outcome)" "retry" "still factory:working: not dropped"
assert_not_contains "$(logf gh.log)" "issue edit" "still factory:working: no label touched"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "still factory:working: queue not read"
# Orphan recovery searches open issues only: a closed one is dropped even so.
cli_reset; waiting_retry 1 $((WNOW - 1))
printf '%s' '{"state":"CLOSED","labels":[{"name":"factory:retry"},{"name":"factory:working"}]}' >"$SHIM/issue-state-547.json"
live_547 CLOSED factory:retry factory:working
run_cli
assert_contains "$(flog)" "reason=retry dropped: closed" "closed + factory:working: dropped (never left waiting)"

# --issue while a retry waits.
cli_reset; no_pr; waiting_retry 1 $((WNOW + 600)); claude_says "FACTORY: stopped $EM Step 3: x"; run_cli --issue martinciu/ccpulse#547
assert_contains "$(logf claude.log)" "[--resume]" "--issue the waiting issue: resumes now"
assert_not_contains "$(flog)" "cooldown" "--issue the waiting issue: no cooldown"
cli_reset; no_pr; waiting_retry 1 $((WNOW + 600)); claude_says "FACTORY: stopped $EM Step 3: x"; run_cli --issue Martinciu/CCpulse#547
assert_contains "$(logf claude.log)" "[--resume]" "--issue the waiting issue, other case: resumes now (GitHub names are case-insensitive)"
cli_reset; waiting_retry 1 $((WNOW - 1)); run_cli --issue martinciu/gruppo#9
assert_eq "$rc" "0" "--issue another: exit 0"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 waits for a retry $EM --issue martinciu/gruppo#9 not run" "--issue another: refused"
assert_eq "$(logf claude.log)" "" "--issue another: nothing run"
assert_not_contains "$(logf gh.log)" "issue view 9 " "--issue another: not even read"
assert_eq "$(rec outcome)" "retry" "--issue another: the retry keeps waiting"

# The quota check, the re-claim and the record before a resume.
cli_reset; waiting_retry 1 $((WNOW - 1)); set_quota '.percent_7d = 99'; run_cli
assert_eq "$rc" "0" "quota over the line: a due retry -> exit 0"
assert_contains "$(flog)" "$EM skipping martinciu/ccpulse#547" "quota over the line: logged"
assert_eq "$(logf claude.log)" "" "quota over the line: no resume"
assert_eq "$(rec outcome)" "retry" "quota over the line: still waiting"
assert_not_contains "$(logf gh.log)" "issue edit" "quota over the line: not re-claimed"
cli_reset; waiting_retry 1 $((WNOW - 1)); touch "$SHIM/ccpulse.fail"; run_cli
assert_eq "$rc|$(rec outcome)" "1|retry" "quota unavailable: a due retry -> exit 1, still waiting"
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); touch "$SHIM/add-label.factory:working.fail"; run_cli
assert_eq "$rc|$(rec outcome)" "1|retry" "re-claim fails: exit 1, still waiting"
assert_eq "$(logf claude.log)" "" "re-claim fails: no run"
assert_not_contains "$(logf gh.log)" "--remove-label factory:retry" "re-claim fails: factory:retry stays"
assert_true "re-claim fails: no resume line" test ! -s "$QFF_LOG_DIR/runs.log"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM re-claim failed" "re-claim fails: logged"
# The labels are checked first, as for a fresh claim.
cli_reset; waiting_retry 1 $((WNOW - 1)); claimed_opens_pr_during_run; run_cli
assert_eq "$rc" "0" "re-claim: missing labels -> the resume still runs"
assert_contains "$(logf gh.log)" "label create factory:working" "re-claim: a missing factory:working is created"
assert_order "re-claim: label create, then factory:working on, then the resume" \
  "gh label create factory:working" "--add-label factory:working" "claude -p --resume"
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); touch "$SHIM/label-list.fail"; run_cli
assert_eq "$rc|$(rec outcome)" "1|retry" "re-claim: labels unavailable -> exit 1, still waiting"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM labels unavailable, the retry keeps waiting" "re-claim: labels unavailable -> logged"
assert_eq "$(logf claude.log)" "" "re-claim: labels unavailable -> no run"
assert_not_contains "$(logf gh.log)" "issue edit" "re-claim: labels unavailable -> nothing claimed"
# A due retry under a reached daily cap waits: the brake comes first.
cli_reset; waiting_retry 1 $((WNOW - 1)); CLI_ENV=(QFF_DAILY_CAP=5)
mkdir -p "$QFF_LOG_DIR"
for i in 1 2 3 4 5; do echo "$TODAY 0$i:00:00 start martinciu/ccpulse#$i"; done >"$QFF_LOG_DIR/runs.log"
run_cli
assert_eq "$rc|$(rec outcome)" "0|retry" "cap over a due retry: exit 0, still waiting"
assert_contains "$(flog)" "pass: daily cap reached" "cap over a due retry: logged"
assert_eq "$(logf claude.log)" "" "cap over a due retry: no run"
# Orphan recovery comes before the cooldown (the retry doesn't skip it).
cli_reset; waiting_retry 1 $((WNOW + 600)); run_cli
assert_order "cooldown: the orphan search comes before the waiting retry is read" \
  "gh search issues --owner martinciu --label factory:working" "gh issue view 547"
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); chmod 555 "$QFF_STATE_DIR/runs"; run_cli; chmod 755 "$QFF_STATE_DIR/runs"
assert_eq "$rc" "1" "record unwritable at the re-claim: exit 1"
assert_eq "$(logf claude.log)" "" "record unwritable at the re-claim: no run"
assert_contains "$(comments)" "quickfix-factory: run record unavailable" "record unwritable at the re-claim: needs-you"

# A first run that fails on infrastructure but names its PR records it (once
# verified); its resume then ends merge-ready on that PR → merged as today.
cli_reset
printf 1 >"$SHIM/claude.rc"; claude_says $'did the work\nFACTORY: merge-ready PR #12' "$UNCH"
run_cli
assert_eq "$(rec outcome)|$(rec pr)" "retry|12" "retry + PR: the first run's verified PR is recorded"
qff_record_write martinciu/ccpulse 547 retry_at=$(($(date +%s) - 1))
printf '%s' "$WAITING" >"$SHIM/issue-state-547.json"; claimed_during_run
rm -f "$SHIM/claude.rc"; claude_says $'resumed\nFACTORY: merge-ready PR #12'
run_cli
assert_contains "$(logf claude.log)" "[--resume]" "retry + PR: the next due pass resumes"
assert_true "retry + PR: the first run's JSON is kept, the resume's beside it" test -s "$RUNJSON" -a -s "$R1"
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "retry + PR: the resume ends merge-ready -> merged"
# A resume's recorded PR never stands in for one this run can't verify.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12; pr_locked_in_time 12
claimed_during_run; cli_pr '.headRefName = "999-other"'; no_pr; claude_says $'resumed\nFACTORY: merge-ready PR #12'
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=merge-ready PR #12 ignored: head 999-other" \
  "resume: a recorded PR it can't verify now -> ignored, never the gate"
assert_not_contains "$(logf gh.log)" "pr merge" "resume: ... no merge"

# Review Focus 1, 2, 3, 4
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 worktree="$T/gone"; run_cli
assert_eq "$rc" "0" "RF1: worktree gone -> exit 0"
assert_contains "$(comments)" "quickfix-factory: worktree missing" "RF1: worktree gone -> needs-you"
assert_eq "$(logf claude.log)" "" "RF1: no run"
assert_not_contains "$(logf gh.log)" "--add-label factory:working" "RF1: not re-claimed"
assert_contains "$(logf gh.log)" "--remove-label factory:retry" "RF1: factory:retry off"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=worktree missing" "RF1: summary"
cli_reset; waiting_retry 1 $((WNOW + 600)); qff_record_write martinciu/ccpulse 547 worktree="$T/gone"; run_cli
assert_contains "$(comments)" "quickfix-factory: worktree missing" "RF1: ... handed over before its time, not after a cooldown"
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 session_id=nope; run_cli
assert_contains "$(comments)" "quickfix-factory: retry record unreadable" "RF2: bad session id -> needs-you"
assert_eq "$(logf claude.log)" "" "RF2: ... never claude --resume with it"
assert_eq "$(logf s.log)" "" "RF2: ... no tmux on it"
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 session_id=; run_cli
assert_contains "$(comments)" "quickfix-factory: retry record unreadable" "RF2: no session id -> needs-you"
cli_reset; waiting_retry 1 soon; run_cli
assert_contains "$(comments)" "quickfix-factory: retry record unreadable" "RF2: bad retry_at -> needs-you"
cli_reset; waiting_retry 1 ""; run_cli
assert_contains "$(comments)" "quickfix-factory: retry record unreadable" "RF2: empty retry_at -> needs-you"
assert_eq "$(logf claude.log)" "" "RF2: empty retry_at -> never taken as due"
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 worktree=; run_cli
assert_contains "$(comments)" "quickfix-factory: retry record unreadable" "RF2: no worktree on record -> needs-you"
cli_reset; waiting_retry 1 $((WNOW - 1)); claimed_opens_pr_during_run; CLI_ENV=(QFF_TIMEOUT=1); echo 5 >"$SHIM/claude.sleep"; run_cli
assert_eq "$rc|$(rec outcome)" "142|needs-you" "RF3: resume times out -> needs-you, exit 142"
assert_eq "$(summary)" "$P outcome=needs-you rc=142 reason=run timed out" "RF3: summary"
assert_not_contains "$(logf gh.log)" "--add-label factory:retry" "RF3: a timeout is no infrastructure failure"
assert_order "RF3: factory:retry off at the re-claim, factory:working off after the hand-off" \
  "--remove-label factory:retry" "--add-label factory:needs-you" "--remove-label factory:working"
cli_reset; waiting_retry 1 $((WNOW - 1)); touch "$SHIM/issue-state.fail"; run_cli
assert_eq "$rc|$(rec outcome)" "1|retry" "RF4: issue view fails -> exit 1, still waiting"
assert_eq "$(logf claude.log)" "" "RF4: no run"
assert_not_contains "$(logf gh.log)" "issue edit" "RF4: nothing dropped or claimed"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM issue unavailable" "RF4: logged"

# ── a waiting retry that can't be reached (#490) ──
# A pass that can't re-read or re-claim its waiting retry counts a miss in the
# run record; QFF_RETRY_MISSES misses in a row (default 3) end the wait: the
# owner gets the issue, once. The passes of one case share a world: no
# reset_logs between them (it deletes factory.log and the notification log).

# notified → how many notifications the world has seen so far.
notified() { local c; c=$(grep -c -- '--- call' "$SHIM/osascript.argv" 2>/dev/null) || true; echo "${c:-0}"; }

# The bound, the issue unreachable (read, label and comment all fail).
cli_reset; waiting_retry 1 $((WNOW - 1))
touch "$SHIM/issue-state.fail" "$SHIM/add-label.fail" "$SHIM/comment.fail"
run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|1" "bound: first miss -> exit 1, still waiting, misses 1"
assert_contains "$(flog)" "$P $EM issue unavailable, the retry keeps waiting (miss 1 of 3)" "bound: first miss logged with its count"
run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|2" "bound: second miss -> misses 2"
assert_contains "$(flog)" "$P $EM issue unavailable, the retry keeps waiting (miss 2 of 3)" "bound: second miss logged with its count"
assert_eq "$(logf osascript.argv)" "" "bound: no message below the bound"
assert_not_contains "$(logf gh.log)" "issue edit" "bound: no label touched below the bound"
run_cli
assert_eq "$rc|$(rec outcome)" "1|needs-you" "bound: third miss -> handed over, exit 1"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=retry given up: issue unavailable (3 passes)" "bound: summary"
assert_contains "$out" "$P outcome=needs-you rc=- reason=retry given up: issue unavailable (3 passes)" "bound: ... on stdout too"
assert_not_contains "$(flog)" "(miss 3 of 3)" "bound: the pass that gives up logs no third 'keeps waiting'"
assert_eq "$(notified)" "1" "bound: one notification"
assert_contains "$(logf osascript.args)" "martinciu/ccpulse#547: retry given up: issue unavailable (3 passes) $EM tmux ccpulse/547" \
  "bound: ... which says why, and names the tmux session"
assert_contains "$(logf s.log)" "argv: [ccpulse] [547]" "bound: the tmux session resuming the run is opened"
assert_contains "$(logf s.log)" "S_CLAUDE_CMD=claude --resume $RSID" "bound: ... on the recorded session"
assert_contains "$(flog)" "$P $EM factory:needs-you not added; factory:retry kept" "bound: the label that couldn't be added keeps factory:retry"
assert_eq "$(logf claude.log)" "" "bound: no run"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "bound: the queue isn't read in the pass that gives up"

# The labels can't be read at the re-claim, three passes in a row (the issue
# itself answers, so the hand-over's label and comment land).
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12; pr_locked_in_time 12
touch "$SHIM/label-list.fail"
run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|1" "bound, labels: first miss"
assert_contains "$(flog)" "$P $EM labels unavailable, the retry keeps waiting (miss 1 of 3)" "bound, labels: logged with its count"
run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|2" "bound, labels: second miss"
assert_eq "$(comments)" "" "bound, labels: no comment below the bound"
run_cli
assert_eq "$rc|$(rec outcome)" "1|needs-you" "bound, labels: third miss -> handed over, exit 1"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=retry given up: labels unavailable (3 passes)" "bound, labels: summary"
assert_order "bound, labels: factory:needs-you on, then factory:retry off" \
  "--add-label factory:needs-you" "--remove-label factory:retry"
assert_not_contains "$(logf gh.log)" "--add-label factory:working" "bound, labels: never re-claimed"
assert_eq "$(comments | wc -l | tr -d ' ')" "1" "bound, labels: one comment"
assert_contains "$(comments)" "quickfix-factory: retry given up: labels unavailable (3 passes) $EM https://github.com/martinciu/ccpulse/pull/12" \
  "bound, labels: ... with the reason and the recorded PR"
assert_eq "$(notified)" "1" "bound, labels: one notification"
assert_eq "$(cat "$SHIM/locked-547")|$(rec locked)" "false|" "bound, labels: the issue is given back unlocked"
assert_eq "$(logf claude.log)" "" "bound, labels: no run"

# factory:working can't be added, three passes in a row.
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); touch "$SHIM/add-label.factory:working.fail"
run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|1" "bound, re-claim: first miss"
assert_contains "$(flog)" "$P $EM re-claim failed, the retry keeps waiting (miss 1 of 3)" "bound, re-claim: logged with its count"
run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|2" "bound, re-claim: second miss"
run_cli
assert_eq "$rc|$(rec outcome)" "1|needs-you" "bound, re-claim: third miss -> handed over, exit 1"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=retry given up: re-claim failed (3 passes)" "bound, re-claim: summary"
assert_contains "$(logf gh.log)" "--remove-label factory:retry" "bound, re-claim: factory:retry off"
assert_true "bound, re-claim: no resume line" test ! -s "$QFF_LOG_DIR/runs.log"
assert_eq "$(logf claude.log)" "" "bound, re-claim: no run"

# Misses of different kinds count together; the last one names the reason.
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); touch "$SHIM/issue-state.fail"; run_cli
assert_eq "$rc|$(rec misses)" "1|1" "mixed: the issue unavailable -> miss 1"
rm -f "$SHIM/issue-state.fail"; touch "$SHIM/label-list.fail"; run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|2" "mixed: then the labels unavailable -> miss 2"
assert_contains "$(flog)" "$P $EM labels unavailable, the retry keeps waiting (miss 2 of 3)" "mixed: ... counted on from the first"
rm -f "$SHIM/label-list.fail"; touch "$SHIM/add-label.factory:working.fail"; run_cli
assert_eq "$rc|$(rec outcome)" "1|needs-you" "mixed: then the re-claim fails -> handed over on the third pass"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=retry given up: re-claim failed (3 passes)" "mixed: the reason is the last miss's"
# The pass after the give-up finds no waiting retry: the queue is read again.
assert_not_contains "$(logf gh.log)" "--label quick-fix" "after the give-up: the queue wasn't read so far"
rm -f "$SHIM/add-label.factory:working.fail"; set_search; run_cli
assert_eq "$rc" "0" "after the give-up: the next pass -> exit 0"
assert_contains "$(logf gh.log)" "--label quick-fix" "after the give-up: ... it reads the queue"
assert_contains "$(flog)" "pass: nothing eligible" "after the give-up: ... to its end"
assert_eq "$(logf claude.log)" "" "after the give-up: no run"
assert_eq "$(notified)" "1" "after the give-up: no second notification"
assert_eq "$(comments | wc -l | tr -d ' ')" "1" "after the give-up: no second comment"

# A pass after a give-up never fails on an issue that stays unreachable.
# (Nothing recovers between the two passes: the issue still can't be read,
# labelled or commented on; only the queue is emptied.)
cli_reset; CLI_ENV=(QFF_RETRY_MISSES=1); waiting_retry 1 $((WNOW - 1))
touch "$SHIM/issue-state.fail" "$SHIM/add-label.fail" "$SHIM/comment.fail"
run_cli
assert_eq "$rc|$(rec outcome)|$(notified)" "1|needs-you|1" "unreachable after the give-up: given up, one notification"
assert_not_contains "$(logf gh.log)" "--label quick-fix" "unreachable after the give-up: the queue wasn't read so far"
assert_eq "$(rec owed)" "factory:needs-you" "unreachable after the give-up: the label that couldn't be added is owed"
assert_not_contains "$(flog)" "hand-over labels unreadable" "unreachable after the give-up: the janitor hasn't looked at it yet"
n_edits=$(grep -c -- 'issue edit' "$SHIM/gh.log")
set_search; run_cli
assert_eq "$rc" "0" "unreachable after the give-up: the next pass -> exit 0"
assert_contains "$(logf gh.log)" "--label quick-fix" "unreachable after the give-up: ... it reads the queue"
assert_eq "$(logf claude.log)" "" "unreachable after the give-up: no run"
assert_eq "$(notified)" "1" "unreachable after the give-up: no second notification"
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 $EM hand-over labels unreadable, retried next pass" \
  "unreachable after the give-up: the next pass's janitor can't read the labels -> logged"
assert_eq "$(rec owed)" "factory:needs-you" "unreachable after the give-up: ... the label is still owed"
assert_eq "$(grep -c -- 'issue edit' "$SHIM/gh.log")" "$n_edits" "unreachable after the give-up: ... and that pass edits no label"
assert_eq "$(logf cli.err)" "" "unreachable after the give-up: ... nothing on stderr"

# The count starts over once a pass reaches the cooldown line.
cli_reset; waiting_retry 1 $((WNOW + 600)); touch "$SHIM/issue-state.fail"; run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|1" "cooldown restart: a miss before retry_at is counted too"
rm -f "$SHIM/issue-state.fail"; run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "0|retry|" "cooldown restart: the issue is read again -> exit 0, the count is cleared"
assert_contains "$(flog)" "pass: cooldown until $(date -r $((WNOW + 600)) +%H:%M) $EM martinciu/ccpulse#547 resumes then (attempt 2 of 3)" \
  "cooldown restart: the cooldown line"
touch "$SHIM/issue-state.fail"; run_cli
assert_eq "$rc|$(rec misses)" "1|1" "cooldown restart: the next miss is the first again"
# A cooldown pass with no miss before it writes nothing (a record write
# replaces the file, so the inode would change).
cli_reset; waiting_retry 1 $((WNOW + 600)); ino=$(stat -f %i "$RECF"); run_cli
assert_eq "$rc|$(stat -f %i "$RECF")" "0|$ino" "cooldown, no miss before: the record is not written"
# The count can't be cleared: the factory failed (exit 1), the line is logged.
cli_reset; waiting_retry 1 $((WNOW + 600)); qff_record_write martinciu/ccpulse 547 misses=1
chmod 555 "$QFF_STATE_DIR/runs"; run_cli; chmod 755 "$QFF_STATE_DIR/runs"
assert_eq "$rc|$(rec misses)" "1|1" "cooldown, the clear fails: exit 1, the count stays"
assert_contains "$(flog)" "$EM martinciu/ccpulse#547 resumes then" "cooldown, the clear fails: the cooldown line is still logged"
assert_contains "$(flog)" "$P $EM run record update failed" "cooldown, the clear fails: logged"
# The count starts over at the re-claim too.
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 misses=2
claimed_during_run; claude_says "FACTORY: stopped $EM Step 3: x"; run_cli
assert_contains "$(logf claude.log)" "[--resume]" "re-claim restart: two misses, then the re-claim works -> the resume runs"
assert_eq "$(rec outcome)|$(rec misses)" "needs-you|" "re-claim restart: the count is cleared with the re-claim"
# A quota skip neither counts nor restarts.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 misses=1
set_quota '.percent_7d = 99'; run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "0|retry|1" "quota skip: exit 0, the count stays as it was"

# The bound is the knob's.
cli_reset; CLI_ENV=(QFF_RETRY_MISSES=1); waiting_retry 1 $((WNOW - 1)); touch "$SHIM/issue-state.fail"; run_cli
assert_eq "$rc|$(rec outcome)" "1|needs-you" "QFF_RETRY_MISSES=1: the first miss hands over, exit 1"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=retry given up: issue unavailable (1 passes)" "QFF_RETRY_MISSES=1: summary"
assert_not_contains "$(flog)" "the retry keeps waiting" "QFF_RETRY_MISSES=1: no 'keeps waiting' line"
cli_reset; CLI_ENV=(QFF_RETRY_MISSES=5); waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 misses=3
touch "$SHIM/issue-state.fail"; run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|4" "QFF_RETRY_MISSES=5: the fourth miss still waits"
assert_contains "$(flog)" "(miss 4 of 5)" "QFF_RETRY_MISSES=5: ... logged against the knob"

# Review Focus 2: the count is never trusted as a number.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 misses=abc
touch "$SHIM/issue-state.fail"; run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|1" "RF2: misses=abc counts as 0 -> one miss makes 1"
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 misses=08
touch "$SHIM/issue-state.fail"; run_cli
assert_eq "$rc|$(rec outcome)" "1|needs-you" "RF2: misses=08 reads as 8 (never octal) -> 9 of 3, handed over, exit 1"
assert_eq "$(logf cli.err)" "" "RF2: ... and bash reports no arithmetic error"
# The record can't be written at a miss: logged, the pass fails as any miss.
cli_reset; waiting_retry 1 $((WNOW - 1)); touch "$SHIM/issue-state.fail"
chmod 555 "$QFF_STATE_DIR/runs"; run_cli; chmod 755 "$QFF_STATE_DIR/runs"
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|" "miss, record unwritable: exit 1, still waiting, nothing counted"
assert_contains "$(flog)" "$P $EM run record update failed" "miss, record unwritable: logged"
assert_contains "$(flog)" "$P $EM issue unavailable, the retry keeps waiting (miss 1 of 3)" "miss, record unwritable: ... with the miss line"

# Review Focus 3: a give-up at the re-read hands over with the record's
# fields as they are; a session id that is no UUID opens no tmux session.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 session_id=nope pr=12
touch "$SHIM/issue-state.fail"; run_cli; run_cli; run_cli
assert_eq "$rc|$(rec outcome)" "1|needs-you" "RF3: bad session id, three misses -> handed over"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=retry given up: issue unavailable (3 passes)" "RF3: ... as a wait given up (the issue was never read)"
assert_eq "$(notified)" "1" "RF3: one notification"
assert_eq "$(logf s.log)" "" "RF3: no tmux on a bad session id"
assert_contains "$(comments)" "pull/12" "RF3: the hand-over's comment links the recorded PR"

# --issue naming the waiting issue counts a miss like any pass.
cli_reset; waiting_retry 1 $((WNOW + 600)); touch "$SHIM/issue-state.fail"; run_cli --issue martinciu/ccpulse#547
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|1" "--issue the waiting issue, unreachable: a miss, exit 1"

# A dropped retry leaves nothing behind for a fresh claim made later in the
# same pass: not its PR in the comment, not its session in tmux. (The owner
# took factory:retry off and quick-fix is still on; the claim's lock fails, so
# the pass hands over before it has a branch, a session or a PR of its own.)
cli_reset; waiting_retry 1 $((WNOW + 600)); qff_record_write martinciu/ccpulse 547 pr=12
printf '%s' '{"state":"OPEN","labels":[]}' >"$SHIM/issue-state-547.json"; live_547 OPEN quick-fix
touch "$SHIM/lock.fail"; run_cli
assert_contains "$(flog)" "reason=retry dropped: label removed" "drop, then a claim: the retry is dropped"
assert_contains "$(logf gh.log)" "--add-label factory:working" "drop, then a claim: the same pass claims the issue afresh"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=lock failed" "drop, then a claim: ... and hands it over before a run"
assert_contains "$(comments)" "quickfix-factory: lock failed" "drop, then a claim: the hand-over's comment"
assert_not_contains "$(comments)" "pull/12" "drop, then a claim: the dropped record's PR is not linked"
assert_eq "$(logf s.log)" "" "drop, then a claim: no tmux session from the dropped record"
assert_eq "$(rec pr)|$(rec session_id)|$(rec branch)" "||" "drop, then a claim: the fresh claim's record starts empty"

# A hand-over whose labels didn't land: a waiting retry went to the owner, but
# factory:needs-you couldn't be added (factory:retry stays), or factory:retry
# didn't come off. The record is needs-you, so no pass looks at the issue's
# factory:retry again: the record says owed=factory:needs-you and the janitor
# of a later pass finishes the labels. The owner heard at the hand-over: no
# second comment, notification or tmux session. (The gh shim never changes an
# issue's labels: a pass that must see a label on rewrites issue-state-547.json.)
BOTH_ON='{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:needs-you"},{"name":"factory:retry"}]}'
JAN="janitor: martinciu/ccpulse#547 $EM"
# ghn <needle> → how many gh calls so far carry it (the failed ones too).
ghn() { local c; c=$(grep -c -F -- "$1" "$SHIM/gh.log" 2>/dev/null) || true; echo "${c:-0}"; }
tmuxed() { local c; c=$(grep -c '^argv:' "$SHIM/s.log" 2>/dev/null) || true; echo "${c:-0}"; }   # tmux sessions opened so far

# Case 2 of the issue: the hand-over label fails, a later pass finishes it.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 worktree="$T/gone"
touch "$SHIM/add-label.factory:needs-you.fail"; run_cli
assert_eq "$(rec outcome)|$(rec owed)" "needs-you|factory:needs-you" "owed: the label fails in a waiting-step hand-over -> marked"
assert_not_contains "$(logf gh.log)" "--remove-label factory:retry" "owed: factory:retry kept meanwhile"
assert_eq "$rc|$(tmuxed)" "0|1" "owed: ... exit 0 as today, the tmux session opened once"
assert_contains "$(flog)" "$P $EM factory:needs-you not added; factory:retry kept" "owed: ... the pass's own log line stays"
rm -f "$SHIM/add-label.factory:needs-you.fail"; set_search; n_notes=$(grep -c -- '--- call' "$SHIM/osascript.argv"); n_comments=$(comments | wc -l)
run_cli
assert_eq "$rc|$(rec owed)" "0|" "owed: the next pass finishes the hand-over"
assert_eq "$(grep -c -- '--add-label factory:needs-you' "$SHIM/gh.log")|$(grep -c -- '--remove-label factory:retry' "$SHIM/gh.log")" \
  "2|1" "owed: the label is added again (the first try failed), then factory:retry comes off once"
assert_eq "$(grep -c -- '--- call' "$SHIM/osascript.argv")|$(comments | wc -l)" "$n_notes|$n_comments" "owed: no second notification, no second comment"
assert_eq "$(logf claude.log)" "" "owed: nothing is run"
assert_eq "$(tmuxed)" "1" "owed: no second tmux session"
assert_contains "$(flog)" "$JAN hand-over finished" "owed: logged by the janitor"
assert_contains "$(flog)" "pass: nothing eligible" "owed: ... and the pass goes on to the queue"
assert_eq "$(rec outcome)" "needs-you" "owed: the record stays needs-you"
# Finished: the pass after that asks nothing more about the issue.
n_views=$(ghn "issue view 547"); run_cli
assert_eq "$rc|$(ghn "issue view 547")|$(ghn "issue edit")" "0|$n_views|3" "owed: once finished, a later pass makes no call for the issue's labels"

# A clean hand-over owes nothing: the record carries no marker, so the janitor
# of a later pass never reads the issue's labels for it.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 worktree="$T/gone"
run_cli
assert_eq "$rc|$(rec outcome)|$(rec owed)" "0|needs-you|" "owed, clean: a waiting-step hand-over whose labels all land -> nothing owed"
LABELS_READ="issue view 547 -R martinciu/ccpulse --json state,labels"
n_views=$(ghn "$LABELS_READ")
assert_true "owed, clean: the pass read the issue's labels (the count below isn't vacuous)" test "$n_views" -ge 1
set_search; run_cli
assert_eq "$rc|$(ghn "$LABELS_READ")" "0|$n_views" "owed, clean: the next pass reads no labels for it"

# The label lands, but factory:retry doesn't come off.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 worktree="$T/gone"
touch "$SHIM/remove-label.fail"; run_cli
assert_eq "$rc|$(rec outcome)|$(rec owed)" "0|needs-you|factory:needs-you" "owed, removal: factory:retry doesn't come off at the hand-over -> marked"
assert_contains "$(flog)" "$P $EM removing factory:retry failed" "owed, removal: the pass's own log line stays"
assert_eq "$(ghn "--add-label factory:needs-you")|$(ghn "--remove-label factory:retry")|$(notified)" "1|1|1" \
  "owed, removal: the owner was told once (label, notification)"
rm -f "$SHIM/remove-label.fail"; printf '%s' "$BOTH_ON" >"$SHIM/issue-state-547.json"; set_search; n_comments=$(comments | wc -l)
run_cli
assert_eq "$rc|$(rec owed)" "0|" "owed, removal: the next pass finishes the hand-over"
assert_eq "$(ghn "--add-label factory:needs-you")|$(ghn "--remove-label factory:retry")" "1|2" \
  "owed, removal: the label isn't added again, factory:retry comes off at the second try"
assert_eq "$(notified)|$(comments | wc -l)|$(tmuxed)" "1|$n_comments|1" "owed, removal: no second notification, comment or tmux session"

# A pass that holds factory:working marks nothing: its kept label is orphan
# recovery's to find (a first run, and a waiting retry once it is re-claimed).
cli_reset; no_pr; claude_says $'stuck\nFACTORY: stopped — Step 3: no idea'; touch "$SHIM/add-label.factory:needs-you.fail"
run_cli
assert_eq "$(rec outcome)|$(rec owed)" "needs-you|" "owed: a pass that holds factory:working -> nothing marked when the label fails"
assert_contains "$(flog)" "factory:needs-you not added; factory:working kept for the next pass" "owed: ... logged as today"
cli_reset; no_pr; claude_says $'stuck\nFACTORY: stopped — Step 3: no idea'; touch "$SHIM/remove-label.fail"
run_cli
assert_eq "$(rec outcome)|$(rec owed)" "needs-you|" "owed: a pass that holds factory:working -> nothing marked when factory:working doesn't come off"
assert_contains "$(flog)" "$P $EM removing factory:working failed" "owed: ... logged as today"
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); claude_says "FACTORY: stopped $EM Step 3: x"; touch "$SHIM/add-label.factory:needs-you.fail"
run_cli
assert_contains "$(logf claude.log)" "[--resume]" "owed: a re-claimed retry runs"
assert_eq "$(rec outcome)|$(rec owed)" "needs-you|" "owed: ... it holds factory:working by then -> nothing marked when the label fails"
assert_contains "$(flog)" "factory:needs-you not added; factory:working kept for the next pass" "owed: ... logged as today"

# The janitor's try keeps failing: no pass fails over it (the janitor runs
# bare under errexit), the marker stays, and each failure is logged.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 worktree="$T/gone"
touch "$SHIM/add-label.factory:needs-you.fail"; run_cli
assert_eq "$(rec outcome)|$(rec owed)" "needs-you|factory:needs-you" "owed, still failing: an owed hand-over"
set_search; run_cli
assert_eq "$rc|$(rec owed)" "0|factory:needs-you" "owed, still failing: the add fails again -> exit 0, still owed"
assert_contains "$(flog)" "$JAN adding factory:needs-you failed, retried next pass" "owed, still failing: ... logged"
assert_eq "$(ghn "--add-label factory:needs-you")|$(ghn "--remove-label factory:retry")" "2|0" \
  "owed, still failing: ... one more try at the label, factory:retry kept"
assert_contains "$(flog)" "pass: nothing eligible" "owed, still failing: ... and the pass goes on to the queue"
assert_eq "$(logf cli.err)" "" "owed, still failing: ... nothing on stderr"
rm -f "$SHIM/add-label.factory:needs-you.fail"; touch "$SHIM/remove-label.fail"; run_cli
assert_eq "$rc|$(rec owed)" "0|factory:needs-you" "owed, still failing: then the removal fails -> exit 0, still owed"
assert_contains "$(flog)" "$JAN removing factory:retry failed, retried next pass" "owed, still failing: ... logged"
assert_eq "$(ghn "--add-label factory:needs-you")|$(ghn "--remove-label factory:retry")" "3|1" \
  "owed, still failing: ... the label went on, one try at factory:retry"
assert_eq "$(logf cli.err)" "" "owed, still failing: ... nothing on stderr"
rm -f "$SHIM/remove-label.fail"; printf '%s' "$BOTH_ON" >"$SHIM/issue-state-547.json"; run_cli
assert_eq "$rc|$(rec owed)" "0|" "owed, still failing: then both work -> finished"
assert_eq "$(ghn "--add-label factory:needs-you")|$(ghn "--remove-label factory:retry")" "3|2" \
  "owed, still failing: ... the label isn't added again, factory:retry comes off"
assert_contains "$(flog)" "$JAN hand-over finished" "owed, still failing: ... logged"
assert_eq "$(notified)|$(comments | wc -l | tr -d ' ')|$(tmuxed)" "1|1|1" "owed, still failing: one notification, comment and tmux session over the four passes"
assert_eq "$(logf claude.log)" "" "owed, still failing: nothing is run"

# Review Focus 4: the issue comes back after a false give-up. Nothing of the
# hand-over reached it (label, comment and unlock all failed), so it still
# says factory:retry and is still locked; the next pass's janitor takes the
# lock off (its lock retry) and finishes the labels.
cli_reset; waiting_retry 1 $((WNOW - 1))
touch "$SHIM/issue-state.fail" "$SHIM/add-label.fail" "$SHIM/comment.fail" "$SHIM/unlock.fail"
run_cli; run_cli; run_cli
assert_eq "$rc|$(rec outcome)|$(rec owed)|$(rec locked)" "1|needs-you|factory:needs-you|1" \
  "RF4: given up with nothing reaching the issue -> the label is owed, the lock still the factory's"
assert_eq "$(cat "$SHIM/locked-547")|$(ghn "--add-label factory:needs-you")|$(ghn "--remove-label factory:retry")" "true|1|0" \
  "RF4: ... still locked, one failed try at the label, factory:retry kept"
n_notes=$(notified); n_comments=$(comments | wc -l | tr -d ' ')
rm -f "$SHIM/issue-state.fail" "$SHIM/add-label.fail" "$SHIM/comment.fail" "$SHIM/unlock.fail"; set_search
run_cli
assert_eq "$rc" "0" "RF4: the issue is back -> the next pass exits 0"
assert_eq "$(logf claude.log)" "" "RF4: ... nothing is run"
assert_eq "$(notified)|$(comments | wc -l | tr -d ' ')" "$n_notes|$n_comments" "RF4: ... no second notification, no new comment"
assert_eq "$(ghn "--add-label factory:needs-you")|$(ghn "--remove-label factory:retry")" "2|1" \
  "RF4: ... the label is added, then factory:retry comes off"
assert_eq "$(rec owed)" "" "RF4: ... the marker is cleared"
assert_eq "$(cat "$SHIM/locked-547")|$(rec locked)" "false|" "RF4: ... and the janitor's lock retry unlocks the issue"
assert_not_contains "$(logf gh.log)" "--add-label factory:working" "RF4: ... it is never re-claimed"
assert_eq "$(rec outcome)" "needs-you" "RF4: ... the record stays needs-you"

# ── the issue lock while a retry waits (#486) ──
LOCK_READ="api repos/martinciu/ccpulse/issues/547 --jq .locked"

# A retry hand-off keeps the lock, and the resume of that claim runs under it.
# The run that gave up had opened no PR; the resume opens PR #12 while it runs.
cli_reset; no_pr
printf 1 >"$SHIM/claude.rc"; claude_says 'gave up' "$UNCH"
run_cli
assert_eq "$(rec outcome)|$(rec locked)" "retry|1" "lock+retry: a retry hand-off keeps locked=1 in the record"
assert_eq "$(cat "$SHIM/locked-547")" "true" "lock+retry: ... and the issue stays locked"
assert_not_contains "$(logf gh.log)" "$LOCK_DEL" "lock+retry: ... no unlock call"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "lock+retry: ... factory:working comes off as before"
qff_record_write martinciu/ccpulse 547 retry_at=$(($(date +%s) - 1))
printf '%s' "$WAITING" >"$SHIM/issue-state-547.json"; claimed_opens_pr_during_run
rm -f "$SHIM/claude.rc"; claude_says $'resumed\nFACTORY: merge-ready PR #12'
run_cli
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "lock+retry: the resume of that claim merges"
assert_contains "$(logf claude.log)" "[--resume]" "lock+retry: ... and it was a resume, not a new run"
assert_eq "$(cat "$SHIM/locked-547")" "false" "lock+retry: ... and only then is the issue unlocked"
assert_eq "$(grep -F -- '-X PUT' "$SHIM/gh.log")" "$LOCK_PUT
$PR_PUT" "lock+retry: one lock call on the issue for the whole claim (then one on the PR the resume opened)"

# Due and still locked: the lock is confirmed before the re-claim.
cli_reset; waiting_retry 1 $((WNOW - 1)); claimed_opens_pr_during_run
claude_says $'resumed\nFACTORY: merge-ready PR #12'
run_cli
assert_order "lock+retry: the lock is confirmed before the re-claim and the resume" \
  "$LOCK_READ" "--add-label factory:working" "claude -p --resume"
assert_not_contains "$(logf gh.log)" "$LOCK_PUT" "lock+retry: a resume doesn't lock again"
assert_eq "$(cat "$SHIM/locked-547")" "false" "lock+retry: a resume that merges takes the lock off"

# A resume that fails on infrastructure again waits again, still locked.
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1))
printf 1 >"$SHIM/claude.rc"; claude_says 'gave up again' "$UNCH"
run_cli
assert_eq "$(rec outcome)|$(rec attempts)|$(rec locked)" "retry|2|1" "lock+retry: a resume that fails again waits again, locked=1 kept"
assert_eq "$(cat "$SHIM/locked-547")" "true" "lock+retry: ... the issue stays locked"
assert_not_contains "$(logf gh.log)" "/lock" "lock+retry: ... no lock or unlock call in that pass"

# Unlocked while it waited: the owner takes over, nothing resumes.
cli_reset; waiting_retry 1 $((WNOW - 1)); echo false >"$SHIM/locked-547"
run_cli
assert_eq "$rc" "0" "lock+retry: unlocked during the wait -> exit 0"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=untrusted input since claim: issue unlocked" \
  "lock+retry: ... needs-you 'untrusted input since claim: issue unlocked'"
assert_eq "$(logf claude.log)" "" "lock+retry: ... no resume after an unlock during the wait"
assert_not_contains "$(logf gh.log)" "--add-label factory:working" "lock+retry: ... not re-claimed"
assert_not_contains "$(logf gh.log)" "$LOCK_PUT" "lock+retry: ... and not locked again"
cli_reset; waiting_retry 1 $((WNOW - 1)); touch "$SHIM/locked.fail"
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=untrusted input since claim: lock unavailable" \
  "lock+retry: the lock can't be read before a resume -> needs-you"
assert_eq "$(logf claude.log)" "" "lock+retry: ... no resume when the lock can't be read"

# A waiting retry handed over before its resume gives the issue back unlocked.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 worktree="$T/gone"
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=worktree missing" "lock+retry: a waiting retry handed over (worktree gone)"
assert_eq "$(cat "$SHIM/locked-547")|$(rec locked)" "false|" "lock+retry: ... is unlocked, locked cleared"
assert_order "lock+retry: ... told first, then unlocked, then factory:retry off" \
  "--add-label factory:needs-you" "$LOCK_DEL" "--remove-label factory:retry"
# ... and when that unlock fails there is no factory:working to keep.
cli_reset; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 worktree="$T/gone"; touch "$SHIM/unlock.fail"
run_cli
assert_eq "$rc" "0" "lock+retry: the unlock fails at a waiting retry's hand-off -> exit 0"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM unlock failed" "lock+retry: ... the failed unlock at the hand-off is logged"
assert_not_contains "$(flog)" "factory:retry kept" "lock+retry: ... no label is kept for it"
assert_contains "$(logf gh.log)" "--remove-label factory:retry" "lock+retry: ... factory:retry comes off"
assert_eq "$(rec outcome)|$(rec locked)" "needs-you|1" "lock+retry: ... the handed-over record keeps locked=1 for the janitor"

# A dropped retry is unlocked.
cli_reset; waiting_retry 1 $((WNOW + 600))
printf '%s' '{"state":"CLOSED","labels":[{"name":"factory:retry"}]}' >"$SHIM/issue-state-547.json"
live_547 CLOSED factory:retry
run_cli
assert_contains "$(flog)" "reason=retry dropped: closed" "lock+retry: a closed waiting retry is dropped"
assert_eq "$(cat "$SHIM/locked-547")|$(rec locked)" "false|" "lock+retry: ... and unlocked, locked cleared"
assert_not_contains "$(logf gh.log)" "issue edit" "lock+retry: ... still no label touched"
cli_reset; waiting_retry 1 $((WNOW + 600))
printf '%s' '{"state":"OPEN","labels":[]}' >"$SHIM/issue-state-547.json"; live_547 OPEN
run_cli
assert_contains "$(flog)" "reason=retry dropped: label removed" "lock+retry: factory:retry removed by the owner -> dropped"
assert_eq "$(cat "$SHIM/locked-547")|$(rec locked)" "false|" "lock+retry: ... and unlocked"
cli_reset; waiting_retry 1 $((WNOW + 600)); touch "$SHIM/unlock.fail"
printf '%s' '{"state":"CLOSED","labels":[{"name":"factory:retry"}]}' >"$SHIM/issue-state-547.json"
live_547 CLOSED factory:retry
run_cli
assert_eq "$rc" "0" "lock+retry: the unlock fails at a drop -> exit 0"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM unlock failed" "lock+retry: ... the failed unlock at the drop is logged"
assert_contains "$out" "$P outcome=needs-you rc=- reason=retry dropped: closed" "lock+retry: ... the drop's summary is still printed"
assert_eq "$(rec outcome)|$(rec locked)" "needs-you|1" "lock+retry: ... the dropped record keeps locked=1 for the janitor"

# The resume's runs.log line can't be written (a directory sits where the
# file goes): the issue is locked and claimed again by then, so the pass
# hands it over instead of ending there.
cli_reset; no_pr; waiting_retry 1 $((WNOW - 1)); claimed_during_run
claude_says $'resumed\nFACTORY: merge-ready PR #12'
mkdir -p "$QFF_LOG_DIR/runs.log"
run_cli
assert_eq "$rc" "1" "lock+retry: the resume line can't be written to runs.log -> exit 1"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=runs.log unavailable" \
  "lock+retry: ... needs-you 'runs.log unavailable'"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM runs.log not written" "lock+retry: ... and factory.log says why"
assert_eq "$(logf claude.log)" "" "lock+retry: ... nothing is resumed without the runs.log line"
assert_eq "$(cat "$SHIM/locked-547")|$(rec locked)" "false|" "lock+retry: ... the issue is unlocked in that pass, locked cleared"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "lock+retry: ... and factory:working comes off"
assert_not_contains "$(logf cli.err)" "runs.log" "lock+retry: ... bash's own redirect error stays off stderr"

# ── install ──
cli_reset
IH="$T/inst-home"
mkdir -p "$IH"
echo Laptop >"$SHIM/hostname"
out=$(HOME="$IH" PATH="$SHIM:$ORIG_PATH" "$CLI" install 2>"$SHIM/cli.err"); rc=$?
assert_eq "$rc" "1" "install: hostname not Studio -> exit 1"
assert_eq "$(find "$IH" -mindepth 1 | head -n1)" "" "install: not Studio -> nothing written"
assert_eq "$(logf launchctl.log)" "" "install: not Studio -> no launchctl"
assert_contains "$(cat "$SHIM/cli.err")" "Studio" "install: not Studio -> says why"

echo Studio >"$SHIM/hostname"
out=$(HOME="$IH" PATH="$SHIM:$ORIG_PATH" "$CLI" install 2>"$SHIM/cli.err"); rc=$?
assert_eq "$rc" "1" "install: ~/.local/bin/quickfix-factory not linked yet -> exit 1"
assert_eq "$(find "$IH" -mindepth 1 | head -n1)" "" "install: not linked -> nothing written"
assert_eq "$(logf launchctl.log)" "" "install: not linked -> no launchctl"
assert_contains "$(cat "$SHIM/cli.err")" "bootstrap" "install: not linked -> says to run bootstrap first"
mkdir -p "$IH/.local/bin"
ln -s "$CLI" "$IH/.local/bin/quickfix-factory"
IPL="$IH/Library/LaunchAgents/com.martinciu.quickfix-factory.plist"
out=$(HOME="$IH" PATH="$SHIM:$ORIG_PATH" "$CLI" install 2>"$SHIM/cli.err"); rc=$?
assert_eq "$rc" "0" "install: Studio -> exit 0"
assert_true "install: the plist is rendered into ~/Library/LaunchAgents" test -f "$IPL"
assert_not_contains "$(cat "$IPL" 2>/dev/null)" "__HOME__" "install: no __HOME__ left"
assert_eq "$(px StandardOutPath "$IPL")|$(px StandardErrorPath "$IPL")" \
  "$IH/Library/Logs/quickfix-factory/launchd.out.log|$IH/Library/Logs/quickfix-factory/launchd.err.log" \
  "install: __HOME__ -> \$HOME in the log paths"
assert_eq "$(px ProgramArguments.2 "$IPL")" "$(px ProgramArguments.2 "$PLT")" \
  "install: the command keeps its literal \$HOME (sh expands it at run time)"
assert_eq "$(plutil -lint "$IPL" 2>&1 | sed 's/.*: //')" "OK" "install: the rendered plist passes plutil -lint"
assert_true "install: the log dir exists" test -d "$IH/Library/Logs/quickfix-factory"
assert_contains "$(logf launchctl.log)" "bootstrap gui/$(id -u) $IPL" "install: launchctl bootstrap gui/<uid> <plist>"
assert_not_contains "$(logf launchctl.log)" "bootout" "install: not loaded before -> no bootout"
assert_eq "$(cat "$SHIM/cli.err")" "" "install: Studio -> nothing on stderr"

reset_logs
touch "$SHIM/launchctl.loaded"
out=$(HOME="$IH" PATH="$SHIM:$ORIG_PATH" "$CLI" install 2>"$SHIM/cli.err"); rc=$?
assert_eq "$rc" "0" "install: previously loaded -> exit 0"
assert_order "install: previously loaded -> bootout first, then bootstrap" \
  "launchctl print gui/$(id -u)/com.martinciu.quickfix-factory" \
  "launchctl bootout gui/$(id -u)/com.martinciu.quickfix-factory" \
  "launchctl bootstrap gui/$(id -u) $IPL"

reset_logs
touch "$SHIM/launchctl-bootstrap.fail"
rm -f "$SHIM/launchctl.loaded"
out=$(HOME="$IH" PATH="$SHIM:$ORIG_PATH" "$CLI" install 2>"$SHIM/cli.err"); rc=$?
assert_eq "$rc" "1" "install: launchctl bootstrap failing -> exit 1"
rm -f "$SHIM/launchctl-bootstrap.fail"

# A pass holds the lock: booting the loaded agent out would orphan its
# headless run, so install refuses before writing or calling anything.
reset_logs
rm -f "$IPL"
touch "$SHIM/launchctl.loaded"
rm -rf "$QFF_STATE_DIR"; mkdir -p "$QFF_STATE_DIR/lock"
sleep 30 &
LPID=$!
echo "$LPID" >"$QFF_STATE_DIR/lock/pid"
out=$(HOME="$IH" PATH="$SHIM:$ORIG_PATH" "$CLI" install 2>"$SHIM/cli.err"); rc=$?
assert_eq "$rc" "1" "install: a pass holds the lock -> exit 1"
assert_eq "$(logf launchctl.log)" "" "install: a pass holds the lock -> no launchctl call at all"
assert_true "install: a pass holds the lock -> the plist is not (re)written" test ! -e "$IPL"
assert_true "install: a pass holds the lock -> the agent stays loaded" test -e "$SHIM/launchctl.loaded"
assert_contains "$(cat "$SHIM/cli.err")" "a pass is running — try again when it ends" "install: a pass holds the lock -> says why"
assert_eq "$(cat "$QFF_STATE_DIR/lock/pid" 2>/dev/null)" "$LPID" "install: a pass holds the lock -> the pass's lock is left in place"
kill "$LPID" 2>/dev/null; wait "$LPID" 2>/dev/null
# The pass is gone but its lock dir stayed (it died): stale, so no obstacle.
out=$(HOME="$IH" PATH="$SHIM:$ORIG_PATH" "$CLI" install 2>"$SHIM/cli.err"); rc=$?
assert_eq "$rc" "0" "install: a stale lock (dead pid) -> exit 0"
assert_true "install: a stale lock -> the plist is rendered" test -f "$IPL"
assert_contains "$(logf launchctl.log)" "bootout gui/$(id -u)/com.martinciu.quickfix-factory" "install: a stale lock -> the loaded agent is booted out"
rm -rf "$QFF_STATE_DIR"
clear_fixtures

# ─── section: status/report plumbing ────────
echo
echo "status/report plumbing"

new_world
reset_logs
QFF_NO_LOG=1 qff_log "should not appear"
assert_true "no-log: QFF_NO_LOG=1 -> qff_log writes nothing (no log dir created)" test ! -e "$QFF_LOG_DIR"
qff_log "visible"
assert_contains "$(flog)" "visible" "no-log: unset -> qff_log still writes"

reset_logs; mkdir -p "$QFF_LOG_DIR"
printf '%s 09:00:00 start martinciu/x#1\n%s 10:00:00 start martinciu/x#2\n%s 10:00:00 start martinciu/x#3\n' \
  "$(date +%F)" "$(date +%F)" "$(date -r $(($(date +%s) - 86400)) +%F)" >"$QFF_LOG_DIR/runs.log"
assert_eq "$(qff_today_starts)" "2" "today: counts only today's start lines"
rm -f "$QFF_LOG_DIR/runs.log"
out=$(qff_today_starts); rc=$?
assert_eq "$rc:$out" "0:0" "today: no runs.log -> 0"
touch "$QFF_LOG_DIR/runs.log"; chmod 000 "$QFF_LOG_DIR/runs.log"
out=$(qff_today_starts); rc=$?
assert_eq "$rc:$out" "2:" "today: unreadable runs.log -> rc 2, nothing printed"
chmod 644 "$QFF_LOG_DIR/runs.log"
# A log dir that exists but isn't searchable (no x bit) hides every log inside
# it from `-e`: that is an unreadable log, not a fresh machine.
printf '%s 09:00:00 start martinciu/x#1\n' "$(date +%F)" >"$QFF_LOG_DIR/runs.log"
printf '%s 09:10:00 pass: martinciu/x#1 outcome=merged rc=0 reason=merged PR #5\n' "$(date +%F)" >"$QFF_LOG_DIR/factory.log"
chmod 000 "$QFF_LOG_DIR"
out=$(qff_today_starts); rc=$?
assert_eq "$rc:$out" "2:" "today: an unsearchable log dir -> rc 2, nothing printed"
out=$(_qff_last_pass_json); rc=$?
assert_eq "$rc:$out" "1:" "last pass: an unsearchable log dir -> rc 1, nothing printed"
out=$(qff_report_json 2026-11-01 2>/dev/null); rc=$?
assert_eq "$rc:$out" "1:" "report lib: an unsearchable log dir -> rc 1, nothing on stdout"
assert_contains "$(qff_report_json 2026-11-01 2>&1 >/dev/null)" "runs.log unreadable" "report lib: ... one stderr line naming runs.log"
chmod 755 "$QFF_LOG_DIR"
assert_eq "$(qff_today_starts)" "1" "today: the log dir searchable again -> the start is counted"
out=$(_qff_last_pass_json); rc=$?
assert_eq "$rc:$(jq -r .issue <<<"$out")" "0:1" "last pass: the log dir searchable again -> the summary is read"

mkdir -p "$QFF_STATE_DIR/lock"
sleep 30 & LP=$!
echo "$LP" >"$QFF_STATE_DIR/lock/pid"
assert_true "lock-live: a live pid -> rc 0" qff_lock_live
touch -t 200001010000 "$QFF_STATE_DIR/lock/pid"
qff_lock_live; assert_eq "$?" "1" "lock-live: pid file written before boot -> rc 1"
echo "$LP" >"$QFF_STATE_DIR/lock/pid"; kill "$LP"; wait "$LP" 2>/dev/null
qff_lock_live; assert_eq "$?" "1" "lock-live: dead pid -> rc 1"
rm -rf "$QFF_STATE_DIR/lock"
qff_lock_live; assert_eq "$?" "1" "lock-live: no lock dir -> rc 1"

# ─── section: qff_queue_walk ────────────────
echo
echo "qff_queue_walk"

# new_world replaced $SHIM: the sesh mapping of the checkouts built by the
# qff_next_issue section is set again.
new_world
set_sesh ccpulse "$CO_CCP" strava "$CO_STR" fitcat "$CO_FIT"
titled() { jq -c --arg t "$2" '.title = $t' <<<"$1"; }   # titled <issue_obj> <title>
WALK_TITLE_STR="tab${TAB}and \\ back"
set_search \
  "$(titled "$(issue_obj martinciu/ccpulse 10 martinciu 2026-11-01T00:00:00Z quick-fix factory:needs-you)" "🏭 emoji")" \
  "$(titled "$(issue_obj martinciu/strava-timeline 11 martinciu 2026-10-01T00:00:00Z quick-fix)" "$WALK_TITLE_STR")" \
  "$(titled "$(issue_obj martinciu/fitcat 12 someone 2026-09-01T00:00:00Z quick-fix)" 'old "one"')"

reset_logs
out=$(qff_queue_walk --all); rc=$?
assert_eq "$rc" "0" "walk --all: rc 0"
assert_eq "$(jq -sc '[.[] | [.repo, .issue, .eligible, .reason]]' <<<"$out")" \
  '[["martinciu/fitcat",12,false,"author someone"],["martinciu/strava-timeline",11,true,""],["martinciu/ccpulse",10,false,"label factory:needs-you"]]' \
  "walk --all: every candidate, oldest first, eligible flag + reason"
assert_eq "$(jq -sr '.[1].title' <<<"$out")" "$WALK_TITLE_STR" "walk: a title with a tab and a backslash round-trips"
assert_eq "$(jq -sr '.[2].title' <<<"$out")" "🏭 emoji" "walk: an emoji title round-trips"
assert_eq "$(jq -sr '.[0].title' <<<"$out")" 'old "one"' "walk: a title with quotes round-trips"
assert_eq "$(jq -sr '.[0].created' <<<"$out")" "2026-09-01T00:00:00Z" "walk: created is the search's createdAt"
assert_eq "$(jq -sr '.[1].checkout' <<<"$out")" "$CO_STR" "walk: eligible candidate carries its checkout"
assert_eq "$(jq -sc '[.[] | .issue | type] | unique' <<<"$out")" '["number"]' "walk: issue is a JSON number"
assert_eq "$(wc -l <<<"$out" | tr -d ' ')" "3" "walk: one line per candidate (a tab in a title never splits one)"
assert_contains "$(flog)" "skip: martinciu/fitcat#12 $EM author someone" "walk: the pass log still has the skip line (author)"
assert_contains "$(flog)" "skip: martinciu/ccpulse#10 $EM label factory:needs-you" "walk: the pass log still has the skip line (label)"
assert_not_contains "$(flog)" "strava-timeline" "walk: an eligible candidate logs nothing"

out=$(qff_queue_walk); rc=$?
assert_eq "$(jq -sc '[.[].issue]' <<<"$out")" "[12,11]" "walk: without --all stops at the first eligible"
assert_eq "$(jq -sr '.[-1].eligible' <<<"$out")" "true" "walk: ... which is its last line"

touch "$SHIM/search.fail"; out=$(qff_queue_walk --all 2>/dev/null); rc=$?
assert_eq "$rc" "2" "walk: search failure -> rc 2"; rm -f "$SHIM/search.fail"
touch "$SHIM/sesh.fail"; out=$(qff_queue_walk --all); rc=$?
assert_eq "$rc" "2" "walk: sesh failure -> rc 2"; rm -f "$SHIM/sesh.fail"
touch "$SHIM/issue-live.fail"; out=$(qff_queue_walk --all 2>/dev/null); rc=$?
assert_eq "$rc" "2" "walk: live re-read failure -> rc 2"; rm -f "$SHIM/issue-live.fail"
out=$(qff_queue_walk --bogus 2>&1); rc=$?
assert_eq "$rc" "2" "walk: unknown argument -> rc 2"
assert_contains "$out" "unknown argument: --bogus" "walk: ... and says which"
out=$(qff_queue_walk --issue nonsense 2>&1); rc=$?
assert_eq "$rc" "2" "walk: malformed --issue -> rc 2"

reset_logs; QFF_NO_LOG=1 qff_queue_walk --all >/dev/null
assert_true "walk: QFF_NO_LOG=1 -> no skip lines written" test ! -e "$QFF_LOG_DIR/factory.log"

# A repo with no sesh entry is listed too: no checkout, not eligible.
set_search \
  "$(titled "$(issue_obj martinciu/ghost 5 martinciu 2026-08-01T00:00:00Z quick-fix)" "no home")"
reset_logs
out=$(qff_queue_walk --all); rc=$?
assert_eq "$rc:$(jq -sc '[.[] | [.repo, .issue, .checkout, .eligible, .reason, .title]]' <<<"$out")" \
  '0:[["martinciu/ghost",5,"",false,"no checkout","no home"]]' \
  "walk: no sesh entry -> listed with checkout \"\", not eligible, reason 'no checkout'"
assert_contains "$(flog)" "skip: martinciu/ghost#5 $EM no checkout" "walk: ... and logged as before"

# The live re-read decides: closed since the search / label removed since.
set_search "$(issue_obj martinciu/ccpulse 10 martinciu 2026-11-01T00:00:00Z quick-fix)"
reset_logs
jq -c '.[0] | .state = "CLOSED"' "$SHIM/search.json" >"$SHIM/issue-live-10.json"
out=$(qff_queue_walk --all)
assert_eq "$(jq -sc '[.[] | [.eligible, .reason]]' <<<"$out")" '[[false,"issue CLOSED"]]' "walk: closed since the search -> reason 'issue CLOSED'"
assert_contains "$(flog)" "skip: martinciu/ccpulse#10 $EM issue CLOSED" "walk: ... and logged"
jq -c '.[0] | .state = "OPEN" | .labels = [{"name":"enhancement"}]' "$SHIM/search.json" >"$SHIM/issue-live-10.json"
out=$(qff_queue_walk --all)
assert_eq "$(jq -sc '[.[] | [.eligible, .reason]]' <<<"$out")" '[[false,"not quick-fix"]]' "walk: quick-fix label removed since the search -> reason 'not quick-fix'"
printf '%s' 'garbage' >"$SHIM/issue-live-10.json"
out=$(qff_queue_walk --all)
assert_eq "$(jq -sc '[.[] | [.eligible, .reason]]' <<<"$out")" '[[false,"issue unreadable"]]' "walk: unreadable live answer -> reason 'issue unreadable'"
rm -f "$SHIM/issue-live-10.json"

# title and created are the search entry's, taken before the live re-read: the
# real `gh issue view --json number,author,labels,createdAt,state` has no title,
# and the gh shim's default answer (the search entry itself) would hide a walk
# that read them from the live answer. So the live answers here drop the title
# and carry another createdAt, for an eligible and a skipped candidate.
set_search \
  "$(titled "$(issue_obj martinciu/strava-timeline 11 martinciu 2026-10-01T00:00:00Z quick-fix)" "$WALK_TITLE_STR")" \
  "$(titled "$(issue_obj martinciu/ccpulse 10 martinciu 2026-11-01T00:00:00Z quick-fix)" "🏭 emoji")"
for live in 11:OPEN 10:CLOSED; do
  jq -c --argjson n "${live%%:*}" --arg s "${live#*:}" \
    '[.[] | select(.number == $n)][0] | del(.title) | .createdAt = "2099-01-01T00:00:00Z" | .state = $s' \
    "$SHIM/search.json" >"$SHIM/issue-live-${live%%:*}.json"
done
out=$(qff_queue_walk --all)
assert_eq "$(jq -sc '[.[] | [.issue, .eligible, .reason]]' <<<"$out")" '[[11,true,""],[10,false,"issue CLOSED"]]' \
  "walk: live answers without a title -> same eligibility and reasons"
assert_eq "$(jq -sr '.[0].title' <<<"$out")" "$WALK_TITLE_STR" "walk: an eligible candidate's title is the search entry's, not the live answer's"
assert_eq "$(jq -sr '.[0].created' <<<"$out")" "2026-10-01T00:00:00Z" "walk: an eligible candidate's created is the search entry's"
assert_eq "$(jq -sr '.[1].title' <<<"$out")" "🏭 emoji" "walk: a skipped candidate's title is the search entry's"
assert_eq "$(jq -sr '.[1].created' <<<"$out")" "2026-11-01T00:00:00Z" "walk: a skipped candidate's created is the search entry's"
rm -f "$SHIM"/issue-live-*.json

# --issue: no search, no title; created comes from the issue view.
issue_obj martinciu/ccpulse 547 martinciu 2026-11-02T00:00:00Z >"$SHIM/issue-view.json"
set_comments 547 martinciu
out=$(qff_queue_walk --issue martinciu/ccpulse#547); rc=$?
assert_eq "$rc:$out" "0:{\"repo\":\"martinciu/ccpulse\",\"issue\":547,\"checkout\":\"$CO_CCP\",\"eligible\":true,\"reason\":\"\",\"created\":\"2026-11-02T00:00:00Z\",\"title\":\"\"}" \
  "walk --issue: the one line, created from the issue view, no title"
: >"$SHIM/issue-view.json"
reset_logs
out=$(qff_queue_walk --issue martinciu/ccpulse#547); rc=$?
assert_eq "$rc:$(jq -sc '[.[] | [.eligible, .reason, .created]]' <<<"$out")" '0:[[false,"issue unreadable",""]]' \
  "walk --issue: an empty issue view -> skipped 'issue unreadable', not a failure"
assert_contains "$(flog)" "skip: martinciu/ccpulse#547 $EM issue unreadable" "walk --issue: ... and logged"

# qff_next_issue is the eligible line of the walk.
set_search \
  "$(titled "$(issue_obj martinciu/strava-timeline 11 martinciu 2026-10-01T00:00:00Z quick-fix)" "$WALK_TITLE_STR")" \
  "$(issue_obj martinciu/fitcat 12 someone 2026-09-01T00:00:00Z quick-fix)"
out=$(qff_next_issue); rc=$?
assert_eq "$rc:$out" "0:martinciu/strava-timeline${TAB}11${TAB}$CO_STR" "next on the walk: still '<repo>TAB<n>TAB<checkout>'"

# ─── section: CLI status ────────────────────
echo
echo "quickfix-factory status"

# new_world replaced $SHIM (Ruling R1): the CLI shims and the sesh mapping of
# the CLI checkouts are set again.
new_world; write_cli_shims; set_sesh ccpulse "$CCO" gruppo "$GCO"; QFF_MERGEABLE_WAIT=0
cli_reset
UUID=3f6b2c1e-5a4d-4e7f-8b9a-0c1d2e3f4a5b
STITLE="tab${TAB}and \\ back \"quoted\" 🏭"   # a title that would break TSV, a naive filter or a log line
# snap → what status must leave untouched: both logs, the log dir's tree and contents, and the state dir's tree and contents.
snap() { { shasum "$QFF_LOG_DIR/factory.log" "$QFF_LOG_DIR/runs.log"; find "$QFF_LOG_DIR" -print | sort; find "$QFF_LOG_DIR" -type f -exec shasum {} + | sort; find "$QFF_STATE_DIR" -print | sort; find "$QFF_STATE_DIR" -type f -exec shasum {} + | sort; } 2>&1; }
sj() { jq -c "$1" <<<"$out"; }
re_iso='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{2}:[0-9]{2}$'

# The queue: an older skipped candidate, the eligible one, a newer skipped one.
set_search \
  "$(titled "$(issue_obj martinciu/gruppo 13 someone 2026-10-01T00:00:00Z quick-fix)" "older, someone else's")" \
  "$(titled "$(issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T00:00:00Z quick-fix)" "the eligible one")" \
  "$(titled "$(issue_obj martinciu/gruppo 548 martinciu 2026-11-15T00:00:00Z quick-fix factory:needs-you)" "handed over")"
echo MacBook >"$SHIM/hostname"   # not the Studio: passing proves there is no Studio guard

mkdir -p "$QFF_LOG_DIR"
printf '%s 23:00:00 start martinciu/gruppo#9\n%s 08:00:00 start martinciu/ccpulse#547\n%s 08:30:00 start martinciu/gruppo#9\n' \
  "$YESTERDAY" "$TODAY" "$TODAY" >"$QFF_LOG_DIR/runs.log"
printf '%s 08:10:00 pass: martinciu/gruppo#9 outcome=ready rc=0 reason=ready to merge\n%s 08:40:00 pass: martinciu/ccpulse#547 outcome=needs-you rc=0 reason=stopped %s Step 1: x outcome=merged\n%s 08:50:00 pass: martinciu/ccpulse#547 %s run record update failed\n' \
  "$TODAY" "$TODAY" "$EM" "$TODAY" "$EM" >"$QFF_LOG_DIR/factory.log"
jq -nc '[{repository:{nameWithOwner:"martinciu/gruppo"}, number:548, title:"handed over", url:"https://github.com/martinciu/gruppo/issues/548"}]' >"$SHIM/needs-you.json"
jq -nc '[{repository:{nameWithOwner:"martinciu/gruppo"}, number:9, title:"ready to merge", url:"https://github.com/martinciu/gruppo/pull/9"}]' >"$SHIM/ready.json"
qff_record_write martinciu/ccpulse 547 project=ccpulse branch=547 session_id=$UUID worktree=/w outcome=running started=$(($(date +%s) - 600))
qff_record_write martinciu/gruppo 548 project=gruppo branch=548 outcome=needs-you
# Older running records, one sorting before and one after the newest: the
# newest `started` wins whatever order the files are read in.
qff_record_write martinciu/aaa 1 outcome=running started=$(($(date +%s) - 7200))
qff_record_write martinciu/zzz 2 outcome=running started=$(($(date +%s) - 3600))
printf 'nope' >"$QFF_STATE_DIR/runs/zz.json"   # garbage next to the records
printf '[]' >"$QFF_STATE_DIR/runs/zy.json"     # valid JSON, not a record
# A waiting retry (not due): status shows it from the records alone.
IR="infrastructure $EM auto mode couldn't check 1 action(s): Bash"
RAT=$(( $(date +%s) + 600 ))
qff_record_write martinciu/ccpulse 549 outcome=retry attempts=1 retry_at=$RAT infra="$IR"
echo "gruppo/548" >"$SHIM/tmux-sessions"
sleep 300 & LP=$!
mkdir -p "$QFF_STATE_DIR/lock"; echo "$LP" >"$QFF_STATE_DIR/lock/pid"

CLI_ENV=(QFF_DAILY_CAP=5); before=$(snap); run_cli status --json; after=$(snap); CLI_ENV=()
assert_eq "$rc" "0" "status: exit 0 (not the Studio, lock held by a live pass)"
assert_eq "$(sj 'keys')" '["agent","last_pass","now","paused","paused_reason","queue","quota","retry","running","today","waiting"]' "status: exactly the documented keys"
now=$(jq -r .now <<<"$out")
[[ $now =~ $re_iso ]]; assert_eq "$?" "0" "status: now is ISO 8601 with offset ($now)"
assert_eq "$(sj '.paused')" "false" "status: not paused"
assert_eq "$(sj '.agent')" '{"loaded":false,"last_exit":null}' "status: agent not loaded"
assert_eq "$(sj '.running | [.repo, .issue, .elapsed_minutes, .branch, .session_id]')" "[\"martinciu/ccpulse\",547,10,\"547\",\"$UUID\"]" "status: running = the newest running record of a live lock (garbage and non-object files ignored)"
rs=$(jq -r '.running.started' <<<"$out")
[[ $rs =~ $re_iso ]]; assert_eq "$?:$(sj '.running.worktree')" '0:"/w"' "status: running.started is ISO 8601, worktree from the record"
# A resumed run (attempts >= 1) counts from the claim's latest resume line.
out_keep=$out; cp "$QFF_LOG_DIR/runs.log" "$T/runs.log.keep"
# 50 min ago: still the newest running record (the others are 1 h and 2 h old).
qff_record_write martinciu/ccpulse 547 attempts=1 started=$(($(date +%s) - 3000)); run_cli status --json
assert_eq "$(sj '.running.elapsed_minutes')" "50" "status: attempts=1, no resume line -> counted from the record's started"
RST=$(date -v-5M '+%F %T')
printf '%s resume martinciu/ccpulse#547\n' "$RST" >>"$QFF_LOG_DIR/runs.log"
run_cli status --json
em=$(sj '.running.elapsed_minutes')
assert_true "status: attempts=1 + resume line 5 min ago -> elapsed_minutes 4..6 ($em)" test "$em" -ge 4 -a "$em" -le 6
rs=$(jq -r '.running.started' <<<"$out")
assert_eq "$rs" "$(date -r "$(date -j -f '%F %T' "$RST" +%s)" -Iseconds)" "status: ... and started is that resume line's stamp"
assert_eq "$(sj '.running | keys')" '["branch","elapsed_minutes","issue","repo","session_id","started","worktree"]' "status: ... with the same running keys"
cp "$T/runs.log.keep" "$QFF_LOG_DIR/runs.log"
qff_record_write martinciu/ccpulse 547 attempts= started=$(($(date +%s) - 600))
out=$out_keep
assert_eq "$(sj '.today')" '{"started":2,"cap":5}' "status: today's starts and the cap"
assert_eq "$(sj '[.waiting[] | [.repo, .issue, .label, .tmux_session]]')" '[["martinciu/gruppo",548,"factory:needs-you","gruppo/548"],["martinciu/gruppo",9,"factory:ready",null]]' "status: waiting, needs-you first, tmux session only when present"
assert_eq "$(sj '.waiting[0] | [.title, .url]')" '["handed over","https://github.com/martinciu/gruppo/issues/548"]' "status: a waiting entry carries its title and url"
assert_eq "$(sj '[.queue[] | [.issue, .eligible]]')" '[[13,false],[547,true],[548,false]]' "status: the whole queue, eligible one after a skipped one, walk continues past it"
assert_eq "$(sj '.queue[0]')" '{"repo":"martinciu/gruppo","issue":13,"title":"older, someone else'"'"'s","created":"2026-10-01T00:00:00Z","eligible":false,"reason":"author someone"}' "status: a queue entry is {repo, issue, title, created, eligible, reason}"
assert_eq "$(sj '.last_pass | [.repo, .issue, .outcome, .reason]')" '["martinciu/ccpulse",547,"needs-you","stopped — Step 1: x outcome=merged"]' "status: last_pass = last summary line (non-summary pass lines ignored)"
lp_at=$(jq -r .last_pass.at <<<"$out")
assert_eq "$lp_at" "$(date -r "$(date -j -f '%F %T' "$TODAY 08:40:00" +%s)" -Iseconds)" "status: last_pass.at is the log stamp as ISO 8601 with offset"
assert_eq "$(sj '.retry | [.repo, .issue, .attempts, .max_attempts, .due, .after_unpause, .reason]')" \
  "[\"martinciu/ccpulse\",549,1,3,false,false,\"$IR\"]" "status: retry field"
assert_eq "$(sj '.retry.retry_at')" "\"$(date -r "$RAT" -Iseconds)\"" "status: retry_at is ISO 8601 with offset"
assert_eq "$(sj '.paused_reason')" "null" "status: not paused -> paused_reason null"
assert_eq "$after" "$before" "status: logs and state dir byte-identical"
assert_eq "$(grep -cE '^(issue edit|issue comment|issue close|label create|pr merge)' "$SHIM/gh.log")" "0" "status: no gh write call"
assert_true "status: no lock taken or replaced" test "$(cat "$QFF_STATE_DIR/lock/pid")" = "$LP"
# The library function alone is silent too: QFF_NO_LOG is forced on inside it.
before=$(snap); direct=$(qff_status_json); drc=$?; after=$(snap)
assert_eq "$drc:$(jq -c 'keys' <<<"$direct")" '0:["agent","last_pass","now","paused","paused_reason","queue","quota","retry","running","today","waiting"]' "status lib: qff_status_json prints the same object"
assert_eq "$after" "$before" "status lib: ... and, without QFF_NO_LOG, still writes no log line (the queue walk logs its skips)"

# A hand-over that still owes its label (#490): a waiting retry went to the
# owner, but factory:needs-you isn't on its issue yet, so no label search finds
# it. Its run record says owed=factory:needs-you, and status lists it from the
# record alone: no gh call, nothing written. The records made here are deleted
# at the end of the block (later cases count the waiting rows).
gh_lines() { wc -l <"$SHIM/gh.log" | tr -d ' '; }   # gh calls so far
RUNS="$QFF_STATE_DIR/runs"
n0=$(gh_lines); run_cli status --json; n1=$(gh_lines); STATUS_GH=$((n1 - n0))   # what a status run asks gh for, no owed record yet
assert_eq "$(sj '.waiting[0]')" \
  '{"repo":"martinciu/gruppo","issue":548,"title":"handed over","url":"https://github.com/martinciu/gruppo/issues/548","label":"factory:needs-you","tmux_session":"gruppo/548","label_owed":false}' \
  "status: a row a label search returned is {repo, issue, title, url, label, tmux_session, label_owed}"
assert_eq "$(sj '[.waiting[].label_owed]')" "[false,false]" "status: ... label_owed false on every searched row"
qff_record_write martinciu/ccpulse 601 project=ccpulse branch=601 outcome=needs-you owed=factory:needs-you
before=$(snap); n0=$(gh_lines); run_cli status --json; n1=$(gh_lines); after=$(snap)
assert_eq "$rc" "0" "status: an owed hand-over in the records -> exit 0"
assert_eq "$(sj '.waiting[] | select(.issue == 601)')" \
  '{"repo":"martinciu/ccpulse","issue":601,"title":null,"url":"https://github.com/martinciu/ccpulse/issues/601","label":"factory:needs-you","tmux_session":null,"label_owed":true}' \
  "status: an owed hand-over is listed from its record"
assert_eq "$(sj '[.waiting[].issue]')" "[548,9,601]" "status: ... after the searched rows"
assert_eq "$(sj '[.waiting[] | select(.issue == 548) | .label_owed]')" "[false]" "status: a row the search found says label_owed false"
assert_eq "$((n1 - n0))" "$STATUS_GH" "status: an owed row costs no gh call"
assert_not_contains "$(logf gh.log)" "issue view 601" "status: no gh call for an owed row"
assert_eq "$after" "$before" "status: an owed record is read, never written (logs and state dir byte-identical)"
assert_eq "$(grep -cE '^(issue edit|issue comment|issue close|label create|pr merge)' "$SHIM/gh.log")" "0" "status: ... no gh write call"
before=$(snap); direct=$(qff_status_json); drc=$?; after=$(snap)
assert_eq "$drc:$(jq -c '[.waiting[].issue]' <<<"$direct")" "0:[548,9,601]" "status lib: qff_status_json lists the owed row too"
assert_eq "$after" "$before" "status lib: ... and writes no log line for it"
run_cli status
assert_contains "$out" "Waiting for you (3):" "status text: the owed row counts under Waiting for you"
assert_contains "$out" "factory:needs-you  martinciu/ccpulse#601  (label not on yet)" "status text: an owed row says the label isn't on yet"
assert_not_contains "$(grep -F '#601' <<<"$out")" "null" "status text: no literal null on that line"
assert_eq "$(grep -F '#601' <<<"$out")" "  factory:needs-you  martinciu/ccpulse#601  (label not on yet)" "status text: ... the whole line, no tmux chip without a session"

# tmux_session is worked out as for a searched row.
printf 'gruppo/548\nccpulse/601\n' >"$SHIM/tmux-sessions"; run_cli status --json
assert_eq "$(sj '.waiting[] | select(.issue == 601) | .tmux_session')" '"ccpulse/601"' "status: an owed row's session is <project>/<branch> of its record when tmux has it"
run_cli status
assert_eq "$(grep -F '#601' <<<"$out")" "  factory:needs-you  martinciu/ccpulse#601  (label not on yet)  [tmux ccpulse/601]" "status text: ... and the line ends [tmux <name>]"
echo denied >"$SHIM/tmux-server"; run_cli status --json
assert_eq "$rc:$(sj '.waiting[] | select(.issue == 601) | .tmux_session')" "0:null" "status: a tmux error -> an owed row's tmux_session null, not a failure"
rm -f "${SHIM:?}/tmux-server"; echo "gruppo/548" >"$SHIM/tmux-sessions"

# The record of an issue the search found: listed once, as the search's row.
qff_record_write martinciu/gruppo 548 owed=factory:needs-you; run_cli status --json
assert_eq "$(sj '[.waiting[] | select(.issue == 548) | .label_owed]')" "[false]" "status: owed on an issue the search found -> that issue once, label_owed false"
assert_eq "$(sj '[.waiting[].issue]')" "[548,9,601]" "status: ... and no other row"
qff_record_write martinciu/gruppo 548 owed=
# ... whatever the case of the slug in the record (a run record keeps the slug
# as --issue typed it, a searched row GitHub's nameWithOwner). It has its own
# file: on a case-insensitive filesystem qff_record_write would reuse the gruppo
# record's file, which later cases depend on.
printf '%s' '{"repo":"Martinciu/Gruppo","n":"548","outcome":"needs-you","owed":"factory:needs-you"}' >"$RUNS/case.json"
run_cli status --json
assert_eq "$(sj '[.waiting[] | select(.issue == 548) | [.repo, .label_owed]]')" '[["martinciu/gruppo",false]]' \
  "status: an owed record whose slug differs in case from the search row's -> that issue once, label_owed false"
assert_eq "$(sj '[.waiting[].issue]')" "[548,9,601]" "status: ... and no other row"
run_cli status
assert_contains "$out" "Waiting for you (3):" "status text: ... counted once"
assert_not_contains "$out" "Martinciu/Gruppo" "status text: ... no second line for the differently cased slug"
rm -f "$RUNS/case.json"
# Same number, other repo: another issue.
qff_record_write martinciu/ccpulse 548 project=ccpulse branch=548 outcome=needs-you owed=factory:needs-you; run_cli status --json
assert_eq "$(sj '[.waiting[] | select(.issue == 548) | [.repo, .label_owed]]')" '[["martinciu/gruppo",false],["martinciu/ccpulse",true]]' \
  "status: the same issue number in another repo is its own row"
qff_record_delete martinciu/ccpulse 548

# Not listed: owed at another outcome, a needs-you record that owes nothing or never said.
for oc in retry running ready merged; do
  qff_record_write martinciu/ccpulse 602 outcome="$oc" attempts=1 retry_at=$((RAT + 600)) owed=factory:needs-you; run_cli status --json
  assert_eq "$rc:$(sj '[.waiting[].issue]')" "0:[548,9,601]" "status: owed on a record at outcome '$oc' -> not listed"
done
qff_record_write martinciu/ccpulse 602 outcome=needs-you owed=; run_cli status --json
assert_eq "$rc:$(sj '[.waiting[].issue]')" "0:[548,9,601]" "status: a needs-you record that owes nothing -> not listed"
qff_record_delete martinciu/ccpulse 602; qff_record_write martinciu/ccpulse 602 project=ccpulse branch=602 outcome=needs-you; run_cli status --json
assert_eq "$rc:$(sj '[.waiting[].issue]')" "0:[548,9,601]" "status: a needs-you record without an owed field -> not listed"
qff_record_delete martinciu/ccpulse 602

# Odd records: skipped in silence (an unreadable file, not an object, a bad repo
# or number) or listed without a session (a project or branch with a colon, or
# empty). Status never fails over one.
i=0
for odd in \
  '{"repo":"martinciu/ccpulse","n":"611","outcome":"needs-you","owed":"factory:needs-you"' \
  '"factory:needs-you"' \
  '{"repo":"martinciu/..","n":"612","outcome":"needs-you","owed":"factory:needs-you"}' \
  '{"repo":"a b/c","n":"612","outcome":"needs-you","owed":"factory:needs-you"}' \
  '{"repo":"martinciu/ccpulse","n":"6x","outcome":"needs-you","owed":"factory:needs-you"}' \
  '{"repo":"martinciu/ccpulse","n":"","outcome":"needs-you","owed":"factory:needs-you"}' \
  '{"repo":"martinciu/ccpulse","outcome":"needs-you","owed":"factory:needs-you"}' \
  '{"repo":["martinciu/ccpulse"],"n":{},"outcome":"needs-you","owed":"factory:needs-you"}' \
  '{"repo":"martinciu/ccpulse","n":"99999999999999999999","outcome":"needs-you","owed":"factory:needs-you"}' \
  '{"repo":"martinciu/ccpulse","n":"0","outcome":"needs-you","owed":"factory:needs-you"}' \
  '{"repo":"martinciu/ccpulse","n":"00","outcome":"needs-you","owed":"factory:needs-you"}'; do
  i=$((i + 1)); printf '%s' "$odd" >"$RUNS/odd-$i.json"
done
printf '%s' '{"repo":"martinciu/ccpulse","n":"615","outcome":"needs-you","owed":"factory:needs-you"}' >"$RUNS/odd-unreadable.json"
chmod 000 "$RUNS/odd-unreadable.json"
printf '%s' '{"repo":"martinciu/ccpulse","n":"0609","outcome":"needs-you","owed":"factory:needs-you"}' >"$RUNS/odd-leading-zero.json"
qff_record_write martinciu/ccpulse 613 project=a:b branch=c:d outcome=needs-you owed=factory:needs-you
qff_record_write martinciu/ccpulse 614 project= branch= outcome=needs-you owed=factory:needs-you
run_cli status --json
assert_eq "$rc" "0" "status: odd run records beside owed ones -> exit 0"
assert_eq "$(sj '[.waiting[] | select(.label_owed) | .issue] | sort')" "[601,609,613,614]" "status: ... only the good rows are listed (a leading zero reads as decimal)"
assert_eq "$(sj '[.waiting[] | has("label_owed")] | all')" "true" "status: ... label_owed on every row"
assert_eq "$(sj '[.waiting[] | select(.issue == 613 or .issue == 614) | .tmux_session]')" "[null,null]" "status: a project or branch with a colon, or an empty one -> tmux_session null"
assert_eq "$(sj '.waiting[] | select(.issue == 609) | .url')" '"https://github.com/martinciu/ccpulse/issues/609"' "status: a number with a leading zero gives a plain issue url"
run_cli status
assert_eq "$rc" "0" "status text: odd run records -> exit 0"
assert_contains "$out" "Waiting for you (6):" "status text: ... the same good rows"
assert_not_contains "$(sed -n '/^Waiting for you/,/^Queue/p' <<<"$out")" "null" "status text: ... and no literal null among them"
run_cli_bare status --json
assert_eq "$rc:$(sj '.waiting[] | select(.issue == 601) | .label_owed')" "0:true" "status: an owed row in a bare env (no locale variable) -> exit 0, the row is there"
chmod 644 "$RUNS/odd-unreadable.json"
rm -f "$RUNS"/odd-*.json; qff_record_delete martinciu/ccpulse 613; qff_record_delete martinciu/ccpulse 614

# A failing search still fails status, owed records or not.
touch "$SHIM/needs-you.fail"; run_cli status --json
assert_eq "$rc:$out" "1:" "status: the needs-you search failing with an owed record -> exit 1, nothing on stdout"
assert_contains "$(cat "$SHIM/cli.err")" "waiting" "status: ... naming waiting"
rm -f "${SHIM:?}/needs-you.fail"

# No owed record and no search hit: waiting is [], not null and not missing.
qff_record_delete martinciu/ccpulse 601
echo '[]' >"$SHIM/needs-you.json"; echo '[]' >"$SHIM/ready.json"; run_cli status --json
assert_eq "$rc:$(sj '.waiting')" "0:[]" "status: nothing waiting -> waiting is []"
run_cli status
assert_contains "$out" "Waiting for you (0):" "status text: nothing waiting -> a zero count"
assert_contains "$out" "  nothing" "status text: ... and 'nothing'"
jq -nc '[{repository:{nameWithOwner:"martinciu/gruppo"}, number:548, title:"handed over", url:"https://github.com/martinciu/gruppo/issues/548"}]' >"$SHIM/needs-you.json"
jq -nc '[{repository:{nameWithOwner:"martinciu/gruppo"}, number:9, title:"ready to merge", url:"https://github.com/martinciu/gruppo/pull/9"}]' >"$SHIM/ready.json"

# Agent
touch "$SHIM/launchctl.loaded"; echo 3 >"$SHIM/launchctl.lastexit"
run_cli status --json
assert_eq "$(sj '.agent')" '{"loaded":true,"last_exit":3}' "status: agent loaded, last exit code 3"
echo 0 >"$SHIM/launchctl.lastexit"; run_cli status --json
assert_eq "$(sj '.agent.last_exit')" "0" "status: last exit code 0 is 0, not null"
echo "78: EX_CONFIG" >"$SHIM/launchctl.lastexit"; run_cli status --json
assert_eq "$(sj '.agent')" '{"loaded":true,"last_exit":78}' "status: an annotated exit code ('78: EX_CONFIG') -> last_exit 78"
echo "(never exited)" >"$SHIM/launchctl.lastexit"; run_cli status --json
assert_eq "$(sj '.agent')" '{"loaded":true,"last_exit":null}' "status: '(never exited)' -> last_exit null"
rm -f "${SHIM:?}/launchctl.lastexit"; run_cli status --json
assert_eq "$(sj '.agent')" '{"loaded":true,"last_exit":null}' "status: no last exit line -> last_exit null"
rm -f "${SHIM:?}/launchctl.loaded"

# tmux: the session is gone, or tmux errs: tmux_session null, no failure.
: >"$SHIM/tmux-sessions"; run_cli status --json
assert_eq "$rc:$(sj '[.waiting[].tmux_session]')" "0:[null,null]" "status: the session is gone -> tmux_session null"
echo "gruppo/548" >"$SHIM/tmux-sessions"; echo denied >"$SHIM/tmux-server"; run_cli status --json
assert_eq "$rc:$(sj '[.waiting[].tmux_session]')" "0:[null,null]" "status: a tmux error -> tmux_session null, not a failure"
rm -f "${SHIM:?}/tmux-server"

# Retry states in text and JSON.
run_cli status; assert_contains "$out" "Retrying: martinciu/ccpulse#549 at $(date -r "$RAT" +%H:%M) (attempt 2 of 3): $IR" "status text: retry line"
assert_eq "$(grep -c '^Retrying: ' <<<"$out")" "1" "status text: one Retrying line"
assert_eq "$(grep -c '^Queue ([0-9]*) '"$EM"' on hold while a retry waits:$' <<<"$out")" "1" "status text: a waiting retry -> Queue heading says on hold"
qff_record_write martinciu/ccpulse 549 retry_at=$(( $(date +%s) - 60 )); run_cli status --json
assert_eq "$(sj '.retry.due')" "true" "status: retry_at in the past -> due"
run_cli status; assert_contains "$out" "(attempt 2 of 3): $IR" "status text: a due retry still names the attempt"
assert_contains "$out" "next pass (due since " "status text: a due retry acts next pass"
qff_record_write martinciu/ccpulse 549 retry_at=soon; run_cli status --json
assert_eq "$(sj '.retry | [.retry_at, .due]')" "[null,true]" "status: non-numeric retry_at -> null, due"
run_cli status; assert_contains "$out" "Retrying: martinciu/ccpulse#549 next pass (record unreadable) (attempt 2 of 3)" "status text: unreadable retry_at"
# retry_at never written / empty / a huge epoch: unreadable, attempts still read.
for bad in none empty huge; do
  case $bad in
    none) qff_record_delete martinciu/ccpulse 549; qff_record_write martinciu/ccpulse 549 outcome=retry attempts=1 infra="$IR" ;;
    empty) qff_record_write martinciu/ccpulse 549 outcome=retry attempts=1 retry_at= infra="$IR" ;;
    huge) qff_record_write martinciu/ccpulse 549 outcome=retry attempts=1 retry_at=9999999999999999999 infra="$IR" ;;
  esac
  run_cli status --json
  assert_eq "$(sj '.retry | [.retry_at, .due, .attempts]')" "[null,true,1]" "status: retry_at $bad -> null, due, attempts 1"
  run_cli status
  assert_contains "$out" "record unreadable) (attempt 2 of 3)" "status text: retry_at $bad -> record unreadable, attempt 2 of 3"
done
qff_record_write martinciu/ccpulse 549 outcome=retry retry_at=$RAT attempts=3 infra=; run_cli status --json
assert_eq "$(sj '.retry | [.attempts, .after_unpause, .reason]')" "[3,true,null]" "status: attempts = max -> after_unpause, no reason -> null"
touch "$QFF_STATE_DIR/pause"
run_cli status; assert_contains "$out" "Retrying: martinciu/ccpulse#549 after you unpause (attempt 4 of 3)" "status text: after unpause, no reason suffix"
assert_not_contains "$out" "(attempt 4 of 3):" "status text: ... without a dangling colon"
rm -f "${QFF_STATE_DIR:?}/pause"
qff_record_write martinciu/ccpulse 549 retry_at=$(( $(date +%s) - 60 )); run_cli status
assert_contains "$out" "next pass (due since " "status text: attempts = max, nothing paused -> next pass"
assert_not_contains "$out" "after you unpause" "status text: ... not 'after you unpause' while nothing is paused"
qff_record_write martinciu/ccpulse 549 attempts=x infra="$IR"; run_cli status --json
assert_eq "$(sj '.retry.attempts')" "0" "status: non-numeric attempts -> 0"
qff_record_delete martinciu/ccpulse 549; run_cli status --json
assert_eq "$(sj '.retry')" "null" "status: no retry record -> retry null"
run_cli status; assert_contains "$out" "Retrying: nothing" "status text: nothing to retry"
assert_eq "$(grep -c '^Queue ([0-9]*):$' <<<"$out")" "1" "status text: no retry -> plain Queue heading"
assert_not_contains "$out" "on hold" "status text: ... no on-hold note"

# Paused / capped: status still answers.
touch "$QFF_STATE_DIR/pause"; run_cli status --json
assert_eq "$rc:$(sj '.paused')" "0:true" "status: paused -> still exit 0, paused true"
assert_eq "$(sj '.paused_reason')" "null" "status: an empty pause file (owner's touch) -> paused_reason null"
run_cli status; assert_contains "$out" "Paused:   yes (pause file present)" "status text: owner's pause renders as before"
printf '2026-12-06 10:00:00 infrastructure %s x (martinciu/ccpulse#549)\nsecond line\n' "$EM" >"$QFF_STATE_DIR/pause"
before=$(snap); run_cli status --json; after=$(snap)
assert_eq "$(sj '.paused_reason')" "\"2026-12-06 10:00:00 infrastructure $EM x (martinciu/ccpulse#549)\"" "status: paused_reason = the pause file's first line"
assert_eq "$after" "$before" "status: ... and the pause file is left alone"
run_cli status; assert_contains "$out" "Paused:   yes $EM 2026-12-06 10:00:00 infrastructure $EM x (martinciu/ccpulse#549)" "status text: pause line"
printf 'a\e[31mb\n' >"$QFF_STATE_DIR/pause"; run_cli status
assert_not_contains "$out" $'\e' "status text: control characters of the pause line never reach the terminal"
rm -f "${QFF_STATE_DIR:?}/pause"
CLI_ENV=(QFF_DAILY_CAP=2); run_cli status --json
assert_eq "$rc:$(sj '.today')" '0:{"started":2,"cap":2}' "status: at the cap -> still exit 0 (no brakes)"
CLI_ENV=(QFF_DAILY_CAP=abc); run_cli status --json
assert_eq "$rc:$(sj '.today.cap')" "0:null" "status: a non-numeric QFF_DAILY_CAP -> cap null"
CLI_ENV=(QFF_DAILY_CAP=0); run_cli status --json
assert_eq "$rc:$(sj '.today.cap')" "0:0" "status: QFF_DAILY_CAP=0 -> cap 0"
CLI_ENV=(); run_cli status --json
assert_eq "$rc:$(sj '.today.cap'):$(sj '.today.started')" "0:null:2" \
  "status: no QFF_DAILY_CAP (default) -> cap null, today's starts still counted"
CLI_ENV=(QFF_DAILY_CAP=); run_cli status --json
assert_eq "$rc:$(sj '.today.cap')" "0:null" "status: QFF_DAILY_CAP= (set, empty) -> cap null"
CLI_ENV=(); run_cli status
assert_contains "$out" "Today:    2 runs started (no daily cap)" "status text: no cap -> (no daily cap)"
CLI_ENV=(QFF_DAILY_CAP=abc); run_cli status
assert_contains "$out" "Today:    2 runs started (no valid cap)" "status text: a non-numeric cap -> (no valid cap)"
CLI_ENV=(QFF_DAILY_CAP=2); run_cli status
assert_contains "$out" "Today:    2 of 2 runs started" "status text: a numeric cap -> <n> of <cap>"
CLI_ENV=(QFF_DAILY_CAP=0); run_cli status
assert_contains "$out" "Today:    2 of 0 runs started" "status text: QFF_DAILY_CAP=0 -> 2 of 0"
CLI_ENV=()

# A hostile title stays data: waiting and queue.
jq -nc --arg t "$STITLE" '[{repository:{nameWithOwner:"martinciu/gruppo"}, number:548, title:$t, url:"https://github.com/martinciu/gruppo/issues/548"}]' >"$SHIM/needs-you.json"
set_search \
  "$(titled "$(issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T00:00:00Z quick-fix)" "$STITLE")"
run_cli status --json
assert_eq "$rc" "0" "status: a title with a tab, quotes, a backslash and an emoji -> exit 0"
assert_eq "$(jq -r '.waiting[0].title' <<<"$out")" "$STITLE" "status: that title round-trips in waiting"
assert_eq "$(jq -r '.queue[0].title' <<<"$out")" "$STITLE" "status: ... and in the queue"
ESC_TITLE=$'evil \e[31mred\e[0m title'
jq -nc --arg t "$ESC_TITLE" '[{repository:{nameWithOwner:"martinciu/gruppo"}, number:548, title:$t, url:"https://github.com/martinciu/gruppo/issues/548"}]' >"$SHIM/needs-you.json"
run_cli status
assert_eq "$rc" "0" "status text: a title with terminal escapes -> exit 0"
assert_not_contains "$out" $'\e' "status text: control characters of a title never reach the terminal"
set_search \
  "$(titled "$(issue_obj martinciu/gruppo 13 someone 2026-10-01T00:00:00Z quick-fix)" "older, someone else's")" \
  "$(titled "$(issue_obj martinciu/ccpulse 547 martinciu 2026-11-01T00:00:00Z quick-fix)" "the eligible one")" \
  "$(titled "$(issue_obj martinciu/gruppo 548 martinciu 2026-11-15T00:00:00Z quick-fix factory:needs-you)" "handed over")"
jq -nc '[{repository:{nameWithOwner:"martinciu/gruppo"}, number:548, title:"handed over", url:"https://github.com/martinciu/gruppo/issues/548"}]' >"$SHIM/needs-you.json"

# Text mode
run_cli status
assert_eq "$rc" "0" "status text: exit 0"
assert_true "status text: not empty" test -n "$out"
for sec in Agent Running Today Waiting Queue "Last pass"; do
  assert_contains "$out" "$sec" "status text: names the '$sec' section"
done
assert_contains "$out" "martinciu/ccpulse#547" "status text: names the running issue"

# Quota: the verdict the next pass would reach; ccpulse never fails status.
set_quota '.percent_7d = 60 | .minutes_to_reset_7d = 840 | .quota_source = "statusline"'
before=$(snap); run_cli status --json; after=$(snap)
assert_eq "$rc:$(sj '.quota | [.ok, .used_pct, .limit_pct, .minutes_to_reset, .source, .reason]')" \
  '0:[true,60,95,840,"statusline",null]' "status: quota object"
assert_eq "$after" "$before" "status: ... asking ccpulse writes nothing under the state and log dirs"
run_cli status
assert_contains "$out" "Quota:    60% of the week used, limit 95% (14h to reset)" "status text: quota line"
assert_eq "$(grep -A1 '^Today:' <<<"$out" | tail -n1 | cut -c1-6)" "Quota:" "status text: ... right after Today"
set_quota '.percent_7d = 96 | .minutes_to_reset_7d = 600'; run_cli status
assert_contains "$out" "Quota:    skip $EM quota 96% ≥ 95% (10h to reset)" "status text: skip verdict"
touch "$SHIM/ccpulse.fail"; CLI_ENV=(QFF_DAILY_CAP=5); run_cli status --json; CLI_ENV=()
assert_eq "$rc:$(sj '.quota | [.ok, .unavailable, .reason]')" '0:[false,true,"quota unavailable (ccpulse failed: rc 1)"]' \
  "status: ccpulse failing -> rc 0, quota unavailable"
assert_eq "$(sj 'keys')" '["agent","last_pass","now","paused","paused_reason","queue","quota","retry","running","today","waiting"]' \
  "status: ... every key still there"
assert_eq "$(sj '.today.cap')" "5" "status: ... every other key intact"
run_cli status
assert_eq "$rc" "0" "status text: ccpulse failing -> exit 0"
assert_contains "$out" "Quota:    unavailable $EM quota unavailable (ccpulse failed: rc 1)" "status text: unavailable verdict"
rm -f "$SHIM/ccpulse.fail" "$SHIM/ccpulse.json"
# No verdict at all (qff_quota_json itself failing): still a quota object, still rc 0.
direct=$(qff_quota_json() { return 1; }; qff_status_json); drc=$?
assert_eq "$drc:$(jq -c '.quota | [.ok, .unavailable, .used_pct, .limit_pct, .reason]' <<<"$direct")" \
  '0:[false,true,null,null,"quota unavailable (quota check failed)"]' "status lib: no quota verdict -> the failed-check object, rc 0"
assert_eq "$(jq -c '.quota | keys' <<<"$direct")" \
  '["age_minutes","limit_pct","minutes_to_reset","ok","reason","source","unavailable","updated_at","used_pct"]' \
  "status lib: ... with the verdict's keys"

# No lock
kill "$LP"; wait "$LP" 2>/dev/null
run_cli status --json
assert_eq "$rc:$(sj '.running')" "0:null" "status: a dead pid in the lock -> running null"
rm -rf "${QFF_STATE_DIR:?}/lock"
run_cli status --json
assert_eq "$rc:$(sj '.running')" "0:null" "status: no lock -> running null"

# Fresh machine: no state dir, no logs.
rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"
run_cli status --json
assert_eq "$rc" "0" "status: fresh machine (no state, no logs) -> exit 0"
assert_eq "$(sj '[.today.started, .last_pass, .running, .paused]')" '[0,null,null,false]' "status: fresh machine -> 0 starts, no last pass, nothing running"
assert_true "status: ... and it creates neither the state nor the log dir" test ! -e "$QFF_STATE_DIR" -a ! -e "$QFF_LOG_DIR"
run_cli status
assert_eq "$rc" "0" "status text: fresh machine -> exit 0"
assert_true "status text: ... and still creates no dir" test ! -e "$QFF_STATE_DIR" -a ! -e "$QFF_LOG_DIR"

# Fail closed: a source that can't be read is exit 1, one stderr line, no JSON.
status_fails() {   # status_fails <fixture file> <word stderr names> <desc>
  touch "$SHIM/$1"; run_cli status --json
  assert_eq "$rc:$out" "1:" "status: $3 -> exit 1, nothing on stdout"
  assert_eq "$(wc -l <"$SHIM/cli.err" | tr -d ' ')" "1" "status: ... one stderr line"
  assert_contains "$(cat "$SHIM/cli.err")" "$2" "status: ... naming the source ($2)"
  rm -f "${SHIM:?}/$1"
}
status_fails search.fail queue "the queue search failing"
status_fails sesh.fail queue "sesh failing"
status_fails issue-live.fail queue "a live re-read failing"
status_fails needs-you.fail waiting "the needs-you search failing"
status_fails ready.fail waiting "the ready search failing"
echo '{}' >"$SHIM/needs-you.json"; run_cli status --json
assert_eq "$rc:$out" "1:" "status: a non-array waiting answer -> exit 1, nothing on stdout"
: >"$SHIM/needs-you.json"; run_cli status --json
assert_eq "$rc:$out" "1:" "status: an empty waiting answer -> exit 1, nothing on stdout"
assert_contains "$(cat "$SHIM/cli.err")" "waiting" "status: ... naming waiting"
jq -nc '[{repository:{nameWithOwner:"martinciu/gruppo"}, number:548, title:"handed over", url:"u"}]' >"$SHIM/needs-you.json"
mkdir -p "$QFF_LOG_DIR"; : >"$QFF_LOG_DIR/runs.log"; chmod 000 "$QFF_LOG_DIR/runs.log"
run_cli status --json
assert_eq "$rc:$out" "1:" "status: an unreadable runs.log -> exit 1, nothing on stdout"
assert_contains "$(cat "$SHIM/cli.err")" "runs.log" "status: ... naming runs.log"
chmod 644 "$QFF_LOG_DIR/runs.log"
: >"$QFF_LOG_DIR/factory.log"; chmod 000 "$QFF_LOG_DIR/factory.log"
run_cli status --json
assert_eq "$rc:$out" "1:" "status: an unreadable factory.log -> exit 1, nothing on stdout"
assert_contains "$(cat "$SHIM/cli.err")" "factory.log" "status: ... naming factory.log"
chmod 644 "$QFF_LOG_DIR/factory.log"
# A log without any pass summary is no failure.
printf '%s 08:00:00 pass: nothing eligible\n' "$TODAY" >"$QFF_LOG_DIR/factory.log"
run_cli status --json
assert_eq "$rc:$(sj '.last_pass')" "0:null" "status: a log with no pass summary -> last_pass null"
# A summary of a run the alarm killed (rc=142): the rc is matched, never part of last_pass.
printf '%s 08:20:00 pass: martinciu/ccpulse#547 outcome=needs-you rc=142 reason=run timed out\n' "$TODAY" >"$QFF_LOG_DIR/factory.log"
run_cli status --json
assert_eq "$rc:$(sj '.last_pass | [keys_unsorted, .issue, .outcome, .reason]')" \
  '0:[["at","repo","issue","outcome","reason"],547,"needs-you","run timed out"]' \
  "status: a timed-out summary (rc=142) is last_pass, still exactly {at, repo, issue, outcome, reason}"
# A reason carries tool stderr, so it can hold a byte that isn't UTF-8: matching
# is byte-wise, whatever the caller's locale, and that summary is still the last pass.
{
  printf '%s 08:00:00 pass: martinciu/ccpulse#546 outcome=merged rc=0 reason=merged PR #11\n' "$TODAY"
  printf '%s 08:10:00 pass: martinciu/ccpulse#547 outcome=needs-you rc=0 reason=bad \xff byte\n' "$TODAY"
} >"$QFF_LOG_DIR/factory.log"
CLI_ENV=(LC_ALL=en_US.UTF-8); run_cli status --json; CLI_ENV=()
assert_eq "$rc:$(sj '.last_pass | [.issue, .outcome]')" '0:[547,"needs-you"]' "status: a last summary with an invalid UTF-8 byte in its reason is still last_pass (earlier ones don't take over)"
assert_eq "$(sj '.last_pass.reason | startswith("bad ") and endswith(" byte")')" "true" "status: ... its reason kept around the byte"
run_cli_bare status --json
assert_eq "$rc:$(sj '.last_pass | [.issue, .outcome]')" '0:[547,"needs-you"]' "status: a last summary with an invalid UTF-8 byte in its reason is still last_pass (earlier ones don't take over) (bare env: no locale variable)"
assert_eq "$(sj '.last_pass.reason | startswith("bad ") and endswith(" byte")')" "true" "status: ... its reason kept around the byte (bare env: no locale variable)"
# A log dir without the search bit: its logs can't be told from none. Fail closed.
chmod 000 "$QFF_LOG_DIR"
run_cli status --json
assert_eq "$rc:$out" "1:" "status: an unsearchable log dir -> exit 1, nothing on stdout (not a fresh machine)"
assert_eq "$(wc -l <"$SHIM/cli.err" | tr -d ' ')" "1" "status: ... one stderr line"
assert_contains "$(cat "$SHIM/cli.err")" "runs.log" "status: ... naming runs.log"
run_cli status
assert_eq "$rc:$out" "1:" "status text: an unsearchable log dir -> exit 1, nothing on stdout"
chmod 755 "$QFF_LOG_DIR"
run_cli status --json
assert_eq "$rc:$(sj '.last_pass.issue')" "0:547" "status: the log dir searchable again -> read as before"

# Usage
run_cli status --bogus
assert_eq "$rc" "2" "status: unknown argument -> usage, exit 2"
assert_contains "$(cat "$SHIM/cli.err")" "quickfix-factory status [--json]" "status: usage lists it"
run_cli status --json extra
assert_eq "$rc" "2" "status: extra argument -> usage, exit 2"
run_cli status extra
assert_eq "$rc" "2" "status: a positional argument -> usage, exit 2"

rm -f "${SHIM:?}/needs-you.json" "${SHIM:?}/ready.json" "${SHIM:?}/launchctl.lastexit" "${SHIM:?}/launchctl.loaded" "${SHIM:?}/tmux-sessions"
rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"
clear_fixtures

# ─── section: CLI report ────────────────────
echo
echo "quickfix-factory report"

# new_world replaced $SHIM (Ruling R1): the CLI shims and the sesh mapping of
# the CLI checkouts are set again. TZ=UTC makes the expected stamps literal.
new_world; write_cli_shims; set_sesh ccpulse "$CCO" gruppo "$GCO"; QFF_MERGEABLE_WAIT=0
cli_reset
echo MacBook >"$SHIM/hostname"   # not the Studio: passing proves there is no Studio guard
CLI_ENV=(TZ=UTC)
mkdir -p "$QFF_LOG_DIR/runs"
rj() { jq -c "$1" <<<"$out"; }
# rsnap → snap, which already covers the log dir's tree (report must not create a file there either).
rsnap() { snap; }

cat >"$QFF_LOG_DIR/runs.log" <<'EOF'
2026-10-01 10:00:00 start martinciu/old#1
2026-11-20 10:00:00 start martinciu/ccpulse#547
2026-11-20 11:00:00 start martinciu/gruppo#93
2026-11-20 12:00:00 start martinciu/gruppo#93
2026-11-21 09:00:00 start martinciu/fitcat#7
2026-11-21 10:00:00 start martinciu/fitcat#7
2026-11-22 08:00:00 start martinciu/ccpulse#600
EOF
cat >"$QFF_LOG_DIR/factory.log" <<'EOF'
2026-11-20 10:30:00 pass: martinciu/ccpulse#547 outcome=merged rc=0 reason=merged PR #12
2026-11-20 11:20:00 pass: martinciu/gruppo#93 outcome=needs-you rc=0 reason=stopped — Step 1: see merged PR #77
2026-11-20 11:21:00 pass: martinciu/gruppo#93 — removing factory:working failed
2026-11-20 12:45:00 pass: martinciu/gruppo#93 outcome=ready rc=0 reason=ready to merge
2026-11-21 10:40:00 pass: martinciu/fitcat#7 outcome=needs-you rc=0 reason=needs-you — merged PR #99
EOF
printf '%s' '{"total_cost_usd":2.5,"session_id":"s93","duration_ms":1,"modelUsage":{"m":{"inputTokens":1,"cacheReadInputTokens":10,"cacheCreationInputTokens":100,"outputTokens":7}}}' \
  >"$QFF_LOG_DIR/runs/2026-11-20-martinciu__gruppo-93.json"
: >"$QFF_LOG_DIR/runs/2026-11-20-martinciu__ccpulse-547.json"
printf '[]' >"$QFF_LOG_DIR/runs/2026-11-21-martinciu__fitcat-7.json"
qff_record_write martinciu/ccpulse 600 outcome=needs-you pr=15

before=$(rsnap); run_cli report --since 2026-11-01 --json; after=$(rsnap)
assert_eq "$rc" "0" "report: exit 0"
assert_eq "$(rj '.since')" '"2026-11-01"' "report: since echoed"
assert_eq "$(rj 'keys')" '["runs","since","totals"]' "report: exactly the documented keys"
assert_eq "$(rj '[.runs[] | [.repo, .issue, .state, .outcome, .wall_minutes, .pr, .cost_usd]]')" \
  '[["martinciu/ccpulse",547,"done","merged",30,12,null],["martinciu/gruppo",93,"done","needs-you",20,null,null],["martinciu/gruppo",93,"done","ready",45,null,2.5],["martinciu/fitcat",7,"unfinished",null,null,null,null],["martinciu/fitcat",7,"done","needs-you",40,null,null],["martinciu/ccpulse",600,"unfinished",null,null,15,null]]' \
  "report: pairing (bounded by the next start), wall time, pr only from a merged reason or the latest row's record, cost only on the last same-day run"
assert_eq "$(rj '.runs[0] | keys_unsorted')" '["repo","issue","started","ended","outcome","reason","state","attempts","wall_minutes","pr","cost_usd","tokens","session_id","timed_out"]' "report: a row has exactly the documented fields"
assert_eq "$(rj '.runs[0] | [.started, .ended]')" '["2026-11-20T10:00:00+00:00","2026-11-20T10:30:00+00:00"]' "report: ISO stamps"
assert_eq "$(rj '.runs[1] | [.reason, .pr]')" '["stopped — Step 1: see merged PR #77",null]' "report: a needs-you reason that mentions a merged PR gives no pr"
assert_eq "$(rj '.runs[2] | [.tokens, .session_id]')" '[{"m":{"in":111,"out":7}},"s93"]' "report: tokens in = input + cache read + cache creation; session id"
assert_eq "$(rj '.runs[1] | [.tokens, .session_id]')" '[null,null]' "report: earlier same-day run -> no cost/tokens/session"
assert_eq "$(rj '.runs[0] | [.tokens, .session_id]')" '[null,null]' "report: a 0-byte run JSON -> nulls"
assert_eq "$(rj '.runs[4] | [.cost_usd, .tokens]')" '[null,null]' "report: a non-object run JSON -> nulls"
assert_eq "$(rj '.runs[3] | [.ended, .reason]')" '[null,null]' "report: unfinished -> ended/reason null"
assert_eq "$(rj '.totals')" '{"runs":6,"by_outcome":{"merged":1,"ready":1,"needs-you":2,"unfinished":2,"running":0,"retrying":0},"cost_usd":2.5,"wall_minutes":135,"timed_out":0}' "report: totals"
assert_eq "$after" "$before" "report: logs and state dir byte-identical"
assert_eq "$(logf gh.log)" "" "report: no gh call at all"
assert_eq "$(logf calls.log)" "" "report: no tmux / launchctl / any shimmed tool call"

# A window that starts later drops the rows before it, not the pairing of the rest.
run_cli report --since 2026-11-21 --json
assert_eq "$(rj '[.runs[] | [.repo, .issue, .state]]')" '[["martinciu/fitcat",7,"unfinished"],["martinciu/fitcat",7,"done"],["martinciu/ccpulse",600,"unfinished"]]' "report: --since keeps only the starts on or after it"
run_cli report --since 2026-12-01 --json
assert_eq "$rc:$(rj '.runs')" "0:[]" "report: nothing in the window -> exit 0, no rows"
assert_eq "$(rj '.totals')" '{"runs":0,"by_outcome":{"merged":0,"ready":0,"needs-you":0,"unfinished":0,"running":0,"retrying":0},"cost_usd":0,"wall_minutes":0,"timed_out":0}' "report: ... and all-zero totals with all six outcome keys"

# Running: the latest start of an issue, a live lock and a record that says running.
qff_record_write martinciu/ccpulse 600 outcome=running
mkdir -p "$QFF_STATE_DIR/lock"
sleep 300 & LP=$!
echo "$LP" >"$QFF_STATE_DIR/lock/pid"
run_cli report --since 2026-11-01 --json
assert_eq "$(rj '.runs[5] | [.state, .outcome, .pr]')" '["running",null,15]' "report: live lock + record running -> state running"
assert_eq "$(rj '.totals.by_outcome | [.unfinished, .running]')" '[1,1]' "report: running counts under running, not unfinished"
# A record's pr and running flag belong to the issue's latest start only.
qff_record_write martinciu/fitcat 7 outcome=running pr=99
run_cli report --since 2026-11-01 --json
assert_eq "$(rj '[.runs[3], .runs[4] | [.state, .pr]]')" '[["unfinished",null],["done",99]]' "report: the record's pr and running only reach the issue's latest start; an earlier dead run stays unfinished"
rm -f "${QFF_STATE_DIR:?}/runs/martinciu__fitcat__7.json"
# Not running: a dead pid, or a live lock whose record isn't running.
qff_record_write martinciu/ccpulse 600 outcome=needs-you
run_cli report --since 2026-11-01 --json
assert_eq "$(rj '.runs[5].state')" '"unfinished"' "report: live lock but the record isn't running -> unfinished"
qff_record_write martinciu/ccpulse 600 outcome=running
kill "$LP"; wait "$LP" 2>/dev/null
run_cli report --since 2026-11-01 --json
assert_eq "$(rj '.runs[5].state')" '"unfinished"' "report: record running but a dead lock -> unfinished"
rm -rf "${QFF_STATE_DIR:?}/lock"
qff_record_write martinciu/ccpulse 600 outcome=needs-you

# Default since: 7 days back.
run_cli report --json
assert_eq "$(rj '.since')" "\"$(TZ=UTC date -v-7d +%F)\"" "report: default since = 7 days ago"

# Usage
run_cli report --since 2026-13-45
assert_eq "$rc" "2" "report: an impossible date -> usage, exit 2"
run_cli report --since 2026-02-30
assert_eq "$rc" "2" "report: a date that rolls over (Feb 30) -> usage, exit 2"
run_cli report --since yesterday
assert_eq "$rc" "2" "report: a non-date -> usage, exit 2"
run_cli report --since 2026-1-5
assert_eq "$rc" "2" "report: a date not in YYYY-MM-DD form -> usage, exit 2"
run_cli report --since ''
assert_eq "$rc" "2" "report: an empty --since -> usage, exit 2"
run_cli report --since
assert_eq "$rc" "2" "report: --since without a value -> usage, exit 2"
run_cli report --bogus
assert_eq "$rc" "2" "report: unknown argument -> usage, exit 2"
assert_contains "$(cat "$SHIM/cli.err")" "quickfix-factory report [--since YYYY-MM-DD] [--json]" "report: usage lists it"
run_cli report extra
assert_eq "$rc" "2" "report: a positional argument -> usage, exit 2"
run_cli report --since 2026-11-01 --json extra
assert_eq "$rc" "2" "report: an extra argument after the options -> usage, exit 2"
run_cli report --json --since 2026-11-01
assert_eq "$rc:$(rj '.since')" '0:"2026-11-01"' "report: the options come in either order"

# Text mode
run_cli report --since 2026-11-01
assert_eq "$rc" "0" "report text: exit 0"
assert_contains "$out" "gruppo#93" "report text: names the issue of a row"
assert_contains "$out" "ccpulse#600" "report text: ... every row"
assert_contains "$out" "135" "report text: shows the wall-minutes total"
assert_contains "$out" "2.50" "report text: shows the cost"
run_cli report --since 2026-12-01
assert_eq "$rc" "0" "report text: an empty window -> exit 0"
assert_true "report text: ... and still prints something" test -n "$out"

# Lookalike log lines and hostile text stay data.
HTITLE=$'tab\tand \\ back "quoted" 🏭'
cat >"$QFF_LOG_DIR/runs.log" <<'EOF'
2026-11-20 10:00:00 start martinciu/ccpulse#1
2026-11-20 11:00:00 start martinciu/ccpulse#2
2026-11-20 12:00:00 start martinciu/ccpulse#3
2026-11-20 13:00:00 start martinciu/ccpulse#4
2026-11-20 14:00:00 start martinciu/ccpulse#5
not a start line at all
2026-11-20 15:00:00 start martinciu/ccpulse#6 extra
EOF
{
  printf '%s\n' '2026-11-20 09:00:00 pass: paused'
  printf '%s\n' '2026-11-20 10:10:00 pass: martinciu/ccpulse#1 outcome=needs-you rc=0 reason=stopped — x outcome=merged rc=0 reason=merged PR #5'
  printf '%s\n' '2026-11-20 11:10:00 pass: martinciu/ccpulse#2 outcome=merged rc=0 reason=merged PR #12 and more'
  printf '2026-11-20 12:10:00 pass: martinciu/ccpulse#3 outcome=needs-you rc=0 reason=%s\n' "$HTITLE"
  printf '%s\n' '2026-11-20 13:10:00 pass: martinciu/ccpulse#4 — run record update failed'
  printf '%s\n' '2026-11-20 15:10:00 pass: martinciu/ccpulse#6 outcome=ready rc=0 reason=ready to merge'
} >"$QFF_LOG_DIR/factory.log"
printf '%s' '{{' >"$QFF_LOG_DIR/runs/2026-11-20-martinciu__ccpulse-1.json"
printf '%s' '{"total_cost_usd":"3","session_id":7,"modelUsage":"x"}' >"$QFF_LOG_DIR/runs/2026-11-20-martinciu__ccpulse-2.json"
printf '%s' '{"total_cost_usd":1.25} {"total_cost_usd":9}' >"$QFF_LOG_DIR/runs/2026-11-20-martinciu__ccpulse-3.json"
printf '%s' '{"total_cost_usd":0.5,"modelUsage":{"a":{"outputTokens":3},"b":{"inputTokens":"x"}}}' >"$QFF_LOG_DIR/runs/2026-11-20-martinciu__ccpulse-4.json"
printf '%s' '{"total_cost_usd":0.75,"session_id":"s5","modelUsage":{"a":{"inputTokens":2,"outputTokens":3}}}' >"$QFF_LOG_DIR/runs/2026-11-20-martinciu__ccpulse-5.json"
qff_record_write martinciu/ccpulse 5 outcome=running pr=7
printf '%s' 'garbage' >"$QFF_STATE_DIR/runs/martinciu__ccpulse__2.json"   # an unreadable record: no pr, no failure
before=$(rsnap); run_cli report --since 2026-11-01 --json; after=$(rsnap)
assert_eq "$rc" "0" "report: lookalike lines, odd run JSONs and an unreadable record -> exit 0"
assert_eq "$(rj '[.runs[] | [.issue, .state, .outcome, .pr, .cost_usd]]')" \
  '[[1,"done","needs-you",null,null],[2,"done","merged",null,null],[3,"done","needs-you",null,null],[4,"unfinished",null,null,0.5],[5,"unfinished",null,7,0.75]]' \
  "report: the first outcome= is the pass's; a merged reason must be exactly 'merged PR #N'; a '—' line, 'pass: paused' and a start with trailing text are not pass lines or starts; odd run JSONs give null cost"
assert_eq "$(jq -r '.runs[0].reason' <<<"$out")" 'stopped — x outcome=merged rc=0 reason=merged PR #5' "report: a reason that contains ' outcome=' is kept whole"
assert_eq "$(jq -r '.runs[2].reason' <<<"$out")" "$HTITLE" "report: a reason with a tab, quotes, a backslash and an emoji round-trips"
assert_eq "$(rj '.runs[3] | [.cost_usd, .tokens]')" '[0.5,null]' "report: token counts that aren't numbers -> tokens null, the cost is still read"
assert_eq "$(rj '.runs[4] | [.tokens, .session_id]')" '[{"a":{"in":2,"out":3}},"s5"]' "report: a clean run JSON gives tokens and session"
assert_eq "$after" "$before" "report: odd input leaves logs and state byte-identical"
# The library alone is silent too (the unreadable record would otherwise log a line).
before=$(rsnap); direct=$(TZ=UTC qff_report_json 2026-11-01); drc=$?; after=$(rsnap)
assert_eq "$drc:$(jq -c '.totals.runs' <<<"$direct")" "0:5" "report lib: qff_report_json prints the same object"
assert_eq "$after" "$before" "report lib: ... and, without QFF_NO_LOG, still writes no log line"
out=$(qff_report_json 'not a date' 2>/dev/null); rc=$?
assert_eq "$rc:$out" "1:" "report lib: a malformed since -> rc 1, nothing on stdout"
# A merged reason carrying the pass's denial note (#453) still gives its pr.
cat >"$QFF_LOG_DIR/runs.log" <<'EOF'
2026-11-21 10:00:00 start martinciu/ccpulse#7
2026-11-21 11:00:00 start martinciu/ccpulse#8
EOF
{
  printf '%s\n' '2026-11-21 10:10:00 pass: martinciu/ccpulse#7 outcome=merged rc=0 reason=merged PR #12 (1 permission denial(s): Bash)'
  printf '%s\n' '2026-11-21 11:10:00 pass: martinciu/ccpulse#8 outcome=merged rc=0 reason=merged PR #13 (2 permission denial(s): Bash and more'
} >"$QFF_LOG_DIR/factory.log"
run_cli report --since 2026-11-01 --json
assert_eq "$rc" "0" "report: merged reasons with a denial note -> exit 0"
assert_eq "$(rj '[.runs[] | [.issue, .pr]]')" '[[7,12],[8,null]]' \
  "report: a merged reason with the denial note keeps its pr; any other trailing text still gives null"
# A cost total that isn't exact in binary floating point comes out rounded.
printf '%s\n' '2026-11-20 10:00:00 start martinciu/ccpulse#1' '2026-11-20 11:00:00 start martinciu/ccpulse#2' >"$QFF_LOG_DIR/runs.log"
: >"$QFF_LOG_DIR/factory.log"
printf '%s' '{"total_cost_usd":0.1}' >"$QFF_LOG_DIR/runs/2026-11-20-martinciu__ccpulse-1.json"
printf '%s' '{"total_cost_usd":0.2}' >"$QFF_LOG_DIR/runs/2026-11-20-martinciu__ccpulse-2.json"
run_cli report --since 2026-11-01 --json
assert_eq "$rc:$(rj '[.runs[].cost_usd]'):$(rj '.totals.cost_usd')" "0:[0.1,0.2]:0.3" "report: the cost total is rounded (0.1 + 0.2 -> 0.3, not 0.30000000000000004)"

# Text mode: control characters of a reason never reach the terminal.
{
  printf '%s\n' '2026-11-20 15:00:00 start martinciu/ccpulse#6'
} >"$QFF_LOG_DIR/runs.log"
printf '2026-11-20 15:10:00 pass: martinciu/ccpulse#6 outcome=needs-you rc=0 reason=evil \e[31mred\e[0m\ttab\n' >"$QFF_LOG_DIR/factory.log"
run_cli report --since 2026-11-01
assert_eq "$rc" "0" "report text: a reason with terminal escapes -> exit 0"
assert_not_contains "$out" $'\e' "report text: control characters of a reason never reach the terminal"
assert_contains "$out" "evil" "report text: ... but the text is still there"

# A reason carries tool stderr, so it can hold a byte that isn't UTF-8: matching
# is byte-wise, whatever the caller's locale, and that summary still pairs.
printf '2026-11-20 10:00:00 start martinciu/ccpulse#1\n2026-11-20 11:00:00 start martinciu/ccpulse#2\n' >"$QFF_LOG_DIR/runs.log"
{
  printf '2026-11-20 10:10:00 pass: martinciu/ccpulse#1 outcome=needs-you rc=0 reason=bad \xff byte\n'
  printf '2026-11-20 11:10:00 pass: martinciu/ccpulse#2 outcome=merged rc=0 reason=merged PR #8\n'
} >"$QFF_LOG_DIR/factory.log"
CLI_ENV=(TZ=UTC LC_ALL=en_US.UTF-8)
run_cli report --since 2026-11-01 --json
CLI_ENV=(TZ=UTC)
assert_eq "$rc:$(rj '[.runs[] | [.issue, .state, .outcome, .wall_minutes, .pr]]')" '0:[[1,"done","needs-you",10,null],[2,"done","merged",10,8]]' "report: a summary with an invalid UTF-8 byte in its reason pairs its run (done), and the one after it still pairs"
assert_eq "$(rj '.runs[0].reason | startswith("bad ") and endswith(" byte")')" "true" "report: ... its reason kept around the byte"
assert_eq "$(rj '.totals.by_outcome | [.merged, .["needs-you"], .unfinished]')" "[1,1,0]" "report: ... and no run is left unfinished"
CLI_ENV=(TZ=UTC); run_cli_bare report --since 2026-11-01 --json; CLI_ENV=(TZ=UTC)
assert_eq "$rc:$(rj '[.runs[] | [.issue, .state, .outcome, .wall_minutes, .pr]]')" '0:[[1,"done","needs-you",10,null],[2,"done","merged",10,8]]' "report: a summary with an invalid UTF-8 byte in its reason pairs its run (done), and the one after it still pairs (bare env: no locale variable)"
assert_eq "$(rj '.runs[0].reason | startswith("bad ") and endswith(" byte")')" "true" "report: ... its reason kept around the byte (bare env: no locale variable)"
assert_eq "$(rj '.totals.by_outcome | [.merged, .["needs-you"], .unfinished]')" "[1,1,0]" "report: ... and no run is left unfinished (bare env: no locale variable)"

# Resumes (#454): a retry summary never ends a row, resume lines add attempts,
# wall time counts the attempts only, and cost / tokens walk the claim's run
# files. log_start / log_resume / log_pass / run_json seed what a pass writes,
# for martinciu/ccpulse#<n> on $RDAY.
RDAY=2026-11-24
log_start() { printf '%s %s:00 start martinciu/ccpulse#%s\n' "$RDAY" "$1" "$2" >>"$QFF_LOG_DIR/runs.log"; }
log_resume() { printf '%s %s:00 resume martinciu/ccpulse#%s\n' "$RDAY" "$1" "$2" >>"$QFF_LOG_DIR/runs.log"; }
# log_pass <HH:MM> <n> <outcome> [reason] [rc]: a pass summary; a retry's reason carries the pass's tail.
log_pass() {
  printf '%s %s:00 pass: martinciu/ccpulse#%s outcome=%s rc=%s reason=%s\n' "$RDAY" "$1" "$2" "$3" "${5:-0}" \
    "${4:-API error: 529 overloaded; resume at 23:59 (attempt 1 of 2)}" >>"$QFF_LOG_DIR/factory.log"
}
# run_json <n> <suffix> <jq expr>: a run JSON of the claim of #<n> ("" its first run, .r<k> resume k).
run_json() { jq -nc "$3" >"$QFF_LOG_DIR/runs/$RDAY-martinciu__ccpulse-$1$2.json"; }
# rows <n> <filter>: <filter> over each row of #<n>, as one list.
rows() { jq -c --argjson n "$1" "[.runs[] | select(.issue == \$n) | $2]" <<<"$out"; }
: >"$QFF_LOG_DIR/runs.log"; : >"$QFF_LOG_DIR/factory.log"
rm -f "${QFF_LOG_DIR:?}"/runs/* "${QFF_STATE_DIR:?}"/runs/*.json

# 547: two resumes, then merged; the session totals grow 2 -> 5 -> 6 (each file replaces the total).
log_start 09:00 547; log_pass 09:10 547 retry
printf '%s\n' "$RDAY 09:30:00 pass: cooldown until 09:40 — martinciu/ccpulse#547 resumes then (attempt 2 of 3)" >>"$QFF_LOG_DIR/factory.log"
log_resume 09:40 547; log_pass 09:50 547 retry
printf '%s\n' "$RDAY 09:51:00 resume martinciu/ccpulse#547 extra" >>"$QFF_LOG_DIR/runs.log"   # not a resume line
log_resume 11:50 547; log_pass 12:00 547 merged "merged PR #12"
run_json 547 ""  '{total_cost_usd:2, modelUsage:{m:{inputTokens:1,outputTokens:1}}, session_id:"s"}'
run_json 547 .r1 '{total_cost_usd:5, modelUsage:{m:{inputTokens:3,outputTokens:3}}, session_id:"s"}'
run_json 547 .r2 '{total_cost_usd:6, modelUsage:{m:{inputTokens:4,outputTokens:4}}, session_id:"s"}'
# 548: one resume whose session totals weren't carried over (2, then a lower 1): added, tokens per model too.
log_start 09:05 548; log_pass 09:15 548 retry; log_resume 10:05 548; log_pass 10:25 548 merged "merged PR #13"
run_json 548 ""  '{total_cost_usd:2, modelUsage:{m:{inputTokens:1,outputTokens:1}}, session_id:"s"}'
run_json 548 .r1 '{total_cost_usd:1, modelUsage:{m:{inputTokens:3,outputTokens:3}, n:{inputTokens:2,outputTokens:2}}, session_id:"s2"}'
# 549: a claim still waiting out its cooldown: its record says retry.
log_start 09:20 549; log_pass 09:30 549 retry
run_json 549 "" '{total_cost_usd:0.5}'
qff_record_write martinciu/ccpulse 549 outcome=retry attempts=1 retry_at=1
# 550: a retry dropped while waiting (the issue was closed): the drop's summary closes the row.
log_start 09:25 550; log_pass 09:35 550 retry; log_pass 10:30 550 needs-you "retry dropped: closed" -
qff_record_write martinciu/ccpulse 550 outcome=needs-you
# 551 / 552: a retry summary, but factory:retry (or the record) didn't take, so orphan
# recovery handed the issue over with no summary: the record isn't retry, or is gone.
log_start 09:45 551; log_pass 09:55 551 retry "API error; factory:retry not added — the next pass hands it over (attempt 1 of 2)"
qff_record_write martinciu/ccpulse 551 outcome=needs-you
log_start 09:50 552; log_pass 10:00 552 retry
# 553: two claims on one day. The second claim cleared the first's resume files, so
# only its own are there; the first claim's row reads none (as any earlier same-day run).
log_start 10:00 553; log_pass 10:10 553 retry; log_resume 10:40 553; log_pass 10:50 553 needs-you "stopped — Step 2"
log_start 13:00 553; log_pass 13:10 553 retry; log_resume 13:40 553; log_pass 13:50 553 merged "merged PR #14"
run_json 553 ""  '{total_cost_usd:3, session_id:"s553"}'
run_json 553 .r1 '{total_cost_usd:4, session_id:"s553"}'
# 554: ten resumes; the files walk in numeric order (.r9 before .r10: 1 -> 5 -> 6; lexical
# order would add the 5 to the 6) and the missing ones are skipped.
log_start 14:00 554
for i in 1 2 3 4 5 6 7 8 9 10; do
  log_pass "14:$(printf %02d $((i * 5 - 4)))" 554 retry; log_resume "14:$(printf %02d $((i * 5)))" 554
done
log_pass 14:51 554 merged "merged PR #15"
run_json 554 ""   '{total_cost_usd:1}'
run_json 554 .r9  '{total_cost_usd:5, session_id:"s9"}'
run_json 554 .r10 '{total_cost_usd:6, session_id:"s10"}'
# 555: a resume still going (record running; no live pass yet, then a live lock).
log_start 12:00 555; log_pass 12:10 555 retry; log_resume 12:40 555
qff_record_write martinciu/ccpulse 555 outcome=running

cl="$RDAY 09:30:00 pass: cooldown until 09:40 — martinciu/ccpulse#547 resumes then (attempt 2 of 3)"
if [[ $cl =~ $_QFF_PASS_LINE_RE ]]; then m=1; else m=0; fi
assert_eq "$m" "0" "report: a cooldown line is no pass summary"
before=$(rsnap); run_cli report --since 2026-11-20 --json; after=$(rsnap)
assert_eq "$rc" "0" "report resumes: exit 0"
assert_eq "$(rows 547 '[.attempts, .state, .outcome, .cost_usd, .wall_minutes]')" '[[3,"done","merged",6,30]]' \
  "report: 3 attempts, the last session total, run time only (no cooldown)"
assert_eq "$(rows 547 '[.started, .ended, .pr, .tokens, .session_id]')" \
  '[["2026-11-24T09:00:00+00:00","2026-11-24T12:00:00+00:00",12,{"m":{"in":4,"out":4}},"s"]]' \
  "report: started is the claim's, ended the closing summary; tokens follow the file that replaced the total"
assert_eq "$(rows 548 '[.attempts, .cost_usd, .tokens, .session_id, .wall_minutes]')" \
  '[[2,3,{"m":{"in":4,"out":4},"n":{"in":2,"out":2}},"s2",30]]' \
  "report: a lower session total is added (2 + 1), its tokens added per model; session from the latest file"
assert_eq "$(rows 549 '[.state, .attempts, .outcome, .ended, .reason, .wall_minutes, .cost_usd]')" \
  '[["retrying",1,null,null,null,10,0.5]]' "report: a claim still waiting -> retrying, no closing summary, the minutes run so far"
assert_eq "$(rows 550 '[.state, .outcome, .reason, .ended, .attempts, .wall_minutes]')" \
  '[["done","needs-you","retry dropped: closed","2026-11-24T10:30:00+00:00",1,10]]' \
  "report: a dropped retry closes its row as needs-you; the wait before the drop isn't run time"
assert_eq "$(rows 551 '[.state, .outcome, .ended, .wall_minutes]') $(rows 552 '[.state, .outcome, .ended, .wall_minutes]')" \
  '[["unfinished",null,null,10]] [["unfinished",null,null,10]]' \
  "report: a retry summary whose record isn't retry (handed over, or gone) -> unfinished, not retrying forever"
assert_eq "$(rows 553 '[.attempts, .state, .outcome, .wall_minutes, .cost_usd, .session_id]')" \
  '[[2,"done","needs-you",20,null,null],[2,"done","merged",20,4,"s553"]]' \
  "report: two claims on one day: each counts its own resumes, only the later one reads the files"
assert_eq "$(rows 554 '[.attempts, .wall_minutes, .cost_usd, .session_id]')" '[[11,11,6,"s10"]]' \
  "report: .r10 walks after .r9 (numeric, not lexical); missing resume files are skipped"
assert_eq "$(rows 555 '[.state, .attempts, .wall_minutes]')" '[["unfinished",2,10]]' \
  "report: a resume with no summary and no live pass -> unfinished, the ended attempts' minutes"
assert_eq "$(rj '.totals')" \
  '{"runs":10,"by_outcome":{"merged":4,"ready":0,"needs-you":2,"unfinished":3,"running":0,"retrying":1},"cost_usd":19.5,"wall_minutes":161,"timed_out":0}' \
  "report: totals count retrying; a retry summary is no outcome"
assert_eq "$after" "$before" "report resumes: logs and state byte-identical"
mkdir -p "$QFF_STATE_DIR/lock"
sleep 300 & LP=$!
echo "$LP" >"$QFF_STATE_DIR/lock/pid"
run_cli report --since 2026-11-20 --json
assert_eq "$(rows 555 '[.state, .attempts, .wall_minutes]')" '[["running",2,10]]' "report: a resume going on (live lock, record running) -> running"
assert_eq "$(rj '.totals.by_outcome | [.unfinished, .running, .retrying]')" '[2,1,1]' "report: ... counted under running"
kill "$LP"; wait "$LP" 2>/dev/null
rm -rf "${QFF_STATE_DIR:?}/lock"
run_cli report --since 2026-11-20
assert_eq "$rc" "0" "report text resumes: exit 0"
assert_eq "$(grep -E '^STARTED ' <<<"$out" | tr -s ' ')" "STARTED ISSUE RESULT ATT MIN PR COST REASON" "report text: header"
assert_contains "$out" "RESULT      ATT  MIN" "report text: an ATT column after RESULT"
assert_contains "$(grep 'martinciu/ccpulse#547' <<<"$out")" " 3 " "report text: the ATT column shows 3"
assert_contains "$(grep 'martinciu/ccpulse#547' <<<"$out")" "merged        3   30  #12" "report text: ... right-aligned like MIN"
assert_contains "$(grep 'martinciu/ccpulse#549' <<<"$out")" "retrying" "report text: RESULT says retrying"
assert_contains "$out" "1 retrying" "report text: the totals line counts retrying"

# Timed-out runs (#476): the alarm killed `claude -p` before it printed its JSON
# (rc=142 in the summary, a 0-byte run file). The row says so, and so do the totals.
: >"$QFF_LOG_DIR/runs.log"; : >"$QFF_LOG_DIR/factory.log"
rm -f "${QFF_LOG_DIR:?}"/runs/* "${QFF_STATE_DIR:?}"/runs/*.json
# 601: a first run killed by the alarm.
log_start 09:00 601; log_pass 10:30 601 needs-you "run timed out" 142
: >"$QFF_LOG_DIR/runs/$RDAY-martinciu__ccpulse-601.json"
# 602: a run that ended on its own.
log_start 11:00 602; log_pass 11:20 602 merged "merged PR #21"
run_json 602 "" '{total_cost_usd:1.5, modelUsage:{m:{inputTokens:1,outputTokens:2}}, session_id:"s602"}'
# 603: a resume killed by the alarm: the first run's file is priced, the resume's is 0 bytes.
log_start 12:00 603; log_pass 12:10 603 retry; log_resume 12:40 603; log_pass 14:10 603 needs-you "run timed out" 142
run_json 603 "" '{total_cost_usd:2, modelUsage:{m:{inputTokens:1,outputTokens:1}}, session_id:"s603"}'
: >"$QFF_LOG_DIR/runs/$RDAY-martinciu__ccpulse-603.r1.json"
# 604: two claims on one day, the first timed out and the trust check replaced its reason: the flag comes from the summary's rc, not the reason text or the run files.
log_start 15:00 604; log_pass 16:30 604 needs-you "untrusted input since claim: comment by stranger" 142
log_start 17:00 604; log_pass 17:10 604 ready "ready to merge"
run_json 604 "" '{total_cost_usd:0.25, session_id:"s604"}'
# 605: no summary at all.
log_start 18:00 605
# 606: a reason that mentions a timeout, with another rc: the rc decides, never the reason text.
log_start 19:00 606; log_pass 19:05 606 needs-you "stopped — Step 2: the test run timed out"

before=$(rsnap); run_cli report --since 2026-11-20 --json; after=$(rsnap)
assert_eq "$rc" "0" "report timed out: exit 0"
assert_eq "$(rows 601 '[.state, .outcome, .reason, .timed_out, .cost_usd, .tokens, .wall_minutes]')" \
  '[["done","needs-you","run timed out",true,null,null,90]]' \
  "report: an rc=142 summary and a 0-byte run file -> timed_out true, cost and tokens null"
assert_eq "$(rows 602 '[.state, .outcome, .pr, .timed_out, .cost_usd, .tokens, .session_id]')" \
  '[["done","merged",21,false,1.5,{"m":{"in":1,"out":2}},"s602"]]' \
  "report: a run that ended on its own reads as before, timed_out false"
assert_eq "$(rows 603 '[.attempts, .state, .outcome, .timed_out, .cost_usd, .tokens, .wall_minutes]')" \
  '[[2,"done","needs-you",true,2,{"m":{"in":1,"out":1}},100]]' \
  "report: a resume killed by the alarm -> timed_out true, the earlier attempt's cost kept"
assert_eq "$(rows 604 '[.state, .outcome, .timed_out, .cost_usd]')" \
  '[["done","needs-you",true,null],["done","ready",false,0.25]]' \
  "report: an earlier same-day claim that timed out is timed_out too (from its summary's rc, not the reason text or the run files)"
assert_eq "$(rows 605 '[.state, .timed_out]')" '[["unfinished",false]]' "report: an unfinished row -> timed_out false"
assert_eq "$(rows 606 '[.state, .outcome, .timed_out, .cost_usd]')" '[["done","needs-you",false,null]]' \
  "report: a reason that mentions a timeout with another rc is not timed_out"
assert_eq "$(rj '[.runs[] | [(.timed_out | type), (keys_unsorted | last)]] | unique')" '[["boolean","timed_out"]]' \
  "report: every row carries timed_out, a boolean, as its last key"
assert_eq "$(rj '.totals')" \
  '{"runs":7,"by_outcome":{"merged":1,"ready":1,"needs-you":4,"unfinished":1,"running":0,"retrying":0},"cost_usd":3.75,"wall_minutes":315,"timed_out":3}' \
  "report: the totals count the timed-out rows; their unknown cost is not in cost_usd"
assert_eq "$after" "$before" "report timed out: logs and state byte-identical"
run_cli report --since 2026-11-20
assert_eq "$rc" "0" "report text timed out: exit 0"
tl() { grep "martinciu/ccpulse#$1 " <<<"$out" | tr -s ' '; }   # the row of #<n>, spaces squeezed
assert_eq "$(tl 601)" "2026-11-24 09:00 martinciu/ccpulse#601 needs-you 1 90 - timed out run timed out" \
  "report text: a timed-out row says 'timed out' where the cost would be"
hdr=$(grep -E '^STARTED ' <<<"$out"); row=$(grep 'martinciu/ccpulse#601 ' <<<"$out"); pre=${hdr%%COST*}
assert_eq "${row:${#pre}:9}" "timed out" "report text: ... under the COST heading"
assert_eq "$(tl 602)" "2026-11-24 11:00 martinciu/ccpulse#602 merged 1 20 #21 \$1.50 merged PR #21" \
  "report text: a priced row shows its cost as before"
assert_eq "$(tl 603)" "2026-11-24 12:00 martinciu/ccpulse#603 needs-you 2 100 - timed out run timed out" \
  "report text: a killed resume says 'timed out' too (its row's cost is incomplete)"
assert_eq "$(tl 605)" "2026-11-24 18:00 martinciu/ccpulse#605 unfinished 1 - - - -" \
  "report text: a row with no cost and no timeout still shows '-'"
assert_eq "$(tl 606)" "2026-11-24 19:00 martinciu/ccpulse#606 needs-you 1 5 - - stopped — Step 2: the test run timed out" \
  "report text: ... and its COST stays '-'"
assert_eq "$(grep 'min of wall time' <<<"$out")" "315 min of wall time, \$3.75 spent, 3 timed-out run(s) not priced" \
  "report text: the header says how many timed-out runs are not priced"
run_cli report --since 2026-12-01
assert_eq "$(grep 'min of wall time' <<<"$out")" "0 min of wall time, \$0.00 spent" \
  "report text: no timed-out run -> the header ends at 'spent'"

# Fresh machine: no state dir, no logs.
rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"
run_cli report --json
assert_eq "$rc" "0" "report: fresh machine (no state, no logs) -> exit 0"
assert_eq "$(rj '.runs')" "[]" "report: fresh machine -> no rows"
assert_eq "$(rj '.totals')" '{"runs":0,"by_outcome":{"merged":0,"ready":0,"needs-you":0,"unfinished":0,"running":0,"retrying":0},"cost_usd":0,"wall_minutes":0,"timed_out":0}' "report: fresh machine -> all-zero totals"
assert_true "report: ... and it creates neither the state nor the log dir" test ! -e "$QFF_STATE_DIR" -a ! -e "$QFF_LOG_DIR"
run_cli report
assert_eq "$rc" "0" "report text: fresh machine -> exit 0"
assert_true "report text: ... and still creates no dir" test ! -e "$QFF_STATE_DIR" -a ! -e "$QFF_LOG_DIR"

# Fail closed: a log that exists but can't be read is exit 1, one stderr line, no JSON.
mkdir -p "$QFF_LOG_DIR"
printf '2026-11-20 10:00:00 start martinciu/ccpulse#1\n' >"$QFF_LOG_DIR/runs.log"
printf '2026-11-20 10:10:00 pass: martinciu/ccpulse#1 outcome=merged rc=0 reason=merged PR #5\n' >"$QFF_LOG_DIR/factory.log"
chmod 000 "$QFF_LOG_DIR/factory.log"
run_cli report --since 2026-11-01 --json
assert_eq "$rc:$out" "1:" "report: an unreadable factory.log -> exit 1, nothing on stdout"
assert_eq "$(wc -l <"$SHIM/cli.err" | tr -d ' ')" "1" "report: ... one stderr line"
assert_contains "$(cat "$SHIM/cli.err")" "factory.log" "report: ... naming factory.log"
chmod 644 "$QFF_LOG_DIR/factory.log"
chmod 000 "$QFF_LOG_DIR/runs.log"
run_cli report --since 2026-11-01 --json
assert_eq "$rc:$out" "1:" "report: an unreadable runs.log -> exit 1, nothing on stdout"
assert_contains "$(cat "$SHIM/cli.err")" "runs.log" "report: ... naming runs.log"
run_cli report --since 2026-11-01
assert_eq "$rc:$out" "1:" "report text: an unreadable runs.log -> exit 1, nothing on stdout"
chmod 644 "$QFF_LOG_DIR/runs.log"
run_cli report --since 2026-11-01 --json
assert_eq "$rc:$(rj '.totals.by_outcome.merged')" "0:1" "report: both logs readable again -> the run is paired"
# A log dir without the search bit: its logs can't be told from none. Fail closed.
chmod 000 "$QFF_LOG_DIR"
run_cli report --since 2026-11-01 --json
assert_eq "$rc:$out" "1:" "report: an unsearchable log dir -> exit 1, nothing on stdout (not a fresh machine)"
assert_eq "$(wc -l <"$SHIM/cli.err" | tr -d ' ')" "1" "report: ... one stderr line"
assert_contains "$(cat "$SHIM/cli.err")" "runs.log" "report: ... naming runs.log"
run_cli report --since 2026-11-01
assert_eq "$rc:$out" "1:" "report text: an unsearchable log dir -> exit 1, nothing on stdout"
chmod 755 "$QFF_LOG_DIR"
run_cli report --since 2026-11-01 --json
assert_eq "$rc:$(rj '.totals.by_outcome.merged')" "0:1" "report: the log dir searchable again -> the run is paired"
# A log with no start line, or no pass line, is no failure.
printf 'nothing here\n' >"$QFF_LOG_DIR/runs.log"
: >"$QFF_LOG_DIR/factory.log"
run_cli report --since 2026-11-01 --json
assert_eq "$rc:$(rj '.runs')" "0:[]" "report: logs without a start line -> exit 0, no rows"

rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"
clear_fixtures

# ─── section: quota check ───────────────────
# qff_quota_json / qff_quota_reason / qff_quota_knobs_reason against the
# ccpulse shim. There is no cli_reset here and the shim reads sleep > fail >
# out > json, so every case removes its own fixture right after.
echo
echo "quota check"

new_world
q() { qff_quota_json | jq -r ".$1"; }   # q <field> → that field of the verdict
# uq <desc> <why> → qff_quota_reason is rc 2 + "quota unavailable (<why>)".
uq() {
  r=$(qff_quota_reason); rc=$?
  assert_eq "$rc:$r" "2:quota unavailable ($2)" "quota: $1 -> unavailable (rc 2)"
}
utc() { date -u -r $(( $(date +%s) + $1 )) "+%FT%T${2-Z}"; }   # utc <offset s> [<suffix>]

# The line: 100 - max(HEADROOM, RESERVE_PER_DAY * minutes / 1440).
set_quota '.percent_7d = 10 | .minutes_to_reset_7d = 840'        # 14 h
assert_eq "$(q limit_pct)|$(q ok)|$(q reason)" "95|true|null" "quota: 14h left -> limit 95 (headroom floor), ok"
set_quota '.percent_7d = 10 | .minutes_to_reset_7d = 3240'       # 2 d 6 h
assert_eq "$(q limit_pct)" "82" "quota: 2d6h left -> limit 82"
set_quota '.percent_7d = 10 | .minutes_to_reset_7d = 9360'       # 6 d 12 h
assert_eq "$(q limit_pct)" "48" "quota: 6d12h left -> limit 48"
set_quota '.percent_7d = 10 | .minutes_to_reset_7d = 3240'
assert_eq "$(QFF_QUOTA_RESERVE_PER_DAY=10 QFF_QUOTA_HEADROOM=0 q limit_pct)" "78" \
  "quota: the knobs are read, the reserve is floored (10 x 2.25 d = 22.5 -> 22 -> limit 78)"
set_quota '.percent_7d = 82 | .minutes_to_reset_7d = 3240'
r=$(qff_quota_reason); rc=$?
assert_eq "$rc:$r" "1:quota 82% ≥ 82% (54h to reset)" "quota: used == limit -> skip (rc 1)"
set_quota '.percent_7d = 81 | .minutes_to_reset_7d = 3240'
r=$(qff_quota_reason); rc=$?
assert_eq "$rc:$r" "0:" "quota: one under the line -> ok, silent"
set_quota 'del(.percent_7d)'                                     # 0% is omitted by ccpulse
assert_eq "$(q used_pct)|$(q ok)" "0|true" "quota: percent_7d absent -> 0%, ok"
set_quota '.minutes_to_reset_7d = 0'
r=$(qff_quota_reason); rc=$?
assert_eq "$rc:$r" "1:quota data predates the weekly reset" "quota: reset passed -> skip"
set_quota ".quota_updated_at = \"$(ago 18000)\""                 # 5 h old
r=$(qff_quota_reason); rc=$?
assert_eq "$rc:$r" "1:quota data 5h old (max 4h)" "quota: older than max age -> skip"
set_quota ".quota_updated_at = \"$(ago 14000)\""                 # just under 4 h
assert_eq "$(q ok)" "true" "quota: under max age -> ok"

# The spec table's order: unavailable → reset passed → stale → over the line.
set_quota ".has_7d = false | .minutes_to_reset_7d = 0"
assert_eq "$(q reason)" "quota unavailable (no 7-day quota)" "quota: order: unavailable before reset passed"
set_quota ".minutes_to_reset_7d = 0 | .quota_updated_at = \"$(ago 18000)\""
assert_eq "$(q reason)" "quota data predates the weekly reset" "quota: order: reset passed before stale"
set_quota ".percent_7d = 99 | .quota_updated_at = \"$(ago 18000)\""
assert_eq "$(q reason)" "quota data 5h old (max 4h)" "quota: order: stale before over the line"

# The whole verdict.
stamp="$(utc 0 '.25Z')"
set_quota ".percent_7d = 60 | .minutes_to_reset_7d = 840 | .quota_source = \"cache_fresh\" | .quota_updated_at = \"$stamp\""
assert_eq "$(qff_quota_json | jq -c '[.ok, .unavailable, .used_pct, .limit_pct, .minutes_to_reset, .updated_at, .age_minutes, .source, .reason]')" \
  "[true,false,60,95,840,\"$stamp\",0,\"cache_fresh\",null]" "quota: the ok verdict, every field"
set_quota '.percent_7d = 96 | .minutes_to_reset_7d = 600'
assert_eq "$(qff_quota_json | jq -c '[.ok, .unavailable, .used_pct, .limit_pct, .minutes_to_reset]')" \
  "[false,false,96,95,600]" "quota: a skip verdict keeps its numbers"
KEYS='["age_minutes","limit_pct","minutes_to_reset","ok","reason","source","unavailable","updated_at","used_pct"]'
assert_eq "$(qff_quota_json | jq -c 'keys')" "$KEYS" "quota: object shape (skip)"
set_quota '.has_7d = false | .quota_source = "cache_stale"'
assert_eq "$(qff_quota_json | jq -c 'keys')" "$KEYS" "quota: object shape (unavailable, read from ccpulse)"
assert_eq "$(q source)|$(q used_pct)" "cache_stale|null" "quota: unavailable keeps the source it could read, numbers null"
# quota_source never decides the verdict: a stale cache (ccpulse through a 429
# streak) is judged by its age alone.
set_quota '.quota_source = "cache_stale"'
assert_eq "$(q ok)" "true" "quota: cache_stale with a fresh stamp -> ok (the source is not read for the verdict)"
set_quota ".quota_source = \"cache_stale\" | .quota_updated_at = \"$(ago 18000)\""
assert_eq "$(q reason)" "quota data 5h old (max 4h)" "quota: cache_stale older than the max age -> the stale skip, by age alone"
touch "$SHIM/ccpulse.fail"
out=$(qff_quota_json); rc=$?
assert_eq "$rc:$(jq -c 'keys' <<<"$out")" "0:$KEYS" "quota: object shape (ccpulse failed), qff_quota_json still rc 0"
assert_eq "$(jq -c '[.ok, .unavailable, .source]' <<<"$out")" "[false,true,null]" "quota: ... ok false, unavailable true"
rm -f "$SHIM/ccpulse.fail" "$SHIM/ccpulse.json"
reset_logs
qff_quota_json >/dev/null
assert_eq "$(logf ccpulse.log)" "status --json" "quota: ccpulse is asked exactly 'status --json', once"

# Unavailable: rc 2, "quota unavailable (<why>)".
touch "$SHIM/ccpulse.fail"; uq "ccpulse exits 1" "ccpulse failed: rc 1"; rm -f "$SHIM/ccpulse.fail"
printf 'garbage' >"$SHIM/ccpulse.out"; uq "garbage output" "ccpulse output is not one JSON object"
printf '{"has_7d":true}\n{"has_7d":true}\n' >"$SHIM/ccpulse.out"; uq "two JSON objects" "ccpulse output is not one JSON object"
printf '[1]' >"$SHIM/ccpulse.out"; uq "a JSON array" "ccpulse output is not one JSON object"
: >"$SHIM/ccpulse.out"; uq "no output" "ccpulse output is not one JSON object"
rm -f "$SHIM/ccpulse.out"
set_quota '.has_7d = false'; uq "has_7d false" "no 7-day quota"
set_quota 'del(.has_7d)'; uq "has_7d absent" "no 7-day quota"
set_quota 'del(.minutes_to_reset_7d)'; uq "minutes_to_reset_7d absent" "no minutes_to_reset_7d"
set_quota '.minutes_to_reset_7d = null'; uq "minutes_to_reset_7d null" "no minutes_to_reset_7d"
set_quota '.minutes_to_reset_7d = "840"'; uq "minutes_to_reset_7d a string" "no minutes_to_reset_7d"
set_quota '.percent_7d = "60"'; uq "percent_7d a string" "percent_7d not a number"
set_quota '.percent_7d = false'; uq "percent_7d false (not read as 0%)" "percent_7d not a number"
set_quota '.percent_7d = null'; uq "percent_7d explicit null (only an absent key is 0%)" "percent_7d not a number"
# jq's fromjson reads a `nan` literal as a number, and set_quota's jq can't
# write one: raw text through ccpulse.out. The stamp is fresh and the other
# field fine, so only the nan stands between this output and an ok verdict.
printf '{"has_7d":true,"percent_7d":nan,"minutes_to_reset_7d":600,"quota_updated_at":"%s"}\n' "$(utc 0)" >"$SHIM/ccpulse.out"
uq "percent_7d nan" "percent_7d not a number"
printf '{"has_7d":true,"percent_7d":10,"minutes_to_reset_7d":nan,"quota_updated_at":"%s"}\n' "$(utc 0)" >"$SHIM/ccpulse.out"
uq "minutes_to_reset_7d nan" "no minutes_to_reset_7d"
rm -f "$SHIM/ccpulse.out"
set_quota 'del(.quota_updated_at)'; uq "quota_updated_at absent" "no quota_updated_at"
set_quota '.quota_updated_at = "yesterday"'; uq "quota_updated_at garbage" "quota_updated_at unreadable"
set_quota '.quota_updated_at = 1733400000'; uq "quota_updated_at a number" "quota_updated_at unreadable"
set_quota '.quota_updated_at = "2026-13-45T10:00:00Z"'; uq "quota_updated_at an impossible date" "quota_updated_at unreadable"
# jq's `$` also matches before a final newline; the stamp must end at the Z.
set_quota ".quota_updated_at = \"$(utc 0)\\n\""; uq "quota_updated_at with a trailing newline" "quota_updated_at unreadable"
set_quota ".quota_updated_at = \"$(utc 3600)\""; uq "quota_updated_at an hour ahead" "quota_updated_at in the future"
rm -f "$SHIM/ccpulse.json"

# Stamp shapes ccpulse (Go) may write.
set_quota ".quota_updated_at = \"$(utc 0)\""
assert_eq "$(q ok)|$(q age_minutes)" "true|0" "quota: a stamp without fractional seconds -> read, age 0"
set_quota ".quota_updated_at = \"$(utc 120)\""
assert_eq "$(q ok)|$(q age_minutes)" "true|0" "quota: a stamp up to 300 s ahead (clock skew) -> ok, age 0"
set_quota ".quota_updated_at = \"$(utc $((3600 - 18000)) '.5+01:00')\""   # 5 h old, as +01:00 wall time
assert_eq "$(q reason)" "quota data 5h old (max 4h)" "quota: a +01:00 offset is applied (5 h old stays 5 h)"
set_quota ".quota_updated_at = \"$(utc 7200 '+02:00')\""                  # now, as +02:00 wall time
assert_eq "$(q ok)|$(q age_minutes)" "true|0" "quota: a +02:00 stamp of now is fresh, not in the future"
set_quota ".quota_updated_at = \"$(utc -18000 '-05:00')\""                # now, as -05:00 wall time
assert_eq "$(q ok)|$(q age_minutes)" "true|0" "quota: a -05:00 stamp of now is fresh, not 5 h old"
rm -f "$SHIM/ccpulse.json"

# A hung ccpulse (its SQLite cache can block). The shim ignores SIGALRM like
# Go does, so only a timeout that kills the process ends it.
echo 5 >"$SHIM/ccpulse.sleep"
t0=$(date +%s)
r=$(QFF_QUOTA_TIMEOUT=1 qff_quota_reason); rc=$?
el=$(( $(date +%s) - t0 ))
rm -f "$SHIM/ccpulse.sleep"
assert_eq "$rc:$r" "2:quota unavailable (ccpulse failed: rc 142)" "quota: ccpulse hangs (ignoring SIGALRM) -> timed out, unavailable"
assert_true "quota: ... in about QFF_QUOTA_TIMEOUT, not the 5 s hang (took ${el}s)" test "$el" -lt 4

# ... and a ccpulse that leaves a grandchild holding its stdout: the deadline
# kills the whole process group, or the caller's $(...) stays open until the
# grandchild's own sleep ends.
echo 5 >"$SHIM/ccpulse.fork"
t0=$(date +%s)
r=$(QFF_QUOTA_TIMEOUT=1 qff_quota_reason); rc=$?
el=$(( $(date +%s) - t0 ))
rm -f "$SHIM/ccpulse.fork"
assert_eq "$rc:$r" "2:quota unavailable (ccpulse failed: rc 142)" "quota: ccpulse leaves a grandchild holding stdout -> timed out, unavailable"
assert_true "quota: ... in about QFF_QUOTA_TIMEOUT, not the grandchild's 5 s (took ${el}s)" test "$el" -lt 4

# ccpulse not installed: a PATH of links to the tools the check needs, never a
# system directory (the real ccpulse is on the original PATH).
NOCC="$T/no-ccpulse-bin"
rm -rf "$NOCC"; mkdir -p "$NOCC"
for tool in jq perl date; do
  if p=$(PATH="$ORIG_PATH" command -v "$tool"); then ln -s "$p" "$NOCC/$tool"; fi
done
if PATH="$NOCC" command -v ccpulse >/dev/null 2>&1; then
  r="(a ccpulse is reachable without the shim; not run)"; rc=refused
else
  r=$(PATH="$NOCC"; qff_quota_reason); rc=$?
fi
assert_eq "$rc:$r" "2:quota unavailable (ccpulse not found)" "quota: ccpulse not on PATH -> unavailable (rc 2)"

# Knobs: checked before ccpulse is asked anything.
reset_logs
r=$(QFF_QUOTA_HEADROOM=101 qff_quota_reason); rc=$?
assert_eq "$rc:$r" "2:quota unavailable (bad QFF_QUOTA_HEADROOM (101))" "quota: a bad knob -> unavailable (rc 2)"
assert_eq "$(logf ccpulse.log)" "" "quota: ... and ccpulse is not called"
r=$(qff_quota_knobs_reason); rc=$?
assert_eq "$rc:$r" "0:" "knobs: defaults -> rc 0, silent"
r=$(QFF_QUOTA_RESERVE_PER_DAY=x qff_quota_knobs_reason); rc=$?
assert_eq "$rc:$r" "1:bad QFF_QUOTA_RESERVE_PER_DAY (x)" "knobs: a non-numeric RESERVE_PER_DAY -> rc 1 + reason"
r=$(QFF_QUOTA_MAX_AGE=0 qff_quota_knobs_reason); rc=$?
assert_eq "$rc:$r" "1:bad QFF_QUOTA_MAX_AGE (0)" "knobs: MAX_AGE 0 -> rc 1"
r=$(QFF_QUOTA_TIMEOUT=0 qff_quota_knobs_reason); rc=$?
assert_eq "$rc:$r" "1:bad QFF_QUOTA_TIMEOUT (0)" "knobs: TIMEOUT 0 (no timeout at all) -> rc 1"
r=$(QFF_QUOTA_HEADROOM=08 qff_quota_knobs_reason); rc=$?
assert_eq "$rc:$r" "1:bad QFF_QUOTA_HEADROOM (08)" "knobs: a leading zero -> rc 1"
r=$(QFF_QUOTA_HEADROOM=99999999999999999999 qff_quota_knobs_reason); rc=$?
assert_eq "$rc" "1" "knobs: a HEADROOM past any integer -> rc 1, no arithmetic overflow"
r=$(QFF_QUOTA_HEADROOM=100 QFF_QUOTA_RESERVE_PER_DAY=0 qff_quota_knobs_reason); rc=$?
assert_eq "$rc:$r" "0:" "knobs: HEADROOM 100 and RESERVE_PER_DAY 0 are valid"

rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"

# ─── section: qff_pr_comment_reason ─────────
echo
echo "qff_pr_comment_reason"

new_world
prc() { qff_pr_comment_reason martinciu/ccpulse 12; }
out=$(prc); rc=$?
assert_eq "$rc:$out" "0:" "pr comments: nothing on the PR -> clean (rc 0, silent)"
assert_order "pr comments: visibility first, then the conversation, the review comments and the reviews, each --paginate" \
  "repo view martinciu/ccpulse --json visibility --jq .visibility" \
  "api repos/martinciu/ccpulse/issues/12/comments --paginate" \
  "api repos/martinciu/ccpulse/pulls/12/comments --paginate" \
  "api repos/martinciu/ccpulse/pulls/12/reviews --paginate"

set_comments 12 martinciu "claude[bot]"
set_pr_thread review-comments 12 martinciu "claude[bot]"
set_pr_thread reviews 12 martinciu "claude[bot]"
out=$(prc); rc=$?
assert_eq "$rc:$out" "0:" "pr comments: owner + claude[bot] on all three endpoints -> clean"

clear_fixtures; set_comments 12 martinciu bob
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR comment by bob" "pr comments: a foreign conversation comment -> 'PR comment by bob'"
clear_fixtures; set_pr_thread review-comments 12 bob
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR review comment by bob" "pr comments: a foreign review comment -> 'PR review comment by bob'"
clear_fixtures
printf '%s' '[{"user":{"login":"bob"},"body":"","state":"APPROVED"}]' >"$SHIM/reviews-12.json"
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR review by bob" "pr comments: a foreign APPROVED review with an empty body -> 'PR review by bob' (the author counts, not the text)"

clear_fixtures; set_comments 12 mallory; set_pr_thread reviews 12 bob
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR comment by mallory" "pr comments: the conversation is checked before the reviews"
clear_fixtures; set_pr_thread review-comments 12 mallory; set_pr_thread reviews 12 bob
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR review comment by mallory" "pr comments: the review comments are checked before the reviews"

clear_fixtures
printf '%s' '[{"user":{"login":"martinciu"}}][{"user":{"login":"bob"}}]' >"$SHIM/reviews-12.json"
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR review by bob" "pr comments: a foreign review on a later page is found"

clear_fixtures
printf '%s' '[{"user":null}]' >"$SHIM/reviews-12.json"
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR review by unknown" "pr comments: a review with no user (deleted account) -> 'unknown', not trusted"
clear_fixtures
printf '%s' '[{"user":{"login":""}}]' >"$SHIM/review-comments-12.json"
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR review comment by unknown" "pr comments: an empty login -> 'unknown', not trusted"

clear_fixtures; touch "$SHIM/visibility.fail"
out=$(prc); rc=$?
assert_eq "$rc:$out" "0:" "pr comments: visibility unreadable + a clean thread -> clean (not knowing never refuses)"
set_pr_thread reviews 12 bob
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR review by bob" "pr comments: visibility unreadable -> the check still runs (never skipped)"

clear_fixtures; echo PRIVATE >"$SHIM/visibility"; set_pr_thread reviews 12 bob; reset_logs
out=$(prc); rc=$?
assert_eq "$rc:$out" "0:" "pr comments: a PRIVATE repo -> clean, whoever commented"
assert_not_contains "$(logf gh.log)" "issues/12/comments" "pr comments: ... and the conversation is not read"
assert_not_contains "$(logf gh.log)" "pulls/12/" "pr comments: ... nor the review comments or reviews"
clear_fixtures; echo INTERNAL >"$SHIM/visibility"; set_pr_thread reviews 12 bob
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR review by bob" "pr comments: an INTERNAL repo is checked like a public one"

clear_fixtures; touch "$SHIM/review-comments.fail"
out=$(prc 2>&1); rc=$?
assert_eq "$rc:$out" "1:PR comments unavailable" "pr comments: review comments unreadable -> 'PR comments unavailable'"
clear_fixtures; touch "$SHIM/reviews.fail"
out=$(prc 2>&1); rc=$?
assert_eq "$rc:$out" "1:PR comments unavailable" "pr comments: reviews unreadable -> 'PR comments unavailable'"
clear_fixtures; printf '%s' 'not json' >"$SHIM/comments-12.json"
out=$(prc); rc=$?
assert_eq "$rc:$out" "1:PR comments unavailable" "pr comments: conversation answer 'not json' -> 'PR comments unavailable'"
for bad in '' '{"message":"Not Found"}'; do
  clear_fixtures; printf '%s' "$bad" >"$SHIM/reviews-12.json"
  out=$(prc); rc=$?
  assert_eq "$rc:$out" "1:PR comments unavailable" "pr comments: reviews answer '${bad:-<empty>}' -> 'PR comments unavailable' (never read as no reviews)"
done

clear_fixtures; reset_logs
out=$(qff_pr_comment_reason martinciu 12); rc=$?
assert_eq "$rc:$out" "1:PR comments unavailable" "pr comments: repo without an owner -> 'PR comments unavailable'"
out=$(qff_pr_comment_reason martinciu/ccpulse 12x); rc=$?
assert_eq "$rc:$out" "1:PR comments unavailable" "pr comments: non-numeric PR number -> 'PR comments unavailable'"
assert_eq "$(logf gh.log)" "" "pr comments: ... and bad arguments reach no gh call"

clear_fixtures; set_pr_thread reviews 12 "claude[bot]"
out=$(QFF_TRUSTED_COMMENTERS="" prc); rc=$?
assert_eq "$rc:$out" "1:PR review by claude[bot]" "pr comments: QFF_TRUSTED_COMMENTERS set-but-empty distrusts claude[bot]"
clear_fixtures; set_pr_thread reviews 12 "helper[bot]"
out=$(QFF_TRUSTED_COMMENTERS="helper[bot]" prc); rc=$?
assert_eq "$rc:$out" "0:" "pr comments: QFF_TRUSTED_COMMENTERS names who is trusted"

# The contract is rc 0 = clean, so the safe call shape is `if ! r=$(…)`.
clear_fixtures; set_pr_thread reviews 12 bob
if ! r=$(prc); then v="blocked: $r"; else v="clean"; fi
assert_eq "$v" "blocked: PR review by bob" "pr comments: 'if ! r=\$(qff_pr_comment_reason …)' blocks a foreign reviewer"
out=$("$BASH" -c 'set -euo pipefail; source "$1"; if ! r=$(qff_pr_comment_reason martinciu/ccpulse 12); then echo "blocked: $r"; fi' _ "$LIB" 2>&1)
assert_eq "$out" "blocked: PR review by bob" "pr comments: ... and the same under the caller's set -euo pipefail"
clear_fixtures

# ─── section: locale (#477) ─────────────────
echo
echo "locale (#477)"

# A locale switch happens only at the top of a subshell-bodied function, which
# exits without switching back: under launchd's bare env, bash's restore of an
# unset LC_ALL in a forked child can SIGSEGV. Two facts make a function safe:
# its source line is `fn() (` (a subshell body, so nothing sits outside the
# subshell) and `declare -f` prints its first statement as `( LC_ALL=C;`.
# The loop also counts the library's functions so a path mismatch can't make
# the offender list vacuously empty.
locale_re='(LC_[A-Z_]+|LANG)='
locale_out=$(
  shopt -s extdebug
  off=() count=0
  for fn in $(compgen -A function); do
    read -r _ line file < <(declare -F "$fn")
    [ "$file" = "$LIB" ] || continue
    count=$((count+1))
    body=$(declare -f "$fn")
    [[ $body =~ $locale_re ]] || continue
    third=$(sed -n 3p <<<"$body"); third=${third#"${third%%[! ]*}"}
    [ "$(sed -n "${line}p" "$LIB")" = "$fn() (" ] && [ "$third" = "( LC_ALL=C;" ] || off+=("$fn")
  done
  echo "${off[*]}"
  echo "$count"
)
locale_offenders=$(sed -n 1p <<<"$locale_out")
locale_count=$(sed -n 2p <<<"$locale_out")
assert_true "locale: the structural check walked the library's functions ($locale_count)" test "${locale_count:-0}" -gt 0
assert_eq "$locale_offenders" "" "locale: no library function switches the locale outside a subshell body"
for fn in _qff_last_pass_json qff_report_json; do
  third=$(declare -f "$fn" | sed -n 3p); third=${third#"${third%%[! ]*}"}
  assert_eq "$third" "( LC_ALL=C;" "locale: $fn runs in its own subshell, LC_ALL=C first"
done

# The stress loop: status and report in a bare env (no LANG/LC_* at all, as
# under launchd), where bash's locale restore in a forked child can SIGSEGV.
# new_world replaced $SHIM (Ruling R1): the CLI shims and the sesh mapping of
# the CLI checkouts are set again.
new_world; write_cli_shims; set_sesh ccpulse "$CCO" gruppo "$GCO"; QFF_MERGEABLE_WAIT=0
cli_reset
echo MacBook >"$SHIM/hostname"   # not the Studio: status and report run anywhere
mkdir -p "$QFF_LOG_DIR"
printf '2026-11-20 10:00:00 start martinciu/ccpulse#1\n2026-11-20 11:00:00 start martinciu/ccpulse#2\n2026-11-20 12:00:00 start martinciu/gruppo#3\n' \
  >"$QFF_LOG_DIR/runs.log"
{
  printf '2026-11-20 10:10:00 pass: martinciu/ccpulse#1 outcome=merged rc=0 reason=merged PR #8\n'
  printf '2026-11-20 11:10:00 pass: martinciu/ccpulse#2 outcome=ready rc=0 reason=ready to merge\n'
  printf '2026-11-20 12:10:00 pass: martinciu/gruppo#3 outcome=needs-you rc=0 reason=bad \xff byte\n'
} >"$QFF_LOG_DIR/factory.log"
if [ -z "$STRESS_RUNS" ]; then
  echo "  SKIP  locale stress loop (set QFF_TEST_STRESS=<n> to run it)"
elif ! [[ $STRESS_RUNS =~ ^[0-9]+$ ]]; then
  assert_true "locale stress: QFF_TEST_STRESS must be a non-negative integer (got: '$STRESS_RUNS')" false
elif ((10#$STRESS_RUNS == 0)); then
  echo "  SKIP  locale stress loop (set QFF_TEST_STRESS=<n> to run it)"
else
  # A run is bad when it exits non-zero or prints anything but one JSON object.
  # report reads the logs above; status runs on a fresh machine (no state, no
  # logs), where it crashed on the base commit (14/200), while with these logs
  # it never did (0/260).
  bad_report=0 bad_status=0
  for ((i = 0; i < 10#$STRESS_RUNS; i++)); do
    run_cli_bare report --since 2026-11-01 --json
    { [ "$rc" = 0 ] && jq -se 'length == 1 and (.[0] | type) == "object"' <<<"$out" >/dev/null 2>&1; } || bad_report=$((bad_report+1))
  done
  rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"
  for ((i = 0; i < 10#$STRESS_RUNS; i++)); do
    run_cli_bare status --json
    { [ "$rc" = 0 ] && jq -se 'length == 1 and (.[0] | type) == "object"' <<<"$out" >/dev/null 2>&1; } || bad_status=$((bad_status+1))
  done
  assert_eq "$bad_report" "0" "locale stress: report --json, $STRESS_RUNS runs in a bare env, none failed"
  assert_eq "$bad_status" "0" "locale stress: status --json, $STRESS_RUNS runs in a bare env on a fresh machine, none failed"
fi

rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"

# ─── section: issue lock ────────────────────
echo
echo "issue lock"

new_world
LR=martinciu/ccpulse
lr() { qff_lock_reason $LR 547; }
lk() { qff_issue_lock $LR 547; }
ul() { qff_issue_unlock $LR 547; }
lstate() { cat "$SHIM/locked-547" 2>/dev/null; }
lrec() { qff_record_get $LR 547 locked 2>/dev/null; }
lworld() { clear_fixtures; reset_logs; rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"; }

# qff_lock_reason
out=$(lr); rc=$?
assert_eq "$rc:$out" "1:issue unlocked" "lock reason: an unlocked issue -> 'issue unlocked'"
assert_contains "$(logf gh.log)" "api repos/martinciu/ccpulse/issues/547 --jq .locked" "lock reason: reads .locked of the issue"
echo true >"$SHIM/locked-547"; out=$(lr); rc=$?
assert_eq "$rc:$out" "0:" "lock reason: a locked issue -> clean (rc 0, silent)"
for bad in null '' 'True' '<html>'; do
  printf '%s\n' "$bad" >"$SHIM/locked-547"; out=$(lr); rc=$?
  assert_eq "$rc:$out" "1:lock unavailable" "lock reason: the answer '$bad' -> 'lock unavailable' (never locked)"
done
lworld; touch "$SHIM/locked.fail"; out=$(lr); rc=$?
assert_eq "$rc:$out" "1:lock unavailable" "lock reason: the read fails -> 'lock unavailable'"
lworld
out=$(qff_lock_reason martinciu 547); rc=$?
assert_eq "$rc:$out" "1:lock unavailable" "lock reason: a bad repo -> 'lock unavailable'"
out=$(qff_lock_reason $LR 5x); rc=$?
assert_eq "$rc:$out" "1:lock unavailable" "lock reason: a bad number -> 'lock unavailable'"
assert_eq "$(logf gh.log)" "" "lock reason: bad arguments never reach gh"

# qff_issue_lock
lworld
# The record must say locked=1 by the time the lock call is made.
printf '#!/opt/homebrew/bin/bash\ncase " $* " in *" -X PUT "*) cp "%s" "%s" 2>/dev/null ;; esac\n' \
  "$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json" "$SHIM/rec-at-put.json" >"$SHIM/gh.hook"; chmod +x "$SHIM/gh.hook"
out=$(lk); rc=$?
assert_eq "$rc:$out" "0:" "lock: an unlocked issue -> locked (rc 0, silent)"
assert_eq "$(lstate)" "true" "lock: ... the issue is locked"
assert_eq "$(lrec)" "1" "lock: ... the record says locked=1"
assert_eq "$(jq -r .locked "$SHIM/rec-at-put.json" 2>/dev/null)" "1" "lock: the record is written before the lock call"
assert_eq "$(grep -c -- '--jq .locked' "$SHIM/gh.log")" "2" "lock: the state is read before the call and read back after it"
assert_contains "$(logf gh.log)" "api repos/martinciu/ccpulse/issues/547/lock -X PUT" "lock: PUT on the lock endpoint"
lworld; echo true >"$SHIM/locked-547"; out=$(lk); rc=$?
assert_eq "$rc:$out" "0:" "lock: an issue someone already locked -> rc 0"
assert_not_contains "$(logf gh.log)" "/lock" "lock: ... no lock call"
assert_eq "$(lrec)" "" "lock: ... and no locked=1 (the lock isn't the factory's)"
lworld; touch "$SHIM/locked.fail"; out=$(lk); rc=$?
assert_eq "$rc:$out" "1:lock unavailable" "lock: the state can't be read -> 'lock unavailable'"
assert_not_contains "$(logf gh.log)" "/lock" "lock: ... nothing is locked blind"
lworld; touch "$SHIM/lock.fail"; out=$(lk); rc=$?
assert_eq "$rc:$out" "1:lock failed" "lock: the lock call fails -> 'lock failed'"
assert_eq "$(lrec)" "1" "lock: ... locked=1 stays, so the unlock still runs"
lworld; touch "$SHIM/lock.noop"; out=$(lk); rc=$?
assert_eq "$rc:$out" "1:lock failed" "lock: the call succeeds but the issue still reads unlocked -> 'lock failed'"
lworld; mkdir -p "$QFF_STATE_DIR"; : >"$QFF_STATE_DIR/runs"   # a file where the records dir goes
out=$(lk 2>/dev/null); rc=$?
assert_eq "$rc:$out" "1:lock failed" "lock: the record can't be written -> 'lock failed'"
assert_not_contains "$(logf gh.log)" "/lock" "lock: ... and no lock nobody would remember"
lworld
out=$(qff_issue_lock martinciu 547); rc=$?
assert_eq "$rc:$out" "1:lock unavailable" "lock: a bad repo -> 'lock unavailable'"

# qff_issue_unlock
lworld; echo true >"$SHIM/locked-547"; out=$(ul); rc=$?
assert_eq "$rc:$out" "0:" "unlock: no run record -> nothing to do"
assert_eq "$(logf gh.log)" "" "unlock: ... gh is not called"
qff_record_write $LR 547 outcome=running; reset_logs; out=$(ul); rc=$?
assert_eq "$rc:$(logf gh.log)" "0:" "unlock: a record without locked=1 -> nothing to do (an owner's lock stays)"
assert_eq "$(lstate)" "true" "unlock: ... the issue stays locked"
qff_record_write $LR 547 locked=1; reset_logs; out=$(ul); rc=$?
assert_eq "$rc:$out" "0:" "unlock: locked=1 -> unlocked (rc 0, silent)"
assert_contains "$(logf gh.log)" "api repos/martinciu/ccpulse/issues/547/lock -X DELETE" "unlock: DELETE on the lock endpoint"
assert_eq "$(lstate):$(lrec)" "false:" "unlock: ... the issue is unlocked and locked is cleared in the record"
for f in unlock.fail unlock.noop locked.fail; do
  lworld; echo true >"$SHIM/locked-547"; qff_record_write $LR 547 outcome=running locked=1; touch "$SHIM/$f"
  out=$(ul); rc=$?
  assert_eq "$rc:$out:$(lrec)" "1::1" "unlock: $f -> rc 1, silent, locked=1 kept for a retry"
done
lworld; qff_record_write $LR 547 outcome=running locked=1; out=$(ul); rc=$?   # never actually locked
assert_eq "$rc:$(lstate):$(lrec)" "0:false:" "unlock: locked=1 on an issue that isn't locked -> a no-op unlock, cleared"
lworld; echo true >"$SHIM/locked-547"; mkdir -p "$QFF_STATE_DIR/runs"
printf 'garbage' >"$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json"   # a record that isn't JSON
out=$(ul); rc=$?
assert_eq "$rc:$out:$(logf gh.log)" "0::" "unlock: an unreadable run record -> nothing to do, gh is not called"
assert_eq "$(lstate)" "true" "unlock: ... an issue it can't show it locked stays locked"

# the record field
lworld
out=$(qff_record_write $LR 547 locked=2 2>&1); rc=$?
assert_eq "$rc:$out" "1:qff_record_write: bad locked: 2" "record: locked takes 1 or nothing"

# ─── section: qff_pr_lock_reason ────────────
echo
echo "qff_pr_lock_reason"

new_world
chk() { out=$(qff_pr_lock_reason martinciu/ccpulse 12); rc=$?; }
# pr_ans <created> <locked-json> <more-json> <nodes-json> [<jq-filter>] → a
# hand-made answer for PR 12 (what the shim prints as is), optionally reshaped
# by <jq-filter> afterwards.
pr_ans() {
  jq -nc --arg c "$1" --argjson l "$2" --argjson more "$3" --argjson n "$4" \
    '{data:{repository:{pullRequest:{createdAt:$c, locked:$l,
       timelineItems:{pageInfo:{hasNextPage:$more}, nodes:$n}}}}} | '"${5:-.}" >"$SHIM/pr-lock-12.json"
}
LK_AT='{"__typename":"LockedEvent","createdAt":"2026-12-08T10:00:03Z"}'
UL_AT='{"__typename":"UnlockedEvent","createdAt":"2026-12-08T10:00:30Z"}'

# the timing
pr_hist 12 100 LockedEvent 97; echo true >"$SHIM/locked-12"; chk
assert_eq "$rc:$out" "0:" "pr lock check: locked 3 s after creation -> clean"
assert_order "pr lock check: the visibility first, then the PR's history" \
  "repo view martinciu/ccpulse --json visibility --jq .visibility" \
  "api graphql -f owner=martinciu -f name=ccpulse -F number=12 -f query="
assert_eq "$(grep -c 'api graphql' "$SHIM/gh.log")" "1" "pr lock check: ... one graphql call, no more"
pr_hist 12 100 LockedEvent 90; chk
assert_eq "$rc:$out" "0:" "pr lock check: a gap of exactly 10 s is in time"
pr_hist 12 100 LockedEvent 89; chk
assert_eq "$rc:$out" "1:PR locked late (11 s)" "pr lock check: 11 s is late"
pr_hist 12 100 LockedEvent 40; chk
assert_eq "$rc:$out" "1:PR locked late (60 s)" "pr lock check: the reason names the gap in seconds"
pr_hist 12 100 LockedEvent 97 LockedEvent 50; chk
assert_eq "$rc:$out" "0:" "pr lock check: a second lock event changes nothing"
pr_hist 12 100 LockedEvent 50 LockedEvent 97; chk
assert_eq "$rc:$out" "0:" "pr lock check: ... whatever order the events come in, the earliest counts"
pr_hist 12 100; echo false >"$SHIM/locked-12"; chk
assert_eq "$rc:$out" "1:PR unlocked" "pr lock check: never locked"
pr_hist 12 100 LockedEvent 40 UnlockedEvent 30; chk
assert_eq "$rc:$out" "1:PR lock lifted" "pr lock check: late, lifted and unlocked at once -> lifted"
pr_hist 12 100 LockedEvent 97 UnlockedEvent 30; chk
assert_eq "$rc:$out" "1:PR lock lifted" "pr lock check: in time, then lifted and unlocked -> lifted"
pr_hist 12 100 LockedEvent 97 UnlockedEvent 30 LockedEvent 20; echo true >"$SHIM/locked-12"; chk
assert_eq "$rc:$out" "1:PR lock lifted" "pr lock check: locked again after an unlock is still lifted"
pr_hist 12 100 LockedEvent 40 UnlockedEvent 30 LockedEvent 20; chk
assert_eq "$rc:$out" "1:PR lock lifted" "pr lock check: late, lifted, locked again -> lifted before late"
pr_hist 12 100; echo true >"$SHIM/locked-12"; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: locked with no lock event"
pr_hist 12 100 LockedEvent 97; echo false >"$SHIM/locked-12"; chk
assert_eq "$rc:$out" "1:PR unlocked" "pr lock check: a lock event but not locked now -> unlocked"

# the knob
pr_hist 12 100 LockedEvent 50; echo true >"$SHIM/locked-12"
out=$(QFF_PR_LOCK_MAX_GAP=60 qff_pr_lock_reason martinciu/ccpulse 12); rc=$?
assert_eq "$rc:$out" "0:" "pr lock check: QFF_PR_LOCK_MAX_GAP=60 allows a 50 s gap"
out=$(QFF_PR_LOCK_MAX_GAP=49 qff_pr_lock_reason martinciu/ccpulse 12); rc=$?
assert_eq "$rc:$out" "1:PR locked late (50 s)" "pr lock check: ... and 49 does not"
pr_hist 12 100 LockedEvent 100
out=$(QFF_PR_LOCK_MAX_GAP=0 qff_pr_lock_reason martinciu/ccpulse 12); rc=$?
assert_eq "$rc:$out" "0:" "pr lock check: QFF_PR_LOCK_MAX_GAP=0 allows a lock in the same second"
pr_hist 12 100 LockedEvent 99
out=$(QFF_PR_LOCK_MAX_GAP=0 qff_pr_lock_reason martinciu/ccpulse 12); rc=$?
assert_eq "$rc:$out" "1:PR locked late (1 s)" "pr lock check: ... and not one second later"
reset_logs
for bad in abc '' 010 -1 1.5 ' 5' 1234567890; do
  out=$(QFF_PR_LOCK_MAX_GAP=$bad qff_pr_lock_reason martinciu/ccpulse 12); rc=$?
  assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: QFF_PR_LOCK_MAX_GAP='${bad:-<empty>}' -> 'PR lock unavailable'"
done
assert_not_contains "$(logf gh.log)" "graphql" "pr lock check: ... and a bad knob never reaches the graphql read"

# an answer that can't be trusted is never a clean one
pr_hist 12 100 LockedEvent 97; echo true >"$SHIM/locked-12"; touch "$SHIM/pr-lock.fail"; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: the call fails -> 'PR lock unavailable'"
clear_fixtures
pr_ans 2026-12-08T10:00:00Z true false "[$LK_AT]"; chk
assert_eq "$rc:$out" "0:" "pr lock check: a hand-made in-time answer is clean (the fixtures below are one change away from it)"
pr_ans 2026-12-08T10:00:00Z true false "[$LK_AT]" '.errors = [{message: "boom"}]'; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: errors in the answer -> 'PR lock unavailable' (even with data beside them)"
: >"$SHIM/pr-lock-12.json"; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: an empty answer -> 'PR lock unavailable'"
printf '%s' 'not json' >"$SHIM/pr-lock-12.json"; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: an answer that is not JSON -> 'PR lock unavailable'"
printf '%s' '[]' >"$SHIM/pr-lock-12.json"; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: an answer that is not an object -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z true false "[$LK_AT]" '.data.repository.pullRequest = null'; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: pullRequest null -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z true false "[$LK_AT]" '.data.repository = null'; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: repository null -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z true true "[$LK_AT]"; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: hasNextPage true -> 'PR lock unavailable' (a history cut off is not read)"
pr_ans 2026-12-08T10:00:00Z false true "[$LK_AT, $UL_AT]"; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: ... even when the page shown already says lifted"
pr_ans 2026-12-08T10:00:00Z true false "[$LK_AT]" 'del(.data.repository.pullRequest.timelineItems.pageInfo)'; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: no pageInfo -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z null false "[$LK_AT]"; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: locked null -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z true false "[$LK_AT]" '.data.repository.pullRequest.createdAt = null'; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: no creation time -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z true false "[$LK_AT]" '.data.repository.pullRequest.createdAt = "yesterday"'; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: a creation time that isn't one -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z true false '[{"__typename":"LockedEvent","createdAt":null}]'; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: a lock event with no time -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z true false '[{"__typename":"ClosedEvent","createdAt":"2026-12-08T10:00:03Z"}]'; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: an event that is neither a lock nor an unlock -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z true false '[{}]'; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: an empty event node -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z true false '{}'; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: nodes that aren't a list -> 'PR lock unavailable'"
pr_ans 2026-12-08T10:00:00Z true false "[$LK_AT]" '.errors = null'; chk
assert_eq "$rc:$out" "0:" "pr lock check: errors null is no error"

# arguments
clear_fixtures; reset_logs
out=$(qff_pr_lock_reason x 12); rc=$?
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: a repo that isn't owner/name -> 'PR lock unavailable'"
out=$(qff_pr_lock_reason martinciu/ccpulse 12a); rc=$?
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock check: a PR number that isn't one -> 'PR lock unavailable'"
assert_eq "$(logf gh.log)" "" "pr lock check: ... and bad arguments reach no gh call"
for args in "" "martinciu/ccpulse" "martinciu/ccpulse 0" "martinciu/ccpulse 012" "../ccpulse 12" "martinciu/ccpulse 1234567890"; do
  # shellcheck disable=SC2086
  out=$(qff_pr_lock_reason $args); rc=$?
  assert_eq "$rc:$out:$(logf gh.log)" "1:PR lock unavailable:" "pr lock check: arguments '$args' -> 'PR lock unavailable', no gh call"
done

# the visibility
pr_hist 12 100; echo false >"$SHIM/locked-12"; echo PRIVATE >"$SHIM/visibility"; reset_logs; chk
assert_eq "$rc:$out" "0:" "pr lock check: a PRIVATE repo -> clean, locked or not"
assert_not_contains "$(logf gh.log)" "graphql" "pr lock check: ... and the history is not read"
for v in PUBLIC INTERNAL private ''; do
  echo "$v" >"$SHIM/visibility"; chk
  assert_eq "$rc:$out" "1:PR unlocked" "pr lock check: visibility '${v:-<empty>}' is checked like a public repo"
done
rm -f "$SHIM/visibility"; touch "$SHIM/visibility.fail"; chk
assert_eq "$rc:$out" "1:PR unlocked" "pr lock check: visibility unreadable -> the check still runs (never skipped)"
clear_fixtures

# what the shim writes, which later tasks' tests lean on: a lock call leaves a
# lock event, an unlock call an unlock event, a no-op neither
reset_logs
gh api repos/martinciu/ccpulse/issues/12/lock -X PUT >/dev/null; chk
assert_eq "$rc:$out" "0:" "pr lock fixtures: a PUT on the lock endpoint leaves a locked PR with a lock event just now -> clean"
assert_eq "$(sed 's/ .*//' "$SHIM/lock-events-12")" "LockedEvent" "pr lock fixtures: ... one LockedEvent line"
gh api repos/martinciu/ccpulse/issues/12/lock -X DELETE >/dev/null; chk
assert_eq "$rc:$out" "1:PR lock lifted" "pr lock fixtures: a DELETE adds an unlock event -> lifted"
assert_eq "$(sed 's/ .*//' "$SHIM/lock-events-12" | tr '\n' ' ')" "LockedEvent UnlockedEvent " "pr lock fixtures: ... in order"
clear_fixtures; touch "$SHIM/lock.noop" "$SHIM/unlock.noop"
gh api repos/martinciu/ccpulse/issues/12/lock -X PUT >/dev/null
gh api repos/martinciu/ccpulse/issues/12/lock -X DELETE >/dev/null
assert_eq "$(ls "$SHIM"/lock-events-* "$SHIM"/locked-* 2>/dev/null)" "" "pr lock fixtures: lock.noop / unlock.noop leave no event and no state"
clear_fixtures; touch "$SHIM/lock.fail"
gh api repos/martinciu/ccpulse/issues/12/lock -X PUT >/dev/null 2>&1
assert_eq "$(ls "$SHIM"/lock-events-* "$SHIM"/locked-* 2>/dev/null)" "" "pr lock fixtures: a failing PUT leaves no event"
clear_fixtures
printf '%s' '{"createdAt":"2026-12-08T10:00:00Z"}' >"$SHIM/pr-view-12.json"
printf 'LockedEvent 2026-12-08T10:00:07Z\n' >"$SHIM/lock-events-12"; echo true >"$SHIM/locked-12"; chk
assert_eq "$rc:$out" "0:" "pr lock fixtures: without pr-created the creation time is the createdAt of pr-view-<pr>.json (7 s gap -> clean)"
printf 'LockedEvent 2026-12-08T10:00:11Z\n' >"$SHIM/lock-events-12"; chk
assert_eq "$rc:$out" "1:PR locked late (11 s)" "pr lock fixtures: ... (11 s gap -> late)"
echo 2026-12-08T10:00:03Z >"$SHIM/pr-created-12"; chk
assert_eq "$rc:$out" "0:" "pr lock fixtures: ... pr-created-<pr> wins over pr-view-<pr>.json (8 s from its time, 11 s from the view's -> clean)"
clear_fixtures; printf '%s' '{"state":"OPEN"}' >"$SHIM/pr-view-12.json"
printf 'LockedEvent %s\n' "$(date -u +%FT%TZ)" >"$SHIM/lock-events-12"; echo true >"$SHIM/locked-12"; chk
assert_eq "$rc:$out" "0:" "pr lock fixtures: ... a pr-view-<pr>.json without createdAt falls back to now"
clear_fixtures; echo true >"$SHIM/locked-13"; printf 'LockedEvent 2026-12-08T10:00:03Z\n' >"$SHIM/lock-events-13"
out=$(qff_pr_lock_reason martinciu/ccpulse 12); rc=$?
assert_eq "$rc:$out" "1:PR unlocked" "pr lock fixtures: the files are per PR (13 is locked, 12 is not)"
clear_fixtures; touch "$SHIM/graphql.fail"; echo true >"$SHIM/locked-12"; printf 'LockedEvent %s\n' "$(date -u +%FT%TZ)" >"$SHIM/lock-events-12"; chk
assert_eq "$rc:$out" "0:" "pr lock fixtures: graphql.fail does not touch the PR lock read"
rm -f "$SHIM/graphql.fail"; printf '%s' 'garbage' >"$SHIM/graphql.json"; chk
assert_eq "$rc:$out" "0:" "pr lock fixtures: ... nor does graphql.json (a pr-lock call is the shim's own branch)"
out=$(qff_edit_reason martinciu/ccpulse 547); rc=$?
assert_eq "$rc:$out" "1:edit check failed" "pr lock fixtures: ... while the edit check still reads graphql.json"
# what the shim can't answer faithfully it refuses, as any call it doesn't
# know (exit 99, never a made-up answer): a PR lock query that came without its
# number, and a lock-events line that is not "<LockedEvent|UnlockedEvent> <time>"
# (left out, it would be a lock or an unlock the history silently lacks)
clear_fixtures
out=$(gh api graphql -f owner=martinciu -f name=ccpulse -f query="$_QFF_PR_LOCK_QUERY" 2>&1); rc=$?
assert_eq "$rc:$out" "99:gh shim: a pullRequest( query needs number=<pr>, got ''" \
  "pr lock fixtures: a PR lock query without number=<pr> -> exit 99, no default answer"
out=$(gh api graphql -f owner=martinciu -f name=ccpulse -F number=12x -f query="$_QFF_PR_LOCK_QUERY" 2>&1); rc=$?
assert_eq "$rc:$out" "99:gh shim: a pullRequest( query needs number=<pr>, got '12x'" \
  "pr lock fixtures: ... nor with a number that is none"
for line in 'LockedEvent' 'Locked 2026-12-08T10:00:03Z' 'LockedEvent 2026-12-08T10:00:03Z junk' ''; do
  printf 'LockedEvent 2026-12-08T10:00:01Z\n%s\n' "$line" >"$SHIM/lock-events-12"
  out=$(gh api graphql -f owner=martinciu -f name=ccpulse -F number=12 -f query="$_QFF_PR_LOCK_QUERY" 2>&1); rc=$?
  assert_eq "$rc:$out" "99:gh shim: a line of lock-events-12 is not '<LockedEvent|UnlockedEvent> <time>'" \
    "pr lock fixtures: a lock-events line '$line' -> exit 99, not an event left out"
done
echo true >"$SHIM/locked-12"; chk
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock fixtures: ... which the lock check reads as unavailable, never as clean"
clear_fixtures

# the call shapes
pr_hist 12 100 LockedEvent 97; echo true >"$SHIM/locked-12"
if ! r=$(qff_pr_lock_reason martinciu/ccpulse 12); then v="blocked: $r"; else v="clean"; fi
assert_eq "$v" "clean" "pr lock check: 'if ! r=\$(qff_pr_lock_reason …)' passes an in-time PR"
pr_hist 12 100 LockedEvent 40
if ! r=$(qff_pr_lock_reason martinciu/ccpulse 12); then v="blocked: $r"; else v="clean"; fi
assert_eq "$v" "blocked: PR locked late (60 s)" "pr lock check: ... and blocks a late one"
out=$("$BASH" -c 'set -euo pipefail; source "$1"; if ! r=$(qff_pr_lock_reason martinciu/ccpulse 12); then echo "blocked: $r"; fi' _ "$LIB" 2>&1)
assert_eq "$out" "blocked: PR locked late (60 s)" "pr lock check: ... the same under the caller's set -euo pipefail"
touch "$SHIM/pr-lock.fail"
out=$("$BASH" -c 'set -euo pipefail; source "$1"; if ! r=$(qff_pr_lock_reason martinciu/ccpulse 12); then echo "blocked: $r"; fi' _ "$LIB" 2>&1)
assert_eq "$out" "blocked: PR lock unavailable" "pr lock check: ... and a failing call under set -euo pipefail"
clear_fixtures

# qff_pr_knobs_reason
out=$(qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "0:" "pr knobs: the defaults are valid"
out=$(QFF_PR_LOCK_MAX_GAP=010 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "1:bad QFF_PR_LOCK_MAX_GAP (010)" "pr knobs: a leading zero in LOCK_MAX_GAP -> rc 1"
out=$(QFF_PR_LOCK_MAX_GAP=0 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "0:" "pr knobs: LOCK_MAX_GAP 0 is valid"
out=$(QFF_PR_LOCK_MAX_GAP= qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "1:bad QFF_PR_LOCK_MAX_GAP ()" "pr knobs: an empty LOCK_MAX_GAP -> rc 1"
out=$(QFF_PR_WATCH_TICK=0 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "1:bad QFF_PR_WATCH_TICK (0)" "pr knobs: a TICK of 0 -> rc 1"
out=$(QFF_PR_WATCH_TICK=0.0 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "1:bad QFF_PR_WATCH_TICK (0.0)" "pr knobs: ... and 0.0"
out=$(QFF_PR_WATCH_TICK=0.2 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "0:" "pr knobs: a fractional TICK is valid"
out=$(QFF_PR_WATCH_TICK=3 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "0:" "pr knobs: a whole TICK is valid"
for bad in .5 2. -1 1e3 abc ''; do
  out=$(QFF_PR_WATCH_TICK=$bad qff_pr_knobs_reason); rc=$?
  assert_eq "$rc:$out" "1:bad QFF_PR_WATCH_TICK ($bad)" "pr knobs: a TICK of '${bad:-<empty>}' -> rc 1"
done
out=$(QFF_PR_WATCH_PUSHED=0 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "1:bad QFF_PR_WATCH_PUSHED (0)" "pr knobs: a PUSHED of 0 -> rc 1"
out=$(QFF_PR_WATCH_PUSHED=1 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "0:" "pr knobs: a PUSHED of 1 is valid"
out=$(QFF_PR_WATCH_PUSHED=1000000 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "1:bad QFF_PR_WATCH_PUSHED (1000000)" "pr knobs: a PUSHED of seven digits -> rc 1"
out=$(QFF_PR_WATCH_SLOW=0 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "1:bad QFF_PR_WATCH_SLOW (0)" "pr knobs: a SLOW of 0 -> rc 1"
out=$(QFF_PR_WATCH_SLOW=0x10 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "1:bad QFF_PR_WATCH_SLOW (0x10)" "pr knobs: a SLOW that isn't decimal -> rc 1"
out=$(QFF_PR_WATCH_SLOW=999999 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "0:" "pr knobs: a SLOW of six digits is valid"
out=$(QFF_PR_WATCH_TICK=0 QFF_PR_WATCH_SLOW=0 qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "1:bad QFF_PR_WATCH_TICK (0)" "pr knobs: the first bad one is named (LOCK_MAX_GAP, TICK, PUSHED, SLOW)"
out=$(QFF_PR_WATCH_SLOW=$'5\n6' qff_pr_knobs_reason); rc=$?
assert_eq "$rc:$out" "1:bad QFF_PR_WATCH_SLOW (5 6)" "pr knobs: a newline in a value never reaches the reason"
out=$("$BASH" -c 'set -euo pipefail; source "$1"; QFF_PR_WATCH_PUSHED=x; if ! r=$(qff_pr_knobs_reason); then echo "blocked: $r"; fi' _ "$LIB" 2>&1)
assert_eq "$out" "blocked: bad QFF_PR_WATCH_PUSHED (x)" "pr knobs: 'if ! r=\$(qff_pr_knobs_reason)' blocks a bad knob under set -euo pipefail"

# qff_pr_comment_reason keeps asking _qff_pr_private (the section above covers it)
clear_fixtures; echo PRIVATE >"$SHIM/visibility"; set_pr_thread reviews 12 bob
out=$(qff_pr_comment_reason martinciu/ccpulse 12); rc=$?
assert_eq "$rc:$out" "0:" "pr lock: qff_pr_comment_reason still skips a PRIVATE repo"
clear_fixtures; echo private >"$SHIM/visibility"; set_pr_thread reviews 12 bob
out=$(qff_pr_comment_reason martinciu/ccpulse 12); rc=$?
assert_eq "$rc:$out" "1:PR review by bob" "pr lock: ... and only an exact PRIVATE does"
clear_fixtures
rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"

# ─── section: qff_pr_lock / qff_pr_unlock ───
echo
echo "qff_pr_lock / qff_pr_unlock"

new_world
LR=martinciu/ccpulse
plk() { qff_pr_lock $LR 547 12; }
pul() { qff_pr_unlock $LR 547; }
prec() { qff_record_get $LR 547 "$1" 2>/dev/null; }
pworld() { clear_fixtures; reset_logs; rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"; }

# qff_pr_lock
pworld
# The record must say pr_locked=12 by the time the lock call is made.
printf '#!/opt/homebrew/bin/bash\ncase " $* " in *" -X PUT "*) cp "%s" "%s" 2>/dev/null ;; esac\n' \
  "$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json" "$SHIM/rec-at-put.json" >"$SHIM/gh.hook"; chmod +x "$SHIM/gh.hook"
out=$(plk); rc=$?
assert_eq "$rc:$out|$(cat "$SHIM/locked-12")|$(prec pr_locked)" "0:|true|12" "pr lock: an unlocked PR is locked and recorded"
assert_eq "$(jq -r .pr_locked "$SHIM/rec-at-put.json" 2>/dev/null)" "12" "pr lock: the record is written before the lock call"
assert_eq "$(grep -c -- 'issues/12 --jq .locked' "$SHIM/gh.log")" "2" "pr lock: the state of the PR is read before the call and read back after it"
assert_contains "$(logf gh.log)" "api repos/martinciu/ccpulse/issues/12/lock -X PUT" "pr lock: PUT on the PR's lock endpoint"
assert_eq "$(ls "$SHIM"/locked-* 2>/dev/null | sed 's|.*/||')" "locked-12" "pr lock: the issue's own lock state is never touched"
assert_eq "$(prec locked)" "" "pr lock: ... nor the record's locked field"
pworld; echo true >"$SHIM/locked-12"; out=$(plk); rc=$?
assert_eq "$rc:$out|$(prec pr_locked)" "0:|" "pr lock: a PR found locked is left alone and not marked"
assert_not_contains "$(logf gh.log)" "/lock" "pr lock: ... no lock call"
assert_eq "$(ls -A "$QFF_STATE_DIR/runs" 2>/dev/null)" "" "pr lock: ... and no record is made for it"
pworld; touch "$SHIM/locked.fail"; out=$(plk); rc=$?
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock: an unreadable state locks nothing"
assert_not_contains "$(logf gh.log)" "/lock" "pr lock: ... nothing is locked blind"
assert_eq "$(prec pr_locked)" "" "pr lock: ... and nothing is marked"
pworld; printf 'garbage\n' >"$SHIM/locked-12"; out=$(plk); rc=$?
assert_eq "$rc:$out" "1:PR lock unavailable" "pr lock: a state that is neither true nor false locks nothing"
pworld; touch "$SHIM/lock.fail"; out=$(plk); rc=$?
assert_eq "$rc:$out|$(prec pr_locked)" "1:PR lock failed|12" "pr lock: a failed call keeps the mark"
pworld; touch "$SHIM/lock.noop"; out=$(plk); rc=$?
assert_eq "$rc:$out" "1:PR lock failed" "pr lock: a call that changes nothing (lock.noop)"
assert_eq "$(prec pr_locked)" "12" "pr lock: ... keeps the mark too"
pworld; mkdir -p "$QFF_STATE_DIR"; : >"$QFF_STATE_DIR/runs"   # a file where the records dir goes
out=$(plk 2>/dev/null); rc=$?
assert_eq "$rc:$out" "1:PR lock failed" "pr lock: a record that can't be written"
assert_not_contains "$(logf gh.log)" "/lock" "pr lock: ... and no lock nobody would remember"
for args in "martinciu 547 12" "martinciu/ccpulse 5x 12" "martinciu/ccpulse '' 12" "martinciu/ccpulse 547 1x" "martinciu/ccpulse 547 ''" "../x/y 547 12"; do
  pworld
  out=$(eval "qff_pr_lock $args" 2>&1); rc=$?
  assert_eq "$rc:$out:$(logf gh.log)" "1:PR lock unavailable:" "pr lock: arguments '$args' -> 'PR lock unavailable', no gh call"
done
pworld
out=$(qff_pr_lock $LR 547 $'12\n13' 2>&1); rc=$?
assert_eq "$rc:$out:$(logf gh.log)" "1:PR lock unavailable:" "pr lock: a PR number with a newline is refused, no gh call"
pworld; qff_record_write $LR 547 locked=1 outcome=running; out=$(plk); rc=$?
assert_eq "$rc:$(prec locked):$(prec outcome):$(prec pr_locked)" "0:1:running:12" "pr lock: the marks of the issue and of the run are kept"

# qff_pr_unlock
pworld; echo true >"$SHIM/locked-12"; out=$(pul); rc=$?
assert_eq "$rc:$out|$(logf gh.log)" "0:|" "pr unlock: no run record -> nothing to do, gh is not called"
qff_record_write $LR 547 outcome=running; reset_logs; out=$(pul); rc=$?
assert_eq "$rc|$(logf gh.log)" "0|" "pr unlock: nothing marked -> gh is not called"
assert_eq "$(cat "$SHIM/locked-12")" "true" "pr unlock: ... a PR the owner locked stays locked"
qff_record_write $LR 547 pr_locked= ; reset_logs; out=$(pul); rc=$?
assert_eq "$rc|$(logf gh.log)" "0|" "pr unlock: an empty mark -> gh is not called"
qff_record_write $LR 547 pr_locked=12; reset_logs; out=$(pul); rc=$?
assert_eq "$rc|$(cat "$SHIM/locked-12")|$(prec pr_locked)" "0|false|" "pr unlock: the factory's lock comes off and the mark is cleared"
assert_eq "$out" "" "pr unlock: ... silently"
assert_contains "$(logf gh.log)" "api repos/martinciu/ccpulse/issues/12/lock -X DELETE" "pr unlock: DELETE on the PR's lock endpoint"
assert_eq "$(grep -c -- 'issues/12 --jq .locked' "$SHIM/gh.log")" "1" "pr unlock: the state is read back after the call"
pworld; echo true >"$SHIM/locked-12"; qff_record_write $LR 547 pr_locked=12; touch "$SHIM/unlock.fail"; out=$(pul); rc=$?
assert_eq "$rc|$(prec pr_locked)" "1|12" "pr unlock: a failed call keeps the mark"
for f in unlock.fail unlock.noop locked.fail; do
  pworld; echo true >"$SHIM/locked-12"; qff_record_write $LR 547 outcome=running pr_locked=12; touch "$SHIM/$f"
  out=$(pul); rc=$?
  assert_eq "$rc:$out|$(prec pr_locked)" "1:|12" "pr unlock: $f -> rc 1, silent, the mark stays for a retry"
done
pworld; qff_record_write $LR 547 pr_locked=12; out=$(pul); rc=$?   # never actually locked
assert_eq "$rc|$(cat "$SHIM/locked-12")|$(prec pr_locked)" "0|false|" "pr unlock: a mark on a PR that isn't locked -> a no-op unlock, cleared"
pworld; echo true >"$SHIM/locked-12"; echo true >"$SHIM/locked-13"; qff_record_write $LR 547 pr=13 pr_locked=12; out=$(pul); rc=$?
assert_contains "$(logf gh.log)" "issues/12/lock -X DELETE" "pr unlock: targets pr_locked (12), not pr (13)"
assert_not_contains "$(logf gh.log)" "issues/13" "pr unlock: ... pr (13) is not even read"
assert_eq "$rc|$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-13")|$(prec pr)" "0|false|true|13" "pr unlock: ... 13 stays locked, 12 comes off"
for bad in '12a' '12/../../x' '-1' '1 2'; do
  pworld; echo true >"$SHIM/locked-12"; mkdir -p "$QFF_STATE_DIR/runs"
  jq -nc --arg v "$bad" '{repo:"martinciu/ccpulse", n:"547", pr_locked:$v}' >"$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json"
  out=$(pul); rc=$?
  assert_eq "$rc:$out|$(logf gh.log)" "0:|" "pr unlock: a mark that is not a number ('$bad') -> nothing to do, gh is not called"
done
pworld; echo true >"$SHIM/locked-12"; mkdir -p "$QFF_STATE_DIR/runs"
printf 'garbage' >"$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json"   # a record that isn't JSON
out=$(pul); rc=$?
assert_eq "$rc:$out|$(logf gh.log)" "0:|" "pr unlock: an unreadable run record -> nothing to do, gh is not called"
assert_eq "$(cat "$SHIM/locked-12")" "true" "pr unlock: ... a PR it can't show it locked stays locked"
out=$(qff_pr_unlock martinciu 547); rc=$?
assert_eq "$rc:$out|$(logf gh.log)" "0:|" "pr unlock: a bad repo -> nothing to do, gh is not called"
pworld; echo true >"$SHIM/locked-12"; qff_record_write $LR 547 pr_locked=12
# the unlock call leaves a record nobody can update: the lock is off, the failure to clear is logged
printf '#!/opt/homebrew/bin/bash\ncase " $* " in *" -X DELETE "*) printf garbage >"%s" ;; esac\n' \
  "$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json" >"$SHIM/gh.hook"; chmod +x "$SHIM/gh.hook"
out=$(pul); rc=$?
assert_eq "$rc:$out|$(cat "$SHIM/locked-12")" "0:|false" "pr unlock: the lock comes off even when the mark can't be cleared"
assert_contains "$(flog)" "PR unlock martinciu/ccpulse#547: record update failed" "pr unlock: ... and the failure to clear is logged"

# the PR's mark and the issue's mark are independent
pworld; echo true >"$SHIM/locked-547"; echo true >"$SHIM/locked-12"; qff_record_write $LR 547 locked=1 pr_locked=12
out=$(pul); rc=$?
assert_eq "$rc|$(cat "$SHIM/locked-547")|$(prec locked)|$(cat "$SHIM/locked-12")|$(prec pr_locked)" "0|true|1|false|" \
  "pr unlock: the issue stays locked and marked"
echo true >"$SHIM/locked-12"; qff_record_write $LR 547 pr_locked=12; reset_logs
out=$(qff_issue_unlock $LR 547); rc=$?
assert_eq "$rc|$(cat "$SHIM/locked-547")|$(prec locked)|$(cat "$SHIM/locked-12")|$(prec pr_locked)" "0|false||true|12" \
  "pr unlock: qff_issue_unlock in turn leaves the PR locked and marked"

# the record fields
pworld
out=$(qff_record_write $LR 547 pr_locked=12a 2>&1); rc=$?
assert_eq "$rc:$out" "1:qff_record_write: bad pr_locked: 12a" "record: pr_locked takes a number or nothing"
assert_eq "$(ls -A "$QFF_STATE_DIR/runs" 2>/dev/null)" "" "record: ... and a refused pr_locked writes nothing"
for bad in -1 ' 12' $'12\n' 1.5 0x1; do
  shown=${bad//$'\n'/\\n}
  qff_record_write $LR 547 pr_locked="$bad" 2>/dev/null; rc=$?
  assert_eq "$rc:$(ls -A "$QFF_STATE_DIR/runs" 2>/dev/null)" "1:" "record: pr_locked '$shown' is refused"
done
qff_record_write $LR 547 pr_locked=12; rc=$?
assert_eq "$rc:$(prec pr_locked)" "0:12" "record: pr_locked=12 round-trips"
qff_record_write $LR 547 pr_locked=; rc=$?
assert_eq "$rc:$(prec pr_locked)|$(jq -r '.pr_locked | type' "$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json")" "0:|string" "record: pr_locked= clears it (an empty string)"
qff_record_write $LR 547 pr_finding="PR review by bob"; rc=$?
assert_eq "$rc:$(prec pr_finding)" "0:PR review by bob" "record: pr_finding round-trips"
qff_record_write $LR 547 pr_finding="PR review by żółw (a=b)"
assert_eq "$(prec pr_finding)" "PR review by żółw (a=b)" "record: ... text with accents and an equals sign is kept as is"
qff_record_write $LR 547 pr_finding=$'PR review\nby bob\tand\x01\rmore\x7f'
assert_eq "$(prec pr_finding)" "PR review by bob and  more " "record: pr_finding control characters are stored as spaces, one each"
assert_eq "$(jq -r '.pr_finding | test("[[:cntrl:]]")' "$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json")" "false" "record: ... none is left in the stored value"
qff_record_write $LR 547 worktree=$'a\nb'
assert_eq "$(prec worktree)" $'a\nb' "record: only pr_finding is cleaned, other fields keep what they are given"
# the same bytes in every locale: the daemon runs under launchd with none, a caller may force C
cat >"$T/pr-finding-locale.sh" <<'CHILD'
source "$1"
QFF_STATE_DIR=$2
qff_record_write martinciu/ccpulse 547 pr_finding=$'PR żółw a\nb \xc2\x85 c\x01' || echo write-failed
qff_record_get martinciu/ccpulse 547 pr_finding
CHILD
for loc in "" "LC_ALL=C" "LANG=en_US.UTF-8"; do
  rm -rf "${T:?}/pr-finding-state"
  out=$(env -i HOME=/nohome PATH="$SHIM:$ORIG_PATH" ${loc:+"$loc"} "$BASH" "$T/pr-finding-locale.sh" "$LIB" "$T/pr-finding-state" 2>&1)
  assert_eq "$out" "PR żółw a b   c " "record: pr_finding is cleaned the same way in a bare env / ${loc:-<no locale>} (a C1 character too)"
done
rm -rf "${T:?}/pr-finding-state"
assert_eq "$(jq -r '[.[] | type] | unique | join(",")' "$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json")" "string" "record: the new fields are JSON strings like the rest"

# strict mode: the caller's set -euo pipefail, and `if ! out=$(…)`
pworld
cat >"$T/pr-lock-strict.sh" <<'CHILD'
set -euo pipefail
source "$1"
if ! r=$(qff_pr_lock martinciu/ccpulse 547 12); then echo "lock=blocked:$r"; else echo "lock=clean"; fi
if qff_pr_unlock martinciu/ccpulse 547; then echo "unlock=ok"; else echo "unlock=rc1"; fi
CHILD
out=$(PATH="$SHIM:$ORIG_PATH" "$BASH" "$T/pr-lock-strict.sh" "$LIB" 2>&1)
assert_eq "$out" $'lock=clean\nunlock=ok' "pr lock: a lock and an unlock under set -euo pipefail"
assert_eq "$(cat "$SHIM/locked-12")" "false" "pr lock: ... the PR is unlocked at the end"
pworld; touch "$SHIM/lock.fail"
out=$(PATH="$SHIM:$ORIG_PATH" "$BASH" "$T/pr-lock-strict.sh" "$LIB" 2>&1)
assert_eq "$out" $'lock=blocked:PR lock failed\nunlock=ok' "pr lock: a failure reads as a reason under 'if ! r=\$(…)' (the failed lock is then unlocked, a no-op)"
pworld; echo true >"$SHIM/locked-12"; qff_record_write $LR 547 pr_locked=12; touch "$SHIM/unlock.noop"
out=$(PATH="$SHIM:$ORIG_PATH" "$BASH" "$T/pr-lock-strict.sh" "$LIB" 2>&1)
assert_eq "$out" $'lock=clean\nunlock=rc1' "pr unlock: rc 1 when the PR still reads locked, and the script survives it"
pworld

# ─── section: the PR watcher ────────────────
echo
echo "qff_pr_find / qff_pr_watch_round / qff_pr_watch"

new_world
LR=martinciu/ccpulse
WREC="$QFF_STATE_DIR/runs/martinciu__ccpulse__547.json"
wrec() { qff_record_get $LR 547 "$1" 2>/dev/null; }   # the run record's field
# wworld → no fixture, no log, no state (a runs dir a test made read-only included)
wworld() {
  clear_fixtures; reset_logs
  rm -f "${SHIM:?}"/put.* "${SHIM:?}/rec-at-read.json"
  chmod -R u+w "$QFF_STATE_DIR" 2>/dev/null
  rm -rf "${QFF_STATE_DIR:?}" "${QFF_LOG_DIR:?}"
}
# lookup_add <jq-filter> → a second entry in the lookup: the first one, reshaped
lookup_add() {
  jq -c ". + [.[0] | $1]" "$SHIM/pr-lookup.json" >"$SHIM/pr-lookup.tmp" && mv "$SHIM/pr-lookup.tmp" "$SHIM/pr-lookup.json"
}

# qff_pr_find
fnd() { out=$(qff_pr_find "$@" 2>&1); rc=$?; }
LOOKUP="api repos/martinciu/ccpulse/pulls?head=martinciu:547&state=open&per_page=100"
wworld; fnd $LR 547
assert_eq "$rc:$out" "0:" "pr find: no PR yet"
set_pr_lookup 12; reset_logs; fnd $LR 547
assert_eq "$rc:$out" "0:12" "pr find: the claim's open PR"
assert_contains "$(logf gh.log)" "$LOOKUP" "pr find: one lookup by head"
assert_eq "$(logf gh.log)" "$LOOKUP" "pr find: ... and no other call"
lookup_add '.number = 13'; fnd $LR 547
assert_eq "$rc:$out" "1:" "pr find: two PRs with this head -> can't tell"
wworld; set_pr_lookup 12; lookup_add '.number = 13 | .head.ref = "548"'; fnd $LR 547
assert_eq "$rc:$out" "0:12" "pr find: of two answers only the one with the claim's head counts"
wworld; set_pr_lookup 12; touch "$SHIM/pr-lookup.fail"; fnd $LR 547
assert_eq "$rc:$out" "1:" "pr find: a failed lookup is not 'no PR'"
while IFS='|' read -r filter what <&3; do
  wworld; set_pr_lookup 12 "$filter"; fnd $LR 547
  assert_eq "$rc:$out" "0:" "pr find: $what -> not the claim's PR, and not an error"
done 3<<'CASES'
.head.ref = "548"|another head (548)
.head.ref = "547-fix"|a head that only starts like the branch (547-fix)
.head.repo.full_name = "mallory/ccpulse"|a fork's head (mallory/ccpulse)
.head.repo = null|a head repo that is gone (head.repo null)
.head.repo.full_name = null|a head repo without a name
.head = null|no head at all
.user.login = "mallory"|another author (mallory)
.user = null|an author that is gone (user null)
.user.login = null|an author without a login
.state = "closed"|a closed PR
.state = null|a PR without a state
CASES
wworld; printf '[null]' >"$SHIM/pr-lookup.json"; fnd $LR 547
assert_eq "$rc:$out" "0:" "pr find: a null entry is no PR, and not an error"
for ans in '{}' '' 'null' '"x"' '[1]' '[] []' 'garbage'; do
  wworld; printf '%s' "$ans" >"$SHIM/pr-lookup.json"; fnd $LR 547
  assert_eq "$rc:$out" "1:" "pr find: an answer that is not one array of PRs ('$ans') -> rc 1"
done
for num in '"12"' null 0 -3 1.5 '{}'; do
  wworld; set_pr_lookup 12 ".number = $num"; fnd $LR 547
  assert_eq "$rc:$out" "1:" "pr find: a match whose number is $num -> rc 1"
done
wworld; set_pr_lookup 12; fnd Martinciu/CCPulse 547
assert_eq "$rc:$out" "0:12" "pr find: the head repo is compared without regard to case (Martinciu/CCPulse)"
assert_contains "$(logf gh.log)" "api repos/Martinciu/CCPulse/pulls?head=Martinciu:547&state=open&per_page=100" \
  "pr find: ... and the lookup carries the slug as given"
wworld; set_pr_lookup 12 '.head.ref = "547-fix/x"'; fnd $LR 547-fix/x
assert_eq "$rc:$out" "0:12" "pr find: a branch with a slash (547-fix/x)"
assert_contains "$(logf gh.log)" "pulls?head=martinciu:547-fix/x&state=open&per_page=100" "pr find: ... goes into the lookup as it is"
wworld; set_pr_lookup 12; QFF_OWNER=someone fnd $LR 547
assert_eq "$rc:$out" "0:" "pr find: the author must be QFF_OWNER"
assert_eq "$(logf gh.log)" "$LOOKUP" "pr find: ... while head= names the repo's owner, not QFF_OWNER"
while IFS='|' read -r what args <&3; do
  wworld; set_pr_lookup 12
  out=$(eval "qff_pr_find $args" 2>&1); rc=$?
  assert_eq "$rc:$out:$(logf gh.log)" "1::" "pr find: $what -> rc 1, no gh call"
done 3<<'CASES'
a repo that is no slug|x 547
no branch|martinciu/ccpulse ''
no branch argument|martinciu/ccpulse
a repo with dots for a name|../x/y 547
a branch with an ampersand|martinciu/ccpulse 'a&b'
a branch with a space|martinciu/ccpulse 'a b'
a branch with two dots|martinciu/ccpulse 547..x
a branch with a question mark|martinciu/ccpulse '547?x'
a branch with a hash|martinciu/ccpulse '547#x'
a branch with a percent sign|martinciu/ccpulse '547%2Fx'
a branch with a colon|martinciu/ccpulse 'a:b'
a branch with a newline|martinciu/ccpulse $'547\n548'
CASES

# qff_pr_watch_round
rnd() { out=$(qff_pr_watch_round $LR 547 "${1-547}" 2>&1); rc=$?; }
rworld() { wworld; qff_record_write $LR 547 outcome=running branch=547; }   # a claim's record, no PR yet
puts() { local c; c=$(grep -c -- ' -X PUT' "$SHIM/gh.log" 2>/dev/null); echo "${c:-0}"; }
wlog() { cut -d' ' -f3- "$QFF_LOG_DIR/factory.log" 2>/dev/null; }   # the factory log without its timestamps

rworld; rnd
assert_eq "$rc|$(wrec pr)|$(wrec pr_locked)" "1||" "round: no PR -> not yet, nothing recorded"
assert_eq "$(wlog)" "PR watch martinciu/ccpulse#547: no PR yet" "round: ... the cause is logged"
assert_eq "$out" "" "round: ... and nothing is printed"
rworld; set_pr_lookup 12; rnd
assert_eq "$rc|$(cat "$SHIM/locked-12")|$(wrec pr)|$(wrec pr_locked)|$(wrec pr_finding)" "0|true|12|12|" "round: the PR is locked, read and recorded"
assert_order "round: lookup, then lock, then the thread" "pulls?head=" "issues/12/lock -X PUT" "pulls/12/reviews"
assert_eq "$out|$(flog)" "|" "round: ... silently, with nothing to log"
assert_eq "$(wrec outcome)|$(wrec branch)" "running|547" "round: ... and the record's other fields are kept"
rworld; set_pr_lookup 12
printf '#!/opt/homebrew/bin/bash\ncase " $* " in *"/pulls/12/reviews "*) cp "%s" "%s" ;; esac\n' \
  "$WREC" "$SHIM/rec-at-read.json" >"$SHIM/gh.hook"; chmod +x "$SHIM/gh.hook"
rnd
assert_eq "$(jq -r '"\(.pr_locked)|\(.pr // "")"' "$SHIM/rec-at-read.json" 2>/dev/null)" "12|" \
  "round: the record's pr is written last (while the thread is read it says pr_locked only)"
rworld; set_pr_lookup 12; set_pr_thread reviews 12 bob; rnd
assert_eq "$rc|$(wrec pr_finding)" "0|PR review by bob" "round: an untrusted author seen under the lock is recorded"
assert_eq "$(wrec pr)|$(wrec pr_locked)|$(cat "$SHIM/locked-12")" "12|12|true" "round: ... and the PR is locked and recorded all the same"
rworld; set_pr_lookup 12; touch "$SHIM/reviews.fail"; rnd
assert_eq "$rc|$(wrec pr_finding)" "0|PR comments unavailable" "round: an unreadable thread is a finding"
rworld; set_pr_lookup 12; echo true >"$SHIM/locked-12"; rnd
assert_eq "$rc|$(wrec pr)|$(wrec pr_locked)" "0|12|" "round: a PR found locked is read and recorded, not marked"
assert_eq "$(puts)" "0" "round: ... no lock call"
assert_contains "$(logf gh.log)" "pulls/12/reviews" "round: ... its thread is read all the same"
rworld; set_pr_lookup 12; touch "$SHIM/lock.fail"; rnd
assert_eq "$rc|$(wrec pr)" "1|" "round: a failed lock is not done"
assert_eq "$(wrec pr_locked)|$(wrec pr_finding)" "12|" "round: ... the mark stays for the unlock"
assert_not_contains "$(logf gh.log)" "/comments" "round: ... and the thread is not read without the lock"
assert_eq "$out|$(wlog)" "|PR watch martinciu/ccpulse#547: PR #12 not locked" "round: ... logged, nothing printed"
rm -f "$SHIM/lock.fail"; rnd
assert_eq "$rc|$(wrec pr)|$(cat "$SHIM/locked-12")" "0|12|true" "round: ... and the next round finishes it"
reset_logs; rnd
assert_eq "$rc|$(logf gh.log)" "0|" "round: a recorded PR -> nothing to do, gh is not called"
rworld; set_pr_lookup 12; touch "$SHIM/locked.fail"; rnd
assert_eq "$rc|$(wrec pr)|$(wrec pr_locked)|$(puts)" "1|||0" "round: a lock state that can't be read -> not yet, nothing locked blind"
rworld; set_pr_lookup 12; touch "$SHIM/pr-lookup.fail"; rnd
assert_eq "$rc|$(wrec pr)|$(wrec pr_locked)" "1||" "round: a failed lookup -> not yet"
assert_eq "$out|$(wlog)" "|PR watch martinciu/ccpulse#547: PR lookup failed" "round: ... logged as a failure, not as 'no PR'"
assert_not_contains "$(logf gh.log)" "/issues/" "round: ... and nothing is locked"
rworld; set_pr_lookup 12; lookup_add '.number = 13'; rnd
assert_eq "$rc|$(wrec pr)|$(wrec pr_locked)" "1||" "round: two open PRs with the claim's head -> not yet"
assert_not_contains "$(logf gh.log)" "/issues/" "round: ... neither is locked"

# what a loop killed mid-round leaves behind (the pass kills it when the run returns)
rworld; set_pr_lookup 12; qff_record_write $LR 547 pr_locked=12; echo true >"$SHIM/locked-12"; rnd
assert_eq "$rc|$(puts)|$(wrec pr_locked)|$(wrec pr)" "0|0|12|12" \
  "round: a half-done round (marked and locked, pr not recorded) is finished: no second PUT, the mark stays"
assert_not_contains "$(logf gh.log)" "-X DELETE" "round: ... and a mark that names the PR found unlocks nothing"
rworld; set_pr_lookup 12; qff_record_write $LR 547 pr_locked=12; rnd
assert_eq "$rc|$(puts)|$(cat "$SHIM/locked-12")|$(wrec pr_locked)|$(wrec pr)" "0|1|true|12|12" \
  "round: marked, but the lock call never landed -> locked now"
rworld; set_pr_lookup 12; qff_record_write $LR 547 pr_locked=12 pr_finding="PR review by bob"; echo true >"$SHIM/locked-12"; rnd
assert_eq "$rc|$(wrec pr_finding)|$(wrec pr)" "0|PR review by bob|12" \
  "round: a finding recorded before the kill is kept though the thread reads clean now"
rworld; set_pr_lookup 12; qff_record_write $LR 547 pr_finding="PR review by bob"; touch "$SHIM/comments.fail"; rnd
assert_eq "$rc|$(wrec pr_finding)|$(wrec pr)" "0|PR review by bob|12" "round: ... nor is it replaced by a later, vaguer one"

# a mark is never moved off a PR the factory locked
rworld; set_pr_lookup 12; qff_record_write $LR 547 pr_locked=11; echo true >"$SHIM/locked-11"; rnd
assert_eq "$rc|$(cat "$SHIM/locked-11")|$(cat "$SHIM/locked-12")|$(wrec pr_locked)|$(wrec pr)" "0|false|true|12|12" \
  "round: the mark names another PR (11) -> that one is unlocked, then 12 is locked and marked"
assert_order "round: ... in that order" "pulls?head=" "issues/11/lock -X DELETE" "issues/12/lock -X PUT"
for f in unlock.fail unlock.noop; do
  rworld; set_pr_lookup 12; qff_record_write $LR 547 pr_locked=11; echo true >"$SHIM/locked-11"; touch "$SHIM/$f"; rnd
  assert_eq "$rc|$(wrec pr_locked)|$(wrec pr)|$(cat "$SHIM/locked-11")" "1|11||true" \
    "round: 11 can't be unlocked ($f) -> not yet, the mark still names 11"
  assert_not_contains "$(logf gh.log)" "issues/12" "round: ... and 12 is not touched: no PUT, not even a read ($f)"
  assert_eq "$out|$(wlog)" "|PR watch martinciu/ccpulse#547: PR #11 not unlocked, PR #12 left unlocked" "round: ... logged ($f)"
done
rworld; set_pr_lookup 12; jq -c '.pr_locked = "1x"' "$WREC" >"$WREC.tmp" && mv "$WREC.tmp" "$WREC"; rnd
assert_eq "$rc|$(wrec pr_locked)|$(wrec pr)" "0|12|12" "round: a mark that is not a number is no mark"
assert_not_contains "$(logf gh.log)" "-X DELETE" "round: ... nothing is unlocked for it"

# the record itself
wworld; set_pr_lookup 12; rnd
assert_eq "$rc|$(logf gh.log)|$(ls -A "$QFF_STATE_DIR/runs" 2>/dev/null)" "1||" \
  "round: no run record -> not yet: gh is not called and no record is made"
assert_eq "$out|$(wlog)" "|PR watch martinciu/ccpulse#547: no readable run record" "round: ... logged"
wworld; set_pr_lookup 12; mkdir -p "$QFF_STATE_DIR/runs"; printf garbage >"$WREC"; rnd
assert_eq "$rc|$(logf gh.log)" "1|" "round: an unreadable run record -> not yet, gh is not called"
assert_eq "$out|$(wlog)" "|PR watch martinciu/ccpulse#547: no readable run record" "round: ... logged, once"
# the record can't be written from the moment the thread is read
ro_hook() {
  printf '#!/opt/homebrew/bin/bash\ncase " $* " in *"/pulls/12/reviews "*) chmod a-w "%s" ;; esac\n' \
    "$QFF_STATE_DIR/runs" >"$SHIM/gh.hook"; chmod +x "$SHIM/gh.hook"
}
rworld; set_pr_lookup 12; set_pr_thread reviews 12 bob; ro_hook; rnd
assert_eq "$rc|$(wrec pr)|$(wrec pr_finding)" "1||" "round: a finding that can't be recorded -> not done, and pr is not written over it"
assert_eq "$out|$(wlog)" "|PR watch martinciu/ccpulse#547: PR #12 finding not recorded" "round: ... logged"
chmod u+w "$QFF_STATE_DIR/runs"; rm -f "$SHIM/gh.hook"; rnd
assert_eq "$rc|$(wrec pr)|$(wrec pr_finding)|$(puts)" "0|12|PR review by bob|1" \
  "round: ... the next round records both, without a second PUT"
rworld; set_pr_lookup 12; ro_hook; rnd
assert_eq "$rc|$(wrec pr)|$(wrec pr_locked)" "1||12" "round: a pr that can't be recorded -> not done"
assert_eq "$out|$(wlog)" "|PR watch martinciu/ccpulse#547: PR #12 not recorded" "round: ... logged"
chmod u+w "$QFF_STATE_DIR/runs"; rm -f "$SHIM/gh.hook"; rnd
assert_eq "$rc|$(wrec pr)|$(puts)" "0|12|1" "round: ... the next round records it, without a second PUT"
while IFS='|' read -r what args <&3; do
  rworld; set_pr_lookup 12
  out=$(eval "qff_pr_watch_round $args" 2>&1); rc=$?
  assert_eq "$rc:$out:$(logf gh.log)" "1::" "round: $what -> rc 1, silent, no gh call"
done 3<<'CASES'
a repo that is no slug|x 547 547
an issue that is no number|martinciu/ccpulse 5x 547
no branch|martinciu/ccpulse 547 ''
a branch with an ampersand|martinciu/ccpulse 547 'a&b'
a repo with dots for a name|../x/y 547 547
no arguments|
CASES

# qff_pr_watch
WT=$(mk_repo "$T/watch" martinciu/ccpulse)
"$REAL_GIT_BIN" -C "$WT" -c user.name=t -c user.email=t@t commit -q --allow-empty -m second
REF=refs/remotes/origin/547
READ="git -C $WT show-ref --verify --hash $REF"   # the loop's look at the branch, as calls.log shows it
# The fixtures use the real git, so calls.log holds the library's git calls only.
wgit() { "$REAL_GIT_BIN" -C "$WT" "$@"; }
# wfresh → a claim's record, no ref for the branch, a 0.1 s tick under the
# default intervals, and a 20 s timeout as a backstop: a loop that should have
# ended fails its test instead of running for two hours.
wfresh() {
  rworld
  wgit update-ref -d "$REF" 2>/dev/null
  wgit update-ref -d "$REF-fix/x" 2>/dev/null
  QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_PUSHED=5 QFF_PR_WATCH_SLOW=30 QFF_TIMEOUT=20
}
# wait_until <seconds> <command …> → rc 0 as soon as the command succeeds, rc 1
# once <seconds> of polling (20 a second) are over. Under load a poll takes
# longer, so the bound only ever stretches.
wait_until() {
  local i n=$(($1 * 20)); shift
  for ((i = 0; i < n; i++)); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 0.05
  done
  "$@" >/dev/null 2>&1
}
gone() { ! kill -0 "$1" 2>/dev/null; }
locked12() { [ "$(cat "$SHIM/locked-12" 2>/dev/null)" = true ]; }
# looked [n] → the loop has logged n looks at the ref (default: one). based → it
# has taken its baseline: its first look has returned. The git shim logs a look
# before git reads the ref, so one logged look proves nothing about the read;
# the loop runs one command at a time, so a second logged look does. A test that
# pushes during the watch waits for `based` first: a ref moved before the first
# read would be the baseline itself, and the push would not be seen as one.
looked() {
  local c; c=$(grep -c -F -- "show-ref --verify --hash" "$SHIM/calls.log" 2>/dev/null)
  [ "${c:-0}" -ge "${1:-1}" ]
}
based() { looked 2; }
lookups() { local c; c=$(grep -c -- 'pulls?head=' "$SHIM/gh.log" 2>/dev/null); echo "${c:-0}"; }
lookups_ge() { [ "$(lookups)" -ge "$1" ]; }
logged() { grep -q -F -- "$1" "$QFF_LOG_DIR/factory.log" 2>/dev/null; }
# watch_bg <args …> → the loop in the background, its pid in WP. It runs in a
# process group of its own (job control, for the launch only), with $WBIN first
# in its PATH when that is set. wkill ends the loop and whatever it had running
# (a sleep, a git or gh call), whatever the test's outcome, and waits until
# none of it is left (wgone): nothing of one test's loop outlives the test or
# writes into the next one's logs. wkill_loop kills the loop's shell alone, so
# what it had running lives on: the pass signals the loop's whole group
# (watch_stop), and a call that signal comes too late for still lands like
# this. watch_fg runs the loop to its end: out, rc and took (whole seconds).
# The fork sits in a group whose stderr is closed: under job control bash's
# forked child may report "child setpgid … Operation not permitted" there (the
# CLI's watch_start closes it too; the loop's own output is thrown away by
# qff_pr_watch either way).
watch_bg() { set -m; { ( PATH="${WBIN:+$WBIN:}$PATH"; qff_pr_watch "$@" ) & } 2>/dev/null; WP=$!; set +m; }
wgone() { ! pgrep -g "$WP" >/dev/null 2>&1; }
wkill_loop() { { kill "$WP"; wait "$WP"; } 2>/dev/null; }
wkill() {
  { kill -- -"$WP"; kill "$WP"; wait "$WP"; } 2>/dev/null   # the group, and the loop by its pid all the same
  wait_until 5 wgone || kill -KILL -- -"$WP" 2>/dev/null
}
watch_fg() { local t0=$SECONDS; out=$(qff_pr_watch "$@" 2>&1); rc=$?; took=$((SECONDS - t0)); }

wfresh; set_pr_lookup 12; QFF_PR_WATCH_SLOW=1
sleep 0 & DEAD=$!; wait "$DEAD"   # reaped: a zombie would still answer kill -0
watch_fg $LR 547 547 "$WT" "$DEAD"
assert_eq "$rc:$out|$((took <= 2))" "0:|1" "watch: a pass that has exited -> returns within 2 s, rc 0, nothing printed"
assert_eq "$(logf gh.log)" "" "watch: ... gh is not called"
wfresh; set_pr_lookup 12; QFF_PR_WATCH_SLOW=600
sleep 30 & PASSPID=$!
watch_bg $LR 547 547 "$WT" "$PASSPID"
assert_true "watch: beside a live pass the loop keeps looking" wait_until 5 looked
{ kill "$PASSPID"; wait "$PASSPID"; } 2>/dev/null
assert_true "watch: the pass dies mid-run -> the loop ends on its own within 2 s" wait_until 2 gone "$WP"
wkill
assert_eq "$(logf gh.log)" "" "watch: ... without a call to GitHub"

# Each iteration sleeps first. Shown by order, not by the clock: for this one
# loop `sleep` is a shim that logs to calls.log, as git and gh do. The test
# shell keeps the real one, so its own polls stay out of the log.
wfresh; set_pr_lookup 12; QFF_PR_WATCH_SLOW=600
mkdir -p "$T/sleep-shim"
printf '#!/opt/homebrew/bin/bash\necho "sleep $*" >>"%s"\nexec "%s" "$@"\n' "$SHIM/calls.log" "$(type -P sleep)" >"$T/sleep-shim/sleep"
chmod +x "$T/sleep-shim/sleep"
WBIN="$T/sleep-shim" watch_bg $LR 547 547 "$WT" $$
assert_true "watch: the loop takes look after look at the ref" wait_until 15 looked 2
wkill
assert_eq "$(head -n 4 "$SHIM/calls.log" 2>/dev/null)" "sleep 0.1
$READ
sleep 0.1
$READ" "watch: each iteration sleeps first: one sleep of QFF_PR_WATCH_TICK, then one look at the ref, and nothing before the first sleep"
assert_true "watch: ... and a loop that is killed leaves nothing running" wgone

wfresh; set_pr_lookup 12; QFF_PR_WATCH_SLOW=1
watch_fg $LR 547 547 "$WT" $$
assert_eq "$rc:$out|$(cat "$SHIM/locked-12" 2>/dev/null)|$(wrec pr)|$(wrec pr_locked)" "0:|true|12|12" \
  "watch: not pushed (no ref) -> a lookup every QFF_PR_WATCH_SLOW s finds, locks and records the PR"
assert_eq "$((took <= 4))|$(flog)" "1|" "watch: ... within 4 s, and nothing is logged"
assert_eq "$(grep '^git ' "$SHIM/calls.log" | sort -u)" "$READ" "watch: one local read of the remote-tracking ref per look, nothing else from git"

wfresh; set_pr_lookup 12; QFF_PR_WATCH_SLOW=600
watch_bg $LR 547 547 "$WT" $$
wait_until 15 based; sleep 1
assert_eq "$(logf gh.log)" "" "watch: just pushed: with no ref, after 1 s GitHub has not been asked"
wgit update-ref "$REF" HEAD
assert_true "watch: ... the ref appears -> the PR is locked within 3 s" wait_until 3 locked12
assert_true "watch: ... and the loop ends once the round is done" wait_until 3 gone "$WP"
wkill
assert_eq "$(wrec pr)|$(wrec pr_locked)" "12|12" "watch: ... the PR is recorded and marked"

wfresh; set_pr_lookup 12; wgit update-ref "$REF" HEAD; QFF_PR_WATCH_PUSHED=1 QFF_PR_WATCH_SLOW=600
watch_fg $LR 547 547 "$WT" $$
assert_eq "$rc:$out|$((took <= 4))|$(cat "$SHIM/locked-12" 2>/dev/null)" "0:|1|true" \
  "watch: pushed (the ref there from the start) -> a lookup every QFF_PR_WATCH_PUSHED s: returns within 4 s, locked"

wfresh; set_pr_lookup 12; wgit update-ref "$REF" HEAD~1; QFF_PR_WATCH_PUSHED=600 QFF_PR_WATCH_SLOW=600
watch_bg $LR 547 547 "$WT" $$
wait_until 15 based; sleep 1
assert_eq "$(logf gh.log)" "" "watch: pushed is not just pushed: a ref from before the watch -> after 1 s GitHub has not been asked"
wgit update-ref "$REF" HEAD
assert_true "watch: ... the ref moves to another commit -> the PR is locked within 3 s" wait_until 3 locked12
assert_true "watch: ... and the loop ends" wait_until 3 gone "$WP"
wkill

# The just-pushed tier ends: its 120 s (_QFF_PR_WATCH_FRESH) are 1 s here.
wfresh; QFF_PR_WATCH_PUSHED=600 QFF_PR_WATCH_SLOW=600; _QFF_PR_WATCH_FRESH=1
watch_bg $LR 547 547 "$WT" $$
wait_until 15 based
wgit update-ref "$REF" HEAD
assert_true "watch: just pushed and no PR yet -> GitHub is asked at every tick (PUSHED and SLOW are 600 s here)" wait_until 3 lookups_ge 2
settled=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
  n=$(lookups); sleep 0.5
  if [ "$n" = "$(lookups)" ]; then settled=1; break; fi
done
wkill; _QFF_PR_WATCH_FRESH=120
assert_eq "$settled" "1" "watch: ... once the push is older than that, back to every QFF_PR_WATCH_PUSHED s: the lookups stop"

wfresh; qff_record_write $LR 547 branch=547-fix/x; set_pr_lookup 12 '.head.ref = "547-fix/x"'; QFF_PR_WATCH_SLOW=600
watch_bg $LR 547 547-fix/x "$WT" $$
wait_until 15 based
wgit update-ref "$REF-fix/x" HEAD
assert_true "watch: a branch with a slash (547-fix/x): its ref appears -> the PR is locked within 3 s" wait_until 3 locked12
wait_until 3 gone "$WP"; wkill
assert_contains "$(logf calls.log)" "$READ-fix/x" "watch: ... the ref is read under the branch's own path"
assert_contains "$(logf gh.log)" "pulls?head=martinciu:547-fix/x&state=open&per_page=100" "watch: ... and the lookup names it as it is"

wfresh; QFF_TIMEOUT=1
watch_fg $LR 547 547 "$WT" $$
assert_eq "$rc:$out|$((took <= 4))" "0:|1" "watch: QFF_TIMEOUT=1 and no PR -> returns within 4 s"

# A resume of a run that had pushed: the ref is there when the watch starts and
# there is no PR yet. GitHub is asked every QFF_PR_WATCH_PUSHED s for as long as
# that lasts: not at every tick, not only every QFF_PR_WATCH_SLOW s.
wfresh; wgit update-ref "$REF" HEAD; QFF_PR_WATCH_PUSHED=1 QFF_PR_WATCH_SLOW=600
t0=$SECONDS
watch_bg $LR 547 547 "$WT" $$
assert_true "watch: a resume with the branch pushed and no PR -> a lookup every QFF_PR_WATCH_PUSHED s (3 within 8 s)" wait_until 8 lookups_ge 3
n=$(lookups); took=$((SECONDS - t0))
assert_eq "$((n <= took + 2))" "1" "watch: ... and not at every tick (a tick is 0.1 s)"
assert_eq "$(grep -c 'no PR yet' "$QFF_LOG_DIR/factory.log" 2>/dev/null)" "1" "watch: ... a cause that repeats is logged once, not at every round"
touch "$SHIM/pr-lookup.fail"
assert_true "watch: a failing lookup is logged, and the loop goes on" wait_until 4 logged "PR watch martinciu/ccpulse#547: PR lookup failed"
set_pr_lookup 12; rm -f "$SHIM/pr-lookup.fail"   # in this order: no round may see an empty lookup in between
assert_true "watch: ... the PR is locked once the lookup answers again" wait_until 4 locked12
assert_true "watch: ... and the loop ends" wait_until 3 gone "$WP"
wkill
assert_eq "$(wlog)" "PR watch martinciu/ccpulse#547: no PR yet
PR watch martinciu/ccpulse#547: PR lookup failed" "watch: ... each cause logged once, in the order it came up"

# The loop is killed while its lock call is still running (the pass kills it
# the moment the run returns): the first PUT waits for put.go before it lands.
wfresh; set_pr_lookup 12; date -u +%FT%TZ >"$SHIM/pr-created-12"; QFF_PR_WATCH_SLOW=1
cat >"$SHIM/gh.hook" <<HOOK
#!/opt/homebrew/bin/bash
case " \$* " in *" -X PUT "*) ;; *) exit 0 ;; esac
[ -e "$SHIM/put.started" ] && exit 0
touch "$SHIM/put.started"
i=0; while [ ! -e "$SHIM/put.go" ] && [ \$i -lt 200 ]; do sleep 0.05; i=\$((i+1)); done
HOOK
chmod +x "$SHIM/gh.hook"
watch_bg $LR 547 547 "$T/no-such-worktree" $$   # no repo to look at: the slow tier still asks
assert_true "watch: a worktree that can't be read -> still a lookup every QFF_PR_WATCH_SLOW s (the lock call starts)" \
  wait_until 6 test -e "$SHIM/put.started"
wkill_loop   # the loop's shell alone: its lock call lives on, as one does that the pass's kill came too late for
assert_eq "$(wrec pr_locked)|$(wrec pr)|$(cat "$SHIM/locked-12" 2>/dev/null)" "12||" \
  "watch: killed while its lock call runs: the mark is recorded, the lock and the record's pr are not there yet"
rnd   # the pass's own last round, while the killed loop's PUT is still on its way
assert_eq "$rc:$out|$(wrec pr)|$(wrec pr_locked)|$(cat "$SHIM/locked-12" 2>/dev/null)" "0:|12|12|true" \
  "watch: ... the next round locks, reads and records the PR all the same"
touch "$SHIM/put.go"
two_locks() { [ "$(grep -c LockedEvent "$SHIM/lock-events-12" 2>/dev/null)" = 2 ]; }
assert_true "watch: ... the killed loop's PUT lands too: two lock events from one lock" wait_until 5 two_locks
# (a wide bound: this is about the two events, not about how fast the suite ran)
out=$(QFF_PR_LOCK_MAX_GAP=600 qff_pr_lock_reason $LR 12); rc=$?
assert_eq "$rc:$out" "0:" "watch: ... and the lock check stays clean (the first lock event counts)"
assert_eq "$(wrec pr)|$(wrec pr_locked)|$(cat "$SHIM/locked-12")" "12|12|true" "watch: ... the record and the lock are as the round left them"
assert_true "watch: ... and with that call over, nothing of the killed loop is left running" wait_until 15 wgone
wkill

# always rc 0, nothing printed, never a hot loop
while IFS='|' read -r what args <&3; do
  wfresh; set_pr_lookup 12; wgit update-ref "$REF" HEAD
  t0=$SECONDS; out=$(eval "qff_pr_watch $args" 2>&1); rc=$?
  assert_eq "$rc:$out|$((SECONDS - t0 <= 1))|$(logf calls.log)" "0:|1|" "watch: $what -> returns at once, rc 0, silent, nothing called"
  assert_eq "$(wlog)" "PR watch: bad arguments" "watch: ... logged ($what)"
done 3<<CASES
a repo that is no slug|x 547 547 '$WT' $$
an issue that is no number|$LR 5x 547 '$WT' $$
no branch|$LR 547 '' '$WT' $$
a branch with an ampersand|$LR 547 'a&b' '$WT' $$
no worktree|$LR 547 547 '' $$
no pass pid|$LR 547 547 '$WT' ''
a pass pid that is no number|$LR 547 547 '$WT' abc
a negative pass pid|$LR 547 547 '$WT' -1
a pass pid of 0|$LR 547 547 '$WT' 0
no arguments|
CASES
for knob in QFF_PR_WATCH_TICK=0 QFF_PR_WATCH_TICK=x QFF_PR_WATCH_PUSHED=0 QFF_PR_WATCH_SLOW=x QFF_TIMEOUT=x QFF_TIMEOUT=0; do
  wfresh; set_pr_lookup 12; wgit update-ref "$REF" HEAD
  t0=$SECONDS; out=$(eval "$knob"' qff_pr_watch $LR 547 547 "$WT" $$' 2>&1); rc=$?
  assert_eq "$rc:$out|$((SECONDS - t0 <= 1))|$(logf calls.log)" "0:|1|" "watch: $knob -> returns at once (no hot loop), rc 0, silent, nothing called"
  assert_eq "$(wlog)" "PR watch martinciu/ccpulse#547: bad ${knob%%=*} (${knob#*=})" "watch: ... logged ($knob)"
done
wfresh; wworld
QFF_PR_WATCH_TICK=2 QFF_PR_WATCH_PUSHED=5 QFF_PR_WATCH_SLOW=30 QFF_TIMEOUT=7200   # the defaults again

# ─── section: qff_hold_reason ───────────────
echo
echo "qff_hold_reason"

# A fresh world: no pr-view-12.json from the CLI sections (it would win over
# pr-view.json). The PR goes into main.
new_world
echo '{"baseRefName":"main"}' >"$SHIM/pr-view.json"
A="ready to merge $EM after the merge run:"
B="ready to merge $EM held by $HF:"
R=$'any  Brewfile  bootstrap.sh\nlive .config/tmux/\nnew  .config/  bootstrap.sh\nnew  bin/  bootstrap.sh\nany  launchd/  quickfix-factory install'

# no rule file on the base
no_hold
assert_eq "$(hold "[$(pf bin/ap "" added)]")" "0|" "hold: no rule file on the base -> not held"
assert_not_contains "$(logf gh.log)" "git/blobs" "hold: ... and no blob is read"
assert_eq "$(hold "[$(pf "$HF" "" added)]")" "1|$B $HF" "hold: a PR that adds the rule file is held, with none on the base"

# any / new / live, first match wins
set_hold "$R"; reset_logs
assert_eq "$(hold "[$(pf Brewfile)]")" "1|$A bootstrap.sh (Brewfile)" "hold: any + modified -> held, with the hint"
assert_contains "$(logf gh.log)" "pr view 12 -R martinciu/ccpulse --json baseRefName" "hold: the base branch from the PR"
assert_contains "$(logf gh.log)" "api repos/martinciu/ccpulse/git/trees/main" "hold: the base branch's root tree"
assert_contains "$(logf gh.log)" "api repos/martinciu/ccpulse/git/blobs/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb -H Accept: application/vnd.github.raw+json" "hold: the rule file by its blob sha, raw"
assert_order "hold: the file list, the base, its tree, the rule file — in that order" \
  "gh api repos/martinciu/ccpulse/pulls/12/files --paginate" "gh api repos/martinciu/ccpulse/pulls/12 --jq .changed_files" \
  "gh pr view 12" "gh api repos/martinciu/ccpulse/git/trees/main" "gh api repos/martinciu/ccpulse/git/blobs/"
assert_eq "$(hold "[$(pf bin/s)]")" "0|" "hold: new + modified -> not held"
assert_eq "$(hold "[$(pf bin/ap "" added)]")" "1|$A bootstrap.sh (bin/ap)" "hold: new + added -> held"
assert_eq "$(hold "[$(pf bin/dashboard "" removed)]")" "1|$A bootstrap.sh (bin/dashboard)" "hold: new + removed -> held"
assert_eq "$(hold "[$(pf .config/btop/btop.conf.template docs/x renamed)]")" "1|$A bootstrap.sh (.config/btop/btop.conf.template)" "hold: new + renamed to a path under it -> held"
assert_eq "$(hold "[$(pf docs/x .config/btop/btop.conf renamed)]")" "1|$A bootstrap.sh (.config/btop/btop.conf)" "hold: new + renamed away from it (the old name) -> held"
assert_eq "$(hold "[$(pf bin/x "" changed)]")" "1|$A bootstrap.sh (bin/x)" "hold: new + any status but modified -> held"
assert_eq "$(hold "[$(pf .config/tmux/bin/x "" added)]")" "0|" "hold: live before new -> not held"
assert_eq "$(hold "[$(pf docs/a.md "" added),$(pf scripts/t.sh)]")" "0|" "hold: no rule matches -> not held"
set_hold $'new  .config/  bootstrap.sh\nlive .config/tmux/'
assert_eq "$(hold "[$(pf .config/tmux/bin/x "" added)]")" "1|$A bootstrap.sh (.config/tmux/bin/x)" "hold: the same rules in the other order -> held (first match wins)"

# several hits: hints by their first appearance in the file, first path + count
set_hold "$R"
assert_eq "$(hold "[$(pf launchd/a.plist),$(pf bin/x "" added),$(pf Brewfile),$(pf docs/a.md)]")" \
  "1|$A bootstrap.sh; quickfix-factory install (launchd/a.plist +2 more)" "hold: several hits -> distinct hints in file order, first path +k more"
assert_eq "$(hold "[$(pf "$HF"),$(pf Brewfile)]")" "1|$A bootstrap.sh ($HF +1 more)" "hold: the rule file itself changed -> always a hit"
set_hold $'any a/ X\nany b/ Y\nany c/ X'
assert_eq "$(hold "[$(pf b/f),$(pf c/f)]")" "1|$A X; Y (b/f +1 more)" "hold: hints by the hint text's first line in the file, not by the rule that hit"
set_hold "$R"; printf '%s' $'live docs/\nany Brewfile bootstrap.sh' >"$SHIM/hold-rules"
assert_eq "$(hold "[$(pf Brewfile)]")" "1|$A bootstrap.sh (Brewfile)" "hold: a last line without a newline still counts"
set_hold $'# only a comment\n\nany docs/'
assert_eq "$(hold "[$(pf docs/a.md)]")" "1|$B docs/a.md" "hold: a rule without a hint -> 'held by'"
set_hold $'# nothing but comments\n\n'
assert_eq "$(hold "[$(pf bin/ap "" added)]")" "0|" "hold: an empty rule file -> not held"
assert_eq "$(hold "[$(pf "$HF")]")" "1|$B $HF" "hold: ... but its own change still is"
set_hold "live $HF"
assert_eq "$(hold "[$(pf "$HF")]")" "1|$B $HF" "hold: a live rule can't cover the rule file itself"
set_hold "$R"
assert_eq "$(hold "[$(pf $'bin/a\nb' "" added)]")" "1|$A bootstrap.sh (bin/a?b)" "hold: a control character in a path is shown as ?"
set_hold $'any docs/ run \x1b[31mthis'
assert_eq "$(hold "[$(pf docs/a.md)]")" "1|$A run ?[31mthis (docs/a.md)" "hold: a control character in a hint is shown as ?"

# Review Focus 1-4
set_hold "$R"
assert_eq "$(hold "[$(pf bin-old/x "" added),$(pf sbin/x "" added),$(pf Brewfile.lock.json),$(pf xBrewfile)]")" "0|" "hold: look-alike paths -> not held"
set_hold $'any\tBrewfile\tbootstrap.sh  \r\nnew  bin/   bootstrap.sh\r'
assert_eq "$(hold "[$(pf Brewfile),$(pf bin/ap "" added)]")" "1|$A bootstrap.sh (Brewfile +1 more)" "hold: CRLF, tabs and trailing spaces parse like their plain twin"
set_hold $'any Brewfile bootstrap.sh\rnew bin/ bootstrap.sh\rany launchd/ quickfix-factory install'
assert_eq "$(hold "[$(pf bin/ap "" added),$(pf launchd/a.plist)]")" "1|$A bootstrap.sh; quickfix-factory install (bin/ap +1 more)" "hold: CR-only line ends parse like their LF twin"
set_hold $'any a*/ star\nany [x]/ bracket'
assert_eq "$(hold "[$(pf abc/f),$(pf x/f)]")" "0|" "hold: glob characters in a rule are literal (no pattern match)"
assert_eq "$(hold "[$(pf 'a*/f'),$(pf '[x]/f')]")" "1|$A star; bracket (a*/f +1 more)" "hold: ... and match the literal path"
set_hold "$R"
assert_eq "$(hold "[$(pf a.go)][$(pf b.go),$(pf Brewfile)]")" "1|$A bootstrap.sh (Brewfile)" "hold: a hit on the second page"

# can't tell -> rc 2, fail closed
for bad in 'bogus bin/' 'any' $'any Brewfile x\nnew'; do
  set_hold "$bad"
  assert_eq "$(hold "[$(pf a.go)]")" "2|hold rules unreadable" "hold: rule file '$bad' -> unreadable"
done
set_hold "$R"
touch "$SHIM/blob.fail"; assert_eq "$(hold "[$(pf a.go)]")" "2|hold rules unavailable" "hold: the blob read fails"; rm -f "$SHIM/blob.fail"
touch "$SHIM/tree.fail"; assert_eq "$(hold "[$(pf a.go)]")" "2|hold rules unavailable" "hold: the tree read fails"; rm -f "$SHIM/tree.fail"
for bad in '' 'garbage' '[]' '{"tree":[],"truncated":true}' '{"truncated":false}' \
           '{"tree":[],"truncated":false}{"tree":[],"truncated":false}' \
           "{\"truncated\":false,\"tree\":[{\"path\":\"$HF\",\"type\":\"tree\",\"sha\":\"$(printf 'b%.0s' {1..40})\"}]}" \
           "{\"truncated\":false,\"tree\":[{\"path\":\"$HF\",\"type\":\"blob\",\"sha\":\"zz\"}]}" \
           "{\"truncated\":false,\"tree\":[{\"path\":\"$HF\",\"type\":\"blob\",\"sha\":\"none\"}]}"; do
  printf '%s' "$bad" >"$SHIM/tree.json"
  assert_eq "$(hold "[$(pf a.go)]")" "2|hold rules unavailable" "hold: tree answer '${bad:0:40}' -> unavailable"
done
set_hold "$R"
touch "$SHIM/pr-files.fail"; assert_eq "$(hold "[$(pf Brewfile)]")" "2|hold check failed" "hold: the files API fails"; rm -f "$SHIM/pr-files.fail"
printf '2' >"$SHIM/pr-changed-files"; assert_eq "$(hold "[$(pf a.go)]")" "2|hold check failed" "hold: an incomplete file list"; rm -f "$SHIM/pr-changed-files"
assert_eq "$(hold '[{"filename":"a.go","status":7}]')" "2|hold check failed" "hold: an entry without a string status"
touch "$SHIM/pr-view.fail"; assert_eq "$(hold "[$(pf a.go)]")" "2|hold check failed" "hold: the PR's base can't be read"; rm -f "$SHIM/pr-view.fail"
for bad in '{"baseRefName":"ma in"}' '{"baseRefName":null}' '{}' '[]' ''; do
  printf '%s\n' "$bad" >"$SHIM/pr-view.json"
  assert_eq "$(hold "[$(pf a.go)]")" "2|hold check failed" "hold: base answer '${bad:-<empty>}' -> check failed"
done
echo '{"baseRefName":"main"}' >"$SHIM/pr-view.json"
reset_logs
out=$(qff_hold_reason martinciu 12); rc=$?
assert_eq "$rc:$out" "2:hold check failed" "hold: a bad repo -> 'hold check failed'"
out=$(qff_hold_reason martinciu/ccpulse 1x); rc=$?
assert_eq "$rc:$out" "2:hold check failed" "hold: a bad PR number -> 'hold check failed'"
assert_eq "$(logf gh.log)" "" "hold: bad arguments never reach gh"

# Review Focus 5: strict mode and a bare environment
cat >"$T/strict-hold.sh" <<'CHILD'
set -euo pipefail
source "$1"
case $2 in
  clear)
    qff_hold_reason martinciu/ccpulse 12
    echo "plain=survived" ;;
  held)
    if ! out=$(qff_hold_reason martinciu/ccpulse 12); then echo "if=$out"; fi
    rc=0
    out=$(qff_hold_reason martinciu/ccpulse 12) || rc=$?
    echo "or=$rc|$out" ;;
esac
echo end
CHILD
run_strict_hold() { PATH="$SHIM:$ORIG_PATH" "$BASH" "$T/strict-hold.sh" "$LIB" "$1" 2>&1; }
set_hold "$R"
printf '%s' "[$(pf docs/a.md)]" >"$SHIM/pr-files.json"
assert_eq "$(run_strict_hold clear)" $'plain=survived\nend' "strict: a plain call on a PR nothing holds -> silent, the script survives"
printf '%s' "[$(pf Brewfile)]" >"$SHIM/pr-files.json"
out=$(run_strict_hold held)
assert_contains "$out" "if=$A bootstrap.sh (Brewfile)" "strict: held under 'if ! out=\$(…)' -> the reason"
assert_contains "$out" "or=1|$A bootstrap.sh (Brewfile)" "strict: held under '\$(…) || rc=\$?' -> rc 1 + the reason"
assert_contains "$out" "end" "strict: held — the script survives"
touch "$SHIM/tree.fail"
out=$(run_strict_hold held)
assert_contains "$out" "or=2|hold rules unavailable" "strict: a failing tree read -> rc 2 + the reason"
assert_contains "$out" "end" "strict: can't tell — the script survives"
rm -f "$SHIM/tree.fail"
out=$(env -i HOME="$HOME" PATH="$SHIM:$ORIG_PATH" "$BASH" "$T/strict-hold.sh" "$LIB" held 2>&1)
assert_contains "$out" "or=1|$A bootstrap.sh (Brewfile)" "bare env (no LANG / LC_*): the same answer, the non-ASCII reason intact"
assert_contains "$out" "end" "bare env: the script survives"

# dotfiles' own rule file, as the base would serve it
set_hold "$(cat "$REPO/$HF")"
assert_eq "$(grep -E '^live[[:space:]]' "$REPO/$HF" | awk '{print $2}' | sort | tr '\n' ' ')" \
  ".config/atuin/ .config/basalt/ .config/ccstatusline/ .config/fish/functions/ .config/ghostty/bg/ .config/lnav/formats/installed/ .config/nvim/lua/ .config/nvimpager/ .config/procs/ .config/tailspin/ .config/tmux/ .config/xh/ .vim/colors/ " \
  "hold (dotfiles): the live list is the 13 directories checked on the Studio"
assert_eq "$(hold "[$(pf bin/quickfix-factory),$(pf scripts/test-quickfix-factory.sh),$(pf CLAUDE.md),$(pf scripts/test-new.sh "" added),$(pf docs/x.html "" added)]")" "0|" \
  "hold (dotfiles): an ordinary factory PR is not held"
assert_eq "$(hold "[$(pf bin/_quickfix-factory "" added),$(pf bin/quickfix-factory "" added),$(pf launchd/com.martinciu.quickfix-factory.plist "" added),$(pf scripts/test-quickfix-factory.sh "" added)]")" \
  "1|$A bootstrap.sh; quickfix-factory install (bin/_quickfix-factory +2 more)" "hold (dotfiles): a PR shaped like #446 -> bootstrap.sh, then install"
assert_eq "$(hold "[$(pf launchd/com.martinciu.quickfix-factory.plist)]")" "1|$A quickfix-factory install (launchd/com.martinciu.quickfix-factory.plist)" "hold (dotfiles): #455, a changed plist"
assert_eq "$(hold "[$(pf mise.global.toml)]")" "1|$A bootstrap.sh (mise.global.toml)" "hold (dotfiles): #444, mise.global.toml"
assert_eq "$(hold "[$(pf bootstrap.sh)]")" "1|$A bootstrap.sh (bootstrap.sh)" "hold (dotfiles): #494, bootstrap.sh itself"
assert_eq "$(hold "[$(pf bin/dashboard "" removed)]")" "1|$A bootstrap.sh (bin/dashboard)" "hold (dotfiles): #242, a removed bin file"
assert_eq "$(hold "[$(pf .config/btop/btop.conf.template .config/btop/btop.conf renamed)]")" "1|$A bootstrap.sh (.config/btop/btop.conf.template +1 more)" "hold (dotfiles): #315, a rename under .config/"
assert_eq "$(hold "[$(pf .config/fish/conf.d/50-x.fish "" added)]")" "1|$A bootstrap.sh (.config/fish/conf.d/50-x.fish)" "hold (dotfiles): a new conf.d file"
assert_eq "$(hold "[$(pf .config/fish/conf.d/30-aliases.fish),$(pf .config/tmux/tmux.conf)]")" "0|" "hold (dotfiles): edits to linked files are not held"
assert_eq "$(hold "[$(pf .config/tmux/bin/tmux-x "" added),$(pf .config/fish/functions/x.fish "" added),$(pf .config/nvim/lua/plugins/x.lua "" added)]")" "0|" \
  "hold (dotfiles): new files in whole-linked directories are not held (#496, #420)"
while IFS= read -r d; do
  assert_eq "$(hold "[$(pf "${d}new-file" "" added)]")" "0|" "hold (dotfiles): a new file under live $d is not held"
done < <(awk '$1 == "live" {print $2}' "$REPO/$HF")
assert_eq "$(hold "[$(pf .config/lazygit/config-base.yml)]")" \
  "1|$A theme-set to the current theme (bootstrap.sh first for a new file) (.config/lazygit/config-base.yml)" "hold (dotfiles): an input of a generated config"
assert_eq "$(hold "[$(pf .config/lazygit/config-base.yml),$(pf bin/new "" added)]")" \
  "1|$A bootstrap.sh; theme-set to the current theme (bootstrap.sh first for a new file) (.config/lazygit/config-base.yml +1 more)" \
  "hold (dotfiles): bootstrap.sh is named first, whichever file hit first"

# ─── section: the PR watcher beside the run (CLI) ──
# The pass starts qff_pr_watch in the background right before each `claude -p`
# call and stops it right after (watch_start / watch_stop), then runs one round
# itself. These are CLI cases; they sit here and not in the CLI section
# because they use what the watcher section defines (wait_until, gone, LOOKUP).
echo
echo "quickfix-factory: the PR watcher beside the run"

# A world of its own, as every section since the CLI's has made one: the CLI
# shims and the sesh mapping of the CLI checkouts are set again.
new_world; write_cli_shims; set_sesh ccpulse "$CCO" gruppo "$GCO"; QFF_MERGEABLE_WAIT=0
PR_READ="api repos/martinciu/ccpulse/issues/12 --jq .locked"
VIS="repo view martinciu/ccpulse --json visibility --jq .visibility"
CREF=refs/remotes/origin/547   # the run's branch, as the worktree's origin shows it once pushed
LOOK="show-ref --verify --hash $CREF"   # the loop's look at it, as calls.log shows it
cgit() { "$REAL_GIT_BIN" -C "$CWT" "$@"; }   # the real git: calls.log keeps the pass's calls only
# wcli → cli_reset, without what a case of this section left: its markers, and
# the pushed branch in the worktree.
wcli() {
  cli_reset
  rm -f "${SHIM:?}/seen-locked" "${SHIM:?}/lock-kept" "${SHIM:?}"/blocked.* "${SHIM:?}/rec-at-judge.json" \
    "${SHIM:?}/run-tty" "${SHIM:?}/kids"
  cgit update-ref -d "$CREF" 2>/dev/null
}
# run_hook → what happens during the run (claude.hook), read from stdin. A hook
# waits by polling, never by a fixed sleep that hopes: `poll <seconds> <command
# …>` is rc 0 as soon as the command succeeds, rc 1 once that long has passed
# (20 polls a second; under load a poll takes longer, so the bound only
# stretches). looks_ge <n>: the loop has logged n looks at the branch's ref
# (the git shim logs a look before git reads the ref, so two logged looks say
# the first one, the loop's baseline, has returned). lookups_ge <n>: n PR
# lookups have been logged. kids: how many children the pass has right now,
# this run and, while it lives, the loop's subshell (ps, not pgrep: macOS pgrep
# leaves its own ancestors, this run, out).
run_hook() {
  { cat <<LIB
#!/opt/homebrew/bin/bash
poll() { local i n=\$((\$1 * 20)); shift
  for ((i = 0; i < n; i++)); do if "\$@" >/dev/null 2>&1; then return 0; fi; sleep 0.05; done
  "\$@" >/dev/null 2>&1; }
looks_ge() { local c; c=\$(grep -c -F -- "$LOOK" "$SHIM/calls.log" 2>/dev/null); [ "\${c:-0}" -ge "\$1" ]; }
lookups_ge() { local c; c=\$(grep -c -F -- "pulls?head=" "$SHIM/gh.log" 2>/dev/null); [ "\${c:-0}" -ge "\$1" ]; }
pass=\$(cat "$QFF_STATE_DIR/lock/pid" 2>/dev/null)
kids() { [ -n "\$pass" ] && ps -A -o ppid= | grep -c "^ *\$pass\\\$"; }
LIB
    cat; } >"$SHIM/claude.hook"
  chmod +x "$SHIM/claude.hook"
}
# snap_at_judge → a gh hook that copies the run record as judge_run finds it
# (its first gh call is `pr view <the PR the run named>`).
snap_at_judge() {
  printf '#!/opt/homebrew/bin/bash\ncase " $* " in *" pr view 12 "*) [ -e "%s" ] || cp "%s" "%s" ;; esac\n' \
    "$SHIM/rec-at-judge.json" "$RECF" "$SHIM/rec-at-judge.json" >"$SHIM/gh.hook"
  chmod +x "$SHIM/gh.hook"
}
# run_cli_launchd [args…] → run_cli_bare as launchd starts the pass: in a
# session of its own, with no controlling terminal (perl forks, the child calls
# setsid and execs the CLI; the parent passes its exit code on).
run_cli_launchd() {
  out=$(cd "$CLI_CWD" && env -i HOME="$HOME" PATH="$SHIM:$ORIG_PATH" \
    QFF_STATE_DIR="$QFF_STATE_DIR" QFF_LOG_DIR="$QFF_LOG_DIR" QFF_BIN_DIR="$SHIM/bin" QFF_MERGEABLE_WAIT=0 \
    XDG_CONFIG_HOME="$HOME/.config" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
    GIT_TERMINAL_PROMPT=0 GIT_CEILING_DIRECTORIES="$T" ${CLI_ENV[@]+"${CLI_ENV[@]}"} \
    perl -MPOSIX -e 'my $p = fork(); exit 126 unless defined $p;
      if ($p) { waitpid($p, 0); exit($? & 127 ? 128 + ($? & 127) : $? >> 8) }
      POSIX::setsid(); exec @ARGV; exit 127' "$CLI" "$@" 2>"$SHIM/cli.err")
  rc=$?
}

# The default pass: the run returns at once, so the loop (asleep for its first
# tick) has made no call when it is stopped, and the pass's own round finds,
# locks and reads the PR before the run is judged. The calls in between are
# pinned whole, so the tick is longer than any run here: under load a 2 s tick
# could let the loop put a look at the ref among them.
wcli; snap_at_judge; CLI_ENV=(QFF_PR_WATCH_TICK=60); run_cli
assert_order "pass: the PR is locked after the run, before it is judged" "claude -p" "pulls?head=" "issues/12/lock -X PUT" "pr view 12"
assert_eq "$(sed 's/ .*//' "$SHIM/lock-events-12" | tr '\n' ' ')" "LockedEvent UnlockedEvent " \
  "pass: the run's PR is locked, and unlocked again at the merge"
assert_eq "$(between "claude -p" "gh pr view 12")" "gh $LOOKUP
gh $PR_READ
gh $PR_PUT
gh $PR_READ
gh $VIS
gh api repos/martinciu/ccpulse/issues/12/comments --paginate
gh api repos/martinciu/ccpulse/pulls/12/comments --paginate
gh api repos/martinciu/ccpulse/pulls/12/reviews --paginate" \
  "pass: ... between the run and its judging: the lookup, the lock (state, PUT, read back), one read of the PR's thread, and nothing else"
assert_eq "$(grep -B1 '^claude -p' "$SHIM/calls.log" | head -n1)" "gh $VIS" \
  "pass: the watcher starts right before the run (its one visibility read is the last call before claude)"
assert_eq "$(jq -r '"\(.pr)|\(.pr_locked)|\(.pr_finding // "")"' "$SHIM/rec-at-judge.json" 2>/dev/null)" "12|12|" \
  "pass: when the run is judged the record names the PR and carries the lock's mark, with no finding"
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "pass: ... and the pass merges as before"
assert_eq "$(cat "$SHIM/cli.err")" "" "pass: ... with nothing on stderr (the loop is stopped silently)"
assert_true "pass: ... and the pass lock is released" test ! -e "$QFF_STATE_DIR/lock"

# What an empty stderr above can't show: with job control on, bash's forked
# child sets its process group too, and reports a failure on the stderr it
# inherited, before the launch's own redirections apply ("child setpgid (N to
# N): Operation not permitted": the parent sets the same group, and under load
# the child now and then loses; measured, 9 launches in 3200, none when they
# run one after another). No single launch can force that, so the launch's
# shape is pinned, as the statements of watch_start in their order: the pass's
# stderr saved and closed, the fork (the subshell closing its copy of the saved
# stderr first, so the loop holds nothing of the pass's), stderr put back.
launch=$(awk '/^watch_start\(\) \{/,/^}/' "$CLI" \
  | grep -oE 'exec \{err\}>&2 2>/dev/null|exec \{err\}>&-|2>&1 &$|exec 2>&"\$err" \{err\}>&-' | tr '\n' '|')
assert_eq "$launch" 'exec {err}>&2 2>/dev/null|exec {err}>&-|2>&1 &|exec 2>&"$err" {err}>&-|' \
  "watch_start: the pass's stderr is closed for the fork and put back after it (what bash's child reports at the fork goes nowhere)"

# The watcher is at work while the run is: the run pushes its branch and opens
# its PR (the hook, once the loop has taken its baseline), and the PR is locked
# before the run returns. The round done, the loop ends on its own: its
# subshell exits while the pass still runs, and must leave the pass lock alone.
wcli; pr_later; CLI_ENV=(QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_PUSHED=1)
run_hook <<HOOK
poll 30 looks_ge 2 || exit 0
cp "$SHIM/pr-lookup.after" "$SHIM/pr-lookup.json"
"$REAL_GIT_BIN" -C "$CWT" update-ref $CREF HEAD
locked() { [ "\$(cat "$SHIM/locked-12" 2>/dev/null)" = true ]; }
poll 30 locked && touch "$SHIM/seen-locked"
# the pass is left with one child (this run) once the loop's subshell is gone
alone() { [ "\$(kids)" = 1 ]; }
poll 30 alone && [ -d "$QFF_STATE_DIR/lock" ] && touch "$SHIM/lock-kept"
exit 0
HOOK
run_cli
assert_true "watch, run alive: the PR is locked while the run is still going" test -e "$SHIM/seen-locked"
assert_true "watch, run alive: ... the loop's subshell has ended by then, and the pass lock is still the pass's" test -e "$SHIM/lock-kept"
assert_eq "$(ghc 'pulls?head=')|$(ghc "$PR_PUT")" "1|1" \
  "watch, run alive: ... one lookup (the loop's, at its first look after the push) and one lock call: the pass's own round finds the PR recorded and calls nothing"
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "watch, run alive: ... the pass merges"
assert_eq "$(cat "$SHIM/cli.err")" "" "watch, run alive: ... nothing on stderr"
assert_true "watch, run alive: ... and the pass lock is released at the end" test ! -e "$QFF_STATE_DIR/lock"

# No PR: nothing is locked, and the pass ends as it did before the watcher.
wcli; no_pr; claude_says "FACTORY: stopped $EM Step 1: x"; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=stopped $EM Step 1: x" "watch, no PR: needs-you as today"
assert_eq "$(ghc 'pulls?head=')" "1" "watch, no PR: the pass's round looked for one"
assert_eq "$(grep -F -- '/lock' "$SHIM/gh.log")" "$LOCK_PUT
$LOCK_DEL" "watch, no PR: the only lock calls are the issue's"
assert_not_contains "$(logf gh.log)" "issues/12" "watch, no PR: ... no call names a PR"
assert_eq "$(rec pr)|$(rec pr_locked)" "|" "watch, no PR: ... the record names none"
assert_not_contains "$(comments)" "/pull/" "watch, no PR: ... and the hand-off links none"
assert_eq "$(grep -c 'PR watch martinciu/ccpulse#547: no PR yet' "$QFF_LOG_DIR/factory.log")" "1" "watch, no PR: logged once"

# A run that stops without naming its PR: the PR the watcher found, locked and
# recorded is the pass's all the same. Its thread is checked (a stranger's
# review on it hands the issue over) and the hand-off links it.
wcli; claude_says "FACTORY: stopped $EM Step 3: x"; stranger_reviews_during_run; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=untrusted input since claim: PR review by bob" \
  "watch, PR not named: a stranger's review on the PR is caught though the run never named it"
assert_eq "$(comments)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: untrusted input since claim: PR review by bob $EM https://github.com/martinciu/ccpulse/pull/12" \
  "watch, PR not named: ... and the hand-off links the PR the watcher found"
assert_eq "$(rec pr)|$(rec pr_locked)|$(cat "$SHIM/locked-12")|$(sed 's/ .*//' "$SHIM/lock-events-12" | tr '\n' ' ')" "12||false|LockedEvent UnlockedEvent " \
  "watch, PR not named: ... the record names it, and the lock's mark it carried took the PR's lock off at the hand-off (one lock, one unlock)"

# A private repo: no watcher, no lookup, no lock on the PR. During the run the
# pass has one child, the run (with a loop there are two, as the next case
# shows).
wcli; echo PRIVATE >"$SHIM/visibility"; CLI_ENV=(QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_SLOW=1)
run_hook <<HOOK
kids >"$SHIM/kids"
exit 0
HOOK
run_cli
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "watch, private repo: the pass merges"
assert_not_contains "$(logf gh.log)" "pulls?head=" "watch, private repo: no PR lookup"
assert_not_contains "$(logf gh.log)" "issues/12/lock" "watch, private repo: no lock call on the PR"
assert_eq "$(cat "$SHIM/kids")|$(grep -c -F -- "$LOOK" "$SHIM/calls.log")" "1|0" \
  "watch, private repo: ... and no loop was started (the run is the pass's only child, the ref is never looked at)"

# Nothing outlives the pass. The loop is at work when the run returns (it has
# asked GitHub: the slow tier is 1 s here); a second after the pass neither
# log has grown (a loop left alive would look at the ref every 0.1 s).
wcli; no_pr; claude_says "FACTORY: stopped $EM Step 1: x"; CLI_ENV=(QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_SLOW=1)
run_hook <<HOOK
kids >"$SHIM/kids"
poll 30 lookups_ge 1
exit 0
HOOK
run_cli
n_gh=$(wc -l <"$SHIM/gh.log"); n_calls=$(wc -l <"$SHIM/calls.log")
assert_eq "$(cat "$SHIM/kids")" "2" "watch, nothing outlives the pass: (during the run the pass has two children: the run and the loop)"
assert_true "watch, nothing outlives the pass: (the loop was at work: its lookup and the pass's own)" test "$(ghc 'pulls?head=')" -ge 2
assert_eq "$rc|$(cat "$SHIM/cli.err")" "0|" "watch, nothing outlives the pass: the loop is stopped mid-work -> exit 0, nothing on stderr"
sleep 1
assert_eq "$(wc -l <"$SHIM/gh.log")|$(wc -l <"$SHIM/calls.log")" "$n_gh|$n_calls" \
  "watch, nothing outlives the pass: a second later neither gh.log nor calls.log has grown"

# Stopping the loop ends what it had running too. Its first lookup hangs
# (block_gh), the run returns while it does: the hanging call and what it had
# started are gone after the pass. Once as the suite runs it, once as launchd
# starts the pass (a bare env, a session of its own, no controlling terminal).
# block_gh <needle> → the first gh call with <needle> hangs: the gh hook writes
# its pid and its parent's (the gh call) to blocked.pid, then waits for
# blocked.go (a minute at most).
block_gh() {
  cat >"$SHIM/gh.hook" <<HOOK
#!/opt/homebrew/bin/bash
case "\$*" in *"$1"*) ;; *) exit 0 ;; esac
[ -e "$SHIM/blocked.pid" ] && exit 0
echo "\$\$ \$PPID" >"$SHIM/blocked.pid"
i=0; while [ ! -e "$SHIM/blocked.go" ] && [ \$i -lt 1200 ]; do sleep 0.05; i=\$((i+1)); done
HOOK
  chmod +x "$SHIM/gh.hook"
}
for runner in run_cli run_cli_launchd; do
  wcli; no_pr; claude_says "FACTORY: stopped $EM Step 1: x"; CLI_ENV=(QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_SLOW=1)
  block_gh "pulls?head="
  run_hook <<HOOK
ps -o tty= -p \$\$ | tr -d ' ' >"$SHIM/run-tty"
poll 30 test -s "$SHIM/blocked.pid"
exit 0
HOOK
  "$runner"
  hook_pid="" gh_pid=""; read -r hook_pid gh_pid <"$SHIM/blocked.pid"
  assert_true "watch, the loop's child ($runner): (its lookup was hanging when the run returned)" test -n "${gh_pid:-}"
  assert_true "watch, the loop's child ($runner): the hanging call is gone after the pass" wait_until 5 gone "${gh_pid:-0}"
  assert_true "watch, the loop's child ($runner): ... and so is what it had started" wait_until 5 gone "${hook_pid:-0}"
  touch "$SHIM/blocked.go"   # whatever the outcome, nothing is left waiting
  assert_eq "$rc|$(summary)|$(cat "$SHIM/cli.err")" "0|$P outcome=needs-you rc=0 reason=stopped $EM Step 1: x|" \
    "watch, the loop's child ($runner): ... the pass ends as it would have, nothing on stderr"
  assert_eq "$(ghc 'pulls?head=')" "2" "watch, the loop's child ($runner): ... after its own lookup (the loop's, and the pass's)"
done
assert_eq "$(cat "$SHIM/run-tty")" "??" "watch, the loop's child (run_cli_launchd): (that run had no controlling terminal)"

# The loop is stopped in the middle of a round: it has locked the PR and is
# reading its thread (that read hangs) when the run returns, without naming
# its PR. The pass's own round finishes the job: the PR is locked already, so
# no second lock call; the thread is read; the PR is recorded, and it is the
# pass's from there on (the hand-off links it).
wcli; pr_later; claude_says "FACTORY: stopped $EM Step 3: x"; CLI_ENV=(QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_PUSHED=1)
block_gh "issues/12/comments"
run_hook <<HOOK
poll 30 looks_ge 2 || exit 0
cp "$SHIM/pr-lookup.after" "$SHIM/pr-lookup.json"
"$REAL_GIT_BIN" -C "$CWT" update-ref $CREF HEAD
poll 30 test -s "$SHIM/blocked.pid"
exit 0
HOOK
run_cli
hook_pid="" gh_pid=""; read -r hook_pid gh_pid <"$SHIM/blocked.pid"
assert_true "watch, stopped mid-round: (the loop's read of the PR's thread was hanging when the run returned)" test -n "${gh_pid:-}"
assert_true "watch, stopped mid-round: the hanging call is gone after the pass" wait_until 5 gone "${gh_pid:-0}"
touch "$SHIM/blocked.go"
assert_eq "$(ghc 'pulls?head=')|$(ghc "$PR_PUT")" "2|1" \
  "watch, stopped mid-round: the pass's round looks the PR up again, and does not lock a PR that is locked"
assert_order "watch, stopped mid-round: ... locked by the loop during the run, its thread read to the end by the pass before the hand-off" \
  "claude -p" "$PR_PUT" "issues/12/comments" "pulls/12/comments" "pulls/12/reviews" "issue comment 547"
assert_eq "$(rec pr)|$(rec pr_locked)|$(cat "$SHIM/locked-12")|$(sed 's/ .*//' "$SHIM/lock-events-12" | tr '\n' ' ')" "12||false|LockedEvent UnlockedEvent " \
  "watch, stopped mid-round: ... the PR is recorded, and the hand-off unlocks it, taking its mark off (one lock, one unlock)"
assert_eq "$(comments)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: stopped $EM Step 3: x $EM https://github.com/martinciu/ccpulse/pull/12" \
  "watch, stopped mid-round: ... and the hand-off links it"
assert_eq "$rc|$(cat "$SHIM/cli.err")" "0|" "watch, stopped mid-round: ... exit 0, nothing on stderr"

# A resume: the watcher runs beside it as beside a first run. The record names
# no PR and there is none when the resume starts; the resume opens it.
wcli; waiting_retry 1 $((WNOW - 1)); claimed_opens_pr_during_run
claude_says $'resumed\nFACTORY: merge-ready PR #12'; run_cli
assert_contains "$(logf claude.log)" "[--resume]" "watch, resume: the retry is resumed"
assert_contains "$(logf gh.log)" "$PR_PUT" "watch, resume: the PR the resume opened is locked"
assert_order "watch, resume: the lookup before the resume (it finds none) comes first" "pulls?head=" "claude -p --resume"
assert_order "watch, resume: ... the PR is locked after the resume, before it is judged" "claude -p --resume" "$PR_PUT" "pr view 12"
assert_contains "$(between "claude -p --resume" "$PR_PUT")" "pulls?head=" "watch, resume: ... and the pass's round looks it up again after the resume, before it locks"
assert_eq "$(grep -B1 '^claude -p' "$SHIM/calls.log" | head -n1)" "gh $VIS" "watch, resume: the watcher starts right before the resume"
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "watch, resume: ... and the pass merges"
# A resume whose record names its PR (an earlier attempt's watcher locked and
# recorded it, in time): no loop, and the pass's round has nothing to do.
wcli; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12 pr_locked=12; pr_locked_in_time 12
claimed_during_run; CLI_ENV=(QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_SLOW=1)
run_hook <<HOOK
cp "$SHIM/issue-state.claimed" "$SHIM/issue-state-547.json"
kids >"$SHIM/kids"
exit 0
HOOK
claude_says $'resumed\nFACTORY: merge-ready PR #12'; run_cli
assert_contains "$(logf claude.log)" "[--resume]" "watch, resume with a PR on record: the retry is resumed"
assert_eq "$(cat "$SHIM/kids")|$(grep -c -F -- "$LOOK" "$SHIM/calls.log")" "1|0" \
  "watch, resume with a PR on record: no loop is started (the run is the pass's only child, the ref is never looked at)"
assert_not_contains "$(logf gh.log)" "pulls?head=" "watch, resume with a PR on record: ... no lookup"
assert_eq "$(grep -F -- 'issues/12/lock' "$SHIM/gh.log")" "$PR_DEL" \
  "watch, resume with a PR on record: ... and no lock call: the PR's only call is the unlock at the merge"

# A bare env (as under launchd): the watcher changes nothing about the pass.
wcli; run_cli_bare
assert_eq "$rc|$(summary)" "0|$P outcome=merged rc=0 reason=merged PR #12" "watch, bare env: still outcome=merged"
assert_eq "$(sed 's/ .*//' "$SHIM/lock-events-12" | tr '\n' ' ')|$(cat "$SHIM/cli.err")" "LockedEvent UnlockedEvent |" \
  "watch, bare env: the PR is locked and, at the merge, unlocked; nothing on stderr"

# The watcher can't find the PR (the lookup by head fails): a log line, never
# a failed pass, and nothing is locked blind. The run names its PR and gh
# shows it is this run's, so the pass has it from judge_run as before the
# watcher: the one case here where the record's pr is not a round's. A PR
# nobody locked: that, and not what the run said, is why the owner gets it.
wcli; touch "$SHIM/pr-lookup.fail"; claude_says "FACTORY: needs-you PR #12 $EM x"; run_cli
assert_eq "$rc|$(rec outcome)" "0|needs-you" "watch, the lookup fails: the pass goes on to its hand-off"
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=untrusted input since claim: PR unlocked" \
  "watch, the lookup fails: ... whose reason is the PR nobody locked, not the run's own"
assert_contains "$(flog)" "PR watch martinciu/ccpulse#547: PR lookup failed" "watch, the lookup fails: ... logged"
assert_not_contains "$(logf gh.log)" "issues/12/lock" "watch, the lookup fails: ... nothing is locked blind"
assert_eq "$(rec pr)|$(rec pr_locked)" "12|" \
  "watch, the lookup fails: ... the PR the run named is verified and recorded by the pass itself, with no lock mark"
assert_order "watch, the lookup fails: ... (verified after the run, by gh's view of it)" "claude -p" "pulls?head=" "pr view 12"
wcli; clear_fixtures

# ─── section: the PR lock comes off where the issue's does ──
# Every site that takes the factory's lock off the issue takes the PR's off
# too, under the same condition: finish_pass (merged, handed over), the retry
# drop, orphan recovery (both branches), the janitor, and the fresh claim over
# a record that still marks a PR. The PR's mark is the record's pr_locked, never
# its pr; a PR found locked was never marked, so none of these touches it.
echo
echo "the PR lock comes off where the issue's does"

new_world; write_cli_shims; set_sesh ccpulse "$CCO" gruppo "$GCO"; QFF_MERGEABLE_WAIT=0
# told <needle> → how many notifications of this world say <needle> (a merge here
# always tells of an incomplete cleanup, the pull; so the total says nothing).
told() { local c; c=$(grep -c -F -- "$1" "$SHIM/osascript.args" 2>/dev/null) || true; echo "${c:-0}"; }

# ── finish_pass: a merge ──
wcli; run_cli
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "pr unlock, merged: the pass merges"
assert_order "pr unlock, merged: the PR's lock comes off after the merge" "pr merge 12" "$PR_DEL"
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "false|false" "pr unlock, merged: ... the PR ends unlocked, and so does the issue"
assert_order "pr unlock, merged: ... before factory:working is removed" "$PR_DEL" "--remove-label factory:working"
assert_eq "$(grep -c -F -- "$PR_DEL" "$SHIM/gh.log")" "1" "pr unlock, merged: ... one unlock call on the PR"
assert_true "pr unlock, merged: ... and the record is gone" test ! -e "$RECF"
assert_not_contains "$(flog)" "unlock failed" "pr unlock, merged: ... nothing to log"
assert_eq "$(told "still locked")" "0" "pr unlock, merged: ... and nobody is told of a lock left"

# The PR's unlock fails: logged and notified, the merge stands, and the issue's
# own unlock is not skipped.
wcli; touch "$SHIM/unlock-12.fail"; run_cli
assert_eq "$rc|$(summary)" "0|$P outcome=merged rc=0 reason=merged PR #12" "pr unlock, merged, the PR's unlock fails: exit 0, the outcome is still merged"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM PR unlock failed after the merge" "pr unlock, merged, the PR's unlock fails: ... logged"
assert_not_contains "$(flog)" "#547 $EM unlock failed after the merge" "pr unlock, merged, the PR's unlock fails: ... not as the issue's"
assert_contains "$(logf osascript.args)" "martinciu/ccpulse#547: merged, but PR #12 is still locked $EM unlock it by hand" "pr unlock, merged, the PR's unlock fails: ... the owner is notified"
assert_not_contains "$(logf osascript.args)" "the issue is still locked" "pr unlock, merged, the PR's unlock fails: ... only about the PR"
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "true|false" "pr unlock, merged, the PR's unlock fails: ... the issue is unlocked all the same"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "pr unlock, merged, the PR's unlock fails: ... factory:working comes off"
assert_eq "$(told "still locked")" "1" "pr unlock, merged, the PR's unlock fails: ... one notification about a lock"

# The issue's unlock fails: the PR's is not skipped.
wcli; touch "$SHIM/unlock-547.fail"; run_cli
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM unlock failed after the merge" "pr unlock, merged, the issue's unlock fails: logged"
assert_not_contains "$(flog)" "PR unlock failed" "pr unlock, merged, the issue's unlock fails: ... not as the PR's"
assert_contains "$(logf osascript.args)" "merged, but the issue is still locked $EM unlock it by hand" "pr unlock, merged, the issue's unlock fails: ... the owner is notified"
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "false|true" "pr unlock, merged, the issue's unlock fails: ... the PR is unlocked all the same"

# Both fail: both are told.
wcli; touch "$SHIM/unlock.fail"; run_cli
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM PR unlock failed after the merge" "pr unlock, merged, both unlocks fail: the PR's is logged"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM unlock failed after the merge" "pr unlock, merged, both unlocks fail: ... and the issue's"
assert_eq "$(told "still locked")" "2" "pr unlock, merged, both unlocks fail: ... one notification each"
assert_contains "$(summary)" "outcome=merged" "pr unlock, merged, both unlocks fail: ... the merge stands"

# A PR found locked was never the factory's: no site unlocks it. (Somebody with
# write access locked it as it was opened: GitHub's history shows that lock, in
# time, so the pass can vouch for the thread and merges.)
wcli; pr_locked_in_time 12; run_cli
assert_contains "$(summary)" "outcome=merged" "pr unlock, a PR found locked: the pass merges"
assert_not_contains "$(logf gh.log)" "issues/12/lock" "pr unlock, a PR found locked, merged: neither locked nor unlocked by the factory"
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "true|false" "pr unlock, a PR found locked, merged: ... it stays locked, the issue is unlocked"

# ── finish_pass: a hand-over ──
wcli; claude_says "FACTORY: needs-you PR #12 $EM Smoke test not run"; run_cli
assert_contains "$(summary)" "outcome=needs-you" "pr unlock, needs-you: the run hands over"
assert_order "pr unlock, needs-you: the hand-off label, then the PR's unlock, then factory:working off" \
  "--add-label factory:needs-you" "$PR_DEL" "--remove-label factory:working"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)|$(cat "$SHIM/locked-547")|$(rec locked)" "false||false|" \
  "pr unlock, needs-you: ... the PR and the issue are unlocked, both marks cleared"
assert_not_contains "$(flog)" "unlock failed" "pr unlock, needs-you: ... nothing to log"

wcli; claude_says "FACTORY: needs-you PR #12 $EM Smoke test not run"; touch "$SHIM/unlock-12.fail"; run_cli
assert_eq "$rc" "0" "pr unlock, needs-you, the PR's unlock fails: exit 0"
assert_contains "$(logf gh.log)" "--add-label factory:needs-you" "pr unlock, needs-you, the PR's unlock fails: ... the owner is still told"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "pr unlock, needs-you, the PR's unlock fails: ... factory:working stays, so the next pass retries"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM unlock failed; factory:working kept for the next pass" "pr unlock, needs-you, the PR's unlock fails: ... logged"
assert_eq "$(rec pr_locked)|$(cat "$SHIM/locked-12")" "12|true" "pr unlock, needs-you, the PR's unlock fails: ... the record keeps pr_locked"
assert_eq "$(cat "$SHIM/locked-547")|$(rec locked)" "false|" "pr unlock, needs-you, the PR's unlock fails: ... the issue is unlocked all the same"

wcli; claude_says "FACTORY: needs-you PR #12 $EM Smoke test not run"; touch "$SHIM/unlock-547.fail"; run_cli
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "pr unlock, needs-you, the issue's unlock fails: factory:working stays"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)|$(cat "$SHIM/locked-547")|$(rec locked)" "false||true|1" \
  "pr unlock, needs-you, the issue's unlock fails: ... the PR is unlocked all the same, the issue's mark stays"

wcli; claude_says "FACTORY: needs-you PR #12 $EM x"; touch "$SHIM/add-label.factory:needs-you.fail"; run_cli
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "false|" "pr unlock, needs-you, the label can't be added: ... the PR is unlocked all the same"
assert_not_contains "$(flog)" "unlock failed" "pr unlock, needs-you, the label can't be added: ... and that is not a failed unlock"

wcli; run_cli --no-merge
assert_contains "$(summary)" "outcome=ready" "pr unlock, ready: --no-merge -> a ready hand-off"
assert_order "pr unlock, ready: the hand-off label, then the PR's unlock, then factory:working off" \
  "--add-label factory:ready" "$PR_DEL" "--remove-label factory:working"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "false|" "pr unlock, ready: ... the PR is unlocked, the mark cleared"
wcli; touch "$SHIM/unlock-12.fail"; run_cli --no-merge
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "pr unlock, ready, the PR's unlock fails: factory:working stays"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM unlock failed; factory:working kept for the next pass" "pr unlock, ready, the PR's unlock fails: ... logged"

# A PR held by a hold rule ends ready, like any hand-over.
wcli; set_hold 'new bin/ bootstrap.sh'
printf '%s' "[$(pf cmd/main.go),$(pf bin/ap "" added)]" >"$SHIM/pr-files.json"
run_cli
assert_contains "$(summary)" "outcome=ready" "pr unlock, held: the hold rule makes it ready"
assert_order "pr unlock, held: the hand-off label, then the PR's unlock, then factory:working off" \
  "--add-label factory:ready" "$PR_DEL" "--remove-label factory:working"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "false|" "pr unlock, held: ... the PR is unlocked, the mark cleared"

wcli; pr_locked_in_time 12; run_cli --no-merge
assert_contains "$(summary)" "outcome=ready" "pr unlock, a PR found locked, ready: --no-merge -> a ready hand-off"
assert_not_contains "$(logf gh.log)" "issues/12/lock" "pr unlock, a PR found locked, ready: neither locked nor unlocked by the factory"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "true|" "pr unlock, a PR found locked, ready: ... it stays locked, nothing is marked"

# A retry hand-off unlocks nothing: the run waits, and both stay locked.
wcli; printf 1 >"$SHIM/claude.rc"; claude_says 'gave up' "$UNCH"; run_cli
assert_eq "$(rec outcome)|$(rec pr_locked)|$(rec locked)" "retry|12|1" "pr unlock, retry hand-off: the record keeps both marks"
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "true|true" "pr unlock, retry hand-off: ... the PR and the issue stay locked"
assert_not_contains "$(logf gh.log)" "-X DELETE" "pr unlock, retry hand-off: ... no unlock call at all"

# ── finish_pass: the hand-over of a waiting retry ──
# The record says the PR is marked (pr_locked) and may name another one (pr).
retry_pr() {   # retry_pr <attempts> <retry_at> [<field=value> …] → waiting_retry, PRs #12 (marked, locked in time) and #13 locked
  waiting_retry "$1" "$2"; shift 2
  qff_record_write martinciu/ccpulse 547 pr_locked=12 "$@"
  pr_locked_in_time 12; echo true >"$SHIM/locked-13"
}
cli_reset; retry_pr 1 $((WNOW - 1)) pr=13 worktree="$T/gone"; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=worktree missing" "pr unlock, retry handed over: the hand-over (worktree gone)"
assert_contains "$(logf gh.log)" "$PR_DEL" "pr unlock, retry handed over: pr_locked (12) is unlocked"
assert_not_contains "$(logf gh.log)" "issues/13" "pr unlock, retry handed over: ... pr (13) is not touched, not even read"
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-13")|$(rec pr_locked)|$(rec pr)" "false|true||13" \
  "pr unlock, retry handed over: ... 12 comes off, 13 stays, the mark is cleared"
assert_order "pr unlock, retry handed over: ... told first, then unlocked, then factory:retry off" \
  "--add-label factory:needs-you" "$PR_DEL" "--remove-label factory:retry"
cli_reset; retry_pr 1 $((WNOW - 1)) worktree="$T/gone"; touch "$SHIM/unlock-12.fail"; run_cli
assert_eq "$rc" "0" "pr unlock, retry handed over, the PR's unlock fails: exit 0"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM unlock failed" "pr unlock, retry handed over, the PR's unlock fails: logged"
assert_not_contains "$(flog)" "factory:retry kept" "pr unlock, retry handed over, the PR's unlock fails: ... no label is kept for it"
assert_contains "$(logf gh.log)" "--remove-label factory:retry" "pr unlock, retry handed over, the PR's unlock fails: ... factory:retry comes off"
assert_eq "$(rec outcome)|$(rec pr_locked)|$(rec locked)" "needs-you|12|" "pr unlock, retry handed over, the PR's unlock fails: ... the record keeps pr_locked for the janitor, the issue is unlocked"

# A wait given up at the bound (#505) is a hand-over: both locks come off, and
# not before: a miss keeps the retry waiting, locked.
cli_reset; retry_pr 1 $((WNOW - 1)) pr=12; touch "$SHIM/label-list.fail"
run_cli; run_cli
assert_eq "$(rec outcome)|$(rec misses)|$(rec pr_locked)" "retry|2|12" "pr unlock, bound: two misses -> still waiting, still marked"
assert_not_contains "$(logf gh.log)" "-X DELETE" "pr unlock, bound: ... no unlock call below the bound"
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "true|true" "pr unlock, bound: ... the PR and the issue stay locked"
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=retry given up: labels unavailable (3 passes)" "pr unlock, bound: the third miss gives the wait up"
assert_order "pr unlock, bound: ... told first, then the PR's unlock, then factory:retry off" \
  "--add-label factory:needs-you" "$PR_DEL" "--remove-label factory:retry"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)|$(cat "$SHIM/locked-547")|$(rec locked)" "false||false|" \
  "pr unlock, bound: ... the PR and the issue are unlocked, both marks cleared"
cli_reset; retry_pr 1 $((WNOW - 1)) pr=12; touch "$SHIM/label-list.fail"
run_cli; run_cli; touch "$SHIM/unlock-12.fail"; run_cli
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM unlock failed" "pr unlock, bound, the PR's unlock fails: logged"
assert_not_contains "$(flog)" "factory:retry kept" "pr unlock, bound, the PR's unlock fails: ... no label is kept for it"
assert_contains "$(logf gh.log)" "--remove-label factory:retry" "pr unlock, bound, the PR's unlock fails: ... factory:retry comes off"
assert_eq "$(rec outcome)|$(rec pr_locked)|$(cat "$SHIM/locked-547")" "needs-you|12|false" \
  "pr unlock, bound, the PR's unlock fails: ... pr_locked stays for the janitor, the issue is unlocked"

# ── the retry drop ──
DROP_CLOSED='{"state":"CLOSED","labels":[{"name":"factory:retry"}]}'
cli_reset; retry_pr 1 $((WNOW + 600)) pr=12
printf '%s' "$DROP_CLOSED" >"$SHIM/issue-state-547.json"; live_547 CLOSED factory:retry
run_cli
assert_contains "$(flog)" "reason=retry dropped: closed" "pr unlock, drop: a closed waiting retry is dropped"
assert_contains "$(logf gh.log)" "$PR_DEL" "pr unlock, drop: ... the PR is unlocked"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)|$(cat "$SHIM/locked-547")|$(rec locked)" "false||false|" \
  "pr unlock, drop: ... the PR and the issue are unlocked, both marks cleared"
assert_not_contains "$(logf gh.log)" "issue edit" "pr unlock, drop: ... still no label touched"
cli_reset; retry_pr 1 $((WNOW + 600)) pr=13
printf '%s' "$DROP_CLOSED" >"$SHIM/issue-state-547.json"; live_547 CLOSED factory:retry
run_cli
assert_eq "$(grep -c -F -- "$PR_DEL" "$SHIM/gh.log")|$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-13")" "1|false|true" \
  "pr unlock, drop: pr_locked (12) is unlocked, pr (13) is not"
assert_not_contains "$(logf gh.log)" "issues/13" "pr unlock, drop: ... 13 is not even read"
cli_reset; waiting_retry 1 $((WNOW + 600)); qff_record_write martinciu/ccpulse 547 pr=12
echo true >"$SHIM/locked-12"; printf '%s' "$DROP_CLOSED" >"$SHIM/issue-state-547.json"; live_547 CLOSED factory:retry
run_cli
assert_not_contains "$(logf gh.log)" "issues/12/lock" "pr unlock, drop: a PR found locked (never marked) is not unlocked"
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "true|false" "pr unlock, drop: ... it stays locked, the issue is unlocked"
cli_reset; retry_pr 1 $((WNOW + 600)) pr=12; touch "$SHIM/unlock-12.fail"
printf '%s' "$DROP_CLOSED" >"$SHIM/issue-state-547.json"; live_547 CLOSED factory:retry
run_cli
assert_eq "$rc" "0" "pr unlock, drop, the PR's unlock fails: exit 0"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM PR unlock failed" "pr unlock, drop, the PR's unlock fails: logged"
assert_contains "$out" "$P outcome=needs-you rc=- reason=retry dropped: closed" "pr unlock, drop, the PR's unlock fails: ... the drop's summary is still printed"
assert_eq "$(rec outcome)|$(rec pr_locked)|$(rec locked)|$(cat "$SHIM/locked-547")" "needs-you|12||false" \
  "pr unlock, drop, the PR's unlock fails: ... pr_locked stays for the janitor, the issue is unlocked all the same"
cli_reset; retry_pr 1 $((WNOW + 600)) pr=12; touch "$SHIM/unlock-547.fail"
printf '%s' "$DROP_CLOSED" >"$SHIM/issue-state-547.json"; live_547 CLOSED factory:retry
run_cli
assert_eq "$(rec pr_locked)|$(cat "$SHIM/locked-12")|$(rec locked)|$(cat "$SHIM/locked-547")" "|false|1|true" \
  "pr unlock, drop, the issue's unlock fails: the PR is unlocked all the same, the issue's mark stays"

# ── the fresh claim ──
# A record an earlier claim left, that no other site has looked at: a dead pass's
# (running), on an issue that no longer carries factory:working. The claim
# starts over, and first takes off the lock it still marks.
FRESH_NOTE="PR comments unavailable"
fresh_claim() {   # fresh_claim → a world whose record marks PR #9 and shows a finding; the run stops, no PR
  wcli; no_pr; claude_says $'stuck\nFACTORY: stopped — Step 3: no idea'
  qff_record_write martinciu/ccpulse 547 outcome=running pr_locked=9 pr_finding="$FRESH_NOTE"
  echo true >"$SHIM/locked-9"
}
fresh_claim; run_cli
assert_contains "$(logf claude.log)" "/mc:factory 547" "pr unlock, fresh claim: the run happens"
assert_order "pr unlock, fresh claim: the PR #9 an earlier claim marked is unlocked after the claim, before the run" \
  "--add-label factory:working" "api repos/martinciu/ccpulse/issues/9/lock -X DELETE" "claude -p"
assert_eq "$(cat "$SHIM/locked-9")|$(rec pr_locked)|$(rec pr_finding)" "false||" "pr unlock, fresh claim: ... the mark and the finding are cleared"
assert_eq "$(told "earlier claim")" "0" "pr unlock, fresh claim: ... nobody is told"
assert_eq "$(grep -c -F -- 'issues/9/lock' "$SHIM/gh.log")" "1" "pr unlock, fresh claim: ... one unlock call"
fresh_claim; touch "$SHIM/unlock-9.fail"; run_cli
assert_contains "$(logf claude.log)" "/mc:factory 547" "pr unlock, fresh claim, the unlock fails: the run still happens"
assert_contains "$(logf osascript.args)" "martinciu/ccpulse#547: PR #9 from an earlier claim is still locked $EM unlock it by hand" \
  "pr unlock, fresh claim, the unlock fails: ... the owner is notified"
assert_eq "$(told "earlier claim")" "1" "pr unlock, fresh claim, the unlock fails: ... one notification for it"
assert_contains "$(flog)" "pass: martinciu/ccpulse#547 $EM PR #9 from an earlier claim is still locked" "pr unlock, fresh claim, the unlock fails: ... logged"
assert_eq "$(cat "$SHIM/locked-9")|$(rec pr_locked)|$(rec pr_finding)" "true||" "pr unlock, fresh claim, the unlock fails: ... the claim's record starts over all the same"
# A record that marks nothing costs the claim no unlock call.
wcli; no_pr; claude_says $'stuck\nFACTORY: stopped — Step 3: no idea'; qff_record_write martinciu/ccpulse 547 outcome=running; run_cli
assert_not_contains "$(between "--add-label factory:working" "claude -p")" "-X DELETE" "pr unlock, fresh claim: no mark -> no unlock call before the run"

# ── orphan recovery ──
PO=$(mk_repo "$T/pl-orph" martinciu/ccpulse)
set_sesh ccpulse "$PO"
OR_WORKING='{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"}]}'
OR_RETRY='{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"},{"name":"factory:retry"}]}'
OR_MERGED='{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"},{"name":"factory:merged"}]}'
pl_orphan() {   # pl_orphan <outcome> <field=value> … → a dead pass's record with those fields; PRs #12 and #13 locked
  clear_fixtures; rm -rf "${QFF_STATE_DIR:?}"; orphan_547; echo true >"$SHIM/locked-12"; echo true >"$SHIM/locked-13"
  qff_record_write martinciu/ccpulse 547 checkout="$PO" project=ccpulse branch=547-fix session_id="$SID" \
    started=1764800000 outcome="$1" "${@:2}"
  reset_logs
}
pl_orphan running pr=12 pr_locked=12; qff_recover_orphans >/dev/null
assert_order "pr orphans: told first, then the PR unlocked, then factory:working off" \
  "--add-label factory:needs-you" "$PR_DEL" "--remove-label factory:working"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "false|" "pr orphans: a dead pass's PR lock is removed, the mark cleared"
assert_not_contains "$(logf gh.log)" "issues/547/lock" "pr orphans: ... the issue was never locked: no call on it"
for oc in needs-you ready; do
  pl_orphan $oc pr=12 pr_locked=12; qff_recover_orphans >/dev/null
  assert_order "pr orphans: a '$oc' record: the label retried, then the PR unlocked, then factory:working off" \
    "--add-label factory:$oc" "$PR_DEL" "--remove-label factory:working"
  assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)|$(comment_line)" "false||" "pr orphans: a '$oc' record: ... unlocked, and the owner is not told twice"
done
pl_orphan running pr=12 pr_locked=12; touch "$SHIM/unlock-12.fail"; qff_recover_orphans >/dev/null
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "pr orphans: the PR's unlock fails -> factory:working stays"
assert_contains "$(flog)" "orphan martinciu/ccpulse#547: unlock failed $EM factory:working kept, retried next pass" "pr orphans: ... logged"
assert_eq "$(rec pr_locked)|$(cat "$SHIM/locked-12")" "12|true" "pr orphans: ... pr_locked stays, for the retry"
rm -f "$SHIM/unlock-12.fail"; reset_logs; qff_recover_orphans >/dev/null
assert_eq "$(comment_line)|$(cat "$SHIM/locked-12")|$(rec pr_locked)" "|false|" "pr orphans: the retry doesn't tell the owner twice, unlocks the PR"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "pr orphans: ... and factory:working comes off"
# Both marked: both are attempted whichever fails.
pl_orphan running pr=12 pr_locked=12 locked=1; echo true >"$SHIM/locked-547"; touch "$SHIM/unlock-547.fail"; qff_recover_orphans >/dev/null
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "false|true" "pr orphans: the issue's unlock fails -> the PR's is still tried (and lands)"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "pr orphans: ... and factory:working stays"
pl_orphan running pr=12 pr_locked=12 locked=1; echo true >"$SHIM/locked-547"; touch "$SHIM/unlock-12.fail"; qff_recover_orphans >/dev/null
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "true|false" "pr orphans: the PR's unlock fails -> the issue's is still tried (and lands)"
assert_not_contains "$(logf gh.log)" "--remove-label factory:working" "pr orphans: ... and factory:working stays"
# pr_locked and pr name different PRs.
pl_orphan running pr=13 pr_locked=12; qff_recover_orphans >/dev/null
assert_contains "$(logf gh.log)" "$PR_DEL" "pr orphans: pr_locked (12) is unlocked"
assert_not_contains "$(logf gh.log)" "issues/13" "pr orphans: ... pr (13) is not touched, not even read"
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-13")" "false|true" "pr orphans: ... 12 comes off, 13 stays"
# A PR found locked (never marked).
pl_orphan running pr=12; qff_recover_orphans >/dev/null
assert_not_contains "$(logf gh.log)" "/lock" "pr orphans: a record without pr_locked -> the PR's lock is left alone"
assert_eq "$(cat "$SHIM/locked-12")" "true" "pr orphans: ... it stays locked"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "pr orphans: ... the orphan is handed off all the same"
# A recorded retry keeps both locks.
pl_orphan retry pr=12 pr_locked=12 attempts=1 retry_at=100 locked=1; echo true >"$SHIM/locked-547"
printf '%s' "$OR_RETRY" >"$SHIM/issue-state-547.json"; qff_recover_orphans >/dev/null
assert_not_contains "$(logf gh.log)" "/lock" "pr orphans: a recorded retry -> no unlock call"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)|$(cat "$SHIM/locked-547")|$(rec locked)" "true|12|true|1" "pr orphans: ... both stay locked and marked"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "pr orphans: ... factory:working comes off as before"
# Already merged.
pl_orphan running pr=12 pr_locked=12; printf '%s' "$OR_MERGED" >"$SHIM/issue-state-547.json"; qff_recover_orphans >/dev/null
assert_order "pr orphans: already merged -> the PR is unlocked before factory:working is removed" "$PR_DEL" "--remove-label factory:working"
assert_eq "$(cat "$SHIM/locked-12")" "false" "pr orphans: ... unlocked"
assert_true "pr orphans: ... and the record is gone" test ! -e "$RECF"
pl_orphan running pr=12 pr_locked=12; printf '%s' "$OR_MERGED" >"$SHIM/issue-state-547.json"; touch "$SHIM/unlock-12.fail"; qff_recover_orphans >/dev/null
assert_contains "$(flog)" "orphan martinciu/ccpulse#547: already merged $EM PR unlock failed" "pr orphans: already merged + a failed PR unlock -> logged"
assert_contains "$(logf gh.log)" "--remove-label factory:working" "pr orphans: ... the label comes off anyway"
pl_orphan running pr=12 pr_locked=12 locked=1; echo true >"$SHIM/locked-547"; printf '%s' "$OR_MERGED" >"$SHIM/issue-state-547.json"; touch "$SHIM/unlock-547.fail"; qff_recover_orphans >/dev/null
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "false|true" "pr orphans: already merged, the issue's unlock fails -> the PR's is still tried (and lands)"
assert_contains "$(flog)" "orphan martinciu/ccpulse#547: already merged $EM unlock failed" "pr orphans: ... the issue's failure is logged as before"
pl_orphan running pr=12; printf '%s' "$OR_MERGED" >"$SHIM/issue-state-547.json"; qff_recover_orphans >/dev/null
assert_not_contains "$(logf gh.log)" "/lock" "pr orphans: already merged, a PR found locked -> left alone"

# ── the janitor ──
# A needs-you record whose PR is not merged: the unlock decision is all the janitor does.
JAN_PR='{"state":"OPEN","headRefName":"547-fix","isCrossRepository":false}'
pl_jan() {   # pl_jan <outcome> <field=value> … → fresh_jan's record at <outcome>, PRs #12 and #13 open and locked
  fresh_jan; qff_record_write martinciu/ccpulse 547 outcome="$1" "${@:2}"
  printf '%s\n' "$JAN_PR" | tee "$SHIM/pr-view-12.json" >"$SHIM/pr-view-13.json"
  echo true >"$SHIM/locked-12"; echo true >"$SHIM/locked-13"
  reset_logs
}
for oc in needs-you ready; do
  pl_jan $oc pr_locked=12; qff_janitor
  assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "false|" "pr janitor: a $oc record that marks the PR (the issue's mark empty) -> unlocked, the mark cleared"
  assert_not_contains "$(logf gh.log)" "issues/547/lock" "pr janitor: ... no call on the issue"
done
assert_eq "$(grep -c -F -- "$PR_DEL" "$SHIM/gh.log")" "1" "pr janitor: ... one unlock call"
# A client attached leaves the record for later: the unlock comes first all the same.
pl_jan needs-you pr_locked=12; attach ccpulse/547-fix; qff_janitor
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "false|" "pr janitor: ... also when the rest of the cleanup is left (a client attached)"
pl_jan needs-you pr_locked=12; touch "$SHIM/unlock-12.fail"; qff_janitor
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 $EM PR unlock failed" "pr janitor: the PR's unlock fails -> logged"
assert_eq "$(rec pr_locked)" "12" "pr janitor: ... pr_locked stays for the next pass"
assert_eq "$(grep -c -F -- "$PR_DEL" "$SHIM/gh.log")" "1" "pr janitor: ... one attempt per record per pass"
fresh_jan; qff_record_write martinciu/ccpulse 547 pr_locked=12; echo true >"$SHIM/locked-12"; touch "$SHIM/unlock-12.fail"; reset_logs; qff_janitor
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 $EM PR unlock failed" "pr janitor: a failed unlock before the cleanup -> logged"
assert_true "pr janitor: ... the record is deleted all the same (never stuck)" test ! -e "$JREC"
# A waiting retry keeps its locks; its issue isn't even read.
pl_jan retry pr_locked=12 attempts=1 retry_at=100; qff_janitor
assert_not_contains "$(logf gh.log)" "/lock" "pr janitor: a waiting retry -> no unlock call"
assert_not_contains "$(logf gh.log)" "issue view 547" "pr janitor: ... its issue isn't even read"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "true|12" "pr janitor: ... the PR stays locked and marked"
# A dead pass: only a closed issue is unlocked.
pl_jan running pr_locked=12
printf '%s' '{"state":"CLOSED","labels":[{"name":"factory:working"},{"name":"factory:merged"}]}' >"$SHIM/issue-state-547.json"; qff_janitor
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "false|" "pr janitor: a dead pass's record on a closed issue -> the PR is unlocked, the mark cleared"
pl_jan running pr_locked=12 locked=1; echo true >"$SHIM/locked-547"
printf '%s' '{"state":"CLOSED","labels":[{"name":"factory:working"},{"name":"factory:merged"}]}' >"$SHIM/issue-state-547.json"; qff_janitor
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")|$(grep -c 'issue view 547' "$SHIM/gh.log")" "false|false|1" \
  "pr janitor: ... both marked: both are unlocked after one read of the issue"
pl_jan running pr_locked=12
printf '%s' '{"state":"OPEN","labels":[{"name":"quick-fix"},{"name":"factory:working"}]}' >"$SHIM/issue-state-547.json"; qff_janitor
assert_not_contains "$(logf gh.log)" "/lock" "pr janitor: a dead pass's record on an open issue -> left to orphan recovery"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "true|12" "pr janitor: ... the PR stays locked and marked"
pl_jan running pr_locked=12; touch "$SHIM/issue-state.fail"; qff_janitor; rm -f "$SHIM/issue-state.fail"
assert_not_contains "$(logf gh.log)" "/lock" "pr janitor: the issue can't be read -> nothing unlocked blind"
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 $EM issue unreadable, lock left for the next pass" "pr janitor: ... logged"
pl_jan running; qff_janitor
assert_not_contains "$(logf gh.log)" "issue view 547" "pr janitor: a dead pass's record that marks nothing -> the issue isn't read"
# Both marked on a needs-you record: neither failure keeps the other from running.
pl_jan needs-you pr_locked=12 locked=1; echo true >"$SHIM/locked-547"; touch "$SHIM/unlock-547.fail"; qff_janitor
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")|$(rec pr_locked)|$(rec locked)" "false|true||1" \
  "pr janitor: the issue's unlock fails -> the PR's is still tried (and lands)"
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 $EM unlock failed" "pr janitor: ... the issue's failure is logged as before"
pl_jan needs-you pr_locked=12 locked=1; echo true >"$SHIM/locked-547"; touch "$SHIM/unlock-12.fail"; qff_janitor
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")|$(rec pr_locked)|$(rec locked)" "true|false|12|" \
  "pr janitor: the PR's unlock fails -> the issue's is still tried (and lands)"
# The owed-label retry (#505) and the PR unlock don't skip or hide each other.
pl_jan needs-you pr_locked=12 owed=factory:needs-you; printf '%s' "$L_RETRY" >"$SHIM/issue-state-547.json"; touch "$SHIM/unlock-12.fail"; reset_logs; qff_janitor
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 $EM PR unlock failed" "pr janitor + owed: the PR's unlock fails -> logged"
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 $EM hand-over finished" "pr janitor + owed: ... the owed labels are finished all the same"
assert_eq "$(jowed)|$(rec pr_locked)" "|12" "pr janitor + owed: ... owed cleared, the PR's mark stays"
pl_jan needs-you pr_locked=12 owed=factory:needs-you; printf '%s' "$L_RETRY" >"$SHIM/issue-state-547.json"; touch "$SHIM/add-label.fail"; reset_logs; qff_janitor
assert_contains "$(flog)" "janitor: martinciu/ccpulse#547 $EM adding factory:needs-you failed, retried next pass" "pr janitor + owed: the label fails -> logged"
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)|$(jowed)" "false||factory:needs-you" "pr janitor + owed: ... the PR is unlocked all the same, the owed mark stays"
pl_jan needs-you pr_locked=12 owed=factory:needs-you; touch "$SHIM/issue-state.fail"; reset_logs; qff_janitor
assert_eq "$(cat "$SHIM/locked-12")|$(rec pr_locked)" "false|" "pr janitor + owed: the issue can't be read for the labels -> the PR is unlocked all the same"
# pr_locked and pr name different PRs; a PR found locked (never marked).
pl_jan needs-you pr=13 pr_locked=12; qff_janitor
assert_contains "$(logf gh.log)" "$PR_DEL" "pr janitor: pr_locked (12) is unlocked"
assert_not_contains "$(logf gh.log)" "issues/13/lock" "pr janitor: ... pr (13) is not unlocked"
assert_eq "$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-13")" "false|true" "pr janitor: ... 12 comes off, 13 stays"
pl_jan needs-you pr=12; qff_janitor
assert_not_contains "$(logf gh.log)" "/lock" "pr janitor: a record without pr_locked -> the PR's lock is left alone"
assert_eq "$(cat "$SHIM/locked-12")" "true" "pr janitor: ... it stays locked"
fresh_jan; qff_janitor
assert_not_contains "$(logf gh.log)" "/lock" "pr janitor: a record with neither mark -> no unlock call"

wcli; clear_fixtures

# ─── section: trust is checked against the PR's lock ──
# After every run and before every resume (untrusted_reason), and once more in
# the merge gate, the pass asks two things about the claim's PR before it reads
# the PR's thread as it is now: what the watcher read on it under the lock (the
# run record's pr_finding), and whether GitHub's own history shows it locked in
# time and never unlocked since (qff_pr_lock_reason). Either one hands the issue
# to the owner, whatever the run said, and never to a retry. These are CLI
# cases (the gate's own are in its section); they sit here because they use
# what the watcher sections define (run_hook, wcli).
echo
echo "quickfix-factory: trust is checked against the PR's lock"

new_world; write_cli_shims; set_sesh ccpulse "$CCO" gruppo "$GCO"; QFF_MERGEABLE_WAIT=0
U="untrusted input since claim"
API_ERR='.is_error = true | .api_error_status = 529'
# tcli → wcli, without the markers a hook of this section left.
tcli() { wcli; rm -f "${SHIM:?}/lifted" "${SHIM:?}/deleted"; }

# ── the record's finding (_qff_pr_finding_reason) ──
fr() { out=$(_qff_pr_finding_reason "${1-martinciu/ccpulse}" "${2-547}" 2>&1); rc=$?; }
tcli; fr
assert_eq "$rc:$out" "0:" "finding: no run record -> none"
qff_record_write martinciu/ccpulse 547 outcome=running pr=12; fr
assert_eq "$rc:$out" "0:" "finding: a record without one -> none"
qff_record_write martinciu/ccpulse 547 pr_finding="PR review by bob"; fr
assert_eq "$rc:$out" "1:PR review by bob" "finding: the record's pr_finding is the reason (rc 1)"
jq -c '.pr_finding = "PR comment by a\nb"' "$RECF" >"$RECF.new" && mv "$RECF.new" "$RECF"; fr
assert_eq "$rc:$out" "1:PR comment by a b" "finding: ... on one line, whatever a hand-edited record holds"
for bad in 'garbage' '"text"' ''; do
  printf '%s' "$bad" >"$RECF"; fr
  assert_eq "$rc:$out" "1:run record unreadable" "finding: a record that can't be read ('${bad:-<empty>}') -> 'run record unreadable', never none"
done
rm -f "$RECF"; ln -s "$T/no-such-record" "$RECF"; fr
assert_eq "$rc:$out" "1:run record unreadable" "finding: a record that is a dangling link -> 'run record unreadable'"
rm -f "$RECF"
fr x 547; assert_eq "$rc:$out" "1:run record unreadable" "finding: a bad repo slug -> 'run record unreadable'"
fr martinciu/ccpulse 5x; assert_eq "$rc:$out" "1:run record unreadable" "finding: a bad issue number -> 'run record unreadable'"
assert_eq "$(logf gh.log)" "" "finding: ... and gh is never asked"
cat >"$T/finding-strict.sh" <<'CHILD'
set -euo pipefail
source "$1"
if ! r=$(_qff_pr_finding_reason martinciu/ccpulse 547); then echo "if=$r"; fi
r=$(_qff_pr_finding_reason martinciu/ccpulse 547) || echo "or=$r"
_qff_pr_finding_reason martinciu/ccpulse 547 >/dev/null || echo "bare=rc$?"
echo end
CHILD
qff_record_write martinciu/ccpulse 547 outcome=running pr_finding="PR review by bob"
out=$("$BASH" "$T/finding-strict.sh" "$LIB" 2>&1)
assert_eq "$out" $'if=PR review by bob\nor=PR review by bob\nbare=rc1\nend' \
  "strict: the finding under 'if ! r=\$(…)', '\$(…) || …' and a bare call guarded by ||: read each time, the script reaches its last line"
printf 'garbage' >"$RECF"
out=$("$BASH" "$T/finding-strict.sh" "$LIB" 2>&1)
assert_eq "$out" $'if=run record unreadable\nor=run record unreadable\nbare=rc1\nend' "strict: ... the same for a record that can't be read"
rm -f "$RECF"
out=$("$BASH" "$T/finding-strict.sh" "$LIB" 2>&1)
assert_eq "$out" "end" "strict: ... and with no record every call is clean in a plain shape"

# ── after a run: the PR's lock ──
# The passing world: GitHub dates the pass's lock 2 s after the PR was opened.
# The run is judged on the issue's lock, thread and edits, then on the PR's
# lock history and thread; the gate asks all of it once more before the merge.
# Both rounds of gh calls are pinned whole (the tick is longer than the run, so
# the loop puts none of its own among them).
# gh_between <a> <b> → between, the gh calls only, a query's text cut off.
gh_between() { between "$1" "$2" | grep '^gh ' | sed 's/ -f query=.*/ -f query=/'; }
TRUST_CALLS="gh $LOCK_READ
gh api repos/martinciu/ccpulse/issues/547/comments --paginate
gh api graphql -f owner=martinciu -f name=ccpulse -F number=547 -f query=
gh $VIS
gh $PR_HIST_Q
gh $VIS
gh api repos/martinciu/ccpulse/issues/12/comments --paginate
gh api repos/martinciu/ccpulse/pulls/12/comments --paginate
gh api repos/martinciu/ccpulse/pulls/12/reviews --paginate"
tcli; CLI_ENV=(QFF_PR_WATCH_TICK=60); run_cli
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "lock check, locked in time: the pass merges"
assert_eq "$(gh_between "gh pr view 12" "gh issue view 547")" "$TRUST_CALLS" \
  "lock check, locked in time: ... the trust checks after the run, whole: the issue's lock, thread and edits, then the PR's lock history, then its thread"
assert_eq "$(gh_between "gh pr checks 12" "gh api repos/martinciu/ccpulse/pulls/12/files")" "$TRUST_CALLS" \
  "lock check, locked in time: ... and the same calls once more at the end of the gate, before the hold rules and the merge"
assert_eq "$(ghc "$PR_HIST_Q")" "2" "lock check, locked in time: ... GitHub's history of the PR is asked for exactly twice"

# The watcher could not lock the PR (the PUT fails for #12 only: the issue's
# own lock is fine). The run says merge-ready and names its PR; gh shows it is
# this run's. Nothing is merged: the owner takes over.
tcli; touch "$SHIM/lock-12.fail"; run_cli
assert_eq "$rc|$(summary)" "0|$P outcome=needs-you rc=0 reason=$U: PR unlocked" \
  "lock check, the PR's lock failed: a merge-ready run is handed to the owner ('PR unlocked')"
assert_not_contains "$(logf gh.log)" "pr merge" "lock check, the PR's lock failed: ... no pr merge"
assert_not_contains "$(logf gh.log)" "pr checks" "lock check, the PR's lock failed: ... the gate is never reached"
assert_contains "$(flog)" "PR watch martinciu/ccpulse#547: PR #12 not locked" "lock check, the PR's lock failed: (the pass's round could not lock it)"
assert_contains "$(logf gh.log)" "$LOCK_PUT" "lock check, the PR's lock failed: (the issue's own lock call went through)"
assert_order "lock check, the PR's lock failed: GitHub's history is asked after the run, once gh showed the PR is this run's" \
  "claude -p" "pr view 12" "$PR_HIST_Q"
assert_eq "$(comments)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: $U: PR unlocked $EM https://github.com/martinciu/ccpulse/pull/12" \
  "lock check, the PR's lock failed: ... the hand-off says why and links the PR"
assert_eq "$(rec outcome)|$(rec pr)" "needs-you|12" "lock check, the PR's lock failed: ... record needs-you, the PR named"
# The thread is not what decides: a stranger's review that is still there
# changes nothing about the reason, the lock comes first.
tcli; touch "$SHIM/lock-12.fail"; set_pr_thread reviews 12 bob; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=$U: PR unlocked" "lock check: the PR's lock is checked before its thread"
# ... and the issue's own checks come before the PR's.
tcli; touch "$SHIM/lock-12.fail"; stranger_comments_during_run; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=$U: comment by bob" "lock check: the issue's thread is checked before the PR's lock"

# Locked, but a minute after the PR was opened (GitHub's two times, not the
# pass's clock): late.
tcli; pr_lock_gap 12 60; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=$U: PR locked late (60 s)" \
  "lock check, locked a minute late: handed to the owner, the reason names the gap"
assert_not_contains "$(logf gh.log)" "pr merge" "lock check, locked a minute late: ... no pr merge"
assert_contains "$(logf gh.log)" "$PR_PUT" "lock check, locked a minute late: (the pass did lock it)"
tcli; pr_lock_gap 12 60; CLI_ENV=(QFF_PR_LOCK_MAX_GAP=60); run_cli
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" \
  "lock check, locked a minute late: QFF_PR_LOCK_MAX_GAP=60 lets it through, after the run and in the gate"

# The lock was on in time and is lifted while the run still works: somebody
# with write access took it off, and whatever was posted since is unknown.
tcli; pr_later; CLI_ENV=(QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_PUSHED=1)
run_hook <<HOOK
poll 30 looks_ge 2 || exit 0
cp "$SHIM/pr-lookup.after" "$SHIM/pr-lookup.json"
"$REAL_GIT_BIN" -C "$CWT" update-ref $CREF HEAD
locked() { [ "\$(cat "$SHIM/locked-12" 2>/dev/null)" = true ]; }
poll 30 locked || exit 0
echo "UnlockedEvent \$(date -u +%FT%TZ)" >>"$SHIM/lock-events-12"
echo false >"$SHIM/locked-12"
touch "$SHIM/lifted"
exit 0
HOOK
run_cli
assert_true "lock check, lifted mid-run: (the watcher had locked the PR, and the lock was taken off while the run was going)" test -e "$SHIM/lifted"
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=$U: PR lock lifted" "lock check, lifted mid-run: handed to the owner ('PR lock lifted')"
assert_not_contains "$(logf gh.log)" "pr merge" "lock check, lifted mid-run: ... no pr merge"

# GitHub's history can't be read: a lock that can't be confirmed is no lock.
tcli; touch "$SHIM/pr-lock.fail"; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=$U: PR lock unavailable" "lock check, the history can't be read: handed to the owner ('PR lock unavailable')"
assert_not_contains "$(logf gh.log)" "pr merge" "lock check, the history can't be read: ... no pr merge"

# Lifted after the run was judged, while the gate read the PR's checks: the
# gate asks GitHub's history once more, and that answer stops the merge.
tcli
printf '#!/opt/homebrew/bin/bash\ncase " $* " in *" pr checks 12 "*)\n  echo "UnlockedEvent $(date -u +%%FT%%TZ)" >>"%s"; echo false >"%s" ;;\nesac\n' \
  "$SHIM/lock-events-12" "$SHIM/locked-12" >"$SHIM/gh.hook"
chmod +x "$SHIM/gh.hook"
run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=gate: PR lock lifted" "lock check, lifted before the merge: the gate refuses ('gate: PR lock lifted')"
assert_not_contains "$(logf gh.log)" "pr merge" "lock check, lifted before the merge: ... no pr merge"
assert_eq "$(ghc "$PR_HIST_Q")" "2" "lock check, lifted before the merge: (the history was clean after the run, and asked for again in the gate)"

# A private repo: its PRs are never locked, and nothing asks whether they were.
tcli; echo PRIVATE >"$SHIM/visibility"; run_cli
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "lock check, private repo: the pass merges a PR nobody locked"
assert_not_contains "$(logf gh.log)" "number=12" "lock check, private repo: ... GitHub's history of the PR is never asked for"
assert_not_contains "$(logf gh.log)" "issues/12/lock" "lock check, private repo: ... (no lock call on the PR)"

# ── after a run: what the watcher read under the lock ──
# Posted, seen, deleted: a stranger reviews the PR as it appears, the watcher
# locks the PR and reads its thread, the stranger's review is gone again before
# the run returns. Every check of the thread as it is then finds it clean; the
# record's finding is what stops the merge.
# seen_then_deleted → the hook: the run pushes and opens PR #12 with bob's
# review already on it (once the loop has taken its baseline), waits until the
# watcher has recorded the PR (its last step, after the read), deletes the review.
seen_then_deleted() {
  pr_later; CLI_ENV=(QFF_PR_WATCH_TICK=0.1 QFF_PR_WATCH_PUSHED=1)
  set_pr_thread reviews 12 bob; mv "$SHIM/reviews-12.json" "$SHIM/reviews.after"
  run_hook <<HOOK
poll 30 looks_ge 2 || exit 0
cp "$SHIM/reviews.after" "$SHIM/reviews-12.json"
cp "$SHIM/pr-lookup.after" "$SHIM/pr-lookup.json"
"$REAL_GIT_BIN" -C "$CWT" update-ref $CREF HEAD
recorded() { [ "\$(jq -r '.pr // empty' "$RECF" 2>/dev/null)" = 12 ]; }
poll 30 recorded || exit 0
rm -f "$SHIM/reviews-12.json"
touch "$SHIM/deleted"
exit 0
HOOK
}
tcli; seen_then_deleted; run_cli
assert_true "finding, posted-seen-deleted: (the review was there when the watcher read the thread, and gone before the run returned)" \
  test -e "$SHIM/deleted" -a ! -e "$SHIM/reviews-12.json"
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=$U: PR review by bob" \
  "finding, posted-seen-deleted: a merge-ready run is handed to the owner, the reason is what the watcher saw"
assert_not_contains "$(logf gh.log)" "pr merge" "finding, posted-seen-deleted: ... no pr merge"
assert_not_contains "$(logf gh.log)" "pr checks" "finding, posted-seen-deleted: ... the gate is never reached"
assert_eq "$(rec pr_finding)|$(sed 's/ .*//' "$SHIM/lock-events-12" | tr '\n' ' ')" "PR review by bob|LockedEvent UnlockedEvent " \
  "finding, posted-seen-deleted: ... the record keeps the finding; the PR was locked once, and unlocked at the hand-off"
assert_not_contains "$(logf gh.log)" "number=12" "finding, posted-seen-deleted: ... decided by the finding, before the lock's history is asked for"
assert_eq "$(grep -c -F -- "pulls/12/reviews" "$SHIM/gh.log")" "1" \
  "finding, posted-seen-deleted: ... the thread was read once, by the watcher: its state after the run decides nothing"
assert_eq "$(comments)" "issue comment 547 -R martinciu/ccpulse --body 🏭 quickfix-factory: $U: PR review by bob $EM https://github.com/martinciu/ccpulse/pull/12" \
  "finding, posted-seen-deleted: ... the hand-off says who and links the PR"
out=$(qff_pr_comment_reason martinciu/ccpulse 12); rc=$?
assert_eq "$rc:$out" "0:" "finding, posted-seen-deleted: (the thread reads clean afterwards: only the finding could tell)"

# A run that names no PR: the PR the watcher recorded is the claim's all the
# same, and so is what it read on it.
tcli; seen_then_deleted; claude_says "FACTORY: stopped $EM Step 3: x"; run_cli
assert_true "finding, PR not named: (the review was read under the lock and deleted during the run)" \
  test -e "$SHIM/deleted" -a ! -e "$SHIM/reviews-12.json"
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=$U: PR review by bob" \
  "finding, PR not named: the reason is the watcher's finding, not what the run said"
assert_not_contains "$(logf gh.log)" "pr view 12" "finding, PR not named: (the run named no PR: gh was never asked whose #12 is)"

# The finding comes before the lock's own answer: a PR locked late, with a
# stranger's review read under that lock and deleted since (the thread as it
# is now has nothing to say, so the reason can only be one of those two).
tcli; pr_lock_gap 12 60; seen_then_deleted; run_cli
assert_true "finding before the lock: (the review was read under the late lock and deleted during the run)" \
  test -e "$SHIM/deleted" -a ! -e "$SHIM/reviews-12.json"
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=$U: PR review by bob" "finding before the lock: it is the reason, not 'PR locked late'"

# The record can't be read when the run is judged (it goes bad once gh has
# shown the PR is this run's): what the watcher found can't be told, so the
# run is not trusted. The pass fails too (exit 1): the record is the factory's.
tcli
printf '#!/opt/homebrew/bin/bash\ncase " $* " in *" pr view 12 "*) echo garbage >"%s" ;; esac\n' "$RECF" >"$SHIM/gh.hook"
chmod +x "$SHIM/gh.hook"
run_cli
assert_eq "$rc|$(summary)" "1|$P outcome=needs-you rc=0 reason=$U: run record unreadable" \
  "finding, the record can't be read: handed to the owner ('run record unreadable'), exit 1"
assert_not_contains "$(logf gh.log)" "pr merge" "finding, the record can't be read: ... no pr merge"
assert_not_contains "$(logf gh.log)" "number=12" "finding, the record can't be read: ... decided before the lock's history is asked for"

# ── an infrastructure failure is retried only with a PR locked in time ──
# The run dies of an API error after it opened its PR (its last text names
# it). With the PR never locked the owner takes over: a resume would work
# against a thread anyone could have written to.
tcli; touch "$SHIM/lock-12.fail"; printf 1 >"$SHIM/claude.rc"
claude_says $'gave up\nFACTORY: needs-you PR #12 '"$EM"' x' "$API_ERR"; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=$U: PR unlocked" \
  "infra + PR never locked: outcome=needs-you, not retry"
assert_eq "$(rec outcome)|$(rec attempts)|$(rec retry_at)" "needs-you||" "infra + PR never locked: ... no retry is recorded"
assert_not_contains "$(logf gh.log)" "--add-label factory:retry" "infra + PR never locked: ... no factory:retry"
assert_contains "$(logf gh.log)" "--add-label factory:needs-you" "infra + PR never locked: ... factory:needs-you"
# The same failure with the PR locked in time: a retry, as before, and both
# locks stay on while it waits.
tcli; printf 1 >"$SHIM/claude.rc"
claude_says $'gave up\nFACTORY: needs-you PR #12 '"$EM"' x' "$API_ERR"; run_cli
assert_contains "$(summary)" "$P outcome=retry rc=1 reason=infrastructure $EM API error 529; resume at " \
  "infra + PR locked in time: outcome=retry, as today"
assert_eq "$(rec outcome)|$(rec attempts)|$(rec pr)|$(rec pr_locked)|$(cat "$SHIM/locked-12")|$(cat "$SHIM/locked-547")" "retry|1|12|12|true|true" \
  "infra + PR locked in time: ... the retry is recorded, the PR and the issue stay locked"
assert_not_contains "$(logf gh.log)" "--add-label factory:needs-you" "infra + PR locked in time: ... no factory:needs-you"
# ... and the next pass confirms that lock from GitHub's history before it
# resumes the run: no second lock call, the resume merges.
printf '%s' "$WAITING" >"$SHIM/issue-state-547.json"; rm -f "$SHIM/claude.rc"; reset_logs
claimed_during_run; claude_says $'resumed\nFACTORY: merge-ready PR #12'; run_cli --issue martinciu/ccpulse#547
assert_order "resume + PR locked in time: the PR's lock is confirmed before the resume" "$PR_HIST_Q" "claude -p --resume"
assert_not_contains "$(logf gh.log)" "$PR_PUT" "resume + PR locked in time: ... it is not locked a second time"
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "resume + PR locked in time: ... the resume merges"
assert_eq "$(sed 's/ .*//' "$SHIM/lock-events-12" | tr '\n' ' ')" "LockedEvent UnlockedEvent " \
  "resume + PR locked in time: ... one lock over both passes, taken off at the merge"
# A failed run that names no PR: the PR the watcher recorded is checked all
# the same (here: locked, but late).
tcli; pr_lock_gap 12 60; printf 1 >"$SHIM/claude.rc"; claude_says 'gave up' "$API_ERR"; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=$U: PR locked late (60 s)" \
  "infra + PR locked late, not named by the run: outcome=needs-you, not retry"
assert_not_contains "$(logf gh.log)" "--add-label factory:retry" "infra + PR locked late, not named by the run: ... no factory:retry"

# ── before a resume ──
# A waiting retry whose record names a PR nobody locked in time (one recorded
# before the factory locked PRs, or after a lock that failed) is handed over
# at the check before the resume: the run is not started again.
tcli; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12; run_cli
assert_eq "$rc|$(summary)" "0|$P outcome=needs-you rc=- reason=$U: PR unlocked" "before a resume, the recorded PR was never locked: handed to the owner"
assert_eq "$(logf claude.log)" "" "before a resume, the recorded PR was never locked: ... no resume"
assert_not_contains "$(logf gh.log)" "$PR_PUT" "before a resume, the recorded PR was never locked: ... and it is not locked now (a late lock proves nothing)"
assert_contains "$(logf gh.log)" "--remove-label factory:retry" "before a resume, the recorded PR was never locked: ... factory:retry comes off"
# The lock was taken off while the retry waited.
tcli; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12 pr_locked=12
pr_hist 12 100 LockedEvent 98 UnlockedEvent 50; echo false >"$SHIM/locked-12"; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=$U: PR lock lifted" "before a resume, the PR's lock was lifted during the wait: handed to the owner"
assert_eq "$(logf claude.log)" "" "before a resume, the PR's lock was lifted during the wait: ... no resume"
# A finding on record (an older one never goes away) stops the resume too.
tcli; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12 pr_locked=12 pr_finding="PR review by bob"
pr_locked_in_time 12; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=$U: PR review by bob" "before a resume, a finding on record: handed to the owner"
assert_eq "$(logf claude.log)" "" "before a resume, a finding on record: ... no resume"

# ── the lookup before a resume ──
# A waiting retry whose record has no PR: its run may have opened one before it
# died of an infrastructure failure, and the watcher had not recorded it. One
# lookup of the claim's PR by its branch comes before the trust checks. It only
# finds: it never locks, so a PR the factory didn't lock in time is handed to
# the owner like a recorded one, and one that was locked in time goes on.
lookups() { ghc 'pulls?head='; }   # PR lookups by head so far
# The PR is found, and nobody locked it in time.
tcli; waiting_retry 1 $((WNOW - 1)); run_cli
assert_eq "$rc|$(summary)" "0|$P outcome=needs-you rc=- reason=$U: PR unlocked" "lookup before a resume, a PR found that was never locked: handed to the owner"
assert_eq "$(rec pr)" "12" "lookup before a resume, a PR found that was never locked: ... it is recorded"
assert_eq "$(logf claude.log)" "" "lookup before a resume, a PR found that was never locked: ... no resume"
assert_not_contains "$(logf gh.log)" "$PR_PUT" "lookup before a resume, a PR found that was never locked: ... and it is not locked now"
assert_contains "$(logf gh.log)" "--remove-label factory:retry" "lookup before a resume, a PR found that was never locked: ... factory:retry comes off"
assert_eq "$(lookups)" "1" "lookup before a resume, a PR found that was never locked: ... one lookup"
assert_contains "$(comments)" "/pull/12" "lookup before a resume, a PR found that was never locked: ... the hand-off links it"
# The PR is found, and it was locked in time (the watcher locked it, the write of `pr` failed).
tcli; waiting_retry 1 $((WNOW - 1)); pr_locked_in_time 12; claimed_during_run; run_cli
assert_order "lookup before a resume, a PR found locked in time: the lookup, then the lock's history, then the resume" \
  "pulls?head=" "$PR_HIST_Q" "claude -p --resume"
assert_not_contains "$(logf gh.log)" "$PR_PUT" "lookup before a resume, a PR found locked in time: ... it is not locked again"
assert_eq "$(summary)" "$P outcome=merged rc=0 reason=merged PR #12" "lookup before a resume, a PR found locked in time: ... the resume merges"
# A recorded PR is never looked up.
tcli; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr=12; pr_locked_in_time 12; claimed_during_run; run_cli
assert_contains "$(logf claude.log)" "[--resume]" "lookup before a resume, a PR on record: resumes"
assert_eq "$(lookups)" "0" "lookup before a resume, a PR on record: ... no lookup at all"
# No PR: the retry goes on, the lookup before the run.
tcli; waiting_retry 1 $((WNOW - 1)); claimed_opens_pr_during_run; printf 1 >"$SHIM/claude.rc"
claude_says $'gave up\nFACTORY: needs-you PR #12 '"$EM"' x' "$UNCH"; run_cli
assert_order "lookup before a resume, no PR: the lookup comes before the resume" "pulls?head=" "claude -p --resume"
assert_eq "$(rec outcome)|$(rec attempts)" "retry|2" "lookup before a resume, no PR: the resume runs (and waits again: an infrastructure failure)"
assert_contains "$(logf gh.log)" "$PR_PUT" "lookup before a resume, no PR: the PR the resume opened is locked beside it"
assert_eq "$(rec pr)|$(rec pr_locked)|$(cat "$SHIM/locked-12")" "12|12|true" "lookup before a resume, no PR: ... recorded, marked, and locked while the retry waits"
# The repo is private: no PR is locked there, so none is looked up.
tcli; waiting_retry 1 $((WNOW - 1)); echo PRIVATE >"$SHIM/visibility"; claimed_opens_pr_during_run; run_cli
assert_contains "$(logf claude.log)" "[--resume]" "lookup before a resume, a private repo: resumes"
assert_eq "$(lookups)" "0" "lookup before a resume, a private repo: ... no lookup before the resume, none after"
# A failed lookup is a miss, like the three of a waiting retry (#505): it counts, and the retry keeps waiting.
tcli; waiting_retry 1 $((WNOW - 1)); touch "$SHIM/pr-lookup.fail"; run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|1" "lookup fails: first miss -> exit 1, still waiting, misses 1"
assert_contains "$(flog)" "$P $EM PR lookup failed, the retry keeps waiting (miss 1 of 3)" "lookup fails: ... logged with its count"
assert_not_contains "$(logf gh.log)" "--remove-label factory:retry" "lookup fails: ... factory:retry stays on"
assert_not_contains "$(logf gh.log)" "--add-label factory:working" "lookup fails: ... nothing is claimed"
assert_eq "$(logf claude.log)" "" "lookup fails: ... no run"
assert_eq "$(notified)" "0" "lookup fails: ... nobody is told below the bound"
run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|2" "lookup fails: second miss -> misses 2"
assert_contains "$(flog)" "$P $EM PR lookup failed, the retry keeps waiting (miss 2 of 3)" "lookup fails: ... logged with its count"
run_cli
assert_eq "$rc|$(rec outcome)" "1|needs-you" "lookup fails: third miss -> handed over, exit 1"
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=retry given up: PR lookup failed (3 passes)" "lookup fails: ... the reason names the lookup"
assert_eq "$(notified)" "1" "lookup fails: ... one notification"
assert_order "lookup fails: ... told first, then factory:retry off" "--add-label factory:needs-you" "--remove-label factory:retry"
assert_eq "$(cat "$SHIM/locked-547")|$(rec locked)" "false|" "lookup fails: ... the issue is given back unlocked"
assert_eq "$(logf claude.log)" "" "lookup fails: ... never a run"
tcli; CLI_ENV=(QFF_RETRY_MISSES=1); waiting_retry 1 $((WNOW - 1)); touch "$SHIM/pr-lookup.fail"; run_cli
assert_eq "$rc|$(rec outcome)" "1|needs-you" "lookup fails, QFF_RETRY_MISSES=1: the first miss gives the wait up"
assert_contains "$(summary)" "reason=retry given up: PR lookup failed (1 passes)" "lookup fails, QFF_RETRY_MISSES=1: ... the reason"
assert_eq "$(notified)" "1" "lookup fails, QFF_RETRY_MISSES=1: ... one notification"
# The count starts over once the retry is re-claimed.
tcli; waiting_retry 1 $((WNOW - 1)); touch "$SHIM/pr-lookup.fail"; run_cli
rm -f "$SHIM/pr-lookup.fail"; no_pr; claude_says "FACTORY: stopped $EM Step 3: x"; run_cli
assert_eq "$(rec misses)" "" "lookup fails, then answers: the re-claim clears the count"
# A lookup that answers wrongly is a failed one (more than one PR with this head).
tcli; waiting_retry 1 $((WNOW - 1))
jq -c '. + .' "$SHIM/pr-lookup.json" >"$SHIM/pr-lookup.two" && mv "$SHIM/pr-lookup.two" "$SHIM/pr-lookup.json"; run_cli
assert_eq "$rc|$(rec outcome)|$(rec misses)" "1|retry|1" "lookup finds two PRs: a miss, as a failed lookup"
assert_eq "$(logf claude.log)" "" "lookup finds two PRs: ... no run"

# A finding on record needs no PR on record to count (a round writes the finding,
# then the PR: the second write may fail). A fresh claim clears it, so it is
# written after the claim, from the run itself.
FIND_HOOK="jq -c '.pr_finding = \"PR review by bob\"' '$RECF' >'$RECF.t' && mv '$RECF.t' '$RECF'"
tcli; no_pr; claude_says "FACTORY: stopped $EM Step 1: x"; during_run "$FIND_HOOK"; run_cli
assert_eq "$(rec pr)|$(rec pr_finding)" "|PR review by bob" "finding without a PR: (the record has the finding and no PR)"
assert_eq "$(summary)" "$P outcome=needs-you rc=0 reason=$U: PR review by bob" \
  "finding without a PR: the reason is the finding, not what the run said"
tcli; no_pr; printf 1 >"$SHIM/claude.rc"; claude_says 'gave up' "$API_ERR"; during_run "$FIND_HOOK"; run_cli
assert_eq "$(rec outcome)|$(rec pr_finding)" "needs-you|PR review by bob" "finding without a PR, an infrastructure failure: the owner takes over"
assert_not_contains "$(logf gh.log)" "--add-label factory:retry" "finding without a PR, an infrastructure failure: ... never a retry"
assert_eq "$(summary)" "$P outcome=needs-you rc=1 reason=$U: PR review by bob" "finding without a PR, an infrastructure failure: ... the reason is the finding"
# The same before a resume: the record of a waiting retry keeps it.
tcli; no_pr; waiting_retry 1 $((WNOW - 1)); qff_record_write martinciu/ccpulse 547 pr_finding="PR review by bob"; run_cli
assert_eq "$(summary)" "$P outcome=needs-you rc=- reason=$U: PR review by bob" "finding without a PR, before a resume: handed to the owner"
assert_eq "$(logf claude.log)" "" "finding without a PR, before a resume: ... no resume"

tcli; clear_fixtures

# ─── sections end here — append new sections ABOVE this line ──

# ─── Summary ────────────────────────────────
echo
echo "─────────────────"
echo "test-quickfix-factory.sh passed: $pass"
echo "test-quickfix-factory.sh failed: $fail"
if [ "$fail" -gt 0 ]; then
  echo
  printf '%s\n' "${fail_msgs[@]}"
  exit 1
fi
exit 0

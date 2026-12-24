# Global Claude Instructions

This file = cross-project rules every machine should follow (committed via the dotfiles repo).
`~/.claude/CLAUDE.local.md` = personal/machine-local notes (untracked, imported below).

## Language — Polish in chat, English in code

- **Chat: Polish.** Everything you say to me in a session (answers,
  questions, option lists, brainstorming, summaries) is in Polish,
  whatever language the repo, its issues or the active skill use.
- **Code: English.** Identifiers, comments, log lines. Text a product
  shows its users follows that product's audience.
- **Issues, PRs, commit messages: by repo visibility.** Public repo:
  English. Private repo: follow its `CLAUDE.md`; when that is silent,
  match its existing issues and PRs; when there are none yet, ask me.
- **Specs and plans:** the repo's issue/PR language. Summarize them for
  me in Polish when you ask for approval.

A repo's own `CLAUDE.md` overrides any layer for that repo.

Why: I think a problem through in Polish, but code and public GitHub
content have other readers. A repo that is English throughout otherwise
pulls the whole conversation into English.

How to apply:

- Visibility: `gh repo view --json visibility -q .visibility`; a repo
  with no GitHub remote counts as private.
- Polish covers prose addressed to me. Text a program reads stays as
  specified: `Closes #N`, label names, a skill's required output line.

## Git and GitHub

- Never add Claude Code as a git commit co-author.
- When pushing a branch to remote, strip the `worktree-` prefix from the
  branch name. Why: local worktree branches are namespaced with `worktree-`
  for the worktrunk/`EnterWorktree` workflow, but the remote should see the
  clean feature-branch name.
- All changes go through a pull request. Never commit or merge directly to
  `main`/`master`: do the work in a worktree (see the policy below) and
  land it via PR. Applies to docs and one-line fixes too. If you find
  yourself on `main`/`master` with uncommitted work, move it into a
  worktree first.

## Worktrees, never branches in the primary checkout

Every change goes through a worktree. The primary checkout (the repo's
own directory, e.g. `~/code/gruppo`) stays on `main`/`master`, clean and
in sync with `origin`. It is never a working copy.

- **New task:** `wt switch --create <branch> --no-cd -y`, then work in
  the path it prints (`.claude/worktrees/<branch>`). Never
  `git checkout -b` / `git switch -c` in the primary checkout, not even
  for a one-line or docs change.
- **Already in a worktree for this task:** keep working there. A
  separate task gets its own worktree, never a branch inside this one.
- **Uncommitted work on `main`/`master`:** `git stash`, create the
  worktree, then `git stash pop` inside it.
- **Primary checkout found on a feature branch** (left over from before
  this rule): say so before starting, and don't add work to that branch.
- **After a PR merges:** fast-forward the primary checkout
  (`git -C <primary> pull --ff-only`) so it matches `origin`.

Why: several primary checkouts are live config. `~/.claude/CLAUDE.md`
links into `~/code/dotfiles`, and `~/.claude/commands/mc` links to
`~/code/gruppo`, so a branch checked out there puts unmerged work into
every session. On 2.12.2026 a `git checkout -b` in `~/code/gruppo` made
an unmerged `/mc:autopilot` change live until its PR merged. When the
primary checkout is always `main`, what's live is what's merged.

## Worktree commands — always `wt`, never `git worktree`

For any worktree operation (create, switch, remove, list) use the
worktrunk CLI (`wt`). Never use `git worktree add`/`remove`/`move`,
and never `rm -rf` a worktree directory by hand.

- Create: `wt switch --create <branch>`
- Remove: `wt remove [<branch>...]`
- Switch / list: `wt switch <branch>`, `wt list`

Why: worktrunk's lifecycle hooks (`pre-start`, `post-start`,
`pre-remove`, `post-remove`, etc.) only fire through `wt`. This
setup relies on them — `[post-start] copy = "wt step copy-ignored"`
carries gitignored content (`.superpowers/`,
`.claude/settings.local.json`, etc.) into new worktrees, and
`[pre-remove] save-shared` runs `wt step copy-ignored` in reverse
to flow gitignored content (specs, plans, anything else gitignored)
back to the primary worktree before deletion. Bypassing `wt`
silently skips both, which usually means lost specs/plans/logs.

How to apply: when a task says "spawn a worktree for X", "switch
to the foo worktree", or "remove/cleanup the worktree", reach for
`wt` first. Cleanup of multiple merged worktrees is `wt list`
(merged ones are dimmed) followed by `wt remove a b c` — there is
no `wt prune` / `wt cleanup`. Only fall back to raw `git worktree`
if `wt` itself is unavailable, and call that out before doing it.

## Worktree cleanup — cheapest-signal-first before `wt remove`

`wt list`'s `⊂` marker is a strict ancestor check (`git branch --merged`).
It misses squash-merges by design, so worktrees that landed on `main` via a
squash-merged PR show as `↑/✗` indefinitely. Worktrunk has a patch-id
fallback (since v0.34, max-sixty/worktrunk#1820) but it only fires when
`git merge-tree` reports a conflict — when `main` has moved many commits
past the squash with no contested lines, the fallback never runs and the
branch stays undimmed.

When deciding whether a worktree is safe to remove (especially one shown
as `↑/✗`), run these checks in cost order. Stop at the first positive
signal — don't run a more expensive check after a cheaper one has already
confirmed merged.

1. **Branch name encodes an issue/PR number** (e.g. `100-legend`,
   `134-preserve-scroll`) — extract the leading number `N`.
2. **Local commit-message grep (instant)** —
   `git log main --oneline --grep '#<N>' -1`. Squash-merged PRs land on
   `main` with `(#<PR-number>)` in the subject and often `closes #<N>` in
   the body. A hit ⇒ the work is in main.
3. **Local ancestor check (instant)** —
   `git branch --merged main | grep <branch>`. Catches non-squash merges
   (rebase, fast-forward, merge-commit). Redundant with the `⊂` marker
   but cheap enough to run as a sanity check.
4. **GitHub issue state (one API call, ~200ms)** —
   `gh issue view <N> --json state,closedAt`. Closed ⇒ likely merged
   but not authoritative (issues close for "won't fix" / "duplicate" too).
5. **GitHub PR state (one API call, ~200ms)** —
   `gh pr list --head <branch> --state merged --limit 1`. Authoritative
   on whether a PR with this branch ref was merged.
6. **Patch-id equivalence (local, slowest)** —
   `git cherry main <branch>`. All commits prefixed `-` ⇒ squash-merged
   via patch-id matching. The final fallback — catches squash-merges
   even when no PR-number convention exists in the commit subject.

Once a positive signal is found, proceed with `wt remove <branch>` per
the always-`wt` rule above. If all six checks fail, the worktree
contains unmerged work — surface the local commits to the user before
removing anything.

Why: cheap local greps are ~10ms each; `gh` API calls are ~200ms each.
For a `wt list` of 30 stale worktrees, running steps 1–3 across all of
them costs <1s total and catches the common case (squash-merged with PR
number in the subject). Reserve the network checks (4–5) and the
heavier `git cherry` scan (6) for branches that survive the cheap pass.

## Exploration scope — ignore other worktrees

When exploring a repo (Read, Grep, Glob, or shell `find`/`rg`), never
descend into `.claude/worktrees/`. Those directories are isolated checkouts
of the same repo used for parallel task work — they are not additional
source. Reading them duplicates results, pollutes search output with stale
branches, and risks acting on code from an unrelated task.

How to apply:

- Skip `.claude/worktrees/**` when listing files, grepping, or globbing.
- When running `rg`/`find` via Bash, exclude the path explicitly
  (`rg --glob '!.claude/worktrees'`, `find . -path ./.claude/worktrees -prune -o ...`).
- If a search legitimately needs to span worktrees (rare — usually only
  when comparing branches), say so first and confirm before proceeding.

## Planning artifacts (Superpowers, Compound Engineering, etc.)

- All specs, plans, and design docs go in `.superpowers/` (e.g.
  `.superpowers/specs/`, `.superpowers/plans/`). `.superpowers/` is
  gitignored — these are never committed.
- Never write to `docs/superpowers/`. Superpowers skills default to that
  path, but it is wrong here.
- Worktree directory: `.claude/worktrees/` (project-local; gitignored).

## Issue tracking — GitHub, not beads

When I say "create a card" / "open an issue" / "track this as work", that
means a **GitHub issue** (`gh issue create`), **not** a bd issue
(`bd create`). Beads is reserved for tracking the `/mc:*` slash-command
workflow (mc:brainstorm → mc:execute → mc:fix → mc:review → mc:workflow),
not general task planning.

Why: planning, feature scoping, follow-ups, and cross-tool work all live
in GitHub — that's where conversation history, labels, milestones, and
PR linkage are. A planning card filed into beads is buried: invisible to
collaborators (typical stealth-mode init), can't be linked cleanly from
a PR, and doesn't show up in `gh issue list` / `gh dash`.

How to apply:

- Default to `gh issue create` for any planning / follow-up / "this
  should be tracked" ask. Match the project's existing issue style (one
  emoji in title, structured body with emoji-prefixed headings/bullets)
  and reference parent issues with `Parent: #N`.
- Classify every follow-up issue (a deferred review finding, or an
  out-of-scope concern found mid-PR) as one of:
  - **`quick-fix`** — no brainstorm needed: the whole issue can be done
    inline as one PR, with no open design decision. The body carries the
    fix sketch: `file:line`, Observed, Expected. Label it `quick-fix`.
  - **needs brainstorm** — an open design question or unclear intent;
    the body names the question. Never label it `quick-fix`.

  If the repo has no `quick-fix` label, create it first; never modify an
  existing one:

  ```sh
  gh label create quick-fix --description "No brainstorm needed — the whole issue can be done inline as one PR"
  ```

  Why: `/mc:autopilot` skips the brainstorm only for issues carrying
  that label, so a missing label always costs a conversation and a wrong
  one skips a needed one.
- Use `bd create` only when the work is explicitly part of an `/mc:*`
  flow — a brainstorm spawning child tasks, an execute step needing a
  sub-issue, a fix queued for `mc:fix` to pick up.
- Dupe-check before creating: skim `gh issue list --state=all --search
  "<keyword>"`. `bd search` queries a different (per-project, stealth)
  store and won't surface GitHub issues.

## quickfix-factory questions

When I ask what the factory is doing, what waits for me, or what it did /
how long / how much: run `quickfix-factory status --json` or
`quickfix-factory report [--since …] --json` and answer from that, in my
language. A `retry` with `after_unpause` on a paused factory waits for me
too: it resumes once I remove the pause file (`paused_reason` says why it
paused). Never start a pass, `install`, or touch its labels to answer.
The factory runs only on the Studio: on another Mac only `waiting` and
`quota` (account-wide, through that Mac's ccpulse) are real (logs, lock,
agent, the pause, `retry`, the `label_owed` rows of `waiting` and the
queue's eligibility are that Mac's), so say so instead of answering from
the rest.

## Web search tool routing

Web search happens almost only in the `notes` vault (99.5% of Exa, Tavily,
Brave and SerpApi calls since 2026-09-01), so the full routing rule lives
in `~/code/notes/CLAUDE.md` (moved 2026-10-24). Anywhere else, search with
the vault's script, not with WebSearch or a hand-written curl. It runs from
any directory and gets the API keys itself:

- **Search** → `python3 ~/code/notes/.claude/scripts/web.py szukaj 'query'
  'another query'`: Exa's free pool, then its paid one ($0.007 per query),
  then Keenable. Put a query with an apostrophe in a file, one per line,
  and pass `--plik FILE`. Exit code 3 → Tavily.
- **Read a page or a PDF** → `web.py czytaj URL [--grep PATTERN]`. The full
  text stays in a file, so reading on doesn't fetch the page again.
- **Reddit** → `web.py reddit 'query'`, and `web.py czytaj URL` for a
  thread. Not Tavily: since 2026-12-14 it returns an empty list for
  `reddit.com` with no error, which reads as "no threads".
- **Crawl, site map** → Tavily (`tvly`).

No personal data in queries: Keenable may train on anonymized usage data.

Why the script: this section used to give a curl recipe, and on 2026-12-24
a session in another repo ran all 10 of its searches through WebSearch.

On a machine without the vault's git clone (Obsidian Sync skips `.claude/`):
Exa (`POST https://api.exa.ai/search`, curl through `fish -lc`, keys in
`~/.config/fish/conf.d/99-secrets.fish`; a `402` on `$EXA_API_KEY` →
retry with `$EXA_PAID_API_KEY`, then Tavily). Reddit there:
`POST https://api.keenable.ai/v1/search/public` with an
`X-Keenable-Title: <app name>` header and the body
`{"query": …, "site": "reddit.com"}`; no key needed.

## Superpowers in auto mode

Auto mode doesn't relax Superpowers' clarifying-question phase. When a
Superpowers skill (`brainstorming`, `writing-plans`, etc.) is active,
ask every clarifying question the skill prescribes — one at a time —
before proposing a design, approach, or plan. Don't bundle questions,
don't shortcut to a recommendation, don't assume on the user's behalf.
Auto mode's "prefer action, make reasonable assumptions" applies to
mechanical execution, not to intent gathering.

## Plan execution — SDD vs inline

When a plan is ready to execute, choose between Subagent-Driven Development
(SDD: a fresh subagent per task with two-stage review) and inline execution
(run the tasks directly in the current session). Don't default to SDD just
because Superpowers labels it "recommended" — that label is generic.

- **Pick inline when** most tasks are mechanical edits where the plan
  dictates the exact bytes (TOML/YAML/HTML fragments, single-line config
  changes, dotfiles, cheatsheet updates), constrained to one or two files
  per task with no branching judgment, or sensitive to working-directory
  discipline (worktrees, monorepos with multiple checkouts) — a fresh
  subagent can't inherit your `cd` context.
- **Pick SDD when** most tasks are real code with logic, tests, and
  multi-file integration; roughly 50–300 lines of new/changed code per
  task with judgment calls the plan doesn't fully specify; and quality
  matters enough that two-stage review (spec compliance, then code
  quality) earns its cost.
- **Mixed plan:** do the first task inline to feel out the profile, then
  switch to SDD only if subsequent tasks are heavier than the first.

State the choice and the reason in one sentence before starting
("Inline — Tasks are TOML/HTML edits with bytes specified" / "SDD —
each task is ~150 lines of TS with branching logic"). Forces honesty
about the call.

Why: SDD's value is fresh per-task context plus quality gates on judgment.
Mechanical dotfiles/config work has no judgment surface for "code quality
review" to assess, and the subagent's fresh context drops the working-
directory discipline the controller is carrying — which is exactly the
discipline that matters most in a worktree-heavy setup.

### Task reviews always run on Opus

In SDD, dispatch every task review with `model: "opus"`, whatever the
diff's size. This overrides the skill's "Model Selection", which allows a
mid-tier reviewer. Implementers and scoped re-reviews of small fixes
still follow the skill.

Why: the weekly limit no longer binds, so a cheaper reviewer saves
nothing I need. It isn't a fix for a measured miss: on the one PR checked
(24.12.2026), the final Opus review found nothing important that the
task reviews hadn't raised. The price is time, a median of ~4 min per
review against ~1 on Sonnet.

## Advisor — not inside subagents

Subagents don't call the `advisor` tool. The controller session reviews
their output, and the controller's own advisor checks it before the
answer. Exception: the brief asks for it explicitly ("call the advisor
before handing back"), because the subagent's output goes out without
the controller reviewing it, or because the subagent is a single
critical verification. Even then, skip it in mechanical phases: push,
PR description, applying edits a plan or a review dictates.

Why: the cost is time, not money. Measured 7–21.12.2026 across all
repos, 181 advisor calls inside subagents took 7.5 h of waiting (median
~2 min each), and a substantive fix followed 13% of them, against 32%
in main threads, where the advisor already reviews the subagent's
report.

How to apply: in every subagent brief, put "don't call the advisor"
next to "do it yourself, don't spawn agents". An explicit line works:
four reviewer subagents briefed that way made zero advisor calls
(21.12.2026), while six of eight briefed without it called it anyway.
This rule lives here, not in one repo, because 81 of the 181 calls came
from outside the notes vault, most of them from issue worktrees in
dotfiles.


## Language runtimes — preferred install methods

For Python, Ruby, Rust, and Node, prefer the **specialized tool** if it
offers something `mise` can't replicate; otherwise use `mise`.

- **Rust → `rustup`**. Toolchain channels (stable/beta/nightly), components
  (`clippy`, `rustfmt`, `rust-analyzer`), and `rust-toolchain.toml`
  per-project pinning. `mise`'s rust plugin wraps `rustup` anyway and
  loses the ergonomics.
- **Python → `uv` (preferred) or `mise`**. `uv` covers the whole Python
  lifecycle: installs interpreters, runs scripts (`uv run`), manages
  projects (`uv init` / `add` / `sync`), installs CLIs (`uv tool`),
  provides a pip-compatible surface (`uv pip`). 10–100× faster than
  `pip`. Use `mise` only if consistency with other runtimes outweighs
  `uv`'s lifecycle wins.
  - **Global `python3` on PATH:** `uv python install <ver> --default`
    drops `python` / `python3` / `python3.<minor>` symlinks into
    `~/.local/bin`. Without `--default`, uv interpreters are reachable
    only through `uv run` / `uv tool`, and bare `python3` falls through
    to Apple's 3.9.6 (EOL Oct 2025).
  - **Apple's `/usr/bin/python3`** is system-only — used by macOS
    internal scripts (Xcode, launchd, App Bundles). Leave it physically
    untouched. After `--default` it stops being the PATH default;
    reach it by full path if a system tool needs it.
  - **No system `pip`.** Inside a project: `uv add` (modifies
    `pyproject.toml`) or `uv pip install` (pip-syntax shim). One-off
    script: `uv run --with <pkg> script.py`. One-off CLI: `uvx <cli>`.
    Never need `pip3` on PATH.
- **Node → `mise`**. No specialized Node manager offers materially more.
  `fnm` is faster but offers nothing else; `nvm` is shell-script-slow.
- **Ruby → `mise`**. Same logic. `rbenv`/`chruby` are good but offer
  nothing `mise` doesn't.

### Anti-patterns — avoid

- ❌ `brew install python` / `brew install python@3.x` (except as a
  transitive dep of another formula like `platformio`).
- ❌ `brew install rust` / installing `rustup-init` and ignoring its
  toolchain machinery afterwards.
- ❌ Mixing `nvm` + `mise` (PATH conflicts, double-shimming).
- ❌ `pipx` once `uv` is available — `uv tool install` supersedes it.
- ❌ Installing Python-based CLIs via `brew` when `uv tool install <cli>`
  works (e.g. `httpie`, `yt-dlp`, `aws-cli`, `platformio`). Brew formulas
  pin a specific brew Python and force a parallel Python stack.
- ❌ Apple's `/usr/bin/python3` for development — frozen at 3.9.6,
  EOL Oct 2025, PEP 668 lockdown blocks system-wide `pip`.
- ❌ System `pip` / `pip3` on PATH — superseded by `uv add` and
  `uv pip` inside venvs.

How to apply: when adding/upgrading a runtime or a Python CLI, default
to the row above. If a brew formula hard-depends on a brew Python
runtime, prefer reinstalling the tool via `uv tool install` and
removing the brew formula instead of carrying both Python stacks.

## Shell preferences

Fish is the only shell I want to maintain config for. When a task involves
adding or modifying shell config (completions, aliases, functions, prompt
glue, hooks), do it in fish only — do not write a parallel zsh version,
do not "port to zsh later", do not suggest it. Existing zsh config stays
working but is in maintenance mode; don't extend it.

How to apply: when asked to add a shell-level feature, write the fish
version and stop. If a project-level CLAUDE.md still references zsh
parity (e.g. dotfiles/CLAUDE.md), follow the user's per-project guidance
but default to fish-only when the project rule is silent.

## Computer use — background by default, full screen only after my "okej"

Since Claude Code 2.1.340 computer use (`mcp__computer-use__*`) has two
modes, and only the second one takes the computer away from me:

- **Background** (`app_*` tools): you act inside one app's window, which can
  be covered or on another Space. My cursor, keyboard and frontmost app stay
  mine.
- **Full-screen control** (`request_full_control`, then `screenshot`,
  `left_click`, `computer_batch` and the like): you drive my real mouse,
  keyboard and window focus. If I keep working meanwhile, we fight over the
  cursor, and my non-granted frontmost app comes back as a black screenshot.

Background is the default. Ask for full-screen control only for a step that
no `app_*` tool can do, and say which step that is.

**In the background:** say in one line which app you're working in and that I
should leave that app alone, then start without waiting for a reply. Say when
you're done with it. No pop-up.

**Before full-screen control,** and always when a session has no `app_*`
tools:

- Before the first click or keystroke of **every** full-screen block
  (later blocks in the same session too), tell me you're taking over the
  screen, roughly for how long and what for, and that I shouldn't touch
  the mouse or keyboard. Then end the turn and wait. Start only after I
  reply "okej" (or an equivalent yes).
- After the last action, say on its own line that you're done and I can
  use the computer again. I may have walked away from the terminal, so at
  the same time show a pop-up with a sound (Bash with `run_in_background`,
  so it doesn't block the turn; it stays until I click OK):

  ```bash
  afplay /System/Library/Sounds/Glass.aiff & osascript -e 'display dialog "Skończyłem klikać. Możesz używać komputera." with title "Claude Code" buttons {"OK"} default button "OK" with icon note giving up after 600'
  ```

Shell commands, reading files and waiting on a copy don't touch the screen
and need no announcement.

Why: on 14.11.2026, while Claude was setting up a ChronoSync task, I
switched to the terminal mid-clicking because nothing told me the screen
was in use. Nothing broke, but it could have. Background mode removes that
conflict: on 16.12.2026 Claude clicked through Calculator on another Space
while I kept using the mouse in other apps.

@~/.claude/CLAUDE.local.md


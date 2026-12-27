# dotfiles — Claude Code instructions

Personal multi-theme, multi-font setup for Ghostty + tmux + vim + fish.
`theme-set` swaps 12 themes (Solarized Dark / Catppuccin Mocha·Frappé·Latte /
Dracula / Gruvbox / Tokyo Night Storm / Nord / Rose Pine·Moon / Everforest /
Kanagawa Wave);
`font-set`
swaps 17 Nerd Fonts. Both switch live. Solarized Dark + JetBrains Mono are the
bootstrap defaults. See "Switchable themes" / "Switchable Ghostty fonts" below.

## Conventions — don't drift from these

- **Manual symlinks via `bootstrap.sh`.** No `stow`/`chezmoi`. Tools whose
  `~/.config/<tool>/` holds only tracked content get whole-dir symlinks
  (`link`); tools mixing tracked + machine-local/runtime state (fish, nvim,
  worktrunk, lnav, sesh) use the **mixed-dir pattern**: real dir, per-file
  symlinks for tracked entries, real files for the rest. Helpers:
  `prepare_real_dir` + `rescue_in_repo` + `link_tracked_entries`
  (iterates `git ls-files` — untracked/gitignored never link; skips
  `*.template`) + `seed_local`. Legacy whole-dir symlinks migrate
  automatically on next run; `rescue_in_repo` heals symlinks-into-repo
  and warns when repo-side + `$HOME` copies both exist (#370). Smoke:
  `scripts/test-bootstrap-linking.sh`.
- **Bash scripts target bash 5.** Shebang `#!/opt/homebrew/bin/bash`; Apple
  Silicon only (`brew bundle` runs first). `mapfile`/`declare -A`/`wait -n`
  OK. No bash-3 shims.
- **Fish is the primary shell**, config in `.config/fish/` (mixed-dir):
  `config.fish` + `functions/` symlinked, `conf.d/` and `completions/` are
  real dirs with per-file symlinks. `config.fish` is empty; concerns split
  into ordered `conf.d/<NN>-<concern>.fish`: `00-env`, `10-colors`, `15-local`
  (untracked), `20-mise`, `25-prompt` (starship), `30-aliases`,
  `35-abbreviations` (git-flow abbrs), `40-plugins` (fzf/zoxide/wt),
  `45-atuin`, `99-secrets`
  (untracked). `15-local`/`99-secrets` are real files
  seeded from `.template` companions. `completions/`: `s.fish`/`wt.fish`
  tracked, machine completions real. Smoke: `scripts/test-fish-loads.sh`.
- **`atuin` owns Ctrl-R only** (`45-atuin.fish`, loaded after fzf so its
  rebind wins). `--disable-up-arrow` keeps Up on fish's native history. Sqlite
  at `~/.local/share/atuin/history.db` (machine-global). Picker:
  `filter_mode=global`, `enter_accept=false` (Enter pastes, Tab runs), ANSI-
  palette theme (auto-adapts, no `theme-set` coupling). Failed commands shown,
  not hidden. Revert: delete the file. First run: `atuin import fish`.
- **`Brewfile` installed by bootstrap** unconditionally before symlinks;
  aborts on failure. **`Brewfile.local`** (gitignored, optional) is a
  machine-local overlay bundled right after, for packages wanted on one
  machine only; absent ⇒ skipped (no-op).
- **Global gitignore symlinked from `.gitignore_global`** → `~/.gitignore_global`.
  Cross-repo never-commit set (Claude state, `.superpowers/`, `.autonomo/`).
  Don't add language patterns — those belong in per-language `.gitignore`.
- **tmux status bar hand-rolled** (`.config/tmux/tmux.conf`, Solarized base16,
  no theme plugins). Each **pin** uses a unique Solarized accent (session=blue,
  active window=green, git chips=violet/yellow, PR=orange, usage-cost=red);
  new pins pick an unused accent (magenta/cyan). Palette reuse across left (usage cluster)
  and right (git chips) clusters is by design — positional, not paired.
  Mode/message/border/inline colors aren't pins.
- **Bar and cap grounds are `bg=default`, never `@color_bar_bg`** (tmux.conf,
  `tmux-status-right`, `tmux-claude-usage`). Ghostty's `background-opacity`
  applies only to the default background, so an explicit hex composites opaque
  and reads as a seam. `@color_bar_bg` stays a hex — it's still the
  *foreground* on the yellow chips. **`message-style`/`message-command-style`
  are the deliberate exception**: tmux 3.7 draws messages *over* the bar, so
  they need `fill=` to clear it, and `fill` must be a **real colour** —
  `fill=default` parses and round-trips through `show -g` but paints nothing
  (renders byte-identical to no `fill` at all). `fill=#{@color_deep_bg}` goes
  opaque across the bar, but only while a message or the `prefix :` prompt is
  up, so it's transient, not a standing seam. `width=` bounds the message
  *text*, but on this config it did not bound the fill (checked at `50%`
  and at fixed columns, prompt and message alike), so it can't be used to
  spare the chips — a barer config bounded it, so don't assume either way.
- **SSH indicator on the session chip** (`tmux-ssh-indicator`). Walks each
  client's parent chain via `ps -o ppid=,ucomm=`, shows a globe glyph when an
  ancestor is `sshd` or `mosh-server` (same glyph — the pin means "remote
  client attached").
  **Use `ucomm`, not `comm`** (comm renders sshd's argv and
  never basename-matches).
- **`moshi-theme` exports the active theme to the Moshi iPhone terminal**
  (fish fn; `moshi-theme [<name>] [--qr]`). Payloads come from committed
  `.config/themes/moshi-<slug>.json` (Moshi v1), generated by
  `scripts/build-moshi-themes.py` from Ghostty.app's **bundled** palettes
  (repo `theme-*.ghostty` files only hold `theme = <Name>` pointers +
  overrides, which win — e.g. solarized selection). Prints a tappable
  `moshi://theme?d=<b64>` deep link (works from Moshi over mosh), pbcopy's
  the `moshi-theme:<b64>` string; `--qr` renders via `qrencode` (Brewfile).
  Import is manual on the phone (no push API). Generator needs Ghostty.app;
  the committed JSONs keep the fn working everywhere else. **Out of sandbox
  scope** (phone pairs with the Mac). Smoke: `scripts/test-moshi-theme.sh`.
- **tmux PR pin** in `status-right` (`tmux-status-right` → `tmux-pr-detect`,
  stale-while-revalidate cache around `gh pr view`, TTL 60s). Orange chip
  ` #<num>` when a PR exists (OPEN or DRAFT); `<prefix> P` opens it on web.
  Cache key uses `git-common-dir` so worktrees share entries. First call after
  a branch switch shows nothing; next 5s tick renders (never blocks on `gh`).
- **tmux Claude usage cluster** — **hidden since 2026-11-03** (usage shows in
  ccstatusline; original `status-left` kept commented out in tmux.conf).
  ccstatusline's yellow 7d chip is a `custom-command` reading
  `ccpulse status --json`, not the built-in `weekly-usage` widget: that one
  polls the usage API itself and shows `[Timeout]` whenever another statusline
  process holds its in-flight fetch lock with no usable cache (fresh sessions,
  before Claude Code sends `rate_limits`). ccpulse keeps the one shared
  usage-API cache + 429 backoff, warmed by the `Stop` hook. The chip body comes
  from `.config/ccstatusline/bin/ccpulse-weekly`, which pipes the statusline
  JSON ccstatusline hands it into `ccpulse status --stdin --json` (`--stdin`
  only when stdin isn't a terminal, so a manual run still works): ccpulse
  stores the payload's `rate_limits` as fresh 5h/7d numbers with no API
  request, and while they're fresh it asks the usage API at most every 30 min
  instead of every 3. Past 1h of quota age
  (`quota_updated_at`) the script appends a Nerd Font hourglass (U+F252) + age
  (`25%  3h`, `2d`), since ccpulse serves its last cache through 429
  streaks; prints `?` when ccpulse has no 7d quota. Smoke:
  `scripts/test-ccstatusline-weekly.sh`. In
  `status-left` (`tmux-claude-usage`, parses
  `ccpulse status --json --index` each 5s tick; `--index` tails new JSONL so
  throughput is live). Two always-on chips: violet 7d weekly + yellow
  5h block, each showing `<pct>%` + reset, plus a red cost chip rendered
  **after** the 5h block when ccpulse reports throughput. Overreach decoration
  (fire + projected %) when `projection.<window>.will_overreach` **and**
  `projection.<window>.confidence != "low"` — a low-confidence projection
  (noisy early-window extrapolation) neither decorates nor auto-expands;
  default-to-ok when the field is absent (older ccpulse). 7d chip auto-expands
  at pct≥80 or on a trusted overreach. The red cost chip shows `$xx/h` (plain
  text, no glyph) from `throughput.cost_per_hour_usd` (`LC_ALL=C printf
  '$%.0f/h'`, rounded, `$0/h` when idle); the 5h chip's right cap fuses into
  it. Graceful degradation: missing `projection` keeps the cluster (drops the
  decoration); missing `throughput` drops the red cost chip (5h closes straight
  into the bar); missing any of the 3 core fields hides it atomically (an idle 5h — `minutes_to_reset: null` — drops just the 5h reset suffix, not the whole cluster, #339).
- **tmux prefix `C-a`** (`C-Space` clashes with macOS input-source switch).
  Pane nav `<prefix> h/j/k/l`; splits `|` `-`. **Cycling pairs are
  single-canonical** (one combo per motion): windows `,`/`.`, sessions
  `Tab`/`S-Tab`/`Space`, reorder `<`/`>` (`swap-window -d`). Defaults
  `n`/`p`/`(`/`)`/`L` unbound; the `C-p`/`C-n` unbinds must run *after* tpm
  (the plugin re-applies them). All `-r` for repeat.
- **tmux-fingers** (`Morantron/tmux-fingers`, TPM): `<prefix> F` copy-mode,
  `<prefix> J` jump-mode. Hint mode: `Ctrl+letter`=open, `Shift+letter`=paste,
  `Tab`=multi-select. Hint colors use ANSI palette refs (auto-adapt). Custom
  patterns: `worktree-…` branches, `#\d+` refs. Fresh machine: after
  `prefix+I` pick "Build from source" (`crystal` is in Brewfile).
- **TPM is the tmux plugin manager.** Loaded: `tmux-sensible`,
  `tmux-sessionx`, `tmux-fingers`. Status bar is hand-rolled; don't remove
  TPM. No session persistence — resurrect/continuum removed (#376): a
  reboot ends sessions; sessionx/`s` recreate them on demand. Smoke:
  `scripts/test-tmux-conf-shape.sh`.
- **OSC 8 hyperlinks pass through tmux** via two `terminal-features`
  `:hyperlinks` entries — without them Claude Code's file-ref links don't
  render. `file://` routing uses macOS defaults (no `duti`).
- **OSC 52 clipboard over mosh** needs the `xterm-256color:Ms=…52;c…`
  `terminal-overrides` entry: tmux sends `52;;` (empty selection), mosh-server
  1.4.0 forwards only `52;c;`. Keep `%p1%.0s` — the shorter recipe lands as
  `Ms: [missing]` on tmux 3.8. Existing clients keep their old caps; it applies
  on (re)attach. Check: `tmux show-messages -T` → `Ms` contains `52;c`.
- **Option key split: left = Alt, right = Polish.** `macos-option-as-alt = left`
  routes left-Option to ESC-prefixed "Alt+key" sequences (atuin / readline /
  nvim / tmux read these); right-Option still types Polish diacritics. Not
  `right_cmd` (Ghostty rejects sided modifiers; `key-remap` drops the byte).
  Companions: `set -g extended-keys on` (tmux, so modifier+arrow CSI reaches
  inner apps) and `keybind = alt+arrow_left/right=unbind` (Ghostty, so its
  word-jump doesn't shadow tmux pane-resize). Trade-off: no Polish in Ghostty
  via left-Option; use Alt+b / Alt+f for word-jump. Smoke:
  `scripts/test-ghostty-config.sh`.
- **Ghostty background image excludes glass.** `.config/ghostty/bg/fog.jpg`
  is tracked; `bootstrap.sh` symlinks the whole `bg/` entry like any other
  tracked path. `background-image-fit = cover`, because the default `contain`
  letterboxes the theme background whenever the image aspect ratio misses the
  window. **`background-blur` must stay `false`:** with `macos-glass-clear`
  the image never renders at all. The renderer's last step is
  `rgba *= in.bg_color.a` (`src/renderer/shaders/shaders.metal`,
  `bg_image_fragment`) and glass drops the terminal's own background alpha to
  zero so the system glass layer shows through, which multiplies the image
  away whatever `background-image-opacity` says. `background-opacity = 0.92`
  is innocent - both established 18.09.2026 by A/B of two live instances.
  Opacity `0.25` is measured, not taste: blended over the Everforest ground
  the brightest 1% of cells still hold 5,5:1 against the foreground, and this
  image keeps the WCAG AA floor (4,5:1) up to 0.42; busier photos top out
  near 0.22, so re-measure before swapping one in. The image is per-terminal
  and duplicated in VRAM per terminal (~19 MB at 2560x1871), so ship
  wallpapers at display width, not source width. Smoke:
  `scripts/test-ghostty-config.sh`.
- **Sesh config split: shared + machine-local.** Repo tracks
  `.config/sesh/sesh.toml` (`Home` session + `import` of `sesh.local.toml`).
  Machine sessions go in the untracked local file (seeded from template). Don't
  drop the `import` line (sesh hard-errors on missing imports). Sesh isn't the
  picker — `tmux-sessionx` is.
- **tmux-sessionx is the session picker** (`<prefix> t`; clock-mode →
  `<prefix> T`; TPM `omerxx/tmux-sessionx`). 70%×70%, sources tmux +
  tmuxinator, zoxide off, filter-current on. Zoxide still loaded for `z`-cd
  (`_ZO_EXCLUDE_DIRS` blocks `~`, Downloads, .config, Library).
- **`<prefix> s` (tmux's own chooser) shows Claude state.** `bind s` runs
  `tmux-claude-status`, then `choose-tree -Zs -F …`: one glyph per window
  after the session name, one before each window name when expanded. Green
  `✓` free (`idle`), orange `◐` working (`busy`), magenta `?` asks me
  (`waiting`), dim `·` no Claude in that window; a session with none shows
  no glyphs. **No red** (it reads as an error), and the shapes differ too:
  tmux 3.8 drops glyph colour on the selected row. Source is Claude
  Code's undocumented registry `~/.claude/sessions/<pid>.json` (`pid` +
  `status` only; an unknown status marks nothing). **Joined to a window by
  process ancestry, not the registry's `tmux` field** — pane ids repeat
  across tmux servers. State is as of the key press. The `-F` format restates
  tmux 3.8's default rows (the smoke fails when an upgrade changes them);
  its continued lines must start in column 0. Green/magenta are ANSI, orange
  is the palette's `@color_accent_orange` read per key press (yellow without
  one, or where it equals the palette's red: rose-pine), so it follows
  `theme-set`. Smoke: `scripts/test-tmux-claude-status.sh`.
- **`<prefix> b` hides Claude Code's status line with the tmux bar.** The
  mod `claude-mods/tmux-bar-toggle` (linked into `~/.claude/skills/`, where
  Claude Code loads it by itself) blocks on `tmux wait-for claude-status-bar`;
  `bind b` signals that channel, and each session re-reads its own `status`.
  **The mod draws the line itself, so `~/.claude/settings.json` must not
  have a `statusLine` key:** in fullscreen Claude Code keeps a blank row for
  a configured command even while it is hidden. The mod runs `ccstatusline`
  with the JSON fields our chips and ccpulse read; a chip that needs another
  field needs it added in `payload()`. With the key present the mod leaves
  that line alone and only blanks it. The `auto mode on` label always stays;
  no mod can hide it.
  Sessions pick up a new mod after `/reload-plugins` or a restart. Smoke:
  `claude plugin test claude-mods/tmux-bar-toggle`,
  `scripts/test-tmux-conf-shape.sh`.
- **`s` is the worktree+session command** (`bin/s` → `~/.local/bin/s`).
  `s [<project>] [<name>]`: inside tmux single arg = worktree name (project
  from cwd); outside = project name; two args = `<project> <name>`. Session
  names use `/`. Branch name verbatim — `s` does **not** apply `worktree-`
  (reserved for `EnterWorktree`). Completions in `completions/s.fish`
  (non-exclusive — fresh names still create).
- **`quickfix-factory` is the Studio-only quick-fix daemon** (`bin/quickfix-factory`
  CLI + sourced `bin/_quickfix-factory`; launchd `com.martinciu.quickfix-factory`,
  every 10 min). A pass takes the oldest open owner-authored `quick-fix` issue,
  runs `claude -p "/mc:factory <n>"` in its own worktree, then merges only
  through the gate (→ `factory:merged`), else `factory:needs-you`/`factory:ready` +
  a tmux session resuming the run + a notification. A claimed issue's conversation
  is locked for the run (lock → comments and edits re-checked → run) and stays locked
  while a retry waits; the lock comes off when the claim ends (merged, handed to the
  owner, a retry dropped), orphan recovery and the janitor retry a failed unlock, and
  a lock the owner set is left alone. So an outsider can't post a comment, have it read
  and delete it between two checks (#486). The run's PR is locked too, by a watcher
  beside the run, within seconds of its creation, and unlocked where the issue is; a PR
  locked more than `QFF_PR_LOCK_MAX_GAP` (10 s) after it was opened, or unlocked since,
  never merges (built on GitHub's docs, untested for reviews: #492, #506).
  Every repo merges only through the gate; `QFF_NO_MERGE="<repo> …"` keeps
  a repo out (empty by default). A PR that
  passes the gate but touches a path in the repo's `.quickfix-factory-hold` (read from
  the base branch; `any` / `new` / `live`, first match wins) isn't merged: it ends
  `factory:ready`, and the issue comment names the step to run after the merge
  (bootstrap, `install`, `theme-set`); a directory that starts being linked whole
  gets a `live` line there, and one that stops loses it. Pause: `touch
  ~/.config/quickfix-factory/pause`. Env `QFF_*` overrides the defaults (timeout
  7200 s, owner, trusted commenters, state/log dirs); no daily cap by default
  (`QFF_DAILY_CAP=<n>` sets one). Before a
  claim the pass reads `ccpulse status --json` and skips (claims nothing) when
  the 7-day quota is past `100 − max(5, 8 × days to reset)`%, older than 4 h
  or unreadable (`QFF_QUOTA_*`). An infrastructure failure (API error, an action
  auto mode couldn't check, a Manual-mode start) goes to `factory:retry`: the
  factory cools down, then resumes the session with `/mc:factory <n> resume`
  (`QFF_RETRY_DELAYS`, default `1800 7200`; `QFF_INFRA_DENIALS`, default 3); the
  ladder's end pauses the factory and notifies once; needs gruppo's factory.md
  resume mode; a waiting retry that can't be re-read or re-claimed for
  `QFF_RETRY_MISSES` passes in a row (default 3) goes to the owner, and a
  hand-over label that failed is retried by the janitor. After a
  merge to `main`, the owner runs bootstrap, then `quickfix-factory install`
  (refuses off the Studio, or before bootstrap linked `~/.local/bin/quickfix-factory`).
  Read-only `quickfix-factory status [--json]` (now: lock, quota, queue, waiting, retry) and
  `report [--since D] [--json]` (runs, wall time, cost).
  A locale switch in the library happens only at the top of a subshell-bodied
  function (`f() ( LC_ALL=C; … )`), never as `local LC_*` or a bare `LC_ALL=C`
  prefix outside one: under launchd's bare env bash's locale restore SIGSEGVs
  (#477). `QFF_TEST_STRESS=<n>` stress-loops status/report there.
  **Out of sandbox scope.** Smoke: `scripts/test-quickfix-factory.sh`.
- **`vim`/`vimdiff` alias to nvim; `vi` is `command vim`** (legacy minimal vim,
  `.vimrc` + `solarized8`). All guarded on `command -v nvim`. Don't add
  vim-plug / LSP to minimal vim.
- **nvim is LazyVim**, Solarized, at `.config/nvim/` (mixed-dir: `init.lua`,
  `mason-lock.json`, `lua/` tracked; `lazy/`/`mason/`/`site/`/lockfiles real).
  Don't replace LazyVim.
- **LazyVim Alt-keymaps kept** (`<A-j>`/`<A-k>` move-line) — safe because the
  Option split makes left-Option emit `<A-x>`. Don't reinstate the
  `pcall(del, …, "<A-j>")` block in `lua/config/keymaps.lua` (pre-split
  workaround).
- **LSPs off by default in nvim** (`lua/plugins/lsp-disable-all.lua`:
  `enabled=false, mason=false` on every LazyVim server; Mason packages stay for
  instant opt-in). Enable per-session `:LspOn <name>` or per-project `.nvim.lua`
  + `vim.lsp.enable`. The `VimLeavePre` autocmd force-stops LSP clients on exit
  (else handle leaks + stale swaps). New servers: append to the list.
- **No schemastore catalog injection** (`lua/plugins/lsp-no-schema-fetch.lua`
  no-ops LazyVim's `before_init`) — the ~700-entry catalog would each trigger
  an HTTP fetch (freeze risk). Inline `$schema` URLs still resolve.
- **Mason LSPs pinned** via `mason-lock.json` (tracked; `:MasonLock` /
  `:MasonLockUpdate`). `lazy-lock.json` is gitignored (churn noise; use
  `:Lazy restore` for single-machine reproducibility).
- **Switchable themes (12).** `theme-set <name>` (fish function) flips
  machine-local active-theme symlinks across hot-path + file-viewer tools.
  Palette files in `.config/themes/` (mixed-dir: tracked `*.tmux` +
  `delta-*.gitconfig`; machine-local `current.tmux` / `delta-current.gitconfig`
  symlinks). Per-tool variants follow `*-<theme>.<ext>` next to each tool's
  config (ghostty/glow/gh-dash/lnav/eza + `starship-<theme>.toml`); active picked
  via a machine-local symlink. tmux reads `@color_*` user options from the
  sourced palette; bat (`$BAT_THEME`) and vivid (`$VIVID_THEME`) are fish
  universal vars set by `theme-set`, which must also **erase the same name
  from the global scope and from the tmux server env** — a tmux server hands
  each pane a stale copy that fish turns into a global, and a global shadows
  the universal (#392); fzf/atuin/fx auto-adapt via ANSI palette refs
  (no per-theme files). **gh-dash is the exception** — its `config.yml` is
  generated (`cat config-base.yml theme-colors-<name>.yml`) since it has no YAML
  includes (see the gh-dash bullet). **Adding a theme:** drop the variant files
  in (existence-guarded `test -f` in `theme-set.fish` auto-engages — partial
  coverage is fine; Latte is the only light theme and ships ghostty/tmux/
  starship/eza/btop/tealdeer only, #215) **and** add the `starship-<theme>.toml` `link` line in
  `bootstrap.sh` (the one tool not covered by `link_tracked_entries`) **and**
  add a `case` in `theme-set.fish`'s `switch $name` block setting `btop_theme`
  (btop names differ: e.g. `tokyo-night`→`tokyo-storm`, `gruvbox`→`gruvbox_dark`;
  brew-bundled themes also need a loop entry in `bootstrap.sh`, vendored ones
  auto-link via `link_tracked_entries`) **and** register it in
  `scripts/build-theme-colors.py` (`THEMES` + `BG` maps; `BG` = terminal bg/fg
  read from Ghostty's bundled theme), then re-run it to refresh
  `docs/theme-colors.html` (the per-theme color reference page) **and** re-run
  `scripts/build-jnv-configs.py` (reads the new theme's tmux `@color_*` palette →
  emits `config-<slug>.toml`; no list edit needed — it iterates the canonical slugs)
  **and** re-run `scripts/build-moshi-themes.py` (reads the new theme's
  Ghostty bundled palette → commits `moshi-<slug>.json`; needs Ghostty.app).
  Fallbacks: bat lacks Tokyo Night + Rose Pine → both fall back to Catppuccin
  Mocha; Everforest and Kanagawa are missing from *both* catalogues, so bat
  **and** vivid fall back together — Everforest to `gruvbox-dark` (nearest warm
  family member), Kanagawa to `catppuccin-mocha` (nearest pastel-on-dark) —
  which keeps the two tools agreeing; lnav themes for
  gruvbox/tokyo-night/nord/rose-pine/everforest/kanagawa are vendored in
  `configs/installed/` (lnav 0.14 doesn't ship them). nvim picks its colorscheme
  at startup from `readlink` of `current.tmux` (`lua/config/theme.lua`).
  Bootstrap "don't clobber" guards preserve a prior pick. Out of v1:
  procs/tailspin/xh/ccstatusline retheme, cheatsheet/screenshot toggle, live
  nvim retheme. Smoke: `scripts/test-theme-switch.sh`.
- **Switchable Ghostty fonts (17 Nerd Fonts).** `font-set <name> [<weight>]
  [<size>]` (fish function) flips a machine-local symlink
  `~/.config/ghostty/font.ghostty` → a per-font one-liner include; weight
  rewrites `font-weight.ghostty`, size rewrites `font-size.ghostty`. Omit either
  to keep current. `config.ghostty` pulls family+size+weight via three
  `config-file` directives; `ghostty +reload` is live. Per-font advertised
  weights live in `__font_set_weights_for.fish` (validation + completion source
  of truth). **Add a font:** drop `font-<short>.ghostty`, append the cask to
  `Brewfile`, extend the `switch` in `font-set.fish` + 1st-arg completion +
  `__font_set_weights_for`. No nvim/tmux/bat coupling.
- **Starship pastel accent — per theme** (`pastel_rose` in each config's
  `[palettes]`). Single flush-left chip ending in a powerline cap; prompt char
  on line 2. Single chip because starship drops `bg:` when both fg+bg are custom
  palette names. Don't extend pastel to other tools. Fish opts into transient
  prompt (`enable_transience` in `25-prompt.fish`) — after Enter the chip
  becomes a bold `❯`. Starship 1.25.x has no `[transient_prompt]` section; don't
  add one.
- **wt config symlinked** from `.config/worktrunk/config.toml` (mixed-dir;
  per-project `approvals.toml` is real, outside the repo).
- **Gitignored content flows between primary and worktrees** in two stages,
  both `wt step copy-ignored`: `[post-start] copy` in at creation,
  `[pre-remove] save-shared` back before removal. No `--force` (never
  overwrites). Auto-discovers new gitignored top-level dirs; `exclude` is shared
  across directions. Don't reintroduce per-path symlink hooks.
- **Worktree status segment** detects via `git rev-parse --git-dir` vs
  `--git-common-dir`. Don't replace with `git worktree list` parsing.
- **Bells silenced at every layer** (Ghostty `bell-features=`, vim `belloff=all`,
  tmux bell/visual/monitor off). Don't re-enable.
- **Terminal tools default Solarized Dark; some follow `theme-set`.** Follow:
  `bat`, `git-delta`, `glow`/`md`, `vivid`/`LS_COLORS`, `eza` (`ll`/`ls` —
  per-theme `~/.config/eza/theme.yml` themes git/perms/icons/headers beyond
  `LS_COLORS`; 12/12, nord hand-mapped; re-read per invocation so the next
  `ll` is themed; needs `EZA_CONFIG_DIR=~/.config/eza` exported in
  `00-env.fish` — eza 0.23 ignores the documented `~/.config/eza` default and
  only reads `theme.yml` from `$EZA_CONFIG_DIR`; sandbox themes it at creation
  via `stage_theme`), fzf, atuin, `btop`, `lazygit`, `hunk`, `tealdeer` (`tldr`; live
  tier — re-reads config each invocation; `TEALDEER_CONFIG_DIR` redirect mirrors
  eza's `EZA_CONFIG_DIR`), `jnv` (live tier; per-theme config-<name>.toml). Stay
  Solarized-only: `procs`, `tailspin` (`tspin`), `xh`. `bat --theme="Solarized
  (dark)"` is the unset fallback. No `tail` alias. Don't introduce alternatives
  (`exa`/`lsd`/`diff-so-fancy`/`mdcat`). Delta git config: README → Setup. `fzf`/`atuin`/`fx` auto-adapt via ANSI palette refs (no per-theme files).
- **`ps` → `procs`** (`.config/procs/procs.toml`; `psh` loads
  `procs-heavy.toml` via `--load-config`, which replaces the whole config so
  style blocks duplicate). Escape: `command ps`/`\ps`. macOS shows only the
  current user; `\ps -ax` for all.
- **Interactive `less` is a `bat` wrapper** (`functions/less.fish`); piped input
  uses `--plain`. `command less` for `+F`/`-R`. Don't `alias less=bat` or set
  `$PAGER=bat`.
- **`md` renders markdown via `glow`** (fish function `functions/md.fish`, not
  an alias; `--style .config/glow/glamour.json`, because glow reads from
  `~/Library/Preferences/glow/` on macOS). **Wraps to the current terminal/pane
  width** — passes `--width $COLUMNS` when stdout is a tty (glow reads width
  once at launch; resize + re-run to re-flow — one-shot/pager modes don't
  re-render), and drops `--width` for piped output so redirected renders stay
  deterministic (glow.yml's width). A later user `-w`/`--width` overrides
  (cobra takes the last flag), so `md -w 100 file` still works. **`mdp` =
  `md -p`** through `$PAGER` (inherits the width). Don't swap to
  `mdcat`/`frogmouth`.
- **`nvimpager` is the global `$PAGER`** (`00-env.fish`, guarded). Loads its own
  `~/.config/nvimpager/init.lua` (not the nvim config), reusing nvim's lazy
  `snacks.nvim` for scroll (existence-guarded — fresh machine works without
  animation). `man` (`MANPAGER=bat`) and `git` (delta) unaffected. Smoke:
  `scripts/test-nvimpager.sh`.
- **`top` → `btop`** (`vim_keys`; follows `theme-set` across all 12 themes).
  `command top` for macOS. `btop.conf` sets `color_theme = "current"` (existing
  machines converged by a guarded `bootstrap.sh` migration that rewrites that
  line); `~/.config/btop/themes/current.theme` is a machine-local symlink
  flipped by `theme-set` (restart tier — btop has no live reload). Themes dir
  holds 12 per-file symlinks: 5 vendored (Catppuccin ×3, Rosé Pine ×2,
  pinned-SHA MIT ports) + 7 shimmed from brew's
  `/opt/homebrew/share/btop/themes/`. `btop.conf` is seeded once from
  `btop.conf.template` (mixed-dir, seed-only), so runtime sort/UI toggles
  don't dirty the repo. Edit the template to change the baked default;
  `current.theme` defaults to `solarized_dark.theme`.
- **`tldr` → `tealdeer`** (follows `theme-set` across all 12 themes; live tier —
  re-reads config each invocation, no reload). Mixed-dir `.config/tealdeer/`:
  per-theme `config-<name>.toml` symlinked, active `config.toml` a machine-local
  symlink flipped by `theme-set`. Four `[style.*]` blocks per theme
  (`command_name` bold, `description`, `example_code`, `example_variable`
  underlined); `example_text` left default. **Colors are `{ rgb = { r,g,b } }`
  tables, not `"#hex"`** — tealdeer 1.8's `[style]` parser rejects hex strings.
  macOS reads `~/Library/Application Support/tealdeer` by default, so
  `00-env.fish` exports `TEALDEER_CONFIG_DIR=~/.config/tealdeer` (absolute;
  eza-style). Sandbox parity via Dockerfile COPY + `.dockerignore` allowlist +
  `stage_theme` floor/overlay. Smoke: `scripts/test-theme-switch.sh`.
- **`ctop` is the container-metrics TUI** (`bcicen/ctop`; raw, no `theme-set`,
  no alias). Live per-container CPU/mem/net/IO; `enter` expands one container.
  Needs a running Docker daemon — OrbStack on this machine; empty table
  otherwise (not a bug). **Out of sandbox scope** (no Docker socket inside the
  container). No config shipped; `S` saves one locally if wanted.
- **`lnav` (raw).** `~/.config/lnav/` real dir; `formats/installed/` whole-dir
  symlinked, `configs/installed/` mixed-dir (tracked theme machinery symlinked,
  active `theme.json` machine-local). `lnav -i` writes to the real dir — `cp`
  new tracked entries into the repo. Don't whole-dir symlink the top dir (#64).
- **`gh dash` (raw; `ghd` abbr).** Mixed-dir `.config/gh-dash/`:
  `config-base.yml` (no `theme:` key) + `theme-colors-<name>.yml` (only the
  `theme:` block). Live `config.yml` is generated by `theme-set` via plain
  `cat` — **don't add `yq`** or a top-level `theme:` to the base (smoke test
  asserts one `^theme:` line). Bootstrap auto-installs the extension. Don't
  re-fragment sections.
- **`lazygit` (git TUI; `<leader>gg` + standalone).** Mixed-dir
  `.config/lazygit/`: `config-base.yml` (delta paging, **no `gui:` key**) +
  `theme-colors-<name>.yml` (only the `gui.theme` block). Live `config.yml`
  is **generated** by `theme-set` via plain `cat base + theme-colors-<name>`
  (gh-dash pattern) — machine-local, never a symlink, never add a `gui:` to
  the base (smoke asserts exactly one `^gui:`). **Restart tier** — lazygit
  reads the theme at launch; relaunch to repaint. **Full 12-theme coverage
  incl. Latte** (catppuccin ships a Latte block), so unlike most followers
  Latte flips rather than degrades. rose-pine/catppuccin vendored upstream
  (MIT); solarized/dracula/gruvbox/tokyo-night/nord/everforest/kanagawa
  derived from `.config/themes/<name>.*`. Bootstrap seeds solarized (don't-clobber).
- **`hunk` is the review-first diff TUI** (brew core; explicit `hunk diff` /
  `hunk show <rev>` — delta keeps git's pager, no gitconfig wiring; agent
  loop via `hunk session list` / `review --json` / `comment add` over a
  loopback daemon). Follows `theme-set` 12/12 incl. Latte: mixed-dir
  `.config/hunk/`, generated `config.toml` = `cat config-base.toml
  theme-<slug>.toml` — **fragment LAST; base stays root-keys-only** (a
  `[table]` would swallow the fragment's `theme` key; smoke-asserted).
  Restart tier. Two hunk-specific traps: an **unknown theme id silently
  falls back** (no launch error — validate fragment ids against hunk's
  built-in registry, not by launching), and `theme` is a *persisted view
  preference*, so `prompt_save_view_preferences = false` in the base keeps
  the in-TUI `t` picker preview-only — without it, quitting after `t`
  offers to save and rewrites theme-set's `theme` line in place. Bootstrap
  symlinks the bundled `hunk-review` skill to `~/.claude/skills/hunk-review`
  through `$(brew --prefix hunk)` (survives upgrades; warn-and-skip guards;
  real-dir never clobbered). **Out of sandbox scope.** Smoke:
  `scripts/test-theme-switch.sh`.
- **`bd` is beads (raw), stealth mode** (`bd init --stealth`): `.beads/` +
  `.claude/settings.local.json` in `.git/info/exclude`, `no-git-ops: true`.
  Re-init only via `--stealth`. **Don't use bd's memory layer** — memory is
  `~/.claude/projects/-Users-martinciu-code-dotfiles/memory/` only. **Don't
  install the `bd prime` SessionStart/PreCompact hooks** (they inject ~1-2k
  tokens contradicting this repo's TodoWrite/auto-memory/PR conventions);
  remove if a prior install left them. Skip `bd setup claude --global`.
- **`diff` → `difft`** (guarded; ad-hoc non-git only — git/vimdiff unaffected).
  Follows the light/dark axis via `DFT_BACKGROUND` (`light` on Latte, `dark`
  elsewhere) + pins `DFT_SYNTAX_HIGHLIGHT=on` — coarse only, no named palette;
  live in the shell that ran `theme-set` and in panes opened after, stale in
  panes already open. Escape `command diff`. Don't pin flags.
- **`xh` is the HTTP client** (`xh`/`xhs`; `--style=solarized` in
  `.config/xh/config.json`). Don't alias `curl`. No `http`/`https` alias.
- **`jnv` + `fx` are the interactive JSON layer over `jq`.** `jnv` (Rust; embeds
  `jaq`) = jq-filter builder (live preview, key/path autocomplete, keyboard-only);
  `fx` (Go) = JSON navigator (mouse/tree fold/expand) + JS-expr pipe transformer
  (`cat x.json | fx '.a.map(…)'`). **jnv authors filters; fx explores blobs;**
  `jq` stays for scripting. **jnv follows `theme-set`** (live tier): per-theme
  `config-<name>.toml` generated by `scripts/build-jnv-configs.py` (base template
  + tmux `@color_*` palette), machine-local `config.toml` symlink flipped by
  `theme-set`; mixed-dir `.config/jnv/`. macOS jnv reads `~/Library/Application
  Support/jnv` (dirs crate, no env redirect), so `functions/jnv.fish` passes
  `--config ~/.config/jnv/config.toml`; `command jnv` = unthemed escape hatch.
  **`fx` auto-adapts via ANSI palette refs** (default `FX_THEME=1`, pinned in
  `00-env.fish`) like fzf/atuin — no per-theme file; presets 4–9 are fixed
  hex/256 and would follow worse. **Both in sandbox scope** (baked via
  `sandbox/mise.toml`).
- **`slm` pipes any prompt to the local LM Studio model** (fish function
  `.config/fish/functions/slm.fish`; LM Studio-only, Mac-only). One-shot,
  buffered: args and/or stdin → one `curl` POST to `$SLM_URL/chat/completions`
  (default `:1234/v1`, keyless) with `$SLM_MODEL` (default `qwen/qwen3.5-9b`)
  → prints `.choices[0].message.content`. Body pins `reasoning_effort: "none"`
  (qwen3.5 is a hybrid thinking model — without it a one-liner burns thousands
  of reasoning tokens and returns empty content, #363) and `max_tokens`
  (`SLM_MAX_TOKENS`, default 512, numeric-guarded). Uses **`curl`, not `xh`** —
  raw JSON body via `jq`, the documented exception. Flags `-m`/`-s`/`-h`; env
  `SLM_URL`/`SLM_MODEL`/`SLM_SYSTEM`/`SLM_MAX_TOKENS` (precedence flag > env >
  built-in). Server not always-on → friendly `LM Studio not reachable` error
  on connection refusal, no auto-start (start the LM Studio app or `lms server
  start`). Stale-env footgun: a long-lived shell exporting an old `SLM_MODEL`
  gets a `Channel Error` from LM Studio; new shells self-heal. 9B model:
  quick/local, not authoritative. **Out of sandbox scope** (LM Studio is a Mac
  server; in-container `localhost` isn't the host). Smoke:
  `scripts/test-slm.sh`. **Slug-quality eval** for the `i`/`ap` branch-slug job:
  `scripts/eval-slug.sh` (`--full`/`-n`/`-m`; `SLM_MODEL=… ` to rank a
  candidate) scores slm output against `scripts/eval-slug-fixtures.jsonl` —
  188 real pre-slm merged ccpulse+dotfiles PRs whose `<issue>-<slug>` branch
  is a human-authored gold slug (30 curated `quick:true`); keyword-overlap
  headline + exact + ≤3-word sanity; LM Studio-gated SKIP, never a CI gate.
  The slug pipeline is **shared** in `bin/_slug-from-issue` (sourced by both
  `bin/_issue-session` — `i`/`ap` — and the eval, so what ships is what's
  measured).
- **`hyperfine`** for benchmarks (warmups / A-B), additive to `time`. Raw.
- **`duf`/`dust`/`dua` are modern `df`/`du`/`du`-aggregate companions** (raw, no
  alias; `du`/`df` stay for scripts). `dua i` opens a TUI deleter.
- **`lazydocker` (raw).** Container-management TUI (lazygit's Docker sibling).
  Needs a running Docker daemon — **OrbStack** here; inert without one (not
  broken on a fresh machine). No alias; launch by name. Config untracked (runs
  built-in defaults from `~/Library/Application Support/jesseduffield/lazydocker/`);
  `theme-set` theming deferred to the #317 lazygit pattern — redirect to an XDG
  path via the `CONFIG_DIR` env var when it lands. **Out of sandbox scope** (the
  sandbox is itself a container — no Docker socket).
- **Obsidian vault tooling: `basalt` + obsidian.nvim** (vault `~/code/notes`,
  host-only — **out of sandbox scope**). basalt = standalone vault TUI via
  mise `github:erikjuhani/basalt` (`tag_regex="^basalt/"` guards against the
  repo's basalt-core tags; arch-specific `bin_path` — the github backend
  extracts tarballs as-is; tracked `config.toml` — `vim_mode`, nerd-font
  `[symbols]`, `experimental_editor` off — whole-dir symlinked (bootstrap
  `link`, like xh/procs); ANSI-adaptive → follows theme-set free (no
  per-theme file); in-TUI editing stays off — `ctrl+alt+e` spawns vi,
  `ctrl+alt+o` opens the app). obsidian.nvim (community fork) =
  wikilinks/backlinks/pickers in nvim — `plugins/obsidian.lua`, registered
  only when the vault exists, loads only on vault files, buffer-local
  `<leader>o` maps, `ui` off (render-markdown.nvim owns rendering),
  `legacy_commands=false`, no daily notes. Dataview/`.base` stay in the
  Obsidian app.
- **`mmdc` renders Mermaid** (mise global npm tool). `.mmd` + `.svg` co-located,
  both committed. Build: `scripts/build-diagrams.sh`. Don't install via
  brew/`npm -g`.
- **`vhs` renders terminal tapes** (Brewfile; no tapes committed yet). Sources
  `docs/tapes/<name>.tape`, outputs `.gif`+`.webm` alongside, all committed.
  Build: `scripts/build-tapes.sh`. Recording env locked top-of-tape (vhs spawns
  ttyd, not Ghostty).
- **`sandbox` runs untrusted CLI/TUI in an isolated Linux container**
  (`bin/sandbox`, Mac-side; `sandbox/{Dockerfile,mise.toml,install-linux.sh}`).
  Bakes the portable dotfiles subset (Brewfile minus tmux/ruby/procs, plus wt).
  Two modes: **container** (no host mounts — untrusted-safe; rebuilds on
  content-hash mismatch) and **machine** (OrbStack mounts Mac home — trusted
  only). `sandbox create <name>` provisions; bare `sandbox <name>` only attaches
  (errors if absent); `sandbox reup <name> [flags]` recreates with new flags,
  keeping the volume. Secrets injected at runtime (never baked). Build needs
  `GITHUB_TOKEN`. Active Mac theme is baked + re-applied on entry; in-container
  theme *switcher*, tmux, sesh, gh, bd, font-set, vhs out of scope. The sandbox
  starship prompt is the one theme tool whose config is **transformed** when
  generated (not symlinked): `stage_theme` injects a container-gated penguin
  glyph + native git branch/status into a copy of the active
  `starship-<theme>.toml`, so the in-sandbox prompt shows container + git
  context while the Mac's shared tomls stay git-less (#280). `lazygit` also
  follows in-sandbox — `stage_theme` regenerates its `config.yml` by plain
  `cat` (host-identical, no transform). **nvimpager** is the sole non-mise
  sandbox tool —
  `stage_nvimpager` clones it + `make install-no-man` (no prebuilt release
  assets), config copied like nvim's (#283). Smoke: `scripts/test-sandbox.sh`
  (also run in CI: `.github/workflows/sandbox.yml`, arm64, on sandbox-path PRs +
  nightly).

## Where things live

- Sources in `$PROJECTS_HOME/dotfiles/`: `.config/` (whole-dir:
  ccstatusline, procs, tailspin, tmux, xh; mixed-dir: btop (live conf
  seeded from template), eza, fish, gh-dash, ghostty, git (aliases.gitconfig;
  `include.path` in ~/.gitconfig), glow, nvim, worktrunk; `themes/`
  palettes; `starship-*.toml`; partial links for sesh + lnav), `.vimrc`,
  `.vim/colors`, `.gitignore_global`,
  `.claude/CLAUDE.md`. `bin/` files symlink to `~/.local/bin/`.
- The repo's `.claude/CLAUDE.md` IS the user-global Claude config (symlinked to
  `~/.claude/CLAUDE.md`). Edits apply machine-wide.
- Helpers: `.config/tmux/bin/{tmux-git-status,tmux-ssh-indicator,tmux-pr-detect,tmux-status-right,tmux-claude-status}`.

## Cheatsheets (`docs/`)

Three hand-generated Solarized HTML pages
(`nvim-`/`terminal-`/`tmux-cheatsheet.html`). **Update the relevant sheet
whenever config drifts** (footers are dated). Shared styles in `docs/style.css`.
Landing `docs/index.html` serves at https://martinciu.github.io/dotfiles/
(Pages: `main`/`docs`, `.nojekyll`). Screenshots: source
`docs/images/example_<tool>.png` (`tmux|vim|terminal`); derivatives
`-hero`/`-thumb` via `scripts/build-screenshots.sh` — never hand-edit
derivatives, re-run after swapping a source.

## Verify changes

- Helper smoke tests: `scripts/test-helpers.sh`
- Bootstrap linking helpers: `scripts/test-bootstrap-linking.sh`
- Regenerate screenshots: `scripts/build-screenshots.sh`
- Render diagrams: `scripts/build-diagrams.sh`
- Render tapes: `scripts/build-tapes.sh`
- Regenerate theme color page: `scripts/build-theme-colors.py`
- Pre-remove save-shared: `scripts/test-wt-pre-remove-save.sh`
- tmux SSH-indicator: `scripts/test-tmux-ssh-indicator.sh`
- tmux PR-pin: `scripts/test-tmux-pr-status.sh`
- tmux Claude usage: `scripts/test-tmux-claude-usage.sh`
- tmux chooser Claude state: `scripts/test-tmux-claude-status.sh`
- ccstatusline weekly chip: `scripts/test-ccstatusline-weekly.sh`
- Moshi theme export: `scripts/test-moshi-theme.sh`
- tmux conf shape: `scripts/test-tmux-conf-shape.sh`
- Claude Code mod: `claude plugin test claude-mods/tmux-bar-toggle`
- Session-root binding: `scripts/test-s-session-root.sh`
- Fish config smoke: `scripts/test-fish-loads.sh`
- Ghostty config smoke: `scripts/test-ghostty-config.sh`
- Reapply symlinks (idempotent): `$PROJECTS_HOME/dotfiles/bootstrap.sh`
- Brew deps (installed by bootstrap): `brew bundle check --file=$PROJECTS_HOME/dotfiles/Brewfile --verbose`
- nvim plugin smoke: `scripts/test-nvim.sh`
- Theme switch smoke: `scripts/test-theme-switch.sh`
- Theme/font stats: `scripts/test-theme-font-stats.sh`
- Sandbox smoke: `scripts/test-sandbox.sh`
- nvimpager smoke: `scripts/test-nvimpager.sh`
- slm smoke: `scripts/test-slm.sh`
- quickfix-factory: `scripts/test-quickfix-factory.sh`
- Shell CI (every PR): `bash -n` on all bash scripts + `shellcheck -S warning` on all but `scripts/*.sh` (`.github/workflows/shell.yml`)

## First-time setup on a new machine

See [`README.md`](README.md) → "Setup (new machine)".

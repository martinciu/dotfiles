function theme-set --description 'Switch colour scheme; bare = show current, --stats = usage report'
    set -l usage "Usage: theme-set <solarized|mocha|frappe|dracula|gruvbox|tokyo-night|nord|latte|rose-pine|rose-pine-moon|everforest|kanagawa>
       theme-set            show current theme + when set
       theme-set --stats [--all]   per-theme usage report"

    # --help / -h
    if contains -- -h $argv; or contains -- --help $argv
        echo $usage
        return 0
    end

    # --stats [--all]
    if contains -- --stats $argv
        set -l all 0
        contains -- --all $argv; and set all 1
        set -l cur (__theme_set_current)
        __theme_font_history theme-set (__theme_set_names) \
            | __theme_font_stats_report THEME "$cur" $all (__theme_set_names)
        return 0
    end

    set -l name $argv[1]

    # Bare invocation → current selection readout.
    if test -z "$name"
        __theme_set_readout
        return 0
    end

    if not contains -- $name (__theme_set_names)
        echo $usage >&2
        return 1
    end

    set -l bat_theme
    set -l vivid_theme
    set -l btop_theme
    set -l dft_background dark   # difftastic light/dark hint; latte overrides below
    switch $name
        case mocha
            set bat_theme "Catppuccin Mocha"
            set vivid_theme "catppuccin-mocha"
            set btop_theme "catppuccin_mocha"
        case frappe
            # bat's id has no accent, unlike the theme's display name.
            set bat_theme "Catppuccin Frappe"
            set vivid_theme "catppuccin-frappe"
            set btop_theme "catppuccin_frappe"
        case dracula
            set bat_theme "Dracula"
            set vivid_theme "dracula"
            set btop_theme "dracula"
        case gruvbox
            set bat_theme "gruvbox-dark"
            set vivid_theme "gruvbox-dark"
            set btop_theme "gruvbox_dark"
        case tokyo-night
            # bat 0.26 has no tokyonight syntax theme; fall back to
            # Catppuccin Mocha (closest pastel-on-dark in bat's catalogue).
            set bat_theme "Catppuccin Mocha"
            set vivid_theme "tokyonight-storm"
            set btop_theme "tokyo-storm"
        case nord
            # bat 0.26+ ships `Nord` built-in (capitalized, no hyphen).
            set bat_theme "Nord"
            set vivid_theme "nord"
            set btop_theme "nord"
        case latte
            set bat_theme "Catppuccin Latte"
            set vivid_theme "catppuccin-latte"
            set btop_theme "catppuccin_latte"
            set dft_background light   # the only light theme
        case rose-pine
            # bat 0.26 has no rose-pine syntax theme; fall back to
            # Catppuccin Mocha (closest pastel-on-dark; Tokyo Night
            # precedent).
            set bat_theme "Catppuccin Mocha"
            set vivid_theme "rose-pine"
            set btop_theme "rose-pine"
        case rose-pine-moon
            # Same bat fallback as Main; vivid ships moon natively.
            set bat_theme "Catppuccin Mocha"
            set vivid_theme "rose-pine-moon"
            set btop_theme "rose-pine-moon"
        case everforest
            # bat 0.26 and vivid 0.11 both lack an Everforest palette —
            # Everforest is the first theme with no match in either
            # catalogue. Fall back to gruvbox-dark in both: it is the
            # nearest family member (warm cream fg on a warm dark ground)
            # and keeps bat and vivid agreeing with each other, which every
            # other theme does. btop's brew share ships the real thing.
            set bat_theme "gruvbox-dark"
            set vivid_theme "gruvbox-dark"
            set btop_theme "everforest-dark-medium"
        case kanagawa
            # bat 0.26 and vivid 0.11 both lack a Kanagawa palette. Fall
            # back to Catppuccin Mocha in both — closest pastel-on-dark
            # in either catalogue, already the bat fallback for
            # tokyo-night and rose-pine, and it keeps bat and vivid
            # agreeing with each other as every other theme does. Note
            # this is a foreground-only choice: both tools colour text on
            # the terminal's own ground, so Mocha's background is never
            # rendered. btop's brew share ships the real thing.
            set bat_theme "Catppuccin Mocha"
            set vivid_theme "catppuccin-mocha"
            set btop_theme "kanagawa-wave"
        case '*'
            set bat_theme "Solarized (dark)"
            set vivid_theme "solarized-dark"
            set btop_theme "solarized_dark"
    end

    # Flip symlinks. -sfn replaces the link atomically. Each flip is
    # existence-guarded on the source: partial-coverage themes (e.g. Latte
    # ships only ghostty/tmux/starship) coexist with full-coverage ones
    # without a bespoke `case` branch. Five themes have every variant present
    # and pass every guard; Latte has four guards fail and those tools keep
    # their previous symlinks pointing at the most-recent dark theme.
    # Future tier-1 extensions for Latte are purely additive — drop the
    # variant file in, the guard auto-engages, no theme-set changes.
    test -f ~/.config/themes/$name.tmux \
        ; and ln -sfn $name.tmux ~/.config/themes/current.tmux
    test -f ~/.config/themes/delta-$name.gitconfig \
        ; and ln -sfn delta-$name.gitconfig ~/.config/themes/delta-current.gitconfig
    test -f ~/.config/ghostty/theme-$name.ghostty \
        ; and ln -sfn theme-$name.ghostty ~/.config/ghostty/theme.ghostty
    test -f ~/.config/starship-$name.toml \
        ; and ln -sfn starship-$name.toml ~/.config/starship.toml
    test -f ~/.config/glow/glamour-$name.json \
        ; and ln -sfn glamour-$name.json ~/.config/glow/glamour.json
    test -f ~/.config/lnav/configs/installed/theme-$name.json \
        ; and ln -sfn theme-$name.json ~/.config/lnav/configs/installed/theme.json
    test -f ~/.config/btop/themes/$btop_theme.theme \
        ; and ln -sfn $btop_theme.theme ~/.config/btop/themes/current.theme
    test -f ~/.config/eza/eza-$name.yml \
        ; and ln -sfn eza-$name.yml ~/.config/eza/theme.yml
    test -f ~/.config/tealdeer/config-$name.toml \
        ; and ln -sfn config-$name.toml ~/.config/tealdeer/config.toml
    test -f ~/.config/jnv/config-$name.toml \
        ; and ln -sfn config-$name.toml ~/.config/jnv/config.toml

    # gh-dash live config is a generated real file, not a symlink.
    # base.yml has no `theme:` key; theme-colors-$name.yml has only `theme:` —
    # plain concatenation produces valid YAML, no merge engine needed.
    # Existence-guarded like the symlink flips above: when no Latte variant
    # exists, gh-dash keeps its previous config.yml.
    if test -f ~/.config/gh-dash/theme-colors-$name.yml
        cat \
            ~/.config/gh-dash/config-base.yml \
            ~/.config/gh-dash/theme-colors-$name.yml \
            > ~/.config/gh-dash/config.yml
    end

    # lazygit live config is a generated real file, same contract as gh-dash:
    # config-base.yml has no `gui:` key; theme-colors-$name.yml has only the
    # `gui.theme` block — plain concatenation is valid YAML. lazygit reads its
    # theme at launch (restart tier), so this repaints on the next launch.
    if test -f ~/.config/lazygit/theme-colors-$name.yml
        cat \
            ~/.config/lazygit/config-base.yml \
            ~/.config/lazygit/theme-colors-$name.yml \
            > ~/.config/lazygit/config.yml
    end

    # hunk live config is a generated real file, same contract as lazygit but
    # TOML: config-base.toml holds root keys only; theme-$name.toml is the
    # fragment (usually one `theme = ...` line, may carry a [custom_theme]
    # table). Fragment concatenates LAST — TOML root keys cannot follow a
    # [table] header, so base must stay table-free (smoke-asserted). hunk
    # reads config at launch (restart tier).
    if test -f ~/.config/hunk/theme-$name.toml
        cat \
            ~/.config/hunk/config-base.toml \
            ~/.config/hunk/theme-$name.toml \
            > ~/.config/hunk/config.toml
    end

    # Persisted env vars. Universals are the store of record, but writing one
    # is not enough to make it take effect (#392): a tmux server hands every
    # pane a copy of the environment it was launched with, fish turns that
    # into a *global*, and a global shadows the universal of the same name.
    # Result before this erase — the value was written on every flip and read
    # on none, so bat / ls colours / difftastic sat on whatever theme was
    # active when the server first started.
    #
    # Erasing the global here is what makes those three live in THIS shell
    # rather than restart-tier. Dropping the name from the tmux server
    # environment (further down, with the other tmux calls) keeps panes opened
    # later from inheriting the stale value and re-creating the shadow. Panes
    # that are already open keep their own copy — a running process's
    # environment cannot be changed from outside — so those still need a new
    # shell.
    #
    # `set -e -g` on an absent name returns status 4 and prints nothing.
    # BAT_THEME is read by bat at startup; VIVID_THEME is read by
    # .config/fish/conf.d/10-colors.fish at fish startup to regenerate
    # LS_COLORS via `vivid generate`. fzf colors are palette-symbolic
    # (ANSI 0–15 refs) and auto-adapt via Ghostty's 16-color palette — no env
    # var needed.
    for __ts_var in BAT_THEME VIVID_THEME DFT_BACKGROUND DFT_SYNTAX_HIGHLIGHT
        set -e -g $__ts_var
    end

    set -Ux BAT_THEME $bat_theme
    set -Ux VIVID_THEME $vivid_theme
    # difftastic (aliased to `diff`) has no named palettes — only a light/dark
    # background hint + syntax-highlight on/off. Follow the light/dark axis;
    # pin syntax-highlight on (matches difftastic's current default, guards
    # against a future default flip). New shells pick these up (restart tier).
    set -Ux DFT_BACKGROUND $dft_background
    set -Ux DFT_SYNTAX_HIGHLIGHT on

    # LS_COLORS is computed once per shell by conf.d/10-colors.fish, so the
    # universal alone would not repaint `ls` until the next shell. Regenerate
    # it here — mirrors that file's logic — so ls follows in this pane too.
    # Guarded on non-empty output: an unknown theme name would otherwise blank
    # LS_COLORS outright.
    if command -q vivid
        set -l __ts_ls (vivid generate $vivid_theme 2>/dev/null)
        test -n "$__ts_ls"; and set -gx LS_COLORS $__ts_ls
    end

    # tmux: re-source config + force status redraw (silent if no server).
    # Gated on FISH_DOTFILES_TEST so the test harness doesn't repaint the
    # live status bar on every flip (same intent as the __ghostty_reload
    # suppression below).
    if not set -q FISH_DOTFILES_TEST
        # Drop the stale copies from the server environment so newly opened
        # panes inherit nothing and see the universals (#392). Silent without
        # a server, like the calls below.
        for __ts_var in BAT_THEME VIVID_THEME DFT_BACKGROUND DFT_SYNTAX_HIGHLIGHT
            tmux setenv -gu $__ts_var 2>/dev/null
        end
        tmux source-file ~/.config/tmux/tmux.conf 2>/dev/null
        tmux refresh-client -S                    2>/dev/null
    end

    echo "theme → $name"
    echo "  live:    tmux + helpers, starship (next prompt), glow, delta, eza, tealdeer, jnv, bat + ls colors + difftastic (this shell)"
    echo "  restart: nvim, gh-dash, lnav, btop, lazygit, hunk"
    # bat / ls / difftastic are live here and in panes opened from now on, but
    # a pane that is already running holds its own copy of the environment and
    # cannot be reached. Gate on another pane actually existing — the pane you
    # are typing in is the one that just got fixed, so `set -q TMUX` alone
    # would print this in the single-pane case where nothing is stale.
    if test (tmux list-panes -a 2>/dev/null | wc -l | string trim) -gt 1
        echo "  panes:   other already-open shells keep the old bat/ls/difftastic until restarted"
    end
    # Ghostty 1.3 limitation: reload_config does NOT repaint existing surfaces
    # when `theme` changes — only NEW windows/tabs/splits opened after reload
    # pick up the new palette. Existing windows keep their old theme until a
    # full Ghostty restart (cmd+q + reopen). See ghostty-org/ghostty#1141.
    # We still fire the reload keystroke so subsequent splits/tabs inherit
    # the new theme without restarting; just don't expect the current window
    # to repaint.
    echo "  ghostty: new windows only — existing surfaces keep old theme until restart (ghostty#1141)"
    __ghostty_reload >/dev/null
end

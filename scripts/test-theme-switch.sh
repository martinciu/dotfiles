#!/opt/homebrew/bin/bash
# Smoke test for theme-set. Flips theme both directions and asserts that
# key symlinks point to the expected variant. Does NOT validate live tmux
# redraws or GUI reloads — those are eyeball-level concerns.
set -uo pipefail

pass=0
fail=0
fail_msgs=()

assert_link() {
    local link="$1" want="$2" desc="$3"
    local got
    got="$(readlink "$link" 2>/dev/null || echo '<missing>')"
    if [ "$got" = "$want" ]; then
        pass=$((pass+1))
        echo "  PASS  $desc"
    else
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        link: $link"$'\n'"        got:  $got"$'\n'"        want: $want")
        echo "  FAIL  $desc"
    fi
}

# Universal-var assertion: theme-set writes DFT_BACKGROUND / DFT_SYNTAX_HIGHLIGHT
# via `set -Ux` (fish universal vars). Those are NOT visible mid-run inside the
# run_theme_set subshell, so read them through a fresh `fish -c` — what a new
# shell would see. Plain `fish -c` loads universal vars; do NOT add --no-config
# (verified: --no-config skips universal-var loading).
#
# `env -u "$var"` is load-bearing: the shell running this script normally has
# the same name already EXPORTED (it was itself started by fish after a prior
# theme-set), and an inherited environment variable SHADOWS the fish universal
# of the same name in the child. Without the unset, every assertion whose
# expected value happens to equal the inherited one passes vacuously, and the
# one that differs (DFT_BACKGROUND=light on latte) fails even though theme-set
# wrote the universal correctly.
assert_env_var() {
    local var="$1" want="$2" desc="$3"
    local got
    got="$(env -u "$var" fish -c "echo \$$var" 2>/dev/null)"
    if [ "$got" = "$want" ]; then
        pass=$((pass+1))
        echo "  PASS  $desc"
    else
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        var:  \$$var"$'\n'"        got:  $got"$'\n'"        want: $want")
        echo "  FAIL  $desc"
    fi
}

# A bat/delta theme id that isn't in the tool's own list only warns and falls
# back to the default theme (#517), so check membership, not a spelled-out
# string: the wrong name copied into the test would pass an equality check.
# <list> is the captured output, one id per line. Not a pipe into `grep -q`:
# under pipefail an early match can SIGPIPE the producer.
assert_theme_listed() {
    local id="$1" list="$2" desc="$3"
    if grep -qxF -- "$id" <<<"$list"; then
        pass=$((pass+1))
        echo "  PASS  $desc"
    else
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        id:   $id"$'\n'"        not in the tool's own theme list")
        echo "  FAIL  $desc"
    fi
}

# gh-dash's live config.yml is a generated real file (cat base + theme-colors)
# rather than a symlink. Assert: (1) it is NOT a symlink, (2) it contains the
# expected per-theme `text.primary` hex, (3) exactly one `theme:` key (catches
# a stray `theme:` accidentally introduced into config-base.yml).
assert_gh_dash_config() {
    local want_hex="$1" desc="$2"
    local path="$HOME/.config/gh-dash/config.yml"
    if [ -L "$path" ]; then
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path"$'\n'"        is a symlink; expected a generated real file")
        echo "  FAIL  $desc"
        return
    fi
    if [ ! -f "$path" ]; then
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path missing")
        echo "  FAIL  $desc"
        return
    fi
    local theme_keys; theme_keys=$(grep -c "^theme:" "$path")
    if [ "$theme_keys" -ne 1 ]; then
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path"$'\n'"        expected 1 top-level theme: key, got $theme_keys")
        echo "  FAIL  $desc"
        return
    fi
    if grep -q "primary: \"$want_hex\"" "$path"; then
        pass=$((pass+1))
        echo "  PASS  $desc"
    else
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path"$'\n'"        did not contain primary: \"$want_hex\"")
        echo "  FAIL  $desc"
    fi
}

# lazygit's live config.yml is a generated real file (cat base + theme-colors)
# like gh-dash, but the theme lives under `gui: -> theme:` (indented), not a
# top-level `theme:`. Assert: (1) not a symlink, (2) exists, (3) exactly one
# top-level `gui:` key (catches a stray gui:/theme block leaking into
# config-base.yml), (4) contains the theme's signature hex (quote-agnostic —
# vendored blocks use ' or ", derived blocks may differ).
assert_lazygit_config() {
    local want_hex="$1" desc="$2"
    local path="$HOME/.config/lazygit/config.yml"
    if [ -L "$path" ]; then
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path"$'\n'"        is a symlink; expected a generated real file")
        echo "  FAIL  $desc"
        return
    fi
    if [ ! -f "$path" ]; then
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path missing")
        echo "  FAIL  $desc"
        return
    fi
    local gui_keys; gui_keys=$(grep -c "^gui:" "$path")
    if [ "$gui_keys" -ne 1 ]; then
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path"$'\n'"        expected 1 top-level gui: key, got $gui_keys")
        echo "  FAIL  $desc"
        return
    fi
    if grep -q "$want_hex" "$path"; then
        pass=$((pass+1))
        echo "  PASS  $desc"
    else
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path"$'\n'"        did not contain $want_hex")
        echo "  FAIL  $desc"
    fi
}

# hunk's live config.toml is a generated real file (cat base + theme
# fragment, fragment LAST — TOML root keys cannot follow a [table] header).
# Assert: (1) not a symlink, (2) exists, (3) exactly one root `theme = `
# key (catches a table leaking into config-base.toml and swallowing the
# fragment), (4) the value matches the expected hunk theme id.
assert_hunk_config() {
    local want_id="$1" desc="$2"
    local path="$HOME/.config/hunk/config.toml"
    if [ -L "$path" ]; then
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path"$'\n'"        is a symlink; expected a generated real file")
        echo "  FAIL  $desc"
        return
    fi
    if [ ! -f "$path" ]; then
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path missing")
        echo "  FAIL  $desc"
        return
    fi
    local theme_keys; theme_keys=$(grep -c '^theme = ' "$path")
    if [ "$theme_keys" -ne 1 ]; then
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path"$'\n'"        expected 1 root 'theme = ' key, got $theme_keys")
        echo "  FAIL  $desc"
        return
    fi
    if grep -q "^theme = \"$want_id\"" "$path"; then
        pass=$((pass+1))
        echo "  PASS  $desc"
    else
        fail=$((fail+1))
        fail_msgs+=("FAIL  $desc"$'\n'"        path: $path"$'\n'"        expected theme = \"$want_id\", got: $(grep '^theme = ' "$path")")
        echo "  FAIL  $desc"
    fi
}

# Root-keys-only invariant for hunk's config-base.toml (repo copy): a [table]
# header would swallow the fragment's root `theme` key at concat time.
assert_hunk_base_tablefree() {
    local path="$REPO/.config/hunk/config-base.toml"
    if [ -f "$path" ] && ! grep -q '^\[' "$path"; then
        pass=$((pass+1))
        echo "  PASS  hunk config-base.toml is table-free (root keys only)"
    else
        fail=$((fail+1))
        fail_msgs+=("FAIL  hunk config-base.toml missing or contains a [table] header"$'\n'"        path: $path")
        echo "  FAIL  hunk config-base.toml is table-free (root keys only)"
    fi
}

REPO="${REPO:-$PROJECTS_HOME/dotfiles}"
THEME_SET_FN="$REPO/.config/fish/functions/theme-set.fish"

# Suppress the live Ghostty reload (`__ghostty_reload`) — the test runs from
# a Ghostty window, so without this every theme-set call fires
# cmd+ctrl+shift+r at the user's real session.
export FISH_DOTFILES_TEST=1

run_theme_set() {
    # Source the function from the repo so the test works regardless of
    # whether ~/.config/fish/functions/theme-set.fish has been wired yet
    # (e.g. on a freshly-checked-out branch before re-running bootstrap).
    #
    # Prepend the repo's functions dir too (same idiom as
    # test-theme-font-stats.sh's fishrun): theme-set calls helpers —
    # __theme_set_names above all — which otherwise autoload from
    # ~/.config/fish/functions, a whole-dir symlink into the PRIMARY
    # checkout. Without this, REPO=$PWD from a worktree sources the
    # branch's theme-set but validates the name against main's theme
    # list, so a newly-added theme is rejected as unknown and nothing
    # flips.
    fish -c "set -p fish_function_path '$REPO/.config/fish/functions'; source $THEME_SET_FN; theme-set $1" >/dev/null
}

echo "theme-set smoke test"
echo "───────────────────"

# Theme-independent invariants — checked once, before any flip.
assert_hunk_base_tablefree

# Read from $REPO, not ~/.config/themes: those are symlinks into the primary
# checkout, so a branch's edit wouldn't be seen.
delta_themes="$(delta --list-syntax-themes | cut -f2)"
for f in "$REPO"/.config/themes/delta-*.gitconfig; do
    id="$(git config -f "$f" delta.syntax-theme)"
    assert_theme_listed "$id" "$delta_themes" "delta knows the syntax-theme in ${f##*/}: $id"
done

# Same for bat's ids: theme-set's own table and the sandbox's copy of it. If a
# table is reworded and nothing matches, the loop still runs once with an empty
# id and fails.
bat_themes="$(bat --list-themes --color=never)"
for f in .config/fish/functions/theme-set.fish sandbox/install-linux.sh; do
    ids="$(sed -nE 's/.*bat(_theme |=)"([^"]+)".*/\2/p' "$REPO/$f" | sort -u)"
    while IFS= read -r id; do
        assert_theme_listed "$id" "$bat_themes" "bat knows the id in ${f##*/}: $id"
    done <<<"$ids"
done

# Remember the starting theme so we can restore at the end.
start_theme="$(readlink "$HOME/.config/themes/current.tmux" 2>/dev/null | sed 's/\.tmux$//')"
: "${start_theme:=solarized}"

# Forward: solarized → mocha
run_theme_set mocha
assert_link "$HOME/.config/themes/current.tmux"               "mocha.tmux"               "current.tmux → mocha.tmux"
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-mocha.gitconfig"    "delta-current.gitconfig → delta-mocha.gitconfig"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-mocha.ghostty"      "ghostty theme.ghostty → theme-mocha.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-mocha.toml"      "starship.toml → starship-mocha.toml"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-mocha.json"       "glow glamour.json → glamour-mocha.json"
assert_gh_dash_config "#cdd6f4" "gh-dash config.yml ← base + theme-colors-mocha"
assert_lazygit_config "#89b4fa" "lazygit config.yml ← base + theme-colors-mocha"
assert_hunk_config "catppuccin-mocha" "hunk config.toml ← base + theme-mocha"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-mocha.json"         "lnav theme.json → theme-mocha.json"
assert_link "$HOME/.config/btop/themes/current.theme" "catppuccin_mocha.theme" "btop current.theme → catppuccin_mocha.theme"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-mocha.yml"            "eza theme.yml → eza-mocha.yml"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-mocha.toml"        "tealdeer config.toml → config-mocha.toml"
assert_link "$HOME/.config/jnv/config.toml"                 "config-mocha.toml"        "jnv config.toml → config-mocha.toml"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (mocha)"
assert_env_var "DFT_SYNTAX_HIGHLIGHT" "on" "DFT_SYNTAX_HIGHLIGHT=on (uniform)"

# Forward: mocha → frappe
run_theme_set frappe
assert_link "$HOME/.config/themes/current.tmux"               "frappe.tmux"                "current.tmux → frappe.tmux"
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-frappe.gitconfig"     "delta-current.gitconfig → delta-frappe.gitconfig"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-frappe.ghostty"       "ghostty theme.ghostty → theme-frappe.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-frappe.toml"       "starship.toml → starship-frappe.toml"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-frappe.json"        "glow glamour.json → glamour-frappe.json"
assert_gh_dash_config "#c6d0f5" "gh-dash config.yml ← base + theme-colors-frappe"
assert_lazygit_config "#8caaee" "lazygit config.yml ← base + theme-colors-frappe"
assert_hunk_config "catppuccin-frappe" "hunk config.toml ← base + theme-frappe"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-frappe.json"          "lnav theme.json → theme-frappe.json"
assert_link "$HOME/.config/btop/themes/current.theme" "catppuccin_frappe.theme" "btop current.theme → catppuccin_frappe.theme"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-frappe.yml"           "eza theme.yml → eza-frappe.yml"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-frappe.toml"       "tealdeer config.toml → config-frappe.toml"
assert_link "$HOME/.config/jnv/config.toml"                 "config-frappe.toml"        "jnv config.toml → config-frappe.toml"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (frappe)"
# The id has to reach BAT_THEME too. `env -u`: same shadowing trap as in
# assert_env_var.
bat_id="$(env -u BAT_THEME fish -c "echo \$BAT_THEME" 2>/dev/null)"
assert_theme_listed "$bat_id" "$bat_themes" "bat knows BAT_THEME (frappe): $bat_id"

# Forward: frappe → dracula
run_theme_set dracula
assert_link "$HOME/.config/themes/current.tmux"               "dracula.tmux"               "current.tmux → dracula.tmux"
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-dracula.gitconfig"    "delta-current.gitconfig → delta-dracula.gitconfig"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-dracula.ghostty"      "ghostty theme.ghostty → theme-dracula.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-dracula.toml"      "starship.toml → starship-dracula.toml"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-dracula.json"       "glow glamour.json → glamour-dracula.json"
assert_gh_dash_config "#f8f8f2" "gh-dash config.yml ← base + theme-colors-dracula"
assert_lazygit_config "#bd93f9" "lazygit config.yml ← base + theme-colors-dracula"
assert_hunk_config "dracula" "hunk config.toml ← base + theme-dracula"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-dracula.json"         "lnav theme.json → theme-dracula.json"
assert_link "$HOME/.config/btop/themes/current.theme" "dracula.theme" "btop current.theme → dracula.theme"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-dracula.yml"          "eza theme.yml → eza-dracula.yml"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-dracula.toml"      "tealdeer config.toml → config-dracula.toml"
assert_link "$HOME/.config/jnv/config.toml"                 "config-dracula.toml"        "jnv config.toml → config-dracula.toml"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (dracula)"

# Forward: dracula → gruvbox
run_theme_set gruvbox
assert_link "$HOME/.config/themes/current.tmux"               "gruvbox.tmux"               "current.tmux → gruvbox.tmux"
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-gruvbox.gitconfig"    "delta-current.gitconfig → delta-gruvbox.gitconfig"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-gruvbox.ghostty"      "ghostty theme.ghostty → theme-gruvbox.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-gruvbox.toml"      "starship.toml → starship-gruvbox.toml"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-gruvbox.json"       "glow glamour.json → glamour-gruvbox.json"
assert_gh_dash_config "#ebdbb2" "gh-dash config.yml ← base + theme-colors-gruvbox"
assert_lazygit_config "#458588" "lazygit config.yml ← base + theme-colors-gruvbox"
assert_hunk_config "gruvbox-dark-medium" "hunk config.toml ← base + theme-gruvbox"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-gruvbox.json"         "lnav theme.json → theme-gruvbox.json"
assert_link "$HOME/.config/btop/themes/current.theme" "gruvbox_dark.theme" "btop current.theme → gruvbox_dark.theme"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-gruvbox.yml"          "eza theme.yml → eza-gruvbox.yml"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-gruvbox.toml"      "tealdeer config.toml → config-gruvbox.toml"
assert_link "$HOME/.config/jnv/config.toml"                 "config-gruvbox.toml"        "jnv config.toml → config-gruvbox.toml"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (gruvbox)"

# Forward: gruvbox → tokyo-night
run_theme_set tokyo-night
assert_link "$HOME/.config/themes/current.tmux"               "tokyo-night.tmux"               "current.tmux → tokyo-night.tmux"
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-tokyo-night.gitconfig"    "delta-current.gitconfig → delta-tokyo-night.gitconfig"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-tokyo-night.ghostty"      "ghostty theme.ghostty → theme-tokyo-night.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-tokyo-night.toml"      "starship.toml → starship-tokyo-night.toml"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-tokyo-night.json"       "glow glamour.json → glamour-tokyo-night.json"
assert_gh_dash_config "#c0caf5" "gh-dash config.yml ← base + theme-colors-tokyo-night"
assert_lazygit_config "#7aa2f7" "lazygit config.yml ← base + theme-colors-tokyo-night"
assert_hunk_config "custom" "hunk config.toml ← base + theme-tokyo-night ([custom_theme] Storm overlay)"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-tokyo-night.json"         "lnav theme.json → theme-tokyo-night.json"
assert_link "$HOME/.config/btop/themes/current.theme" "tokyo-storm.theme" "btop current.theme → tokyo-storm.theme"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-tokyo-night.yml"      "eza theme.yml → eza-tokyo-night.yml"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-tokyo-night.toml"  "tealdeer config.toml → config-tokyo-night.toml"
assert_link "$HOME/.config/jnv/config.toml"                 "config-tokyo-night.toml"        "jnv config.toml → config-tokyo-night.toml"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (tokyo-night)"

# Forward: tokyo-night → nord
run_theme_set nord
assert_link "$HOME/.config/themes/current.tmux"               "nord.tmux"               "current.tmux → nord.tmux"
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-nord.gitconfig"    "delta-current.gitconfig → delta-nord.gitconfig"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-nord.ghostty"      "ghostty theme.ghostty → theme-nord.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-nord.toml"      "starship.toml → starship-nord.toml"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-nord.json"       "glow glamour.json → glamour-nord.json"
assert_gh_dash_config "#d8dee9" "gh-dash config.yml ← base + theme-colors-nord"
assert_lazygit_config "#5e81ac" "lazygit config.yml ← base + theme-colors-nord"
assert_hunk_config "nord" "hunk config.toml ← base + theme-nord"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-nord.json"         "lnav theme.json → theme-nord.json"
assert_link "$HOME/.config/btop/themes/current.theme" "nord.theme" "btop current.theme → nord.theme"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-nord.yml"             "eza theme.yml → eza-nord.yml"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-nord.toml"         "tealdeer config.toml → config-nord.toml"
assert_link "$HOME/.config/jnv/config.toml"                 "config-nord.toml"        "jnv config.toml → config-nord.toml"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (nord)"

# Forward: nord → rose-pine
run_theme_set rose-pine
assert_link "$HOME/.config/themes/current.tmux"               "rose-pine.tmux"               "current.tmux → rose-pine.tmux"
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-rose-pine.gitconfig"    "delta-current.gitconfig → delta-rose-pine.gitconfig"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-rose-pine.ghostty"      "ghostty theme.ghostty → theme-rose-pine.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-rose-pine.toml"      "starship.toml → starship-rose-pine.toml"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-rose-pine.json"       "glow glamour.json → glamour-rose-pine.json"
assert_gh_dash_config "#e0def4" "gh-dash config.yml ← base + theme-colors-rose-pine"
assert_lazygit_config "#31748f" "lazygit config.yml ← base + theme-colors-rose-pine"
assert_hunk_config "rose-pine" "hunk config.toml ← base + theme-rose-pine"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-rose-pine.json"         "lnav theme.json → theme-rose-pine.json"
assert_link "$HOME/.config/btop/themes/current.theme" "rose-pine.theme" "btop current.theme → rose-pine.theme"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-rose-pine.yml"        "eza theme.yml → eza-rose-pine.yml"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-rose-pine.toml"    "tealdeer config.toml → config-rose-pine.toml"
assert_link "$HOME/.config/jnv/config.toml"                 "config-rose-pine.toml"        "jnv config.toml → config-rose-pine.toml"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (rose-pine)"

# Forward: rose-pine → rose-pine-moon
run_theme_set rose-pine-moon
assert_link "$HOME/.config/themes/current.tmux"               "rose-pine-moon.tmux"               "current.tmux → rose-pine-moon.tmux"
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-rose-pine-moon.gitconfig"    "delta-current.gitconfig → delta-rose-pine-moon.gitconfig"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-rose-pine-moon.ghostty"      "ghostty theme.ghostty → theme-rose-pine-moon.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-rose-pine-moon.toml"      "starship.toml → starship-rose-pine-moon.toml"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-rose-pine-moon.json"       "glow glamour.json → glamour-rose-pine-moon.json"
assert_gh_dash_config "#e0def4" "gh-dash config.yml ← base + theme-colors-rose-pine-moon"
assert_lazygit_config "#3e8fb0" "lazygit config.yml ← base + theme-colors-rose-pine-moon"
assert_hunk_config "rose-pine-moon" "hunk config.toml ← base + theme-rose-pine-moon"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-rose-pine-moon.json"         "lnav theme.json → theme-rose-pine-moon.json"
assert_link "$HOME/.config/btop/themes/current.theme" "rose-pine-moon.theme" "btop current.theme → rose-pine-moon.theme"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-rose-pine-moon.yml"   "eza theme.yml → eza-rose-pine-moon.yml"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-rose-pine-moon.toml" "tealdeer config.toml → config-rose-pine-moon.toml"
assert_link "$HOME/.config/jnv/config.toml"                 "config-rose-pine-moon.toml"        "jnv config.toml → config-rose-pine-moon.toml"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (rose-pine-moon)"

# Forward: rose-pine-moon → everforest
run_theme_set everforest
assert_link "$HOME/.config/themes/current.tmux"               "everforest.tmux"               "current.tmux → everforest.tmux"
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-everforest.gitconfig"    "delta-current.gitconfig → delta-everforest.gitconfig"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-everforest.ghostty"      "ghostty theme.ghostty → theme-everforest.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-everforest.toml"      "starship.toml → starship-everforest.toml"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-everforest.json"       "glow glamour.json → glamour-everforest.json"
assert_gh_dash_config "#d3c6aa" "gh-dash config.yml ← base + theme-colors-everforest"
assert_lazygit_config "#7fbbb3" "lazygit config.yml ← base + theme-colors-everforest"
assert_hunk_config "everforest-dark" "hunk config.toml ← base + theme-everforest"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-everforest.json"         "lnav theme.json → theme-everforest.json"
assert_link "$HOME/.config/btop/themes/current.theme" "everforest-dark-medium.theme" "btop current.theme → everforest-dark-medium.theme"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-everforest.yml"        "eza theme.yml → eza-everforest.yml"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-everforest.toml"    "tealdeer config.toml → config-everforest.toml"
assert_link "$HOME/.config/jnv/config.toml"                 "config-everforest.toml"        "jnv config.toml → config-everforest.toml"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (everforest)"

# Forward: everforest → kanagawa
run_theme_set kanagawa
assert_link "$HOME/.config/themes/current.tmux"               "kanagawa.tmux"               "current.tmux → kanagawa.tmux"
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-kanagawa.gitconfig"    "delta-current.gitconfig → delta-kanagawa.gitconfig"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-kanagawa.ghostty"      "ghostty theme.ghostty → theme-kanagawa.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-kanagawa.toml"      "starship.toml → starship-kanagawa.toml"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-kanagawa.json"       "glow glamour.json → glamour-kanagawa.json"
assert_gh_dash_config "#dcd7ba" "gh-dash config.yml ← base + theme-colors-kanagawa"
assert_lazygit_config "#7e9cd8" "lazygit config.yml ← base + theme-colors-kanagawa"
assert_hunk_config "kanagawa-wave" "hunk config.toml ← base + theme-kanagawa"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-kanagawa.json"         "lnav theme.json → theme-kanagawa.json"
assert_link "$HOME/.config/btop/themes/current.theme" "kanagawa-wave.theme" "btop current.theme → kanagawa-wave.theme"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-kanagawa.yml"        "eza theme.yml → eza-kanagawa.yml"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-kanagawa.toml"    "tealdeer config.toml → config-kanagawa.toml"
assert_link "$HOME/.config/jnv/config.toml"                 "config-kanagawa.toml"        "jnv config.toml → config-kanagawa.toml"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (kanagawa)"

# Forward: kanagawa → latte (partial-coverage theme — only ghostty/tmux/starship
# flip; delta/glow/lnav/gh-dash stay on kanagawa by design, see spec).
run_theme_set latte
# Positive contract — what flips:
assert_link "$HOME/.config/themes/current.tmux"               "latte.tmux"               "current.tmux → latte.tmux"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-latte.ghostty"      "ghostty theme.ghostty → theme-latte.ghostty"
assert_link "$HOME/.config/starship.toml"                     "starship-latte.toml"      "starship.toml → starship-latte.toml"
assert_link "$HOME/.config/btop/themes/current.theme" "catppuccin_latte.theme" "btop current.theme → catppuccin_latte.theme (full coverage incl. Latte)"
assert_link "$HOME/.config/eza/theme.yml"                     "eza-latte.yml"            "eza theme.yml → eza-latte.yml (latte ships eza)"
assert_link "$HOME/.config/tealdeer/config.toml"             "config-latte.toml"        "tealdeer config.toml → config-latte.toml (full coverage incl. Latte)"
assert_link "$HOME/.config/jnv/config.toml"                 "config-latte.toml"        "jnv config.toml → config-latte.toml"
assert_env_var "DFT_BACKGROUND" "light" "DFT_BACKGROUND=light (latte)"
assert_lazygit_config "#1e66f5" "lazygit config.yml ← base + theme-colors-latte (flips; has a Latte variant)"
assert_hunk_config "catppuccin-latte" "hunk config.toml ← base + theme-latte (flips; has a Latte variant)"
# Negative contract — what does NOT flip (partial coverage stays on previous theme = kanagawa):
assert_link "$HOME/.config/themes/delta-current.gitconfig"    "delta-kanagawa.gitconfig"        "delta stays on kanagawa (no delta-latte.gitconfig)"
assert_link "$HOME/.config/glow/glamour.json"                 "glamour-kanagawa.json"           "glow stays on kanagawa (no glamour-latte.json)"
assert_link "$HOME/.config/lnav/configs/installed/theme.json" "theme-kanagawa.json"             "lnav stays on kanagawa (no theme-latte.json)"
assert_gh_dash_config "#dcd7ba" "gh-dash stays on kanagawa (no theme-colors-latte.yml)"

# Reverse: latte → solarized
run_theme_set solarized
assert_link "$HOME/.config/themes/current.tmux"               "solarized.tmux"             "current.tmux → solarized.tmux (reverse)"
assert_link "$HOME/.config/ghostty/theme.ghostty"             "theme-solarized.ghostty"    "ghostty theme.ghostty → theme-solarized.ghostty (reverse)"
assert_link "$HOME/.config/starship.toml"                     "starship-solarized.toml"    "starship.toml → starship-solarized.toml (reverse)"
assert_link "$HOME/.config/btop/themes/current.theme" "solarized_dark.theme" "btop current.theme → solarized_dark.theme (reverse)"
assert_hunk_config "solarized-dark" "hunk config.toml ← base + theme-solarized (reverse)"
assert_env_var "DFT_BACKGROUND" "dark" "DFT_BACKGROUND=dark (solarized, reverse)"

# Restore starting state.
run_theme_set "$start_theme"

# Summary
echo
echo "───────────────────"
echo "$pass passed, $fail failed"
if [ "$fail" -gt 0 ]; then
    echo
    printf '%s\n' "${fail_msgs[@]}"
    exit 1
fi

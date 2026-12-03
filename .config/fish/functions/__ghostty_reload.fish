function __ghostty_reload \
        --description 'Trigger Ghostty config reload via System Events when Ghostty is frontmost; echo a status line'
    # Ghostty has no CLI reload action — the only path is the per-surface
    # `reload_config` keybind (cmd+ctrl+shift+r in this config). We
    # synthesize that keystroke via System Events, which routes to the
    # frontmost app. Skip when Ghostty isn't frontmost so we don't
    # inject the keystroke into a different app. First call may prompt
    # for Accessibility permission on the terminal hosting fish; without
    # it the keystroke fails (-25211). A failed keystroke prints the
    # osascript error to stderr and returns non-zero — stderr because
    # theme-set/font-set call this with stdout sent to /dev/null.
    if set -q FISH_DOTFILES_TEST
        echo "skipped (FISH_DOTFILES_TEST set)"
        return
    end
    set -l frontmost (osascript -e 'tell application "System Events" to get name of first application process whose frontmost is true' 2>/dev/null)
    if test (string lower -- $frontmost) = ghostty
        set -l out (osascript -e 'tell application "System Events" to keystroke "r" using {command down, control down, shift down}' 2>&1)
        set -l rc $status
        if test $rc -ne 0
            echo "__ghostty_reload: reload keystroke failed (osascript exit $rc)" >&2
            set -q out[1]; and printf '  %s\n' $out >&2
            if string match -q -- '*-25211*' "$out"
                echo "  hint: grant Accessibility to the app hosting fish in System Settings → Privacy & Security → Accessibility" >&2
            end
            return $rc
        end
        echo "cmd+ctrl+shift+r sent to focused window (other windows: manual)"
    else
        echo "hit cmd+ctrl+shift+r per window (frontmost is $frontmost, not Ghostty)"
    end
end

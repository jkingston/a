# a shell integration for fish: OSC 133 semantic prompts, OSC 7 cwd, title.
# Auto-sourced from /etc/fish/conf.d/a.fish; safe to source more than once.
# Fish >= 4.0 emits OSC 133 prompt marks natively (fish feature `mark-prompt`),
# so for those versions only add OSC 7 and the window title. Older fish gets
# the full set of hooks.

if not status is-interactive
    return
end
if set -q __A_SHELL_INTEGRATION
    return
end
set -g __A_SHELL_INTEGRATION fish

function __a_urlencode
    set -l p (string replace -a '%' '%25' -- $argv[1])
    set p (string replace -a ' ' '%20' -- $p)
    set p (string replace -a '#' '%23' -- $p)
    set p (string replace -a '?' '%3F' -- $p)
    printf '%s' $p
end

function __a_cwd_title
    set -l host $hostname
    printf '\e]7;file://%s%s\e\\' "$host" (__a_urlencode "$PWD")
    printf '\e]0;%s@%s: %s\a' "$USER" (string replace -r '\..*$' '' -- "$host") (string replace -r "^$HOME" '~' -- "$PWD")
end

# Fish 4.0+ (and current Arch fish) already emits OSC 133 A/B/C/D itself.
if string match -qr '^([4-9]|[1-9][0-9])\.' -- $FISH_VERSION
    function __a_precmd --on-event fish_prompt
        __a_cwd_title
    end
    return
end

# Legacy fish (< 4.0): emit the prompt marks ourselves.
function __a_precmd --on-event fish_prompt
    set -l ret $status
    printf '\e]133;D;%s\a' $ret
    __a_cwd_title
    printf '\e]133;A\a'
end

function __a_preexec --on-event fish_preexec
    printf '\e]133;C\a'
end

# Wrap fish_prompt once so OSC 133 B is emitted after the prompt text.
if functions -q fish_prompt
    functions -c fish_prompt __a_original_fish_prompt
    function fish_prompt
        __a_original_fish_prompt
        printf '\e]133;B\a'
    end
end

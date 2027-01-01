# a shell integration for fish: OSC 7 cwd and window title.
# Auto-sourced from /etc/fish/conf.d/a.fish; safe to source more than once.
# Fish >= 4.0 emits OSC 133 semantic prompt marks natively; only OSC 7 and the
# window title are added here.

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

function __a_precmd --on-event fish_prompt
    __a_cwd_title
end

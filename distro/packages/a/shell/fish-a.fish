# Global fish hook: load a's shell integration when fish is installed.
if status is-interactive
    test -r /usr/share/a/shell/a.fish; and source /usr/share/a/shell/a.fish
end

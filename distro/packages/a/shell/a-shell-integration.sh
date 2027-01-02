# Enable a's shell integration for login shells (sourced by /etc/profile).
# Bash gets it here for `a --session` / tmux login shells; the installer also
# adds the bash snippet to new users' ~/.bashrc for non-login interactive
# shells. zsh users source /usr/share/a/shell/a.zsh explicitly; fish loads
# /etc/fish/conf.d/a.fish automatically.

case $- in
*i*) ;;
*) return 0 2>/dev/null || exit 0 ;;
esac

if [ -n "${BASH_VERSION-}" ] && [ -r /usr/share/a/shell/a.bash ]; then
	. /usr/share/a/shell/a.bash
elif [ -n "${ZSH_VERSION-}" ] && [ -r /usr/share/a/shell/a.zsh ]; then
	. /usr/share/a/shell/a.zsh
fi

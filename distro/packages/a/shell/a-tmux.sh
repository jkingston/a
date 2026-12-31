# Start (or reattach to) the console tmux session for local interactive login
# shells on a's terminal. Sourced from /etc/profile.
#
# tmux is the console UI: closing the last session, closing all sessions or
# detaching must never leave the user at a bare login prompt. The loop runs
# `tmux new-session -A` again whenever the client exits:
#   - sessions exist -> attach the most recently used one;
#   - no sessions     -> create a new default session.
# `prefix + d` therefore reattaches; use a's lock screen (or poweroff/reboot/
# loginctl terminate-session) to leave the console deliberately.
#
# Non-interactive shells, SSH logins, tmux panes ($TMUX), non-a terminals and
# explicit A_NO_TMUX=1 logins are untouched. Three consecutive startup failures
# break out instead of spinning forever (e.g. a broken tmux configuration).

case $- in
*i*) ;;
*) return 0 2>/dev/null || exit 0 ;;
esac

if [ -t 0 ] && [ -t 1 ] &&
	[ -z "${TMUX-}" ] &&
	[ -z "${SSH_CONNECTION-}" ] &&
	[ "${TERM-}" = xterm-ghostty ] &&
	[ -z "${A_NO_TMUX-}" ] &&
	command -v tmux >/dev/null 2>&1; then
	__a_tmux_failures=0
	while :; do
		if tmux new-session -A; then
			__a_tmux_failures=0
		else
			__a_tmux_failures=$((__a_tmux_failures + 1))
			if [ "$__a_tmux_failures" -ge 3 ]; then
				break
			fi
			sleep 0.2
		fi
	done
	unset __a_tmux_failures
	exit
fi

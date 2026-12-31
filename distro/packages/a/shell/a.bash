# a shell integration for bash: OSC 133 semantic prompts, OSC 7 cwd, title.
# Loaded from /etc/profile.d for login shells and from ~/.bashrc for new users.
# Safe to source more than once; does nothing in non-interactive shells.

[[ $- == *i* ]] || return 0
[[ -n ${__A_SHELL_INTEGRATION-} ]] && return 0
__A_SHELL_INTEGRATION=bash

__a_urlencode() {
	local p=$1
	p=${p//\%/%25}
	p=${p// /%20}
	p=${p//#/%23}
	p=${p//\?/%3F}
	printf '%s' "$p"
}

__a_osc7() {
	printf '\033]7;file://%s%s\033\\' "${HOSTNAME:-localhost}" "$(__a_urlencode "$PWD")"
}

__a_title() {
	local host=${HOSTNAME:-localhost}
	host=${host%%.*}
	printf '\033]0;%s@%s: %s\007' "${USER:-}" "$host" "${PWD/#$HOME/~}"
}

# Runs before the prompt: report the previous command's status, working
# directory and title, then mark the prompt start.
__a_precmd() {
	local __a_status=$?
	# A later startup file or prompt theme may have replaced PS1 after this
	# snippet was first sourced; keep the input mark at the end of the prompt.
	case ${PS1-} in
	*"$__a_prompt_end"*) ;;
	?*) PS1="${PS1}${__a_prompt_end}" ;;
	esac
	printf '\033]133;D;%s\007' "$__a_status"
	__a_osc7
	__a_title
	printf '\033]133;A\007'
}

# End of the prompt (PS1) marks where user input begins. Readline invisible
# wrappers keep the marker out of prompt-width calculations.
__a_prompt_end=$'\[\033]133;B\007\]'
case ${PS1-} in
*"$__a_prompt_end"*) ;;
?*) PS1="${PS1}${__a_prompt_end}" ;;
esac

# PS0 is displayed after a command line is read and before it is executed:
# that is the OSC 133 "command executed" mark without a DEBUG trap (which
# would fire inside functions and subshells too). Do not use \[...\] here:
# PS0 is not run through readline's prompt-width translation and would emit
# literal SOH/STX bytes.
__a_preexec=$'\033]133;C\007'
case ${PS0-} in
*"$__a_preexec"*) ;;
*) PS0="${PS0}${__a_preexec}" ;;
esac

# Run first so $? still belongs to the user's command, even when other prompt
# hooks (Arch's default title hook, completion, prompt themes) are present.
if [[ ${PROMPT_COMMAND@a} == *a* ]]; then
	PROMPT_COMMAND=(__a_precmd "${PROMPT_COMMAND[@]}")
else
	# In this branch PROMPT_COMMAND is a string by definition; shellcheck still
	# sees the array branch above.
	# shellcheck disable=SC2128,SC2178
	PROMPT_COMMAND="__a_precmd${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
fi

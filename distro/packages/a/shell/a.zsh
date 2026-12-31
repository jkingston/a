# a shell integration for zsh: OSC 133 semantic prompts, OSC 7 cwd, title.
# Source from ~/.zshrc; safe to source more than once.

[[ -o interactive ]] || return 0
[[ -n ${__A_SHELL_INTEGRATION-} ]] && return 0
typeset -g __A_SHELL_INTEGRATION=zsh

autoload -Uz add-zsh-hook

__a_urlencode() {
	emulate -L zsh
	local p=$1
	p=${p//\%/%25}
	p=${p// /%20}
	p=${p//\#/%23}
	p=${p//\?/%3F}
	print -rn -- "$p"
}

__a_precmd() {
	local ret=$?
	# Prompt themes may replace PROMPT after this file is sourced.
	if [[ -n ${PROMPT-} && ${PROMPT} != *$'\e]133;B\a'* ]]; then
		PROMPT="${PROMPT}"$'%{\e]133;B\a%}'
	fi
	print -rn -- $'\e]133;D;'"$ret"$'\a'
	print -rn -- $'\e]7;file://'"${HOST:-localhost}$(__a_urlencode "$PWD")"$'\e\\'
	print -rn -- $'\e]0;'"${USER:-}@${${HOST:-localhost}%%.*}: ${PWD/#$HOME/~}"$'\a'
	print -rn -- $'\e]133;A\a'
}

__a_preexec() {
	print -rn -- $'\e]133;C\a'
}

add-zsh-hook precmd __a_precmd
add-zsh-hook preexec __a_preexec

# %{...%} tells zsh the sequence has zero display width.
if [[ -n ${PROMPT-} && ${PROMPT} != *$'\e]133;B\a'* ]]; then
	PROMPT="${PROMPT}"$'%{\e]133;B\a%}'
fi

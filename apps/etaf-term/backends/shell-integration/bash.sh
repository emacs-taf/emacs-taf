# etaf-term shell integration for Bash (OSC 7 + OSC 133 + OSC 51 helper)
[ -n "${ETAF_TERM_BASH_LOADED:-}" ] && return 0
ETAF_TERM_BASH_LOADED=1

__etaf_term_in_cmd=0

__etaf_term_debug_trap() {
  [ "$BASH_COMMAND" = "$PROMPT_COMMAND" ] && return
  if [ "$__etaf_term_in_cmd" -eq 0 ]; then
    __etaf_term_in_cmd=1
    printf '\033]133;C;cmdline=%s\007' "${BASH_COMMAND//;/ }"
  fi
}

__etaf_term_prompt_cmd() {
  local rc=$?
  if [ "$__etaf_term_in_cmd" -eq 1 ]; then
    printf '\033]133;D;%d\007' "$rc"
    __etaf_term_in_cmd=0
  fi
  printf '\033]7;file://%s%s\007' "${HOSTNAME:-localhost}" "${PWD}"
  printf '\033]133;A\007'
}

etaf_cmd() {
  printf '\033]51;E%s\007' "$*"
}

trap '__etaf_term_debug_trap' DEBUG
PROMPT_COMMAND="__etaf_term_prompt_cmd${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
PS1="${PS1}\[\033]133;B\007\]"

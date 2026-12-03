# etaf-term shell integration for Zsh (OSC 7 + OSC 133 + OSC 51 helper)
# Source this file or let etaf-term inject it automatically.
[[ -n "${ETAF_TERM_ZSH_LOADED:-}" ]] && return 0
ETAF_TERM_ZSH_LOADED=1

__etaf_term_last_cmd=""
__etaf_term_in_cmd=0

__etaf_term_osc7() {
  printf '\e]7;file://%s%s\a' "${HOST:-localhost}" "${PWD}"
}

__etaf_term_preexec() {
  __etaf_term_last_cmd="$1"
  __etaf_term_in_cmd=1
  local LC_ALL=C s="${1//$'\n'/ }" out="" i ch
  (( ${#s} > 240 )) && s="${s[1,240]}"
  for (( i = 1; i <= ${#s}; i++ )); do
    ch="${s[i]}"
    case "$ch" in
      [a-zA-Z0-9._~/-]) out+="$ch" ;;
      ' ') out+="%20" ;;
      *) printf -v ch '%%%02X' "'$ch"; out+="$ch" ;;
    esac
  done
  printf '\e]133;C;cmdline_url=%s\a' "$out"
}

__etaf_term_precmd() {
  local rc=$?
  if (( __etaf_term_in_cmd )); then
    printf '\e]133;D;%d\a' "$rc"
    __etaf_term_in_cmd=0
  fi
  __etaf_term_osc7
  printf '\e]133;A\a'
}

etaf_cmd() {
  local cmd="$1"
  shift
  local payload="$cmd"
  for arg in "$@"; do
    payload="${payload} ${arg}"
  done
  printf '\e]51;E%s\a' "$payload"
}

autoload -Uz add-zsh-hook
add-zsh-hook preexec __etaf_term_preexec
add-zsh-hook precmd __etaf_term_precmd
if [[ "$PROMPT" != *$'\e]133;B\a'* ]]; then
  PROMPT="${PROMPT}"$'%{\e]133;B\a%}'
fi

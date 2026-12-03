# etaf-term shell integration for Fish (OSC 7 + OSC 133 + OSC 51 helper)
if set -q ETAF_TERM_FISH_LOADED
    exit 0
end
set -g ETAF_TERM_FISH_LOADED 1

function __etaf_term_preexec --on-event fish_preexec
    printf '\e]133;C;cmdline=%s\a' (string replace -a ';' ' ' -- "$argv[1]")
end

function __etaf_term_postexec --on-event fish_postexec
    printf '\e]133;D;%d\a' "$status"
end

function __etaf_term_prompt --on-event fish_prompt
    printf '\e]7;file://%s%s\a' (hostname) "$PWD"
    printf '\e]133;A\a'
end

function etaf_cmd
    printf '\e]51;E%s\a' (string join ' ' $argv)
end

set -u
cd "$(dirname "$0")" || exit 1
REX_BLOCK=controller

rex() {
    case $* in
        '--autostart=false block call -s session -b supervisor process')
            jq -n --arg cwd "$(pwd -P)" '{foreground: {pid: 42, name: "drinky", cwd: $cwd}}'
            ;;
        '--autostart=false block call -s session -b supervisor program_status')
            printf '{"records":[{"state":"%s","app":"drinky",\n' "$reported"
            printf '"owner":{"name":"drinky","pid":%s}}]}\n' "$owner"
            ;;
        '--autostart=false block call -s session -b supervisor size')
            printf '{"rows":6,"columns":%s}\n' "${columns:-80}"
            ;;
        '--autostart=false capture -s session -b supervisor --trim') printf '%s\n' "$screen" ;;
        '--autostart=false window inspect -s session window --json') printf '%s\n' "$layout" ;;
        '--autostart=false send-key -s session -b supervisor ctrl+d') echo quit ;;
        '--autostart=false wait -s session window --for 1s') return "${wait_status:-0}" ;;
        *) return 1 ;;
    esac
}

sleep() {
    reported=done
}

check() {
    local expected=$1 reported=$2 screen=${3:-} owner=${4:-42} output status
    output=$(source ./watch.sh session "${5:-supervisor}" "${6:-42}" "${@:7}")
    status=$?
    if [[ $expected == refuse ]]; then
        [[ $status != 0 && -z $output ]] && return 0
    elif [[ $status == 0 && $output == "$expected" ]]; then
        return 0
    fi
    printf 'Expected %s, got %s (status %d).\n' "$expected" "$output" "$status" >&2
    exit 1
}

pause='Turn paused: context can overflow
Ctrl+R: Continue · Ctrl+T: Handoff · Esc: Cancel turn'
check check-pause working "$pause"
narrow='Turn paused: context can over…
Ctrl+R: Continue
Ctrl+T: Handoff
Esc: Cancel turn'
columns=30 check check-pause working "$narrow"
columns=80 check done working "$narrow"
columns=14 check refuse working 'Turn paused: …
Ctrl+R: Conti…
Ctrl+T: Hando…
Esc: Cancel t…'
check done working "$pause"$'\n1\n2\n3\n4\n5\n6'
check done working 'Turn paused: context can overflow'
check idle idle "$pause"
check error error
check blocked blocked
check refuse working "$pause" 43
check refuse done '' 42 supervisor 43
REX_BLOCK=supervisor check refuse done
check refuse unknown

layout='{"session_id":"session","window_id":"window",
    "layers":[{"blocks":[{"block_id":"supervisor"}]}]}'
footer='──────────────────────────

──────────────────────────
Model: server/local/worker'

finish() {
    check "$1" "$2" "$3" "${4:-42}" supervisor 42 --finish window
}

finish $'quit\nclosed' done "$footer"
wait_status=3 finish $'quit\nclosed' done "$footer"
wait_status=1 finish $'quit\nunconfirmed' done "$footer"
finish kept done "${footer/$'\n\n'/$'\ndraft\n'}"
finish kept done "$footer"$'\nPress Ctrl+D again to quit.'
finish kept done ''
finish refuse done "$footer" 43
finish busy working "$footer"
finish busy blocked "$footer"
finish kept idle "$footer"
finish kept error "$footer"
REX_BLOCK=supervisor finish refuse done "$footer"
layout=${layout/supervisor/other} finish kept done "$footer"
layout=$(jq '.window_id = "other"' <<< "$layout") finish kept done "$footer"
layout=$(jq '.session_id = "other"' <<< "$layout") finish kept done "$footer"
layout=$(jq '.layers[0].blocks += [{block_id:"extra"}]' <<< "$layout")
finish kept done "$footer"
finish busy working "$footer"

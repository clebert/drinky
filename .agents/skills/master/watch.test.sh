set -u
cd "$(dirname "$0")" || exit 1
REX_BLOCK=master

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
        *) return 1 ;;
    esac
}

sleep() {
    reported=done
}

check() {
    local expected=$1 reported=$2 screen=${3:-} owner=${4:-42} output status
    output=$(source ./watch.sh session "${5:-supervisor}" "${6:-42}")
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
check refuse done '' 42 master
check refuse unknown

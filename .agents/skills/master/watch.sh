set -euo pipefail

session=${1:?missing session}
pane=${2:?missing pane}
pid=${3:?missing PID}
[[ "$pane" != "${REX_BLOCK:?missing master pane}" ]] || exit 1
root=$(pwd -P)

query() {
    rex --autostart=false block call -s "$session" -b "$pane" "$1"
}

for ((poll = 0; poll < 20; poll++)); do
    query process | jq -e --arg root "$root" --arg pid "$pid" '
        .foreground | .name == "drinky" and .cwd == $root and (.pid | tostring) == $pid
    ' >/dev/null
    state=$(query program_status | jq -er --arg pid "$pid" '
        [.records[] | select(.id == null)] | select(length == 1) | .[0]
        | select(.app == "drinky" and .owner.name == "drinky" and (.owner.pid | tostring) == $pid)
        | .state
    ')
    case $state in
        working) ;;
        done|error|idle|blocked) echo "$state"; exit 0 ;;
        *) exit 1 ;;
    esac

    size=$(query size | jq -er '
        [.rows, .columns] | select(all(.[]; type == "number" and . > 0)) | @tsv
    ')
    read -r rows columns <<< "$size"
    handoff='Ctrl+T: Handoff'
    (( columns >= ${#handoff} )) || exit 1
    title='Turn paused: context can overflow'
    if (( columns < ${#title} )); then title="${title:0:columns-1}…"; fi
    pause=$(rex --autostart=false capture -s "$session" -b "$pane" --trim | tail -n "$rows" |
        awk -v title="$title" -v handoff="$handoff" '
            { sub(/^ +/, ""); sub(/ +$/, "") }
            $0 == title { start = NR }
            start && NR > start && NR <= start + 3 && index($0, handoff) { found = 1 }
            END { print found + 0 }
        ')
    if [[ $pause == 1 ]]; then
        echo check-pause
        exit 0
    fi
    sleep 10
done
echo working

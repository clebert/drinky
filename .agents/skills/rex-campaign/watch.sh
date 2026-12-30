set -euo pipefail

session=${1:?missing session}
pane=${2:?missing pane}
pid=${3:?missing PID}
[[ "$pane" != "${REX_BLOCK:?missing controller pane}" ]] || exit 1
root=$(pwd -P)

query() {
    rex --autostart=false block call -s "$session" -b "$pane" "$1"
}

observe() {
    query process | jq -e --arg root "$root" --arg pid "$pid" '
        .foreground | .name == "drinky" and .cwd == $root and (.pid | tostring) == $pid
    ' >/dev/null
    state=$(query program_status | jq -er --arg pid "$pid" '
        [.records[] | select(.id == null)] | select(length == 1) | .[0]
        | select(.app == "drinky" and .owner.name == "drinky" and (.owner.pid | tostring) == $pid)
        | .state
    ')
}

capture() {
    rex --autostart=false capture -s "$session" -b "$pane" --trim
}

if [[ ${4:-} == --finish ]]; then
    [[ $# == 5 ]] || exit 1
    window=${5:?missing window}
    observe
    case $state in
        done) ;;
        working|blocked) echo busy; exit 0 ;;
        *) echo kept; exit 0 ;;
    esac
    rex --autostart=false window inspect -s "$session" "$window" --json |
        jq -e --arg session "$session" --arg window "$window" --arg pane "$pane" '
            .session_id == $session and .window_id == $window and
            [.layers[].blocks[].block_id] == [$pane]
        ' >/dev/null || { echo kept; exit 0; }
    capture | tail -n 4 | awk '
        NR == 1 && /^(─)+$/ { edge = $0 }
        NR == 2 && $0 == "" { empty = 1 }
        NR == 3 && edge && $0 == edge { framed = 1 }
        NR == 4 && /Model: / { status = 1 }
        END { exit !(empty && framed && status) }
    ' || { echo kept; exit 0; }
    rex --autostart=false send-key -s "$session" -b "$pane" ctrl+d
    result=0
    rex --autostart=false wait -s "$session" "$window" --for 1s >/dev/null 2>&1 || result=$?
    case $result in
        0|3) echo closed ;;
        *) echo unconfirmed ;;
    esac
    exit 0
fi

[[ $# == 3 ]] || exit 1
for ((poll = 0; poll < 20; poll++)); do
    observe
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
    pause=$(capture | tail -n "$rows" |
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

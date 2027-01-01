#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

log() {
    printf '[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$1"
}

log "Check the documented Zig release series. Installed compiler: $(zig version)"
series=$(sed -n 's/^ *\.minimum_zig_version = "\([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' build.zig.zon)
for file in README.md www/index.html; do
    named=$(grep -oE 'Zig [0-9]+\.[0-9]+\.[0-9]+' "$file" | sort -u)
    if [ "$named" != "Zig $series" ]; then
        printf 'check: %s must name Zig %s, the release series that build.zig.zon tracks.\n' \
            "$file" "${series:-?}" >&2
        exit 1
    fi
done

log 'Build Drinky and the generators.'
zig build ${GITHUB_ACTIONS:+--verbose}
log 'Check Zig formatting.'
zig fmt --check build.zig build.zig.zon src lib scripts
log 'Scan for code comments.'
zig run scripts/comment_scan.zig -- build.zig build.zig.zon src lib scripts
log 'Check line widths.'
zig run scripts/width_scan.zig -- build.zig build.zig.zon src lib scripts

log 'Check the allocation failure tests.'
for file in $(grep -rl 'checkAllAllocationFailures(' src lib scripts --include='*.zig'); do
    if tr -d ' \n' <"$file" | grep -oE 'checkAllAllocationFailures\([^,]*,' |
        grep -qv 'no_resize_allocator,$'; then
        printf 'check: %s runs checkAllAllocationFailures on an allocator that can resize.\n' \
            "$file" >&2
        printf 'Its allocation count can change between runs. Use core.testing.no_resize_allocator.\n' >&2
        exit 1
    fi
    if tr -d '[:space:]' <"$file" |
        grep -qE '\.paint\([^;]*\)catchreturnerror\.OutOfMemory'; then
        printf 'check: %s changes a render error into OutOfMemory.\n' "$file" >&2
        printf 'Allocation tests must preserve render errors. Use a non-failing output writer.\n' >&2
        exit 1
    fi
done

log 'Check formatting with Prettier.'
npx --yes prettier@3 --check --log-level warn '**/*.md' 'www/**/*.{html,css,js}'

log 'Build and run the tests in safe mode.'
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT
{
    zig build test -Doptimize=safe --summary all ${GITHUB_ACTIONS:+--verbose} &&
        touch "$logs/passed"
} 2>&1 | tee "$logs/summary"
[ -f "$logs/passed" ] || exit 1

log 'Compare the declared and executed test counts.'
ran=$(grep -oE '/[0-9]+ tests passed' "$logs/summary" | grep -oE '[0-9]+')
declared=$(grep -rhE '^test ' src lib scripts --include='*.zig' | wc -l | tr -d ' ')

if [ "${ran:-0}" != "$declared" ]; then
    printf 'check: %s tests declared in source but only %s ran.\n' "$declared" "${ran:-0}" >&2
    printf 'A test file is not reachable from its module root.\n' >&2
    exit 1
fi

printf 'check: all %s declared tests ran.\n' "$declared"

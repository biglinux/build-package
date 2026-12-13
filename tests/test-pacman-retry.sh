#!/usr/bin/env bash
# pacman-retry reruns a transaction only when a download was cut, and gives
# back pacman's own status. A fake pacman prints, on each call, the stderr a
# real pacman 7.1 printed in that case, and records its arguments.
set -Eeuo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat > "$work/bin/pacman" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
n=$(wc -l < "$CALLS")
[[ -f $ERRORS/$n ]] || exit 0
cat "$ERRORS/$n" >&2
exit 7
FAKE
chmod +x "$work/bin/pacman"

# The two endings a stream reset gave in real builds, and a failure no rerun fixes.
cut_library='error: failed retrieving file '\''linux-big73-7.3.8-2-x86_64.pkg.tar.zst'\'' from packages.biglinux.com.br : HTTP/2 stream 3 reset by server (error 0x1 PROTOCOL_ERROR)
error: failed to commit transaction (download library error)'
cut_skipped='error: failed retrieving file '\''qt6-webengine-6.140.0-1-x86_64.pkg.tar.zst'\'' from mirrors.manjaro.org : HTTP/2 stream 13 reset by server (error 0x1 PROTOCOL_ERROR)
warning: too many errors from mirrors.manjaro.org, skipping for the remainder of this transaction
warning: failed to retrieve some files
error: failed to commit transaction (unexpected error)'
# A caller's --color=always wins over ours; the color resets inside the line.
cut_colored=$'\e[1;31merror: \e[0mfailed retrieving file '\''base-3-2-any.pkg.tar.zst'\'' from mirrors.manjaro.org : HTTP/2 stream 1 reset by server (error 0x1 PROTOCOL_ERROR)'
conflict='error: failed to commit transaction (conflicting files)'

fail=0
check() {  # check NAME EXPECTED ACTUAL
    if [[ $2 == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1: expected [$2], got [$3]"; fail=1; fi
}

run() {  # run ERROR... -> "exit status/calls", one ERROR per failing call
    local case_dir status=0 n=0 error
    case_dir=$(mktemp -d "$work/case.XXXXXX")
    mkdir "$case_dir/errors"
    for error; do
        n=$((n + 1))
        printf '%s\n' "$error" > "$case_dir/errors/$n"
    done
    : > "$case_dir/calls"
    CALLS=$case_dir/calls ERRORS=$case_dir/errors PATH="$work/bin:$PATH" \
        bash "$here/../scripts/pacman-retry.sh" -S --noconfirm base \
        > "$case_dir/out" 2> "$case_dir/err" || status=$?
    printf '%s/%s' "$status" "$(wc -l < "$case_dir/calls")"
}

check 'a clean transaction runs once' '0/1' "$(run)"
check 'a cut download is installed on the rerun' '0/2' "$(run "$cut_library")"
check 'a cut with another final error is rerun too' '0/2' "$(run "$cut_skipped")"
check 'a cut in color is rerun too' '0/2' "$(run "$cut_colored")"
check 'four cuts in a row still install' '0/5' "$(run "$cut_library" "$cut_library" "$cut_skipped" "$cut_library")"
check 'five cuts give up with pacman'"'"'s status' '7/5' \
    "$(run "$cut_library" "$cut_library" "$cut_library" "$cut_library" "$cut_library")"
check 'a conflict is not rerun' '7/1' "$(run "$conflict")"
check 'a conflict after a cut stops there' '7/2' "$(run "$cut_library" "$conflict")"

: > "$work/calls"
CALLS=$work/calls ERRORS=$work/none PATH="$work/bin:$PATH" \
    bash "$here/../scripts/pacman-retry.sh" -Syyu --needed --noconfirm
check 'pacman gets the arguments as given' '--color=never -Syyu --needed --noconfirm' "$(< "$work/calls")"

mkdir "$work/shown"
printf '%s\n' "$cut_library" > "$work/shown/1"
: > "$work/calls"
CALLS=$work/calls ERRORS=$work/shown PATH="$work/bin:$PATH" \
    bash "$here/../scripts/pacman-retry.sh" -S base 2> "$work/stderr"
check 'pacman'"'"'s errors still reach the log' 1 "$(grep -c 'reset by server' "$work/stderr")"

((fail == 0)) && echo && echo 'all passed'
exit "$fail"

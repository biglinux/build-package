#!/usr/bin/env bash
# pacman, run again when a download was cut. A CDN that resets one stream
# fails the transaction before anything is installed, while what arrived
# stays in the cache and the cut files resume from their .part; a rerun
# fetches only the rest. Any other failure returns at once.
#
# The per-file line is the signal: the transaction's final error varies
# (download library error, unexpected error) while it does not. stderr goes
# to a file, not a pipe, which a daemon a scriptlet starts would hold open.
set -uo pipefail

max_attempts=5
errors=$(mktemp) || exit 1
trap 'rm -f -- "$errors"' EXIT

for ((attempt = 1; ; attempt++)); do
    LC_ALL=C pacman --color=never "$@" 2>"$errors"
    status=$?
    cat -- "$errors" >&2
    if ((status == 0 || attempt == max_attempts)) ||
        ! grep -q "failed retrieving file '" "$errors"; then
        exit "$status"
    fi
    printf 'pacman-retry: a download was interrupted; attempt %s of %s\n' \
        "$((attempt + 1))" "$max_attempts" >&2
done

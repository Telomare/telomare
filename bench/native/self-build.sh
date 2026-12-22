#!/usr/bin/env bash
# Pass as --compiler to time the same serialized request on both paths.
set -eu
: "${COMPILER:?set COMPILER to the native BuildMain executable}"
work=$(mktemp -d)
trap 'rm -f "$work/request" "$work/1" "$work/4"; rmdir "$work"' EXIT
cat > "$work/request"
for jobs in 1 4; do
    echo "jobs=$jobs" >&2
    time "$COMPILER" "$@" --jobs "$jobs" --parallel-stats < "$work/request" > "$work/$jobs"
done
cmp "$work/1" "$work/4" >&2
cat "$work/1"

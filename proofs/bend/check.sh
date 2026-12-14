#!/usr/bin/env bash
# Run in the directory containing Spec, LAWS and PROOF.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
verdict() {
    bend "$1/PROOF.bend" --verdict >"$work/log" 2>&1
}
if ! verdict . || ! grep -qx 'ALL PROOFS CHECK' "$work/log"; then
    cat "$work/log" >&2
    exit 1
fi
cat "$work/log"
reject() {
    local dir="$work/$1"
    mkdir "$dir"
    cp ./*.bend "$dir/"
    sed -i "$3" "$dir/$2.bend"
    if verdict "$dir" || ! grep -qx 'SOME PROOFS FAIL' "$work/log" ||
        ! grep -Fq "$4" "$work/log"; then
        cat "$work/log" >&2
        echo "Expected a proof failure for $1" >&2
        exit 1
    fi
    echo "Rejected $1"
}
reject missing PROOF '/^def L.fusion/,/^$/d' 'TODO'
reject drop Spec '/case Drop{}:/ {n;s/Zero{}/x/;}' 'L.iter_zero'
reject polarity Spec 's/arms(f, g)}/arms(g, f)}/' 'L.branch'
reject stale Spec 's/left(r), right(r)/left(r), s/' 'L.guarded'
reject exhaustion Budget '/^def limit/,/^$/s/Next{None{}}/None{}/' 'L.fuel_tests'

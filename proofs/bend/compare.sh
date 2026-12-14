#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home"
mkdir -p "$HOME"
cp proofs/bend/{Machine,Spec,Budget,Charges}.bend "$work/"
runghc -XGHC2021 -Wno-x-partial -isrc -iarena -itest proofs/bend/Fixtures.hs >"$work/Fixtures.bend"
count=$(grep -c '^def selected_' "$work/Fixtures.bend")
for group in source work allocated; do
    test "$count" -eq "$(grep -c "^def ${group}_" "$work/Fixtures.bend")"
done
bend "$work/Fixtures.bend" --verdict | tee "$work/log"
grep -qx 'ALL PROOFS CHECK' "$work/log"
echo "$count source, selected-code, time and allocation comparisons passed"

#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp proofs/bend/{Machine,Spec}.bend "$work/"
runghc -XGHC2021 -Wno-x-partial -isrc -iarena -itest proofs/bend/Fixtures.hs >"$work/Fixtures.bend"
count=$(grep -c '^def selected_' "$work/Fixtures.bend")
test "$count" -eq "$(grep -c '^def source_' "$work/Fixtures.bend")"
bend "$work/Fixtures.bend" --verdict | tee "$work/log"
grep -qx 'ALL PROOFS CHECK' "$work/log"
echo "$count source and selected-code comparisons passed"

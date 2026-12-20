#!/bin/sh
# Run from the repository root. The ordinary verifier decides every check.
set -eu
exp=experiments/prover-demand
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/Surface"
cp src/Surface/Prove.hs src/Surface/ProofCache.hs "$work/Surface/"
patch -s -d "$work" -p0 < "$exp/search.patch"
ghc --make -j4 -v0 -XGHC2021 -O1 -Wno-x-partial -i"$work" -isrc \
  -outputdir "$work/obj" -with-rtsopts=-A64m "$exp/Study.hs" -o "$work/run"
if [ "$#" -eq 0 ]; then
  set -- self-host/Main.surface self-host/ResolveMain.surface self-host/TypeMain.surface \
    self-host/CoreMain.surface self-host/ReportMain.surface "$exp/Caller.surface" "$exp/Refine.surface"
fi
"$work/run" "$@" 2>"$work/log" || { tail -25 "$work/log"; exit 1; }
awk -F '\t' '
  function report() {
    if (file) print file, n, misses[3], misses[4], misses[5], misses[6]
    n = 0
    for (i = 3; i <= 6; i++) misses[i] = 0
  }
  BEGIN { print "source checks standalone ground-only no-wake no-sharing" }
  /^FILE / { report(); file = substr($0,6); next }
  /^(promise|entry) / {
    if (NF != 6) exit 1
    n++
    changed = 0
    for (i = 3; i <= 6; i++) if ($i != "same") {
      misses[i]++
      changed = 1
    }
    if (changed) print file, $0 > "/dev/stderr"
  }
  END { if (!n) exit 1; report() }
' "$work/log"

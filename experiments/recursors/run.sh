#!/bin/sh
# From the repository root. Never feed a transformed body to the seed.
set -eu
exp=experiments/recursors
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/Surface"
sed 's/^module Surface.Prove .*where/module Probe where/' src/Surface/Prove.hs > "$work/Probe.hs"
sed 's/^module Surface.Interp .*where/module Interpreter where/' src/Surface/Interp.hs > "$work/Interpreter.hs"
# Observe only checks that passed both the prover and termination.
sed '
/^import Text.Read/aimport qualified Compare\nimport Debug.Trace (traceM)
/^  checkTermination prog$/a\  traceM (Compare.survey (case goal of { Promise _ -> "promise"; Entry _ -> "entry" }) prog)
' src/Surface/ProofCache.hs > "$work/Surface/ProofCache.hs"
ghc --make -v0 -j4 -O1 -XGHC2021 -Wall -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
  -i"$work" -i"$exp" -isrc -outputdir "$work/obj" -with-rtsopts=-A64m "$exp/Study.hs" -o "$work/study"
if [ "$#" -eq 0 ]; then
  set -- self-host/Main.surface self-host/ResolveMain.surface self-host/TypeMain.surface \
         self-host/CoreMain.surface self-host/ReportMain.surface
fi
"$work/study" "$@" 2>"$work/log" || { tail -25 "$work/log"; exit 1; }
awk '
  BEGIN { print "goal singletons recognized fixed-only measured goals original fresh recursor seed sliced scoped derived differences" }
  $1 == "entry" { print; entries++ }
  $1 == "entry" || $1 == "promise" {
    if (NF != 14) exit 1
    count[$1]++
    for (i=2;i<=NF;i++) total[$1,i]+=$i
  }
  END {
    if (!entries) exit 1
    for (kind in count) {
      printf "%s(%d)", kind, count[kind]
      for (i=2;i<=14;i++) printf " %d", total[kind,i]
      print ""
    }
  }
' "$work/log"

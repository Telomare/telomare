#!/bin/sh
# Run from the repository root. Keep both variants out of the source tree.
set -eu
bin=${NEWLANG:-$(cabal list-bin exe:newlang)}
out=$(mktemp -d)
echo "Compiler logs and isolated modules in $out"
for module in Arithmetic Core ReportBlocks ReportBuild ReportDemand ReportGroup ReportIndex ReportLoop ReportOrigins TreeFold
do
  cp "self-host/$module.surface" "$out/"
done
grep -Fxq 'predict :: Program -> Either ReportError Program' self-host/Predict.surface
sed '/^predict :: /d' self-host/Predict.surface >"$out/Predict.surface"
"$bin" types "$out/Predict.surface"
"$bin" check "$out/Predict.surface" +RTS -s >"$out/inferred.log" 2>&1
cp self-host/Predict.surface "$out/Predict.surface"
if "$bin" check "$out/Predict.surface" +RTS -s >"$out/explicit.log" 2>&1
then
  echo 'The explicit signature passed.'
else
  head -n 3 "$out/explicit.log"
  exit 1
fi
grep -E 'total memory in use|Total   time' "$out/inferred.log" "$out/explicit.log"

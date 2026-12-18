#!/bin/sh
# Run at the repository root. All substitutions are in private copies.
set -eu
dir=experiments/let-optimization
out=$(mktemp -d)
echo "Compiler variants and results in $out"
cabal build --offline lib:internal

build() {
  name=$1
  shift
  cabal exec --offline -- ghc -O1 -Wall -Wno-name-shadowing -Wno-x-partial \
    -XGHC2021 -rtsopts -package-id=newlang-0.1.0.0-inplace-internal \
    -i"$dir" -outputdir "$out/$name-obj" -o "$out/$name" "$@"
}

build check "$dir/Check.hs"
"$out/check"

# Use the same E type in both runs. Override all four optE call sites
# and rebuild the driver that calls these modules.
mkdir -p "$out/alt/Surface" "$out/old" "$out/new"
cp src/Surface/Compile.hs "$out/alt/Surface/"
sed 's/^import Core.Build$/import Core.Build hiding (optE)\
import Baseline (optE)/' src/Surface/Lower.hs > "$out/alt/Surface/Lower.hs"
sed 's/compileE, optE)/compileE)\
import Baseline (optE)/' src/Surface/Traversal.hs > "$out/alt/Surface/Traversal.hs"
sed 's/import Core.Build (E(..), optE)/import Core.Build (E(..))\
import Baseline (optE)/' "$dir/Probe.hs" > "$out/Probe.hs"
for file in "$out/Probe.hs" "$out/alt/Surface/Lower.hs" "$out/alt/Surface/Traversal.hs"
do
  grep -Fxq 'import Baseline (optE)' "$file"
done
build baseline -i"$out/alt" "$out/Probe.hs"
build current "$dir/Probe.hs"
"$out/baseline" +RTS -T
"$out/current" +RTS -T

build old-emit -i"$out/alt" "$dir/Emit.hs"
build new-emit "$dir/Emit.hs"
"$out/old-emit" "$out/old" test/cases/[a-z]*.surface examples/*.surface
"$out/new-emit" "$out/new" test/cases/[a-z]*.surface examples/*.surface
diff -qr "$out/old" "$out/new"
echo "Matched compiler results for $(find "$out/new" \( -name '*.error' -o -name '*.core' \) | wc -l) sources"

case "${1:-}" in
  "") ;;
  suite)
    cabal test --offline newlang-test --test-show-details=direct ;;
  bootstrap)
    "$out/current" self-host/CoreMain.surface self-host/ReportMain.surface +RTS -T
    "$out/old-emit" "$out/old" self-host/CoreMain.surface
    "$out/new-emit" "$out/new" self-host/CoreMain.surface self-host/ReportMain.surface +RTS -s
    test -s "$out/new/ReportMain.core"
    test -s "$out/new/CoreMain.core"
    cmp "$out/old/CoreMain.core" "$out/new/CoreMain.core"
    cmp "$out/old/CoreMain.warnings" "$out/new/CoreMain.warnings"
    if [ -n "${2:-}" ]; then
      cmp "$2" "$out/new/ReportMain.core"
    else
      "$out/old-emit" "$out/old" self-host/ReportMain.surface
      cmp "$out/old/ReportMain.core" "$out/new/ReportMain.core"
      cmp "$out/old/ReportMain.warnings" "$out/new/ReportMain.warnings"
    fi
    echo "Both bootstrap steps match" ;;
  *) echo "usage: sh $dir/run.sh [suite | bootstrap [baseline.core]]" >&2; exit 1 ;;
esac

#!/bin/sh
# Run from the repository root. Compile the trial in a temporary source tree.
set -eu
study=experiments/lexer-design
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src/Surface" "$work/normal" "$work/seed"
cp src/Surface/Elab.hs src/Surface/Prove.hs "$work/src/Surface/"
# The historical comparison starts before instance proof slicing.
patch -R -s -d "$work/src" -p1 --fuzz=0 < experiments/caller-facts/groups.patch
patch -R -s -d "$work" -p1 --fuzz=0 < experiments/proof-search/instance.patch
cp self-host/*.surface "$study"/*.surface "$work/normal/"
patch -R -s -d "$work/normal" -p1 --fuzz=0 < "$study/lexer.patch"
sed 's/A | B | C | D | E | Hit/Hit | A | B | C | D | E/' "$study/Order.surface" > "$work/normal/First.surface"
# Share the exact reply encoding, without the original step or decoder.
sed '/^request (PackFix/,$d' "$work/normal/Main.surface" > "$work/normal/Wire.surface"
for stage in Decode Classify Scan LayoutOnly; do
  case $stage in
    Decode) action='source' ;;
    Classify) action='map (\c -> Point c (classify c)) source' ;;
    Scan) action='rawTokens source' ;;
    LayoutOnly) action='lexSource source' ;;
  esac
  {
    printf 'import Scanner\nimport Lexer\nrun source = %s\n' "$action"
    sed -n '/^request (PackFix/,$p' "$work/normal/Main.surface" |
      sed 's/then run source else (1,\[\])/then Just (run source) else Nothing/;s/request (PackFix \[\]) = (1,\[\])/request (PackFix \[\]) = Nothing/'
  } > "$work/normal/$stage.surface"
done
cp "$work/normal/"*.surface "$work/seed/"
patch -s -d "$work/seed" -p1 --fuzz=0 < "$study/order.patch"
cp -R "$work/normal" "$work/buckets"
patch -s -d "$work/buckets" -p1 --fuzz=0 < "$study/buckets.patch"

study_build() {
  ghc --make -v0 -O1 -XGHC2021 -Wno-x-partial -i"$work/src" -isrc \
    -outputdir "$work/obj" -main-is Study "$study/Study.hs" self-host/Check.hs -o "$work/study"
  "$work/study" "$work" "$1"
}

study_build stock
patch -s -d "$work" -p1 --fuzz=0 < "$study/proof.patch"
study_build trial
cmp "$work/stock.txt" "$work/trial.txt"
echo "Test case outcomes and accepted Core IDs agree"

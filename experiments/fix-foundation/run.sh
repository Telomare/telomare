#!/bin/sh
# Run from the repository root. Modify only temporary compiler and library copies.
set -eu
study=experiments/fix-foundation
lib=experiments/fixed-points
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
sh experiments/fix-foundation/baseline.sh "$out"
run_study() {
  ghc --make -O0 -v0 -XGHC2021 -Wno-x-partial -i"$study" -i"$out/src" \
    -outputdir "$out/obj" -main-is Study "$study/Study.hs" -o "$out/study"
  "$out/study" "$1" "$out/$1.txt" "$out"/test/cases/bad_*.surface "$out"/test/cases/ok_*.surface
}
run_study baseline
patch -s -d "$out" -p1 --fuzz=0 < "$study/primitive.patch"
run_study primitive
diff -u "$out/baseline.txt" "$out/primitive.txt"
patch -s -d "$out" -p1 --fuzz=0 < "$study/erase.patch"
run_study early
diff -u "$out/baseline.txt" "$out/early.txt"

# Swap out the two recursive declarations underneath the original library.
mkdir -p "$out/$lib"
cp "$lib"/*.surface "$out/$lib/"
sed -e 's/export (Fix, /export (/' -e '/^data /d' \
    -e 's/^embed x = .*/embed x = PackFix x/' \
    -e 's/^project (In .*/project (PackFix x) = x/' \
    "$lib/Fixed.surface" > "$out/$lib/Fixed.surface"
ghc --make -O0 -v0 -XGHC2021 -Wno-x-partial -i"$out/src" \
  -outputdir "$out/obj" -o "$out/library" "$lib/Study.hs"
(cd "$out" && ./library)

patch -s -d "$out" -p1 --fuzz=0 < "$study/visitor.patch"
run_study visitor
diff -u "$out/baseline.txt" "$out/visitor.txt"

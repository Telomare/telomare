#!/bin/sh
# Run from the repository root. All generated modules live in a temporary directory.
set -eu
study=experiments/base-functors
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
build_study() {
  ghc --make -v0 -O0 -Wno-x-partial -XGHC2021 -i"$1" -i"$study" \
    -outputdir "$out/obj" "$study/Study.hs" -o "$out/study"
}
if [ "$#" -gt 0 ]; then
  build_study src
  "$out/study" "$@"
  exit
fi
sh experiments/fix-foundation/baseline.sh "$out"
cp "$study"/*.surface "$study"/*.input experiments/fixed-points/Fixed.surface "$out/"
cp examples/surface/Tree.surface examples/surface/Equality.surface examples/surface/Transform.surface "$out/"
echo "Library Fix"
build_study "$out/src"
(cd "$out" && ./study && mv steps.txt library.txt)

echo "Primitive Fix"
for part in primitive erase; do
  patch -s -d "$out" -p1 --fuzz=0 < "experiments/fix-foundation/$part.patch"
done
cat > "$out/Fixed.surface" <<'EOF'
embed :: f (Fix f) -> Fix f
embed x = PackFix x
project :: Fix f -> f (Fix f)
project (PackFix x) = x
EOF
build_study "$out/src"
(cd "$out" && ./study && diff -u library.txt steps.txt)

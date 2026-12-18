#!/bin/sh
# Run from the repository root. No project sources or stores are modified.
set -eu
study=experiments/child-origins
scope=experiments/scoped-traversal
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src/Surface" "$work/first"
cp "$study"/*.surface "$scope"/Syntax.surface "$scope"/Scope.surface "$scope"/RawWalk.surface "$scope"/Fused.surface "$work/"
cp "$work"/Scope.surface "$work"/Fused.surface "$work/first/"
sed -e 's/^  = EVar Nat/  = ENat/' -e 's/^  | ENat$/  | EVar Nat/' "$work/Syntax.surface" > "$work/first/Syntax.surface"

check() {
  ghc --make -O1 -v0 -XGHC2021 -Wno-x-partial -i"$work/src" -i"$study" -isrc \
    -outputdir "$work/obj" -main-is Check "$study/Check.hs" "$scope/Study.hs" -o "$work/check"
  "$work/check" "$1" "$work" lib/*.surface examples/surface/*.surface "$scope"/*.surface
}
# Isolate origin recovery from the subsequent match specialization pass.
git show a27a7b3:src/Surface/Elab.hs > "$work/historical.hs"
sed -f "$study/historical-elab.sed" "$work/historical.hs" > "$work/Elab.hs"
cp "$work/Elab.hs" "$work/src/Surface/"
check stock
sed -e '/^import Surface.IR$/a import qualified Origins' \
    -e 's/esInsts = IM.insert iid inst /esInsts = IM.insert iid (Origins.recover inst) /' \
    "$work/Elab.hs" > "$work/src/Surface/Elab.hs"
check recover
patch -s -d "$work" -p1 --fuzz=0 < "$study/capture.patch"
check capture

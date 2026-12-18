#!/bin/sh
# Run from the repository root. The two clients are byte-for-byte identical.
set -eu
bin=${NEWLANG:-$(cabal list-bin exe:newlang)}
out=$(mktemp -d)
echo "Isolated modules in $out"
cat > "$out/Grow.surface" <<'SURFACE'
count 0 = 0
count n = count (n - 1)
SURFACE
cat > "$out/Client.surface" <<'SURFACE'
import Grow
call :: Nat -> Nat
call n = count n
SURFACE
cp "$out/Client.surface" "$out/ZClient.surface"
"$bin" types "$out/Grow.surface"
"$bin" check "$out/ZClient.surface"
"$bin" check "$out/Client.surface"

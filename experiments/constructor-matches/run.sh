#!/bin/sh
# Run from the repository root. All variants use fresh, uncached checks.
set -eu
variants="stock current"
bootstrap=no
for option in "$@"; do
  case "$option" in
    --bootstrap) bootstrap=yes ;;
    --prototypes) variants="stock cover factor paths current" ;;
    *) echo "Usage: $0 [--bootstrap] [--prototypes]" >&2; exit 2 ;;
  esac
done
if [ "$bootstrap" = yes ] && ! grep -q '^guardFacts scope outcome test = case spineTest test of' self-host/TypeCheck.surface; then
  echo "The bootstrap comparison requires the version of TypeCheck.surface that tests spineTest first in guardFacts." >&2
  exit 2
fi
study=$PWD/experiments/constructor-matches
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R src app lib runtime test examples self-host newlang.cabal "$work/"
cp "$study"/*.surface "$work/"
git show 91a2ad0:src/Surface/Elab.hs > "$work/src/Surface/Elab.hs"
cp src/Surface/Elab.hs "$work/current.hs"
cd "$work"
sed 's/| K0 | K1 | K2 | K3 | End/| End | K0 | K1 | K2 | K3/' Tags.surface > Near.surface
patch -s -p1 --fuzz=0 < "$study/count.patch"

check() {
  file=$1
  log=$variant-$(basename "$file").log
  if ! (ulimit -v 3400000 && timeout 180 "$compiler" check "$file" +RTS -s) >"$log" 2>&1; then
    tail -30 "$log" >&2
    exit 1
  fi
  awk -v label="$variant $file" '
    !seen && /\.(go|guardFacts) / {body=$2; proof=$3; seen=1}
    /maximum residency/ {peak=$1}
    /Total *time/ {sub(/[(]/,""); elapsed=$(NF-1)}
    END {
      if (!seen || !peak || !elapsed) exit 1
      print label, body, proof, peak, elapsed
    }
  ' "$log"
}

echo 'variant file body proof residency(bytes) elapsed'
for variant in $variants; do
  case "$variant" in
    stock) ;;
    current) cp current.hs src/Surface/Elab.hs ;;
    *) patch -s -p1 --fuzz=0 < "$study/$variant.patch" ;;
  esac
  cabal build --offline -v0 exe:newlang
  compiler=$(cabal list-bin exe:newlang)
  check Near.surface
  check Tags.surface
  # The stock check is already excessive with three fields.
  if [ "$variant" != stock ]; then check Wide.surface; fi
  if [ "$variant" != cover ] && [ "$variant" != factor ]; then
    echo '((0,0),((1,0),0))' | "$compiler" stream Second.surface \
      --backend interpreter --model digits --cost --measure > second.out 2> second.log
    grep -qx '(1, 0)' second.out
    echo "$variant Second.surface $(grep '^measured:' second.log)"
  fi
  if [ "$bootstrap" = yes ]; then
    check self-host/TypeCheck.surface
    case "$variant" in
      factor|paths|current)
        patch -s -p1 --fuzz=0 < "$study/guard.patch"
        (variant=$variant-fallback
         check self-host/TypeCheck.surface
         if [ "$variant" != factor-fallback ]; then check self-host/CoreMain.surface; fi)
        patch -R -s -p1 --fuzz=0 < "$study/guard.patch"
        ;;
    esac
  fi
done

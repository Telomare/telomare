#!/usr/bin/env bash
# Reconstruct the pre-integration planner only for the baseline builds.
set -euo pipefail
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial -rtsopts -isrc -iarena -iapp -iexperiments -outputdir "$out/obj")
mkdir -p "$out/original/Backend/Arena"
cp arena/Backend/Arena/Planner.hs "$out/original/Backend/Arena/"
patch -sfR -p1 -F0 -d "$out/original" < experiments/CheckedPair.patch
ghc -i"$out/original" "${flags[@]}" -v app/Main.hs -o "$out/base" > "$out/link" 2>&1 || { tail -25 "$out/link" >&2; exit 1; }
cp "$out/obj/Backend/Arena/Planner.o" "$out/base.o"
ghc "${flags[@]}" -v0 app/Main.hs -o "$out/pair"
cp "$out/obj/Backend/Arena/Planner.o" "$out/pair.o"
# Preserve object order. Pad the end of the planner to move downstream code.
mapfile -t objects < <(awk -v p="$out/obj/" '/--gc-sections/ && /Main.o/ {for(i=1;i<=NF;i++) if(index($i,p)==1 && $i ~ /\.o$/) print $i}' "$out/link")
[[ ${objects[-1]} == "$out/obj/Main.o" ]]
file="$out/obj/Backend/Arena/Planner.o"
addr() { nm "$1" | awk -v name="$2" '$3 ~ name {print "0x" $1}'; }
parse='Boundary_zdwparseWith_info$'
shiftBytes=$(( $(addr "$out/pair" "$parse") - $(addr "$out/base" "$parse") ))
((shiftBytes > 0))
for offset in 0 16 32 48; do
  for v in base pair aligned; do
    pad=$offset
    src=$v
    if [[ $v == aligned ]]; then src=base; pad=$((pad+shiftBytes)); fi
    exe="$out/$v$offset"
    printf '.text\n.rept %d\n.byte 0x90\n.endr\n.section .note.GNU-stack,"",@progbits\n' "$pad" | as -o "$out/pad.o"
    ld -r "$out/$src.o" "$out/pad.o" -o "$out/layout.o"
    ghc -v0 -rtsopts -package text -package array -package transformers -package mtl -package containers \
      -package directory -package filepath -package template-haskell "${objects[@]/$file/$out/layout.o}" -o "$exe"
    [[ $(( $(addr "$exe" "$parse") )) == $(( $(addr "$out/$src" "$parse") + pad )) ]]
  done
done
# Switch only at preparation. Both modes now share all code addresses.
mkdir -p "$out/select/Backend/Arena"
sed -e 's/^staging :: G.Graph/staging :: Bool -> G.Graph/' \
    -e 's/^staging graph@/staging False graph = snd (plan graph)\nstaging True graph@/' \
    arena/Backend/Arena/Planner.hs > "$out/select/Backend/Arena/Planner.hs"
sed -e 's/^prepare :: Term/prepare :: Bool -> Term/' -e 's/^prepare step =/prepare fast step =/' \
    -e 's/Planner.staging graph/Planner.staging fast graph/' \
    src/Backend/Arena/Checked.hs > "$out/select/Backend/Arena/Checked.hs"
sed -e '/import System.Exit/i import System.Environment (getEnv)' \
    -e 's/program <- initialization (C.prepare step)/fast <- (== "pair") <$> getEnv "CHECKED_PLAN"\n  program <- initialization (C.prepare fast step)/' \
    app/ArenaHost.hs > "$out/select/ArenaHost.hs"
ghc -i"$out/select" "${flags[@]}" -v0 app/Main.hs -o "$out/both"
# Rebuild the executable using the project's normal package boundaries.
mkdir -p "$out/project"
cp -R app src arena lib newlang.cabal "$out/project/"
for version in base pair; do
  if [[ $version == base ]]; then
    cp "$out/original/Backend/Arena/Planner.hs" "$out/project/arena/Backend/Arena/"
  else
    cp arena/Backend/Arena/Planner.hs "$out/project/arena/Backend/Arena/"
  fi
  (cd "$out/project"; cabal build -v0 --offline exe:newlang
   cp "$(cabal list-bin --offline exe:newlang)" "$out/${version}Cabal")
done
echo 'binary,parser,advance,predict,reader' > "$out/CheckedAddresses.csv"
for name in base pair both baseCabal pairCabal {base,aligned,pair}{0,16,32,48}; do
  exe="$out/$name"
  echo "$name,$(addr "$exe" "$parse"),$(addr "$exe" 'Checked_zdwadvance_info$'),$(addr "$exe" 'Prediction_predict1_info$'),$(addr "$exe" '_hGetChunk1_info$')" >> "$out/CheckedAddresses.csv"
done
for offset in 0 16 32 48; do
  diff -u <(grep "^aligned$offset," "$out/CheckedAddresses.csv" | cut -d, -f2-) \
          <(grep "^pair$offset," "$out/CheckedAddresses.csv" | cut -d, -f2-)
done
taskset -c "${REGRESSION_CPU:-3}" "${PYTHON:-python3}" experiments/CheckedRegression.py "$out"
if [[ $# -gt 0 ]]; then
  mkdir -p "$1"
  cp "$out"/Checked{Regression,Addresses}.csv "$1/"
else
  cat "$out"/Checked{Regression,Addresses}.csv
fi

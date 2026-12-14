#!/usr/bin/env bash
set -euo pipefail
source experiments/rotation-sources.sh
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
python=${PYTHON:-python3}
export PYTHONDONTWRITEBYTECODE=1
unset WIDE_REPEAT
prefix=()
if [[ -n ${PARSE_CPU:-} ]]; then prefix=(taskset -c "$PARSE_CPU"); fi

# This study measures the old character reader and locates hGetChar in the linked binary.
mkdir -p "$dir/original/app"
cp app/ArenaHost.hs "$dir/original/app/"
cp newlang.cabal "$dir/original/"
patch -sfR -p1 --fuzz=0 -d "$dir/original" < experiments/Reader-chunk.patch
for variant in rotate base; do
  obj="$dir/$variant"
  stage_rotation_sources "$variant" "$obj"
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -i"$dir/original/app" -iapp -v0)
  ghc "${flags[@]}" -outputdir "$obj/cli" app/Main.hs -o "$obj/check"
done
obj="$dir/work"
mkdir -p "$obj/Backend/Arena"
cp "$dir/base/Backend/Arena/Machine.hs" "$dir/rotate/Backend/Arena/Workspace.hs" "$obj/Backend/Arena/"
ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
  -isrc -i"$obj" -iarena -iexperiments -itest/arena -i"$dir/original/app" -iapp -v0 -outputdir "$obj/cli" app/Main.hs -o "$obj/check"
for variant in base rotate work; do
  obj="$dir/$variant"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -i"$dir/original/app" -iapp -v0 -outputdir "$obj/cli" \
    -main-is ParseCost experiments/ExecutionProfile.hs experiments/ParseCost.hs -o "$obj/parse"
done
# GNU binutils, x86-64 Linux. Retain GHC's link order.
for v in base rotate; do
  obj="$dir/$v"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -i"$dir/original/app" -iapp -v -outputdir "$obj/cli" \
    app/Main.hs -o "$obj/ordered" > "$obj/order" 2>&1
  mapfile -t objects < <(awk -v prefix="$obj/cli/" '/--gc-sections/ && /Main.o/ { for(i=1;i<=NF;i++) if (index($i,prefix)==1 && $i ~ /\.o$/) print $i }' "$obj/order")
  for part in Pad Host; do
    if [[ $part == Pad ]]; then
      file="$obj/cli/Backend/Arena/Boundary.o"
      symbol=zdwparseWith_info
      csv="$dir/ParseCostOffsets.csv"
      field=parse_address
    else
      file="$obj/cli/ArenaHost.o"
      symbol=ArenaHost_arenaHost1_info
      csv="$dir/ParseCostHostOffsets.csv"
      field=host_address
    fi
    if [[ $v == base ]]; then echo "engine,offset,$field,append_address" > "$csv"; fi
    objcopy -O binary -j .text "$file" "$obj/$part.text"
    cmp "$dir/base/$part.text" "$obj/$part.text"
    for offset in 0 24 40; do
      out="$dir/${v}${part}$offset"
      mkdir -p "$out"
      for end in before after; do
        n=$offset
        if [[ $end == after ]]; then n=$((64-offset)); fi
        printf '.text\n.rept %d\n.byte 0x90\n.endr\n.section .note.GNU-stack,"",@progbits\n' "$n" | as -o "$out/$end.o"
      done
      ld -r "$out/before.o" "$file" "$out/after.o" -o "$out/Boundary.o"
      ghc -v0 -package array -package transformers -package mtl -package containers -package directory \
        -package filepath -package template-haskell "${objects[@]/$file/$out/Boundary.o}" -o "$out/check"
      nm "$out/check" | awk -v v="$v" -v n="$offset" -v symbol="$symbol" \
        '$3 ~ (symbol "$") {p=$1} /zdwappendDecimal_info$/ {a=$1}
         END {print v "," n "," p "," a}' >> "$csv"
    done
  done
done
for v in base rotate; do
  obj="$dir/${v}Strict"
  mkdir -p "$obj/Backend/Arena"
  cp -a "$dir/$v/cli" "$obj/"
  cp "$dir/$v/Backend/Arena/"{Machine,Workspace}.hs "$obj/Backend/Arena/"
  sed -i '/^appendDecimal w@/,/^  go 0 d$/s/let go i carry/let go !i !carry/' "$obj/Backend/Arena/Workspace.hs"
  grep -q 'let go !i !carry' "$obj/Backend/Arena/Workspace.hs"
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -i"$dir/original/app" -iapp -v0 -outputdir "$obj/cli")
  ghc "${flags[@]}" -main-is ParseCost experiments/ExecutionProfile.hs experiments/ParseCost.hs -o "$obj/parse"
  ghc "${flags[@]}" app/Main.hs -o "$obj/check"
done
(
  echo 'round,position,engine,case,tokens,chars,ns,bytes'
  names=(base rotate work)
  for ((i=0;i<6;i++)); do
    for ((j=0;j<3;j++)); do
      name=${names[(i+j)%3]}
      "${prefix[@]}" "$dir/$name/parse" | sed "s/^/$i,$j,$name,/"
    done
    if [[ $i == 2 ]]; then names=(work rotate base); fi
  done
) > "$dir/ParseCostMicro.csv"
"${prefix[@]}" "$python" experiments/ParseCost.py "$dir" > "$dir/ParseCostCLI.csv"
"${prefix[@]}" "$python" experiments/ParseCost.py "$dir" --host > "$dir/ParseCostHost.csv"
(
  echo 'round,position,engine,case,tokens,chars,ns,bytes'
  names=(base baseStrict rotateStrict)
  for ((i=0;i<6;i++)); do
    for ((j=0;j<3;j++)); do
      name=${names[(i+j)%3]}
      "${prefix[@]}" "$dir/$name/parse" | sed "s/^/$i,$j,$name,/"
    done
    if [[ $i == 2 ]]; then names=(rotateStrict baseStrict base); fi
  done
) > "$dir/ParseCostStrict.csv"
"${prefix[@]}" "$python" experiments/ParseCost.py "$dir" --programs > "$dir/ParseCostPrograms.csv"
echo engine,offset,host,handle,parse > "$dir/ParseCostLibraryOffsets.csv"
for v in base rotate baseStrict rotateStrict; do
  obj="$dir/$v"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -i"$dir/original/app" -iapp -v -outputdir "$obj/cli" \
    app/Main.hs -o "$obj/orderedlib" > "$obj/liborder" 2>&1
  mapfile -t objects < <(awk -v prefix="$obj/cli/" '/--gc-sections/ && /Main.o/ { for(i=1;i<=NF;i++) if (index($i,prefix)==1 && $i ~ /\.o$/) print $i }' "$obj/liborder")
  file="$obj/cli/Main.o"
  [[ ${objects[-1]} == "$file" ]]
  for offset in 0 16 32 48; do
    out="$dir/${v}Lib$offset"
    mkdir -p "$out"
    printf '.text\n.rept %d\n.byte 0x90\n.endr\n.section .note.GNU-stack,"",@progbits\n' "$offset" | as -o "$out/end.o"
    ld -r "$file" "$out/end.o" -o "$out/Main.o"
    ghc -v0 -package array -package transformers -package mtl -package containers -package directory \
      -package filepath -package template-haskell "${objects[@]/$file/$out/Main.o}" -o "$out/check"
    nm "$out/check" | awk -v v="$v" -v n="$offset" '/ArenaHost_arenaHost1_info$/{h=$1} /_hGetChar2_info$/{a=$1} /zdwparseWith_info$/{p=$1}
        END {print v "," n "," h "," a "," p}' >> "$dir/ParseCostLibraryOffsets.csv"
  done
done
cat "$dir/ParseCostLibraryOffsets.csv"
"${prefix[@]}" "$python" experiments/ParseCost.py "$dir" --library > "$dir/ParseCostLibrary.csv"
"${prefix[@]}" "$python" experiments/ParseCost.py "$dir" --relink > "$dir/ParseCostRelink.csv"
for panel in CLI Host Micro Strict Programs Library Relink; do
  out="$dir/ParseCost$panel"
  "$python" experiments/ParseCost.py --summary < "$out.csv" > "${out}Summary.csv"
done
for v in base baseStrict rotateStrict; do
  obj="$dir/$v"
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -i"$dir/original/app" -iapp -v0 -outputdir "$obj/cli")
  ghc "${flags[@]}" test/arena/Main.hs -o "$obj/arenaTest"
  "$obj/arenaTest" > "$obj/arenaTest.log"
  ghc "${flags[@]}" -main-is DecimalChecks test/arena/DecimalChecks.hs -o "$obj/decimalTest"
  "$obj/decimalTest" > "$obj/decimalChecks"
  cmp "$dir/base/decimalChecks" "$obj/decimalChecks"
  wc -l "$obj/decimalChecks"
done
if [[ $# -gt 0 ]]; then
  mkdir -p "$1"
  cp "$dir"/ParseCost*.csv "$1/"
fi

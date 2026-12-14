#!/usr/bin/env bash
set -euo pipefail
source experiments/rotation-sources.sh
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
python=${PYTHON:-python3}
export PYTHONDONTWRITEBYTECODE=1
unset WIDE_REPEAT
prefix=()
if [[ -n ${ROTATION_CPU:-} ]]; then prefix=(taskset -c "$ROTATION_CPU"); fi

for v in base rotate; do
  obj="$dir/$v"
  stage_rotation_sources "$v" "$obj"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iapp -v0 -outputdir "$obj/cli" app/Main.hs -o "$obj/newlang"
done
echo engine,offset,host,hGetChunk,parse > "$dir/BufferedRotationOffsets.csv"
for v in base rotate; do
  obj="$dir/$v"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iapp -v -outputdir "$obj/cli" \
    app/Main.hs -o "$obj/rotationorder" > "$obj/liborder" 2>&1
  mapfile -t objects < <(awk -v prefix="$obj/cli/" '/--gc-sections/ && /Main.o/ { for(i=1;i<=NF;i++) if (index($i,prefix)==1 && $i ~ /\.o$/) print $i }' "$obj/liborder")
  file="$obj/cli/Main.o"
  [[ ${objects[-1]} == "$file" ]]
  for offset in 0 16 32 48; do
    out="$dir/${v}Lib$offset"
    mkdir -p "$out"
    printf '.text\n.rept %d\n.byte 0x90\n.endr\n.section .note.GNU-stack,"",@progbits\n' "$offset" | as -o "$out/end.o"
    ld -r "$file" "$out/end.o" -o "$out/Main.o"
    ghc -v0 -package text -package array -package transformers -package mtl -package containers -package directory \
      -package filepath -package template-haskell "${objects[@]/$file/$out/Main.o}" -o "$out/check"
    nm "$out/check" | awk -v v="$v" -v n="$offset" '/ArenaHost_arenaHost1_info$/{h=$1} /_hGetChunk1_info$/{a=$1} /zdwparseWith_info$/{p=$1}
        END {print v "," n "," h "," a "," p}' >> "$dir/BufferedRotationOffsets.csv"
  done
done
cat "$dir/BufferedRotationOffsets.csv"
for variant in base rotate; do
  obj="$dir/$variant"
  flags=(-XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial
    -isrc -i"$obj" -iarena -iexperiments -itest/arena -iapp -v0 -outputdir "$obj/tests")
  sed '/(r,y) <- call h input/a\      putStrLn ("TRACE " ++ show (r,y))' \
    test/arena/ReclaimChecks.hs > "$obj/ReclaimChecks.hs"
  ghc "${flags[@]}" test/arena/Main.hs -o "$obj/test"
  "$obj/test" > "$obj/log"
  grep '^TRACE ' "$obj/log" > "$obj/steps"
  cmp "$dir/base/steps" "$obj/steps"
  wc -l "$obj/steps"
  for suite in FuelBatchChecks FusionChecks LimbChecks FuelSessions PrimitiveChecks ResultBatchChecks ReuseChecks; do
    src="experiments/$suite.hs"
    if [[ $suite == ReuseChecks ]]; then src="test/arena/$suite.hs"; fi
    ghc "${flags[@]}" -main-is "$suite" "$src" -o "$obj/trace"
    "$obj/trace" > "$obj/$suite.results"
    cmp "$dir/base/$suite.results" "$obj/$suite.results"
    wc -l "$obj/$suite.results"
  done
done
ghc -XGHC2021 -O1 -Wno-x-partial -v0 -outputdir "$dir/clitest" test/cli/Main.hs -o "$dir/cliTest"
for v in base rotate; do
  PATH="$dir/$v:$PATH" "$dir/cliTest"
done
"$python" experiments/ReaderChecks.py "$dir/base/newlang" "$dir/rotate/newlang"
"${prefix[@]}" "$python" experiments/BufferedRotation.py "$dir" > "$dir/BufferedRotation.csv"
"$python" experiments/BufferedRotation.py --summary < "$dir/BufferedRotation.csv" | tee "$dir/BufferedRotationSummary.csv"
if [[ $# -gt 0 ]]; then
  mkdir -p "$1"
  cp "$dir"/BufferedRotation*.csv "$1/"
fi

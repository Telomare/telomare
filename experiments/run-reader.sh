#!/usr/bin/env bash
set -euo pipefail
source experiments/rotation-sources.sh
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
python=${PYTHON:-python3}
export PYTHONDONTWRITEBYTECODE=1
unset WIDE_REPEAT
prefix=()
if [[ -n ${READER_CPU:-} ]]; then prefix=(taskset -c "$READER_CPU"); fi

# Reconstruct the original reader in temporary files for both controls.
mkdir -p "$dir/readerOriginal/app"
cp app/ArenaHost.hs "$dir/readerOriginal/app/"
cp newlang.cabal "$dir/readerOriginal/"
patch -sfR -p1 --fuzz=0 -d "$dir/readerOriginal" < experiments/Reader-chunk.patch
for v in base rotate; do
  obj="$dir/${v}Reader"
  mkdir -p "$obj"
  cp "$dir/readerOriginal/app/ArenaHost.hs" "$obj/"
  patch -sf -p2 --fuzz=0 -d "$obj" < experiments/Reader.patch
  stage_rotation_sources "$v" "$obj"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iapp -v0 -outputdir "$obj/cli" app/Main.hs -o "$obj/newlang"
done
echo engine,offset,host,handle,parse > "$dir/ReaderOffsets.csv"
for v in baseReader rotateReader; do
  obj="$dir/$v"
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj" -iarena -iapp -v -outputdir "$obj/cli" \
    app/Main.hs -o "$obj/readerlink" > "$obj/liborder" 2>&1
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
    nm "$out/check" | awk -v v="$v" -v n="$offset" '/ArenaHost_arenaHost1_info$/{h=$1} /_hGetChar2_info$/{a=$1} /zdwparseWith_info$/{p=$1}
        END {print v "," n "," h "," a "," p}' >> "$dir/ReaderOffsets.csv"
  done
done
cat "$dir/ReaderOffsets.csv"
ghc -XGHC2021 -O1 -Wno-x-partial -v0 -outputdir "$dir/clitest" test/cli/Main.hs -o "$dir/readerTest"
for v in base rotate; do
  PATH="$dir/${v}Reader:$PATH" ARENA_READER=chunk "$dir/readerTest"
done
for v in Original Buffered; do
  obj="$dir/reader$v"
  mkdir -p "$obj/app"
  stage_rotation_sources base "$obj"
  if [[ $v == Buffered ]]; then
    cp app/ArenaHost.hs "$obj/app/"
  fi
  ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -i"$obj/app" -i"$obj" -iarena -iapp -v0 -outputdir "$dir/soloBuild" app/Main.hs -o "$obj/newlang"
  PATH="$obj:$PATH" "$dir/readerTest"
done
"$python" experiments/ReaderChecks.py "$dir/readerOriginal/newlang" "$dir/readerBuffered/newlang"
for v in base rotate; do
  "$python" experiments/ReaderChecks.py "$dir/${v}Reader/newlang"
done
for panel in CLI Layout; do
  args=()
  if [[ $panel == Layout ]]; then args=(--layouts); fi
  out="$dir/Reader$panel"
  "${prefix[@]}" "$python" experiments/Reader.py "$dir" "${args[@]}" > "$out.csv"
  "$python" experiments/Reader.py --summary < "$out.csv" | tee "${out}Summary.csv"
done
"${prefix[@]}" "$python" experiments/Reader.py "$dir" --residency | tee "$dir/ReaderMemory.csv"
"${prefix[@]}" "$python" experiments/Reader.py "$dir" --rejected | tee "$dir/ReaderRejected.csv"
"${prefix[@]}" "$python" experiments/Reader.py "$dir" --standalone > "$dir/ReaderStandalone.csv"
"$python" experiments/Reader.py --summary < "$dir/ReaderStandalone.csv" | tee "$dir/ReaderStandaloneSummary.csv"
if [[ $# -gt 0 ]]; then
  mkdir -p "$1"
  cp "$dir"/Reader*.csv "$1/"
fi

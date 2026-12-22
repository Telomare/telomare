#!/usr/bin/env bash
# x86-64 Linux. Supply trusted compilers for the same sources. Objects
# must export nl_main_native_prog. The request is one text line.
set -euo pipefail
here=experiments/compiler-loops
out=${1:?usage: stage-gap.sh NEWDIR STAGE1 STAGE2.o REQUEST [OPTIMIZED.o]}
stage1=${2:?missing native stage 1 compiler}
stage2=${3:?missing stage 2 object}
request=${4:?missing request}
cc=${CC:-$(ghc --info | sed -n 's/.*"C compiler command","\([^"]*\)".*/\1/p')}
timer=$(type -P time)
mkdir "$out"
cp runtime/c/newlang_arena.c "$out/"
patch -s -F0 -d "$out" -p0 < "$here/runtime-zero.patch"
limits=(--cells 3000000 --instructions 1000000000000 --input-bytes 5000000
        --parse-slots 3000000 --output-bytes 268435456)

link() {
  "$cc" -std=c99 "-O$2" -Iruntime/c "$3" "$4" runtime/c/newlang_host.c -o "$out/$1"
}

# Each row must reproduce the entire reference reply, including the
# application code. No instrumentation is linked into these measurements.
bench() {
  for ((n=0; n<${RUNS:-3}; ++n)); do
    "$timer" -f "$1,%e,%U,%M" "$2" "${limits[@]}" < "$request" > "$out/result"
    cmp "$out/expected" "$out/result"
  done
}

# Count ordinary pairs visited by the two operand scans independently.
# No extra list traversal is needed. Report only nonempty counters.
trace() {
  {
    cat <<'C'
#include <stdio.h>
static unsigned long long left_steps[8], right_steps[8], pairs;
__attribute__((destructor)) static void report_steps(void) {
  fprintf(stderr, "cons calls %llu\n", pairs);
  for (int i=0;i<8;i++) if (left_steps[i] || right_steps[i])
    fprintf(stderr, "op %d left %llu right %llu\n",i,left_steps[i],right_steps[i]);
}
C
    sed -e '/^nl_status nl_x86_cons(.*{$/a\  pairs++;' \
        -e '/^nl_status nl_x86_prim2(/,$ {
          /spine_of(s, r_val, /a\  right_steps[op] += pb;
          /spine_of(s, l, /a\  left_steps[op] += pa;
        }' "$2"
  } > "$out/trace.c"
  link trace 2 "$stage2" "$out/trace.c"
  "$out/trace" "${limits[@]}" < "$request" > "$out/result" 2> "$out/$1.counts"
  cmp "$out/expected" "$out/result"
  cat "$out/$1.counts"
}

stock=runtime/c/newlang_arena.c
fast=$out/newlang_arena.c
"$stage1" "${limits[@]}" < "$request" > "$out/expected"
bench stage1 "$stage1"
for opt in 2 3; do
  link stock "$opt" "$stage2" "$stock"
  link fast "$opt" "$stage2" "$fast"
  bench "stage2-O$opt" "$out/stock"
  bench "zero-O$opt" "$out/fast"
done
trace stock "$stock"
trace fast "$fast"
if [[ $# -ge 5 ]]; then
  link optimized 2 "$5" "$stock"
  link optimized-fast 2 "$5" "$fast"
  bench optimized "$out/optimized"
  bench optimized-fast "$out/optimized-fast"
fi

if [[ ${EMITTER:-0} == 1 ]]; then
  # The emitter now includes the optimization. Build a compiler without
  # it, then use that compiler on the same current sources as stage 2.
  cli=$(cabal list-bin exe:newlang)
  mkdir "$out/source"
  cp self-host/*.surface "$out/source/"
  patch -s -R -F0 -d "$out/source" -p0 < "$here/stage-zero.patch"
  "$cli" compile "$out/source/BuildMain.surface" --compiler "$stage1" \
    --compiler-cells 240000000 -o "$out/previous" +RTS -A128m -M4G -K1G
  "$cli" compile self-host/BuildMain.surface --compiler "$out/previous" \
    --compiler-cells 240000000 --emit obj --name nl_main -o "$out/previous.o" +RTS -A128m -M4G -K1G
  for opt in 2 3; do
    link baseline "$opt" "$out/previous.o" "$stock"
    bench "previous-O$opt" "$out/baseline"
  done
fi

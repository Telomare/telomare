#!/bin/sh
# From the repository root. Optionally set TELOMARE, COMPILER, CC and CPU.
set -eu
dir=bench/native
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [ -z "${TELOMARE:-}" ]; then
    cabal build exe:telomare >&2
    TELOMARE=$(cabal list-bin exe:telomare)
fi
if [ -z "${CC:-}" ]; then
    CC=$(command -v cc || ghc --info | sed -n 's/.*("C compiler command","\([^"]*\)").*/\1/p')
fi
"$CC" --version | head -1 >&2
set --
if [ -n "${COMPILER:-}" ]; then set -- --compiler "$COMPILER"; fi
for src in examples/surface/SumList.tel examples/surface/Length.tel \
           examples/surface/Gcd.tel examples/surface/CheckedCounter.tel \
           "$dir"/Mix.tel "$dir"/Split.tel "$dir"/Fib.tel "$dir"/Tree.tel "$dir"/TailLength.tel; do
    name=$(basename "$src" .tel)
    "$TELOMARE" compile "$src" "$@" --emit obj --name "$name" -o "$tmp/$name.o" >&2
done
compile() {
    "$CC" -std=c99 -Wall -Wextra -Werror -Iruntime/c -O3 -c "$@"
}
set --
compile "$dir/bench.c" -o "$tmp/bench.o"
"$CC" -std=c99 -pthread -O2 -Iruntime/c -c runtime/c/newlang_arena.c -o "$tmp/runtime.o"

run() {
    "$CC" -pthread "$@" "$tmp"/*.o -o "$tmp/bench"
    if [ -n "${CPU:-}" ]; then
        taskset -c "$CPU" "$tmp/bench"
    else
        "$tmp/bench"
    fi
}

references() {
    compile "$@" "$dir/kernels.c" -o "$tmp/direct.o"
    compile "$@" -DHELPERS "$dir/kernels.c" -o "$tmp/helpers.o"
}

references
echo 'Baseline'
RECORDS=1 run
echo 'Immediate arithmetic fast path'
compile "$dir/words.c" -o "$tmp/words.obj"
run "$tmp/words.obj" -Wl,--wrap=nl_x86_prim2
echo 'C controls (remainder only, restricted recursion optimizations)'
references -DCONTROL -fno-optimize-sibling-calls
run
echo 'Generated calls per dispatch'
compile "$dir/calls.c" -o "$tmp/calls.o"
compile -DPROFILE "$dir/bench.c" -o "$tmp/bench.o"
for helper in call cons tail prim2; do set -- "$@" "-Wl,--wrap=nl_x86_$helper"; done
run "$@"

#!/usr/bin/env bash
# Run after run.sh prepare and reference. Work only on temporary copies.
set -euo pipefail
here=experiments/compiler-loops
out=$(realpath "${1:?usage: native.sh WORKDIR STAGE2.core [prepare|bench|self|stock]}")
stage=$(realpath "${2:?supply a saved BuildMain Core step}")
n="$out/native"
timer=$(type -P time)
mkdir -p "$n"

prepare() {
  local cc=${CC:-$(ghc --info | sed -n 's/.*"C compiler command","\([^"]*\)".*/\1/p')}
  local pkg
  pkg=$(sed -n 's/^id: *//p' dist-newstyle/packagedb/ghc-"$(ghc --numeric-version)"/newlang-*-inplace-internal.conf)
  mkdir -p "$n"/{Backend/{Arena,X86},elf}
  cp "$out/runtime.c" "$n/"
  cp "$out/Backend/Arena/Graph.hs" "$n/Backend/Arena/"
  cp src/Backend/X86.hs "$n/Backend/"
  cp src/Backend/X86/{IR,RegAlloc,Opt,Codegen}.hs "$n/Backend/X86/"
  sed '/^--- a\/test/,$d' "$here/monus.patch" | patch -s -F0 -d "$n" -p2
  patch -s -F0 -d "$n" -p1 < "$here/native.patch"
  cabal exec -- ghc -O2 -XGHC2021 -XLambdaCase -rtsopts -Wno-x-partial -package-id "$pkg" \
    -i"$n" -outputdir "$n/obj" "$here/Native.hs" -o "$n/emit"
  "$timer" -f 'emit %e s %M KiB' "$n/emit" "$stage" "$n/elf" +RTS -M6G -A64m
  local flags=(-O3 -std=gnu11 -Wall -Wextra -Werror -DINLINE_HELPERS -I"$n" -I"$n/elf" -Iruntime/c -no-pie)
  "$cc" "${flags[@]}" -DLAZY "$here/Arena.c" -o "$n/lazy"
  "$timer" -f 'link %e s %M KiB' "$cc" "${flags[@]}" -DLAZY "$here/Native.c" "$n"/elf/*.o -o "$n/cached"
  "$cc" "${flags[@]}" "$here/Native.c" "$n"/elf/*.o -o "$n/plain"
}

sample() {
  local runner=$1 input=$2
  local args=("$n/$runner" "$out/$input" 10000000)
  case $runner in
    lazy) args=("$n/lazy" "$out/shared" "$out/$input" 10000000) ;;
    prototype) args=("$out/prototype" "$out/shared" "$out/$input") ;;
  esac
  "$timer" -f '%e,%M' -o "$n/time" "${args[@]}" > "$n/actual" 2> "$n/stats" ||
    { cat "$n/stats" >&2; exit 1; }
  cmp "$n/actual" "$out/$input.expected"
  printf '%s,%s,%s,%s,%s\n' "$round" "$input" "$runner" \
    "$(awk '/^execute / {print $2}' "$n/stats")" "$(cat "$n/time")"
}

bench() {
  echo round,request,runner,execute_s,process_s,max_rss_kib
  for ((round=1;round<=${ROUNDS:-3};round++)); do
    variants=(plain cached lazy prototype)
    if ((round%2==0)); then variants=(prototype lazy cached plain); fi
    for variant in "${variants[@]}"; do
      sample "$variant" check
      if [[ $variant != plain ]]; then
        for input in empty build reject; do sample "$variant" "$input"; done
      fi
    done
  done
}

case ${3:-bench} in
  prepare) prepare ;;
  bench) bench ;;
  self)
    "$timer" -f '%e sec %M KiB' "$n/cached" "$out/self" 240000000 > "$n/self.native"
    cmp "$n/self.native" "$out/self.out"
    cmp "$n/self.native" "$out/self.prototype" ;;
  stock)
    "$timer" -f '%e sec %M KiB' timeout 120 "$(cabal list-bin exe:newlang)" compile "$stage" \
      --emit obj -o "$n/stock.o" +RTS -A64m -M5G ;;
  *) exit 2 ;;
esac

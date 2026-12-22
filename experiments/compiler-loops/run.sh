#!/usr/bin/env bash
# Run from the repo root. Keep the large generated artifacts outside the tree.
set -euo pipefail
here=experiments/compiler-loops
out=${1:?usage: run.sh WORKDIR STAGE2.core [prepare|reference|bench|self|inline|trace|all]}
stage=${2:?supply a saved BuildMain Core step}
timer=$(type -P time)
mkdir -p "$out"
out=$(realpath "$out")
stage=$(realpath "$stage")

runners() {
  local cc=${CC:-$(ghc --info | sed -n 's/.*"C compiler command","\([^"]*\)".*/\1/p')}
  local flags=(-O3 -std=gnu11 -Wall -Wextra -Werror -I"$out" -Iruntime/c)
  cp runtime/c/newlang_arena.c "$out/runtime.c"
  patch -s -F0 -d "$out" -p1 < "$here/runtime.patch"
  "$cc" "${flags[@]}" "$here/Arena.c" -o "$out/arena"
  "$cc" "${flags[@]}" -DCACHE "$here/Arena.c" -o "$out/cache"
  "$cc" "${flags[@]}" -DINLINE_HELPERS "$here/Arena.c" -o "$out/helpers"
  "$cc" "${flags[@]}" -DCACHE -DINLINE_HELPERS "$here/Arena.c" -o "$out/both"
  "$cc" "${flags[@]}" -DTRACE "$here/Arena.c" -o "$out/trace"
  "$cc" "${flags[@]}" "$here/Prototype.c" -o "$out/prototype"
}

prepare() {
  cabal build exe:newlang
  mkdir -p "$out/Backend/Arena" "$out/lexer-control"
  cp src/Backend/Arena/{Graph,Machine,Roots}.hs "$out/Backend/Arena/"
  patch -s -F0 -d "$out" -p1 < "$here/graph.patch"
  local pkg
  pkg=$(sed -n 's/^id: *//p' dist-newstyle/packagedb/ghc-"$(ghc --numeric-version)"/newlang-*-inplace-internal.conf)
  cabal exec -- ghc -O2 -XGHC2021 -XLambdaCase -Wno-x-partial -rtsopts -package-id "$pkg" \
    -i"$out" -iself-host -outputdir "$out/obj" "$here/Study.hs" -o "$out/study"
  runners
  local lex="$out/lexer-control"
  "$(cabal list-bin exe:newlang)" compile self-host/Main.surface --emit core -o "$lex/lexer.core" +RTS -A64m
  for mode in inline shared; do
    "$out/study" "$mode" "$lex/lexer.core" "$lex" +RTS -A64m -M5G
  done
  "$out/study" shared "$stage" "$out" +RTS -A64m -M5G
}

reference() {
  local lex="$out/lexer-control"
  "$out/study" reference "$lex/lexer.core" "$lex" lexer +RTS -A64m
  "$out/study" reference "$stage" "$out" empty check build reject +RTS -A64m -M5G
}

sample() {
  local variant=$1 dir=$2 mode=$3 input=$4 cells=$5
  local args=("$dir/$mode" "$dir/$input")
  if [[ $variant != prototype ]]; then args+=("$cells"); fi
  "$timer" -f '%e,%M' -o "$out/time" "$out/$variant" "${args[@]}" \
    > "$out/actual" 2> "$out/stats" || { cat "$out/stats" >&2; exit 1; }
  cmp "$out/actual" "$dir/$input.expected"
  printf '%s,%s,%s,%s,%s,%s\n' "$round" "$input" "$mode" "$variant" \
    "$(awk '/^execute / {print $2}' "$out/stats")" "$(cat "$out/time")"
}

bench() {
  echo round,request,loops,runner,execute_s,process_s,max_rss_kib
  for ((round=1;round<=${ROUNDS:-3};round++)); do
    variants=(arena cache helpers both prototype)
    modes=(inline shared)
    if ((round%2==0)); then
      variants=(prototype both helpers cache arena)
      modes=(shared inline)
    fi
    for variant in "${variants[@]}"; do
      for mode in "${modes[@]}"; do
        if [[ $variant != prototype || $mode != inline ]]; then
          sample "$variant" "$out/lexer-control" "$mode" lexer 1000000
        fi
      done
      sample "$variant" "$out" shared empty 10000000
      sample "$variant" "$out" shared check 10000000
      if [[ $variant == both || $variant == prototype ]]; then
        sample "$variant" "$out" shared build 10000000
        sample "$variant" "$out" shared reject 10000000
      fi
    done
  done
}

self_build() {
  "$out/study" self "$stage" "$out" +RTS -A64m
  "$timer" -f '%e sec %M KiB' "$out/both" "$out/shared" "$out/self" 240000000 > "$out/self.out"
  "$timer" -f '%e sec %M KiB' "$out/prototype" "$out/shared" "$out/self" > "$out/self.prototype"
  cmp "$out/self.out" "$out/self.prototype"
  "$out/study" verify "$stage" "$out" +RTS -A64m -M5G
}

case ${3:-all} in
  prepare) prepare ;;
  runners) runners ;;
  inline) timeout 120 "$out/study" inline "$stage" "$out" +RTS -A64m -M5G -s ;;
  reference) reference ;;
  bench) bench ;;
  self) self_build ;;
  trace) "$out/trace" "$out/shared" "$out/check" 10000000 > "$out/actual"
         cmp "$out/actual" "$out/check.expected" ;;
  all) prepare; reference; bench | tee "$out/results.csv" ;;
  *) exit 2 ;;
esac

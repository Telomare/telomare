#!/usr/bin/env bash
# Bootstrap a trusted BuildMain on x86-64 Linux. The initial compiler
# object must export nl_main_native_prog. Use a fresh work directory.
set -euo pipefail
here=experiments/compiler-loops
out=${1:?usage: self-build.sh WORKDIR [INITIAL.o]}
cc=${CC:-$(ghc --info | sed -n 's/.*"C compiler command","\([^"]*\)".*/\1/p')}

generate() {
  local compiler=$1 name=$2 cells=240000000
  cp runtime/c/newlang_arena.c "$out/runtime.c"
  if [[ ${CACHE_SPINES:-0} == 1 ]]; then
    patch -s -F0 -d "$out" -p0 < "$here/self-build.patch"
    cells=790000000
  fi
  "$cc" -O2 -Iruntime/c -I"$out" -DSELF_BUILD_CELLS="$cells" \
    "$here/SelfBuild.c" "$compiler" -o "$out/$name-runner"
  time "$out/$name-runner" < "$out/request" > "$out/$name.reply"
  "$out/bridge" package "$out/$name.reply" "$out/$name.o" +RTS -A64m -K1G
}

if [[ $# == 2 ]]; then
  mkdir "$out"
  cabal build exe:newlang
  pkg=$(sed -n 's/^id: *//p' dist-newstyle/packagedb/ghc-"$(ghc --numeric-version)"/newlang-*-inplace-internal.conf)
  cabal exec -- ghc -O2 -XGHC2021 -rtsopts -package-id "$pkg" -iself-host \
    -outputdir "$out/tools" "$here/SelfBuild.hs" -o "$out/bridge"
  "$out/bridge" request "$out/request"
  generate "$2" first
  "$cc" -O2 -Iruntime/c "$out/first.o" runtime/c/{newlang_host,newlang_arena}.c -o "$out/BuildMain"
else
  generate "$out/first.o" second
  cmp "$out/first.reply" "$out/second.reply"
  cmp "$out/first.o" "$out/second.o"
  echo 'Identical native replies and ELF objects'
fi

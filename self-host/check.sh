#!/bin/sh
# Run suites at once against a native build of the current compiler.
# usage: self-host/check.sh [SUITE | SUITE:NAME ...]   (default: every suite)
# A name selects checks by substring in native, cases, corpus and examples,
# or one program in typed. See native.sh for the base compiler this needs.
# Set COMPILER to test an executable that already exists.
set -eu
all="lexer parser inference frontend queries native cases corpus examples typed bindgen cli"
[ $# -gt 0 ] || set -- $all
for item in "$@"; do
  name=${item%%:*}
  case " $all " in
    *" $name "*) ;;
    *) echo "unknown suite $name, expected one of $all" >&2; exit 2 ;;
  esac
  case $item in
    native:?*|cases:?*|corpus:?*|examples:?*|typed:?*) ;;
    *:*) echo "cannot select part of suite $name" >&2; exit 2 ;;
  esac
done
cabal build -v1 --enable-tests all >&2
TELOMARE=$(cabal list-bin exe:telomare)
export TELOMARE
compiler=${COMPILER:-$(sh self-host/native.sh)}
# The CLI and binding tests invoke telomare by name.
export PATH="$(dirname "$TELOMARE"):$PATH" TELOMARE_COMPILER="$compiler"
logs=$(mktemp -d)
build=$(cabal list-bin test:build-test)
suite() {
  name=${1%%:*}
  case $1 in
    *:*) set -- "${1#*:}" ;;
    *) set -- ;;
  esac
  case $name in
    queries|native|cases|corpus|examples) "$build" --compiler "$compiler" "--$name" "$@" ;;
    typed) "$build" --compiler "$compiler" --typed "$logs/typed-$number" "$@" ;;
    *) "$(cabal list-bin "test:$name-test")" ;;
  esac
}
attempt() {
  start=$(date +%s); status=pass
  suite "$item" > "$logs/$number.log" 2>&1 || status=FAIL
  echo "$status $item $(($(date +%s) - start))s"
  if [ $status = pass ]; then : > "$logs/$number.pass"; fi
}
# These suites use every core by themselves. Running them together would
# only add up their memory, so take turns while the others run alongside.
wide() { case ${1%%:*} in lexer|parser|native|cases|corpus|examples) ;; *) return 1 ;; esac; }
number=0
for item in "$@"; do
  number=$((number + 1))
  if ! wide "$item"; then ( attempt ) & fi
done
number=0
for item in "$@"; do
  number=$((number + 1))
  if wide "$item"; then ( attempt ); fi
done
wait
failed=0
number=0
for item in "$@"; do
  number=$((number + 1))
  if [ ! -e "$logs/$number.pass" ]; then
    failed=1
    echo "== $item ($logs/$number.log)"
    tail -n 20 "$logs/$number.log"
  fi
done
[ $failed = 1 ] || rm -rf "$logs"
exit $failed

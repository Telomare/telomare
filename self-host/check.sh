#!/bin/sh
# Run suites at once against a native build of the current compiler.
# usage: self-host/check.sh [SUITE | SUITE:NAME ...]   (default: every suite)
# A name selects checks by substring in native, or one program in cases,
# typed or examples. See native.sh for the base compiler this requires.
set -eu
all="reference linear proofs lexer parser resolver typecheck inference frontend queries native cases typed examples bindgen cli"
[ $# -gt 0 ] || set -- $all
for item in "$@"; do
  name=${item%%:*}
  case " $all " in
    *" $name "*) ;;
    *) echo "unknown suite $name, expected one of $all" >&2; exit 2 ;;
  esac
  case $item in
    native:?*|cases:?*|typed:?*|examples:?*) ;;
    *:*) echo "cannot select part of suite $name" >&2; exit 2 ;;
  esac
done
cabal build -v1 --enable-tests all >&2
TELOMARE=$(cabal list-bin exe:telomare)
export TELOMARE
compiler=$(sh self-host/native.sh)
# The CLI and binding tests invoke telomare by name. Requests with a
# store still use the embedded compiler because it owns that cache.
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
    reference) "$(cabal list-bin test:telomare-test)" ;;
    proofs) "$(cabal list-bin test:obligation-test)" ;;
    queries|native|cases) "$build" --compiler "$compiler" "--$name" "$@" ;;
    typed) "$build" --compiler "$compiler" --typed "$logs/typed-$number" "$@" ;;
    examples) "$build" --native-examples "$compiler" "$@" ;;
    *) "$(cabal list-bin "test:$name-test")" ;;
  esac
}
number=0
for item in "$@"; do
  number=$((number + 1))
  ( start=$(date +%s); status=pass
    suite "$item" > "$logs/$number.log" 2>&1 || status=FAIL
    echo "$status $item $(($(date +%s) - start))s"
    if [ $status = pass ]; then : > "$logs/$number.pass"; fi ) &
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

#!/bin/sh
# Run either CI check from the repository root.
set -eu
case "${1:-}" in
  # The embedded compiler and its store, without building a native one.
  quick)
    cabal build --enable-tests --dry-run exe:telomare
    jq -e -f self-host/boundary.jq dist-newstyle/cache/plan.json
    cabal test --enable-tests build-test --test-options=--queries --test-show-details=direct
    cabal test --enable-tests cli-test --test-options=--content-store --test-show-details=direct
    ;;
  # Rebuild the compiler to a fixed point, then run every suite with it.
  full)
    cabal build --enable-tests all
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    TELOMARE=$(cabal list-bin exe:telomare) sh self-host/rebuild.sh "$work/stages"
    COMPILER="$work/stages/three" sh self-host/check.sh
    ;;
  *) echo 'usage: self-host/verify.sh quick|full' >&2; exit 2 ;;
esac

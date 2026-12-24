#!/bin/sh
# Run either CI check from the repository root.
set -eu
case "${1:-}" in
  quick)
    cabal build --dry-run exe:telomare
    jq -e -f self-host/boundary.jq dist-newstyle/cache/plan.json
    cabal test telomare-test linear-test obligation-test --test-show-details=direct
    cabal test build-test --test-options=--queries --test-show-details=direct
    cabal test cli-test --test-options=--content-store --test-show-details=direct
    exit 0
    ;;
  full) ;;
  *) echo 'usage: self-host/verify.sh quick|full' >&2; exit 2 ;;
esac

cabal build exe:telomare test:build-test
cli=$(cabal list-bin exe:telomare)
# The typed suite invokes telomare by name.
export PATH="$(dirname "$cli"):$PATH"
tests=$(cabal list-bin test:build-test)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
TELOMARE="$cli" sh self-host/rebuild.sh "$work/stages"
compiler="$work/stages/three"
for suite in --queries --native --cases; do
  echo "Checking stage three $suite"
  "$tests" --compiler "$compiler" "$suite"
done
"$tests" --compiler "$compiler" --typed "$work/typed"
"$tests" --native-examples "$compiler"

#!/bin/sh
# The local theorem concerns private states before the report discards them.
# Expose those states only to this test, with the original implementation.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir "$out/Core"
for module in Cost CostProgram Report; do
  sed "/^module Core\.$module$/,/^  ) where$/c\\module Core.$module where" \
    "src/Core/$module.hs" > "$out/Core/$module.hs"
  grep -q "^module Core\.$module where" "$out/Core/$module.hs"
done
ghc -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -i"$out" -isrc -outputdir "$out" test/proofs/DescriptionChecks.hs -o "$out/check" -v0
"$out/check"

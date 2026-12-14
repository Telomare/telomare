#!/bin/sh
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
ghc -XGHC2021 -O1 -Wall -Werror -Wno-name-shadowing -Wno-unused-do-bind -Wno-x-partial \
    -isrc -iarena -iexperiments -outputdir "$out" -v0 -main-is ArenaReportStudy \
    experiments/ArenaReportStudy.hs -o "$out/check"
"$out/check" "$@"

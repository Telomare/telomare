#!/bin/sh
# Print the path of a native compiler built from the current sources.
# usage: self-host/native.sh [--bootstrap | --accept COMPILER]
#
# An accepted native compiler builds every edit, which is much faster than
# interpreting the embedded image. A faulty edit can never build its own
# fix because only --accept replaces that base. Accept stage three of
# rebuild.sh, which also checks the fixed point. --bootstrap instead takes
# the build that `telomare bootstrap` makes from the embedded compiler.
set -eu
cache=${TELOMARE_NATIVE:-.telomare/native}
mkdir -p "$cache"
if [ "${1:-}" = --accept ]; then
  cp "${2:?missing compiler}" "$cache/base.new"
  mv "$cache/base.new" "$cache/base"
  exit 0
fi
# The CLI supplies the shipped library and the C runtime.
if [ -z "${TELOMARE:-}" ]; then
  cabal build -v1 exe:telomare >&2
  TELOMARE=$(cabal list-bin exe:telomare)
fi
if [ "${1:-}" = --bootstrap ]; then
  "$TELOMARE" bootstrap --compiler embedded -o "$cache/base" >&2
elif [ ! -x "$cache/base" ]; then
  echo "No accepted compiler. Run self-host/native.sh --bootstrap once." >&2
  exit 1
fi
# The CLI decodes the reply and writes the object file.
key=$(cat "$cache/base" "$(command -v "$TELOMARE")" self-host/*.tel lib/*.tel runtime/c/* | sha256sum | cut -c1-16)
compiler="$cache/$key"
if [ ! -x "$compiler" ]; then
  "$TELOMARE" compile self-host/BuildMain.tel --compiler "$cache/base" -o "$compiler.new" +RTS -A128m >&2
  mv "$compiler.new" "$compiler"
fi
echo "$(cd "$cache" && pwd)/$key"

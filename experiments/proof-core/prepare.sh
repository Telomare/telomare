# Expose the existing backend's body entry point only in the temporary copy.
set -eu
mkdir -p "$1/src"
cp self-host/*.surface experiments/proof-core/*.surface "$1/src/"
sed 's/, lower)$/, lower, lowerWith)/' self-host/Lower.surface > "$1/src/Lower.surface"

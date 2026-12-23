#!/usr/bin/env bash
# Check the proofs about the compiler's output for examples/counter.tel,
# then check that the checker rejects changed output, laws and proofs.
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home"
mkdir -p "$HOME"
verdict() {
    bend "$1/PROOF.bend" --verdict >"$2" 2>&1
}
if ! verdict . "$work/log" || ! grep -qx 'ALL PROOFS CHECK' "$work/log"; then
    cat "$work/log" >&2
    exit 1
fi
echo "artifact: $(grep -x 'ALL PROOFS CHECK' "$work/log")"
reject() {
    local dir="$work/$1/artifact" log="$work/$1.log"
    mkdir -p "$dir"
    cp ../Spec.bend "$work/$1/"
    cp ./*.bend "$dir/"
    sed -i "$3" "$dir/$2.bend"
    if cmp -s "$dir/$2.bend" "$2.bend"; then
        echo "The change $1 did not apply" >&2
        exit 1
    fi
    if verdict "$dir" "$log" || ! grep -qx 'SOME PROOFS FAIL' "$log" ||
        ! grep -Fq "$4" "$log"; then
        cat "$log" >&2
        echo "Expected a proof failure for $1" >&2
        exit 1
    fi
    echo "Rejected $1"
}
# The changes are independent: check them all at once.
pids=()
# Changes to the compiled program.
reject swapped Counter 's/S.Both{S.Snd{}, S.Fst{}}, t23()/S.Both{S.Fst{}, S.Snd{}}, t23()/' 'L.add_trees' &
pids+=($!)
reject payload Counter '/^def t16/,/^$/s/S.Both{S.Drop{}, S.Id{}}/S.Both{S.Drop{}, S.Drop{}}/' 'L.add_trip' &
pids+=($!)
reject flag Counter '/^def t6/,/^$/s/S.Both{S.Both{S.Drop{}, S.Drop{}}, S.Snd{}}/S.Both{S.Drop{}, S.Snd{}}/' 'L.add_loop' &
pids+=($!)
reject output Counter '/^def step/,/^$/s/S.Both{t112(), t112()}/S.Both{t112(), t111()}/' 'L.counter_step' &
pids+=($!)
# A wrong law and a wrong induction step.
reject law LAWS 's/== N.shift(b, a) : S.Tree}/== N.shift(a, b) : S.Tree}/' 'L.add_trees' &
pids+=($!)
reject induction PROOF '/^def L.add_loop/,/^$/s/L.add_loop(b, S.Pair{S.Zero{}, p})/L.add_loop(b, p)/' 'L.add_loop' &
pids+=($!)
status=0
for pid in "${pids[@]}"; do
    wait "$pid" || status=1
done
exit "$status"

# Caller facts through recursive helpers

The [prover](../../src/Surface/Prove.hs) now checks safety in dependency
order and keeps independent verification for recursion bounds. It retries
a mutually recursive group when another member needs caller facts.
The comparison script reverses the [patch](groups.patch) in a temporary
copy to recover the prover at `0dc6ff7`. Elaboration, the proof budget
and the meaning of contracts are unchanged.

## Where the old second pass stopped

[All.surface](All.surface) checks a list with `all (\x -> x < 4) ns`.
Inside the successful branch, calling `bounded ns` works. Calling
`outer [ns]` used to fail, although `outer` just calls `bounded` on each list
and adds the answers.

In the old prover the first pass finds that `bounded` needs facts from its caller.
`outer` has no assertion of its own. The second pass tries to justify
the call to `bounded` in the body of `outer` for *every* list of lists.
That fails. The guard in `step` never gets a chance to justify the call.
The existing prover already knows how to use this guard if it reaches
the call site.

## How far to propagate a requirement

1. Run the existing independent pass on all specialized bodies. Keep
   its evidence for the sum of child measures. Seed the set of
   caller-dependent instances with failures that have no contract.
   With an empty set the existing result is final for the instances.
2. Use the existing strongly connected components of the full proof
   graph, including calls inside proof blocks. Visit callees before
   their callers. A call to a caller-dependent helper must be checked
   even when its result is discarded.
3. If another uncontracted member fails, mark it caller-dependent.
   Discard the group's provisional checks and the lemma cache and
   recheck its remaining members. Each retry removes at least one
   member from the independent checks. A group of size k needs at
   most k(k+1)/2 body verifications in this pass. Other groups already
   processed cannot call back into this group.
4. Keep failures of promised contracts in the final group result.
   Verify `step` against the resulting requirements. For a known
   constructor, the prover can unfold the callee. For an unknown
   argument, it can try an induction with the predicates established
   by the caller. The ordinary termination check still covers the
   complete graph.

The prover defers a requirement only when the current body cannot
establish it. A wrapper that guards its own call can still check
independently. A whole-program retry after every newly dependent
wrapper also worked on the simple chains. Dependency order avoids
rechecking unrelated groups at each depth.

## Why safety and fuel need separate passes

[Measures.surface](Measures.surface) is a counterexample to combining
both passes. For 2 ≤ k < 6, `f k` calls `f (k - 1)` twice and calls
`helper 100`. Each recursive call decreases, but at k = 5 the two
child measures sum to 8. The helper's own recursive call decreases
from 100 to zero.

The original one-pass experiment verified the helper inside its
caller. That verification replaced the caller measure in the symbolic
world with 100, so the prover compared 8 with 100 and awarded a linear
bound to `f`. With input 5 the compiled loop ran out of fuel and
returned an internal frame. The interpreter returned output 1,500.
The original and integrated compilers both return 1,500.

Only a successful independent check can establish a uniform sum bound.
The second pass can remove a caller-dependent instance from that set.
It cannot add one. A different implementation could explicitly scope
the measure accumulator to each invocation. The two-pass version uses
the existing separation and needs fewer changes.

## Evidence and limits

Run `sh experiments/caller-facts/run.sh` from the repository root with
GHC and `patch`. It uses temporary sources and no proof store.
[Study.hs](Study.hs) tests the following cases.

* Guards on a scalar through 0, 1, 2, 4, 8, 16 and 32 nested wrappers.
  The valid guard is `n < 4`. Changing it to `n < 5` admits 4.
* A predicate on a list or list of lists, a repeated call, an invalid
  later element, a discarded result and an explicit `requires True`
  that must hold on the helper's entire domain.
* [Mutual recursion](Mutual.surface) on concrete and unknown-length
  lists, including a weaker guard and a call on changed arguments.

The integrated prover accepts 11 additional valid programs across these 30 checks.
Both versions reject all 17 negative controls. For each accepted program
the driver compares Core with the interpreter on 81 inputs, with a
nonzero saved state. It separately checks the measure counterexample.

The experiment compares diagnostics or Core IDs and proof reports for
87 compiler fixtures and seven examples, and runs the generated
induction, arithmetic and obligation checks. These checks exercise
specific failure modes. The [compiler suite](../../test/Main.hs) includes
the measure counterexample, guarded lists, mutual calls and negative
controls. The [obligation argument](../../proofs/obligations.md#propagating-caller-facts)
describes when provisional lemmas must be discarded. The integration
also invalidates stored proofs and verified preludes.

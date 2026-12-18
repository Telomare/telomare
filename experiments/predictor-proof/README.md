# Proof search for the predictor's signature

The bootstrap [translator](../../self-host/Predict.surface) has the type

```haskell
predict :: Program -> Either ReportError Program
```

The seed at `23c76dd` inferred this type but exhausted the proof budget
when given the same signature explicitly. The [interface checker](../../src/Surface/Typed/Verify.hs)
verifies the explicit promise on arbitrary inputs, independently of the
actual caller. The inferred version can rely on checking actual uses.

## Cause

The [prover](../../src/Surface/Prove.hs) first verifies the recursive
instances. It then walks backwards through the entry block to see which
computations are needed for remaining checks. If this leaves an empty
block, verification is complete. Otherwise the ordinary entry proof
retains calls that may supply facts for a check.

Tracing this preliminary pass for `predict` showed no caller-dependent
instances and just one statement left in the block.

```text
Block [SUniversal "arbitrary_14147"] (ANat 0)
```

That statement creates an unconstrained tree for the hypothetical
caller's program. No remaining check read it. Keeping the declaration
forced the ordinary entry proof to explore combinations of branches
while evaluating the translator and its arithmetic builders. Both the
trial and the exact retry have a budget of 400,000 statements.

The backwards pass now drops a symbolic input when it has no remaining
uses. The entry block for this signature becomes empty. Any check that
depends on an input, including a check inside one arm of a branch,
retains that input. The [proof argument](../../proofs/obligations.md#demand-and-interval-reasoning-in-step)
explains why the other cases are unchanged.

## Reproduction

```sh
cabal build exe:newlang
sh experiments/predictor-proof/check.sh
```

The script isolates the modules needed by the translator, checks
the inferred and explicit versions without a proof store, and prints
the log directory. Set `NEWLANG` to use a previously built executable.
The script exits unsuccessfully if the signature fails.

| Seed | Explicit signature | Elapsed seconds | GHC total memory in use (MiB) |
| --- | --- | ---: | ---: |
| Before | Too many cases | 46.86 | 2,506 |
| After | Accepted | 0.32 | 24 |

These runs used an identical signed source file on Linux with GHC
9.12.4.20261102. The updated seed also checked the complete
`self-host/ReportMain.surface` in 1.82 seconds.

The [regression tests](../../test/Main.hs) reduce the failure to seven
independent matches on a six-constructor type. The negative case calls a
function on a safe pair of arguments but makes a promise that fails when
both arguments are `Hit`. The verifier must still reject that signature.

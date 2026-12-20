# Proof search in recursive functions

The [compiler](../../src/Surface/Prove.hs) tries a smaller proof of each
recursive instance before symbolically executing its full body. The
original IR remains available for retry, induction, termination analysis
and lowering. Each attempt has the existing limits of 400,000 statements
and 2,000 unfolds. In the comparison below, stock denotes the previous
prover and trial denotes the version at `0dc6ff7`. The script reverses
the later caller-fact changes in a temporary copy for both builds.

## Two symptoms, one cause

* [Order](../lexer-design/Order.surface) counts occurrences of a late
  constructor among four independent inputs. The old prover ran out of cases
  computing the answer even though there is no assertion about it.
  Moving the constructor to the front happens to reduce the number of
  branches. Reordering `Tok` in the [lexer](../lexer-design/README.md)
  exposes the same problem in `Layout.walk`.
* The [inline paramorphism](../fixed-points/proof-search.md) pairs a
  child with its recursive answer. Inspecting the original child wakes
  suspended recursive calls while computing the result. The stock build
  exceeded three seconds here. The trial checked the inline and paired
  workers together in about 0.16 seconds. Both returned `2*n + 2` for
  inputs 0, 1, 2, 9 and 42 in Core and in the interpreter with obligations.

In both examples the standalone verifier throws the computed return
value away. It needs the checks encountered on the way and the sum of
recursive measures along each path. Postconditions that use the return
value are themselves explicit checks.

[Local](Local.surface) separates this idea from the earlier shortcut for
functions with no checks. It adds `assert (\n -> n <= 1) (value a)` to
the first summand. Only the first match contributes to that goal. Both
stock and the [earlier prototype](../lexer-design/proof.patch) exhaust
the case budget. In a diagnostic build the new trial spent 115 symbolic
statements checking `count` in Local and zero in Order. The reordered
`Layout.walk` also needed zero. These are counts for individual instance
checks, excluding the static scan and the enclosing proof.

## Which work can go?

1. Start the existing backwards demand analysis at an unused return
   value. Keep the computations feeding checks, assumptions, unreachable
   branches and measure decreases. Preserve control flow into those
   statements, including inside conditional arms. Keep distinct calls
   and measures when the goal needs them.
2. Discharge an obligation or discard an assumption syntactically when
   every leaf returns a positive literal and the decision tree contains
   only pure bindings. Reject this shortcut on **any** call or nested
   proof statement. This covers many clause tests generated for matches
   with a wildcard fallback. A constant result alone is insufficient.
3. Omit an unused call only when the current pass has no obligation to
   check the callee at that site. The first pass checks every instance
   separately. The second pass retains every call to a callee that needs
   caller facts, with its arguments intact. Explicit preconditions and
   measure checks remain separate statements in both passes.
4. If the smaller proof fails or runs out of statements, retry the full
   body from the same incoming state. No trial lemmas, failures or budget
   consumption carry over. If the trial proves safety but misses the
   linear measure bound, prefer a successful full check. A failed retry
   cannot supply a linear bound.

The implementation reuses the [observation rules](../../proofs/obligations.md#demand-and-interval-reasoning-in-step)
for whole trees and right-spine lengths. Interval approximation stays
confined to the existing main proof. Inline evaluation and induction
need their results and still use the original bodies. The full call
graph includes calls that exist only in proofs or have unused results.

## Why the safeguards matter

**Keep coverage in the IR.** In the kernel, if `i == s` then `i - s`
has spine length zero and must be the empty tree. The arithmetic solver
can establish the length while leaving the result represented by an
unknown tree. A coverage test for `Nat` splits that tree and rules out
the nonempty case. Removing the test during elaboration lost this
derivation in one of 664 generated cases. The recursive version in
[Search.hs](Search.hs) needed the fallback. Its reduced attempt failed
after 11 statements and its full proof succeeded in 44.

**Keep caller-dependent calls.** [Caller](../lexer-design/Caller.surface)
uses the result of a local recursive helper that asserts `n < 4`.
[Dead](Dead.surface) discards the same result. Arbitrary input violates
both programs. A control build that removed the membership check for
caller-dependent callees accepted both. Stock and the trial reject both.

## Reproduce

Run `sh experiments/proof-search/run.sh` from the repository root with
GHC and `patch`. Set `BENCH=1` for timings. The script reverses the
[prover change](instance.patch) in a temporary source tree for the
stock build and reapplies it for the trial. Both run
without a proof store. The comparison
checks diagnostics on rejected programs and Core IDs, proof failures
and linear-fuel instance sets on accepted programs.

* All 95 reports agreed across 87 compiler cases, seven examples and
  the lexer at `e4685a3`. The reordered lexer matched the seed on 31,395
  tokens across 163 files.
* Both compilers accepted the same 126 of 664 generated programs.
  The interpreter checked 18,144 executions for each compiler.
* The trial passed the existing checks for 162 affine induction cases,
  20 operand refinements, 357 arithmetic claims and 288 shared bindings.

The [benchmark](../ProverPerformance.hs) times `prove` on already
elaborated entry programs. These are median CPU times over five batches
on one machine with GHC 9.12.4.20261102 and `-O1`. The allocation columns measure
cumulative GHC heap allocation per run. Parsing, checking the declarations
that supply the entry program, and lowering are outside the measurement.

| Workload | Stock ms | Trial ms | Stock MiB | Trial MiB |
| --- | ---: | ---: | ---: | ---: |
| 52 passing fixtures and 7 examples | 193.5 | 173.4 | 1,390 | 1,199 |
| Original lexer, current token order | 1,880.2 | 150.0 | 13,446 | 494 |

The proof for the original lexer used about 8% of its previous CPU
time. The input program and generated Core were identical across builds.

## Limits

An assertion about all four matches may still need all four. A failed
trial can cost an extra proof attempt. A goal that genuinely needs
recursive unfolding can still hit the existing limits. The inline
paramorphism result shows that this particular verification can avoid
unfolding. It leaves the general question of when to wake a suspended
call open.

Both historical versions had a limitation in propagating caller facts. In
[Caller](../lexer-design/Caller.surface), replace the output expression
with `unsafe [1,2,3]` and the call passes. Using `outer [[1,2,3]]`
also satisfies the assertion, yet both versions rejected it. The
second pass checked `outer` on arbitrary arguments and stopped there.
The [current prover](../caller-facts/README.md) accepts this example
by checking recursive groups in dependency order.

The [regression suite](../../test/Main.hs) covers the local assertion,
inline callback, discarded call, retry, nested obligations and measure
sums. See the [obligation argument](../../proofs/obligations.md#demand-in-recursive-instances)
for the conditions on the optimization.

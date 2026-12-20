# A proof Core for the self-hosted compiler

The [bootstrap](../../self-host/README.md) now implements the approach.
The table below records the original comparison. Rerunning the study
uses the current bootstrap in the first column. The production compiler
now agrees with the prototype on acceptance for all 28 named programs
and all 20 threshold probes. The harness checks the emitted Core from
both compilers on the same 120 inputs per accepted program.

**Move traversal recognition after first-order elaboration.** A small
experiment in newlang can verify a guarded loop with no knowledge of
surface patterns, operator names or recursive call syntax. Its useful
boundary is the last point where checks are explicit and the loop can
already run. Erasure comes afterwards.

Run either command from the repository root.

```sh
sh experiments/proof-core/run.sh
sh experiments/proof-core/run.sh --core
```

Both use the real bootstrap parser, resolver and Core generator. The
[preparation script](prepare.sh) exposes the backend's body entry point
in a temporary copy of Lower. The first command interprets both compilers'
seed IR and runs emitted programs through the plain Core evaluator.
The second also compiles the experimental compiler to Core and compares
every reply, including rejections, with the interpreted compiler.
The seed still builds the compilers. This fragment cannot compile itself.

## What gets simpler?

```haskell
step ((n,_),(_,i)) = ((),keep n (forest i))
keep n xs = if length xs >= n + 1 then keep n (tail xs) else xs
```

[Traversal](../../self-host/Traversal.surface) tries to recognize a
decreasing call in resolved syntax. [TypeCheck](../../self-host/TypeCheck.surface)
also needs to establish that the projection is legal. The bootstrap
rejects this program at the projection. Changing only `tail` to
`tailOrEmpty` moves the rejection to the recursive call.

[Fragment](Fragment.surface) matches saturated operators and calls, checks
the two argument types, and replaces names with register paths. It uses
one bottom-up fold. Intermediate operands distinguish numbers, lists,
comparisons and tail positions. A comparison chooses the order of its
arms. A partial operation contributes a check *where its operand is used*.
A single cons arm requires a check too. The example becomes

```text
Loop (push xs)
  Split xs (push n)
    Stop xs
    Check xs
      Next n (pop xs)
```

Here Split means strict less-than on spine lengths. A path pops zero or
more right edges, saturating at zero, then pushes zeroes. Its length is
`max(0, base - pops) + pushes`. Paths keep their actual tree payload.
The same path can serve as a list or as a length when only its spine is
observed. This representation would need an explicit conversion if the
function could return a numeric length as data.

[Proof](Proof.surface) uses one strict inequality test for three obligations.

| Site | Required fact |
| --- | --- |
| Entry | Initial rank < fuel |
| Check | 0 < operand |
| Next | New rank < current rank |

The rank is the length of the second register. Having more ticks than
the rank pays for one final Stop, including on empty input. After Next
the rank falls by at least one and one tick has been spent. Checking the
body for arbitrary registers makes the argument valid again with changed
parameters. No branch assumption crosses the back edge.

For two paths from the same register the difference of lengths is
constant, then monotone, then constant. Checking the lowest possible
input and the final offset suffices. For example, popping once and pushing
once gives enough fuel at zero and fails on every positive input.

[Erase](Erase.surface) requires a certificate whose constructor is private
to Proof. It removes the checks and emits the existing VLoop. A guarded
`tail`, a total projection and a one-arm cons match produce identical
executable Core in the example. Erasing earlier would hide the difference
between an unsafe projection and a legal total one. The translator is
trusted to emit every required check, and erasure must preserve path
semantics. A certificate alone cannot catch a dropped source obligation.

## Results and controls

[Study.hs](Study.hs) uses deliberately selected examples of guarded list
recursion. Compiler-wide coverage remains unmeasured.

| Among 28 named programs | Bootstrap | Seed | Experiment |
| --- | ---: | ---: | ---: |
| Accepted out of 16 positive examples | 4 | 14 | 16 |
| Accepted out of 12 expected rejections | 0 | 0 | 0 |

* The simplest repair works for one cell. Rewriting the guard to
  `n < length xs` gets past the bootstrap. For two cells both
  `length xs >= n + 2` and `length xs > n + 1` still fail. The experiment
  handles both through the same path calculation.
* Initially the checker kept just two lower bounds. Testing `n > 0`
  before `length xs >= n` established a cell. Reversing the order lost
  the connection. Replaying the branch's older comparisons once on each
  new assumption proved both orders without touching the translator.
  The seed rejects both examples at termination checking. Replay can
  take quadratic work in nesting depth and remains incomplete.
* The rejections include an unsafe guard, a missing case, leakage between
  sibling branches, a stalled total projection, two unsupported forms
  and **one terminating loop**. In `if n < length xs then keep (n+1) xs
  else xs` the right measure is `length xs - n`. A fixed list rank
  cannot prove it. Rejection means the proposed plan failed.
* The sweep varies the offset from 0 to 4 and the number of partial
  projections from 1 to 4. All 20 decisions matched `offset >= pops`.
  Six direct fuel probes include a large constant and a bound that works
  only at zero. All 26 accepted compilation runs were checked on 120
  inputs each against a separate suffix calculation, including trees
  with nonzero heads. The harness also compares the 14 applicable named
  cases with the seed interpreter.

## Original migration proposal

Keep the existing resolver. First separate saturated calls and typed
operands from the proof decisions inside TypeCheck. Lower patterns to
decisions with source-located obligations, then replace tail calls with
transitions. Try that output alongside Traversal on the existing
[bootstrap cases](../../self-host/StepChecks.hs), including rejected
programs and diagnostics, before changing which implementation authorizes
emission. Reuse Lower and keep the wire format.

The experiment has 66 lines in Proof and 144 in the translator, erasure
and driver combined. Even this small fragment spends more code getting
to and from the proof language than on verification. It assumes one
boundary adapter, a single two-argument worker, a restricted expression
grammar and one rank. The production cost falls on the compiler's
specializer, pattern compiler and diagnostic handling. The next test is
whether those passes can share one first-order representation across
helpers, captures and other argument layouts. A second permanent front
end would defeat the simplification. No seed or surface change is needed
for that experiment.

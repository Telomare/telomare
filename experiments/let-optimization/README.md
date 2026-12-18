# Binding elimination in the seed compiler

[Core.Build.optE](../../src/Core/Build.hs) now summarizes free variable
uses and applies substitutions together. It preserves both bootstrap
steps byte for byte and fixes an overflow in the previous use counter.

The bootstrap digits translator exposed the scaling problem. The
[previous optimizer](Baseline.hs) took minutes just to eliminate local
bindings from the open main expression of
[ReportMain](../../self-host/ReportMain.surface). The integrated pass
takes about 0.08 CPU seconds on that expression. Generating the step's
predictor is a separate expense.

## Reproduce

From the repository root with GHC and Cabal, build the [probe](Probe.hs)
against the same internal library as the compiler.

```sh
out=$(mktemp -d)
cabal build --offline lib:internal
cabal exec --offline -- ghc -O1 -Wall -XGHC2021 -rtsopts \
  -package-id=newlang-0.1.0.0-inplace-internal -outputdir "$out" \
  experiments/let-optimization/Probe.hs -o "$out/probe"
"$out/probe" +RTS -T
```

With no arguments it generates valid surface programs of this form,
varying the number of additions.

```haskell
step (_, (s,i)) = (s,extendTree s (extendTree s (extendTree s i)))
```

With file arguments it measures the open main body of each file.
These two examples require the bootstrap sources through digits report
generation.

```sh
"$out/probe" self-host/CoreMain.surface +RTS -T
"$out/probe" self-host/ReportMain.surface +RTS -T
```

The probe forces the lowered expression before timing. It forces the
optimized expression by counting its nodes and the maximum number of
enclosing let bodies. It leaves closed terms inside applications alone,
just as the optimizer does. Reported allocation is cumulative, including
the final linear scan. It measures neither peak memory nor execution
cost of the generated step.

## Baseline measurements

GHC 9.12.4.20261102, seed `7ec1c98`. Every addition contributes five
nodes before optimization and three after. Doubling the number of
additions from 4,000 to 8,000 quadrupled allocation.

| Additions | Input nodes | Output nodes | CPU seconds | Allocated bytes |
| ---: | ---: | ---: | ---: | ---: |
| 1,000 | 5,005 | 3,003 | 0.0095 | 84,165,696 |
| 2,000 | 10,005 | 6,003 | 0.0457 | 377,715,536 |
| 4,000 | 20,005 | 12,003 | 0.1941 | 1,474,025,616 |
| 8,000 | 40,005 | 24,003 | 0.8444 | 5,901,863,696 |

The bootstrap step generator has 138,395 nodes and a maximum binding
depth of 3,506. The pass took 7.96 CPU seconds and allocated 16.4 GB.
The digits translator with projection support has 440,347 nodes and a
maximum binding depth of 39,608. The previous version had 440,270 nodes
and depth 39,611, so the problem predates projection support.

On the translator, a separate timing run reached the open expression
in 4.03 CPU seconds. Forcing `optE` and traversing the result took an
additional 366.84 CPU seconds and allocated approximately 580 GB in
total. This run also summed the sizes of all let bodies in each traversal.
The result had 367,135 nodes and binding depth 230. These measurements
exclude translation of the resulting step into a cost predictor.

### Cost translation is a separate expense

With a 3,000,000 KiB virtual address limit, the CLI build of ReportMain
wrote the 2,313,635-byte step and ran out of memory producing the digits
cost file. The [predictor probe](../predictor-sharing/Probe.hs) completed
in a fresh process with a 6 GiB virtual address limit, reading that step
and forcing the complete printed predictor. This checks the second stage
in isolation. It does not establish the minimum memory for a full build.

| Term | Tree nodes | Distinct nodes |
| --- | ---: | ---: |
| ReportMain step | 45,430,460 | 149,239 |
| Its standard digits predictor | 43,060,550,273 | 2,043,356 |

The printed predictor had 38,509,182 characters. The probe took 507
seconds elapsed and used 2,460 MiB of total GHC memory. The tree counts
include repeated uses of the same subterm. Both files use sharing.

## Cause

For each `Let x a b`, the old optimizer processes the body, then `count`
visits the entire optimized body to find uses of `x`. For a single use,
`subst` walks the body again. In the example every intermediate sum is
used once. The inlined suffix grows by one addition each time, so the
sum of the lengths scanned grows quadratically. The final output is
linear in the input.

The old counter also has a correctness issue. A use in a loop body
counts twice to discourage moving expensive work into a loop. With a
single reference under 64 nested loops on a 64-bit machine, the weight
wraps to zero. The optimizer removes a live binding. Compiling the result
then fails with `Core.Build: unbound variable x`. The [test](Check.hs)
builds this expression directly with the public Core builder. Each loop
runs once and returns its inner value. The original expression returns
one. This demonstrates a builder bug. The surface lowerer generally
embeds already closed loops in `Ap`, so the example does not establish
a failure on surface source.

## Integrated pass

The [optimizer](../../src/Core/Build.hs) walks the expression from the leaves up.
Each subtree reports its free variables and classifies each use as
single or repeated. A missing key means unused. Two occurrences always
merge to repeated, as does any free use from a loop body. This suffices
for every inlining decision.

For a let, inspect the optimized body's uses before visiting the
definition. If the name is unused, discard the definition. Otherwise
count the definition's dependencies once when retaining the binding
or substituting it once. Duplicating a trivial definition also duplicates
its dependencies. This matters for an alias of an expensive outer value.

The summary distinguishes variables, other cheap forms and all remaining
expressions. For instance, substituting into `fst x` keeps it cheap only
when the replacement is a variable. The final traversal builds the
expression with one environment for the pending substitutions. Binder
names must still be unique. Applications keep closed terms
opaque.

| Main expression | Previous CPU seconds | Current CPU seconds | Previous allocation | Current allocation |
| --- | ---: | ---: | ---: | ---: |
| 8,000 additions | 0.818 | 0.0058 | 5.90 GB | 13.2 MB |
| CoreMain | 7.96 | 0.0094 | 16.4 GB | 15.4 MB |
| ReportMain | — | 0.0813 | — | 129 MB |

These measurements use the node and depth scan in [Probe.hs](Probe.hs).
The earlier ReportMain timing included extra traversal statistics. With
the same extra statistics the prototype took 0.445 CPU seconds and
allocated 231 MB, down from 366.84 seconds and 580 GB. All these figures
cover binding elimination and scanning the result on the main expression
alone. Compiling and printing the complete ReportMain step took the
prototype 49 seconds elapsed in a fresh process, excluding its cost file.

For the generated chains the integrated pass allocated 1.28, 2.80, 6.06
and 13.15 MB as the number of additions doubled from 1,000 through 8,000.
It still pays for map operations. In particular, a loop visits the set
of free names of its body. These results do not establish a linear bound
on arbitrary input.

## Comparing the two implementations

Run the [script](run.sh) from the repository root. It rebuilds the
lowerer and traversal emitter in a temporary directory with all four
uses of `optE` redirected to the [previous optimizer](Baseline.hs). The
other build uses the production library directly.

```sh
sh experiments/let-optimization/run.sh
sh experiments/let-optimization/run.sh suite
sh experiments/let-optimization/run.sh bootstrap
```

The first command compares exact optimized syntax on 50,625 generated
expressions and checks their execution on two inputs each. It also runs
the loop overflow example, measures the chains and compares emitted Core,
warnings and errors on 87 surface cases and seven examples. All 94
compiler results matched. The suite option additionally runs
[the compiler tests](../../test/Main.hs), including regression cases for
nested loops, inlining and a 40,000-binding chain.

The bootstrap option requires the self-hosting sources. To avoid
repeating the slow baseline build, pass the previous `ReportMain.core`
as a final argument. Both CoreMain and ReportMain matched byte for byte.
For this version of the translator the ReportMain step has SHA-256
`5a4902e3531015be567270041e7aa5e79860acc004f1c068013f4505407fabd5`.

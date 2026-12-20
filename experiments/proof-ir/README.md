# Should the seed switch to a proof IR?

**Keep the production prover and the integrated Boolean shape analysis.**
The logical rules stayed small, but the translator took on most of the
semantic work. Replacing the prover would lose required proofs, including
proofs needed to load the prelude. Running the prototype as a fallback would
mean maintaining two implementations. A one-line change to the seed recovers
all five additional successes we observed.

This experiment compares against 07e76c6. It lives outside the compiler
build. The seed change is a control in a temporary copy.

## The decisive test

Running only on elaborated entry programs gave a misleadingly good result.
The regular front end had already used the seed to check interfaces and
laws. [shadow.sh](shadow.sh) instruments `Surface.Prove.prove` in a temporary
build of [the main test suite](../../test/Main.hs). It sends the very same IR
to each implementation and always returns the original seed result. This
includes proof hosts with arbitrary inputs, and preserves all negative
tests, diagnostics and downstream compilation decisions.

| Outcome in 954 calls to the prover | Calls |
| --- | ---: |
| Both succeeded with identical linear-fuel sets | 879 |
| Only the seed succeeded | 12 |
| Only the prototype succeeded | 0 |
| Neither succeeded | 63 |

These are invocations, including repeats and tests designed to fail. The
suite passed with the seed deciding. The prototype missed three prelude
laws (`lookupHere`, multiplication associativity and commutativity), two
checks of the same tree postcondition, one branch annotation and six checks
in recursive helper examples. Four of the latter failed to establish an
inferred zero argument. A zero requirement is too restrictive for general
caller facts. The prelude misses alone rule out a drop-in replacement.

The first run also exposed a prototype crash in the signature of
`Prelude.filter`. Erasing executable code had removed a symbolic binder
inside a function. The proof translation now preserves universal binders
and avoids sharing call results when functions can introduce fresh choices.
[Checks.hs](Checks.hs) includes a regression with two calls on the same
arguments. This is an example of semantics that remains in the translator
even though it has disappeared from the logic.

## Why the entry comparison looked so good

The final prototype closes all 236 obligations in 55 positive fixtures,
all seven top-level examples and all five self-hosting entry points.
The exact sets of instances qualifying for linear fuel agree wherever
both succeed. Of 36 negative fixtures, 18 reach this comparison and both
leave them open. Another 18 fail earlier during loading or elaboration.

| Self-hosting entry | Goals | Immediately true | Strict decreases | Open without inferred lemmas | Open with lemmas |
| --- | ---: | ---: | ---: | ---: | ---: |
| CoreMain | 791 | 787 | 0 | 4 | 0 |
| Main | 128 | 128 | 0 | 0 | 0 |
| ReportMain | 2,249 | 2,240 | 4 | 5 | 0 |
| ResolveMain | 476 | 476 | 0 | 0 | 0 |
| TypeMain | 813 | 765 | 44 | 4 | 0 |
| **Total** | **4,457** | **4,396** | **48** | **13** | **0** |

Counts include repeated specializations across programs and exclude optional
fuel proofs. Just 61 goals survive simplification. Local arithmetic handles
all 48 decreases. The 13 postconditions on filter and append require an
equation relating the length function's result to the input's right spine.

## Cost of the decision

Median CPU milliseconds and MiB allocated per run, on the same machine with
GHC 9.12.4, `-O1` and a 64 MiB nursery. Each run covers a whole row of inputs.

| Inputs | Seed | Seed with atom change | Search and replay | Replay with existing proof |
| --- | ---: | ---: | ---: | ---: |
| 55 fixtures and 7 examples | 5.02 / 33.47 | 5.06 / 33.90 | 16.30 / 109.11 | 3.68 / 23.07 |
| 5 self-hosting entries | 144.14 / 218.30 | 145.09 / 218.43 | 454.05 / 778.30 | 194.53 / 150.92 |

[Assess.hs](Assess.hs) warms each workload, then takes the median of five
batches on the same elaborated inputs. It rereads inputs through an IORef,
forces verification and the linear-fuel set size, and excludes explicit
collections between batches. Replay includes regenerating the obligations
and rechecking induction lemmas. It assumes an in-memory certificate already
exists. Measurements cover prover work only. They say little about total
compile time, peak memory or the cost of a future self-hosted implementation.

Searching only for lemmas referenced from a body with an open goal and
recognizing trivially true match checks removed much unnecessary work.
Even so, search with replay cost about 3.2 times the seed on both workloads.
Replay alone was cheaper on small programs and more expensive on the
self-hosting entries. The existing [proof cache](../../src/Surface/ProofCache.hs)
already avoids fresh search on successful hits.

## The five additional proofs

The 664 [kernel-level probes](../ObligationChecks.hs) exposed a specific
gap. For instance, after testing `i < s`, the program asks whether `s` itself
is nonzero. The seed knows the length inequality, but its final `holds`
test gives up on an unresolved symbolic atom. Each of the other four cases
also follows directly from a positive length, sometimes after addition.

[atom.sh](atom.sh) changes just that arm of `holds` in a temporary module.

```haskell
SAt a -> entails (lsub (lvar a) (lconst 1))
```

An atom's linear variable already represents its right-spine length.
Positive length is exactly nonzero. This control matched the prototype
on all the generated comparisons below. It also matched the original
seed's decisions and successful fuel sets on all 954 main-suite calls.
The five gains are kernel probes. We did not observe a corresponding
increase in accepted repository programs.

| Additional comparison | Inputs | Seed accepts | Prototype accepts |
| --- | ---: | ---: | ---: |
| Targeted derivations and false controls | 15 | 11 | 11 |
| Kernel obligations | 664 | 126 | 131 |
| Affine induction with coefficients 0, 1, 2 | 162 | 45 | 45 |
| Same family with coefficients 3, 7, 19 | 162 | 45 | 45 |
| Integer gaps | 357 | 119 | 119 |
| Operand refinement | 20 | 20 | 20 |
| Folded calls | 20 | 7 | 7 |

The targeted cases and exact arithmetic oracles come from
[Completeness.hs](../Completeness.hs). Both provers reject all invalid
affine and integer claims. Two [folded-call cases](../shape-inference/Fixtures.hs)
known to be safe remain open in both. The kernel comparison measures the
prover directly, excluding later fuel planning and lowering. These suites
guided development. The main-suite comparison was the broader test.

For each accepted case above the driver also executes the original IR on
144 input pairs. Separately, of 2,178 generated guarded assertions, 813
have checked certificates and passed all 81 small input pairs. Execution
refuted 1,356 and left nine inconclusive. Controls include missing proof
branches, omitted checks, forged bounds and summaries, misleading samples,
independent symbolic results and unused calls inside assumptions.
These tests can expose unsoundness but cannot prove its absence.

## Where the complexity went

* [Logic.hs](Logic.hs) has three formulas, linear inequalities over naturals,
  conjunctions and disjunctions. The proof either shows the current rows
  inconsistent or selects an existing disjunction and refutes every arm.
  [Certificate.hs](Certificate.hs) regenerates the obligations, verifies
  proposed lemmas and checks exact coverage. Together they occupy 75 lines.
* [Extract.hs](Extract.hs) takes 479 lines. It tracks tree identity, guarded
  projections, numeral and list facts, arithmetic, assumptions, arbitrary
  inputs, caller requirements, recursive groups and measures. It counts
  sequential calls together and uses only the selected arm at a branch.
  The optional sum proof supports the linear bound of section 11.3a.
  Individual strict decreases remain mandatory.
* [Search.hs](Search.hs) adds 88 lines. It spends up to 128 proof nodes per
  attempt. Two samples suggest an affine result length. The checker
  verifies the equation for arbitrary trees by induction on successful
  finite calls. Separate templates recognize lists of numerals and prove
  that a function produces them unconditionally or given a numeral or a
  list of numerals. The checker tests zero and an arbitrary pair, with
  only the function's own hypothesis available for recursive calls.
  An inferred zero argument is checked at every call, including recursive
  and discarded calls. Functions with declared contracts cannot use it.

That makes 642 lines against 1,110 in [Surface.Prove](../../src/Surface/Prove.hs).
Both rely on the existing 165-line linear solver and 126-line Boolean
shape analysis. The trusted part of the prototype includes the whole
translation and its semantics for built-ins. The small replay loop alone
is a poor estimate of the porting effort.

The prototype still lacks general caller-dependent retry, polynomial
identities and general induction under section 12.2. It does not implement
`proveInvariant` or production-quality failure reporting. The separate
termination and measure-dependency passes would still be required.
For self-hosting, the most useful result is the narrow atom improvement.
Revisit a larger proof IR if independent certificates become a requirement
or a future design can cover the missed proofs with a smaller trusted
translation and competitive verification cost.

## Reproduce

From the repository root with the usual GHC and Cabal environment, run

```sh
experiments/proof-ir/run.sh
experiments/proof-ir/run.sh --assess
experiments/proof-ir/run.sh --bench test/cases/ok_*.surface examples/*.surface
experiments/proof-ir/run.sh --bench self-host/*Main.surface
experiments/proof-ir/shadow.sh
```

The first command also accepts individual paths. `--bench` reports any
excluded programs and times the common successes. The shadow script
compiles `test/Main.hs` from source with a temporary wrapper around the
prover. It prints discrepancies even when the test executable passes.
Its scope is the main suite. Other Cabal test components are outside this comparison.

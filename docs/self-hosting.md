# A self-hosting plan for newlang

Write a compiler in ordinary `.surface` modules and run
the resulting Core with the existing host. Aim first for a compiler that
can check and rebuild its own source. Then make it a replacement for the
ordinary `newlang build` path, including the cost program. Keep the
Haskell compiler as the bootstrap seed and an independent reference.

The first implementation should answer two questions early. Can a total
step check and lower even a small language that is useful for writing a
compiler? Can the current toolchain build and run that step at compiler
scale? Test both as the compiler grows.

## What counts as success?

Freeze a source bundle `S` containing the compiler, its libraries and
the language definitions it needs. Fix the entry module, options and
work limits. Run each build in a fresh process with the store disabled.

| Stage | How to produce it |
| --- | --- |
| 0 | Build today's Haskell compiler from a recorded revision. |
| 1 | Compile the compiler sources with stage 0. |
| 2 | Run the stage 1 Core step on `S`. Save the compiler it emits. |
| 3 | Run the stage 2 Core step on the same `S`. Save its output independently. |

For the **first self-build**, stages 2 and 3 must have the same canonical step
ID. Both must also compile other programs correctly and reject bad ones.
Change a compiler diagnostic in `S`, rebuild with stage 2 and exercise
the changed diagnostic. This checks that the source actually drives the
build. Stage 1 may differ because the seed can lower the same program
differently.

For **build parity**, repeat with the full checked prelude and both emitted
artifacts. Compare the stage 2 and 3 step IDs, predictor IDs, model and
schema. [Core.Content](../src/Core/Content.hs) ignores printer names and
temporary node numbers. [Core.Report](../src/Core/Report.hs) carries the
metadata separately. A stable compiler can still miscompile programs, so
keep the independent tests below.

The host can read files, supply exact boundary sizes, run Core, validate
the output format and write files. All decisions about source meaning,
acceptance and emitted terms belong in newlang. Once testing a self-build,
disable any Haskell fallback for those decisions. Native code generation,
the arena, terminal UI, bindings, proof-directed plan search, certification
and cache reuse can stay separate. A future distribution could ship the
compiler Core and a runner to avoid building the Haskell seed on every
installation.

## Start with one complete path

The [single-file lexer](../self-host/README.md) now covers the input and
tokenization part of this path. Run `cabal test lexer-test` to compare
its compiled Core with the seed. The next step is to parse the swap
directly from the located tokens.

1. **Make a reference harness.** Pass a versioned request as one raw input
   to a stateless `step`. Include an entry name, named source texts,
   library origins, options and work limits. Start with one file.
   Decode every raw tree, ignore the old state and return zero state.
   Distinguish success, invalid request, source diagnostic, unsupported
   feature and exhausted work limit. An arena refusal is a host failure.
   Record the pass, source location where available and reason.
2. **Compile a swap.** Read actual source text, tokenize it with positions,
   parse a step with a boundary pattern, resolve names, check types and
   emit projections and pairs. Allow arbitrary binder names and nested
   pairs. Reject unbound names, duplicate binders and non-pair results.
   Test variants that project the sizes as well as the data. Use the
   Haskell runner to execute the output.
3. **Compile the [counter](../examples/counter.surface).** Add comments,
   application and the real `rawAdd` definition. Then add a first-order
   helper, a branch and one structurally recursive list traversal.
   Check malformed inputs, empty lists and a deliberately non-decreasing
   call. This reaches both the obligation checker and fuel generation.
4. **Translate one predictor early.** For swap, implement the
   `digits` standard report for the Core forms used. Require an explicit
   unsupported result on other forms. Compare against the Haskell
   translation of the *emitted* step. Extend to the counter and traversal
   as the translation grows. Keep this experiment independent of the
   first step-only self-build.

Here is a reference fixture verified with the current compiler.

```sh
out=$(mktemp -d)
printf 'step (_, (s, i)) = (i, s)\n' > "$out/Swap.surface"
newlang build "$out/Swap.surface" --model digits -o "$out"
cat "$out/Swap.core"                                    # step = <snd ; snd, snd ; fst>
printf '2\n3\n' | newlang stream "$out/Swap.core"       # 0 then 2
newlang eval "$out/Swap.cost.core" '((2,3),(2,3))'      # (5, 12)
```

Return Core as a table of the seven node forms with references to earlier
rows and an explicit root. Check tags, arities and references before
running it. A temporary host adapter can use [Core.Text](../src/Core/Text.hs)
to print it. For build parity, emit the public files in newlang and
round-trip them through the existing readers. Preserve shared subterms
throughout. Even swap's `digits` predictor has 10,692 tree nodes and
only 844 distinct nodes.

## Get the compiler inside its own language

The main dependency is the [implicit prelude](../src/Surface/Typed.hs).
Every ordinary module gets a checked [Prelude.surface](../lib/Prelude.surface).
It already uses interfaces, implementation builders and laws. Even a
compiler written entirely with simple equations inherits this dependency.

For the first self-build, define a documented subset of today's language.
Use the existing [primitive environment](../src/Surface/Typed/Environment.hs)
and a small, explicit support module written in that subset. Have stage 0
check these sources as ordinary newlang too. Check that every name used
by the compiler resolves to the same primitive or explicit definition in
both builds. Avoid implicit prelude helpers and name collisions. If this
proves difficult, add a way to select the same small prelude in the seed.
Keep this mode isolated from ordinary builds. Never import a Haskell
snapshot of inferred types or mark unchecked prelude laws as proved.

Grow the subset by compiling the compiler's own modules with each working
pass. Keep a list of the first unsupported constructs, with small examples.
The order below follows the [existing pipeline](../src/Surface/Compile.hs).

| Milestone | Work and evidence needed to advance |
| --- | --- |
| Read the sources | Implement layout, patterns, data declarations and imports. Compare tokens and positions with [Surface.Lexer](../src/Surface/Lexer.hs). Resolve siblings before bundled modules and reject cycles and ambiguous names. Run on the compiler's own sources including malformed edits. |
| Check and specialize | Start with first-order functions, products, lists, regular data, exhaustive matches and explicit signatures. Add polymorphism and static callbacks as needed. Compare inferred interfaces and [first-order IR](../src/Surface/IR.hs) after renumbering local names. Reject occurs-check failures and escaping functions. |
| Prove and lower | Start with structural descent and explicit work counters. Check obligations and termination, including proof-only calls, before erasure. Lower recursive groups to bounded loops with continuation data when needed. Compare against [Surface.Interp](../src/Surface/Interp.hs) and exercise the first self-build as soon as all compiler modules pass. |
| Check the real prelude | Add remaining inference, contracts, measures, arithmetic, structural operations, interfaces and law checking. Check the prelude from source against primitives. Break a law in an unused implementation and require rejection. Remove the reduced prelude from the ordinary path. |
| Produce both files | Finish simplification and cost translation for the selected step. Cover reference and digits, standard and allocation, derived control forms and intrinsic matching. Repeat the bootstrap and run the compatibility tests. |

A new construct enters the compiler's own source only once the previous
compiler can handle it, or via an explicit rebuild from stage 0. Keep the
last working compiler and the matching sources for each such transition.

## Design questions to settle with experiments

### Can the checker express the compiler's data?

Start with direct trees for binary expressions. For variable-arity
children, the checker rejects `Call (List Expr)` but accepts `Call Args`
with `data Args = Args (List Expr)`. The wrapper erases during compilation.
Alternatively, write `data ExprNode r = Var Nat | Call (List r)` and form
`Fix ExprNode`. The [expression example](../examples/surface/Expressions.surface)
uses the checked fold in [Recursion](../lib/Recursion.surface).

The [scoped traversal study](../experiments/scoped-traversal/README.md)
matched the Haskell compiler's free-name sets on parsed and linked
definitions. Use `Fix Expr` and `Fix Pattern` for the bootstrap parser's
output, with definitions and clauses parameterized by the expression type.
A visitor can then choose a different environment for each child at no
extra Core cost over direct recursion. Share interned names across the
module when building the dependency graph. For a single pass on serialized
input, walking the encoding directly was cheaper than decoding a typed tree.
For a typed view over that input, [pass the visitor into the reader](../experiments/child-origins/README.md)
and decode local definitions and case alternatives when visiting each
element. This preserves the child paths needed for structural descent.
The compiler can also [specialize an immediate match](../experiments/match-specialization/README.md)
inside the reader's branches. It retries only for recursive groups that
lack a bound. This gave the same measured visitor costs on the samples.
The resulting lists still need to be children of the input for this
structural argument to work.

The compiler now [propagates structural descent choices through incoming
calls](../proofs/termination-and-fuel.md), so both decoder variants that
exceeded the previous search limit compile.

A [compiler experiment](../experiments/fix-foundation/README.md) also
translated a scoped traversal over three mutually recursive sorts into
nested fixed points. Keep the public names for those sorts. Measure
peak space as well as time when comparing representations. Reserve node
IDs for data that benefits from sharing.

The [recursive data proposal](recursive-data.md) describes the available
`Recursive` and `Corecursive` interfaces. Use `LayerIso` when a pass
relies on both round trips. A fold needs only the reader.
The [nested field study](nested-recursive-fields.md) covers
the current wrapper technique and the deferred changes to field rules.

For a named tree with direct children, a [generated base functor](../examples/surface/TreeFolds.surface)
lets the same fold operate on either the named tree or an explicit
`Fix`. Project a single layer at a time. Converting a whole tree to
`Fix` first more than doubled peak space in the binary summation example.

### Can every pass finish safely?

[Spec §§3.7, 8 and 11](../spec.txt) allow a bounded compiler step.
Core expresses primitive recursive functions on naturals. A universal
evaluator for arbitrary Core terms would exceed that class. Compiling
syntax to code avoids that requirement. Bound any evaluation during
specialization or proof search. Represent pending parser actions,
substitutions and proof goals as data. Use structural recursion where
possible and explicit fuel for searches. Test chains of substitutions,
cyclic constraints, growing closures and proof exhaustion. A failed or
unfinished check must produce no executable.

Follow [the proof order](../src/Surface/ProofCache.hs) for dependencies,
obligations and termination. Preserve signed coefficients and integer
rounding when porting [linear feasibility](../src/Surface/Linear.hs).
Compare with [bounded exhaustive tests](../test/linear/LinearChecks.hs).
Keep compiler search limits separate from the fuel justified for loops
in the generated program. If a single request becomes impractical, test
bounded resumable passes with validated state and an overall host limit.

### Will a compiler-sized build fit?

The [specializer](../src/Surface/Elab.hs) unfolds non-recursive helpers.
Try `p0 x = rawAdd x x`, `p1 x = p0 (p0 x)` and so on, with
`step (_, (s,i)) = (s, p1 i)` calling the last helper. At revision
`2725911`, going from `p4` to `p8` grew the step from 867 to 13,827
tree nodes. The `digits` predictor grew from 1,110 to 3,510 distinct
nodes, but traversing it as a tree visits over 3 million nodes.

Track source size, specialized statements, expanded and distinct Core
nodes, artifact bytes, build time and peak memory per stage. Measure
execution separately. Double the depth of helper chains and the number
of names in scope. Compare simple association lists against indexed
trees for symbol lookup and interning. If repeated unfolding dominates,
investigate sharing before increasing limits.

This small scan validates each code point and counts it. Run from the
repository root with `newlang` and `jq` on the path.

```sh
out=$(mktemp -d)
cat > "$out/Scan.surface" <<'SURFACE'
scan n [] = Just n
scan n (x:xs) = case decodeNat x of
  Nothing -> Nothing
  Just c -> if isChar c then scan (n + 1) xs else Nothing

step (_, (_,i)) = (0, scan 0 (rawList i))
SURFACE
newlang build "$out/Scan.surface" --model digits -o "$out"
for file in examples/counter.surface examples/tictactoe.surface lib/Prelude.surface
do
  jq -Rsc 'explode' "$file"
done > "$out/records"
newlang stream "$out/Scan.core" < "$out/records" || echo "Check for InstructionLimit above"
newlang stream "$out/Scan.core" --instructions 20000000 < "$out/records"
```

At revision `2725911`, the default arena accepted the counter and refused
the other two records with `InstructionLimit`. With 20 million instructions
per record it returned counts of 107, 5,159 and 15,928. This measures only
decoding and counting. The [single-file lexer](../self-host/README.md)
uses the host's exact pair count to validate all numeral spines together
and indexes the seed's Unicode classes. It handles counter and tic-tac-toe
within the default limit and Prelude at seven million instructions. The
[bundle experiment](../experiments/lexer-design/README.md#extending-validation-to-a-bundle)
checks how each additional field contributes to the count. Keep explicit
limits and record refusals when adding the parser and whole compiler
before choosing between larger sessions and incremental input.

## Regression policy

* Run [positive and negative cases](../test/cases), [typed CLI tests](../test/cli/Typed.hs),
  examples and the compiler sources through both compilers. Track unsupported
  cases separately. A negative test passes only if it reaches the intended
  check. Minimize every disagreement before deciding which compiler to fix.
* Compare output **and next state** over streams, resumed states and
  malformed trees with exact sizes. For costs, run the existing
  [measurement checks](../test/Main.hs) against the emitted step under
  its own model. Different valid lowerings can have different costs.
* For each blocker, save a failing example, the rule or resource involved,
  a workaround and its measured cost. Try a library or compiler fix first.
  If the language must change, update the specification, proof arguments
  affected, seed compiler and positive and negative tests together.
  Rebuild from the seed and repeat the last passing milestone.

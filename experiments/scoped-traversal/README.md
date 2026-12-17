# Free names on compiler syntax

[Self-hosting plan](../../docs/self-hosting.md) · [Recursive data](../../docs/recursive-data.md)

**Use a scoped visitor over a typed tree when the parser already produces
one.** The generic visitor compiled to exactly the same Core as direct
recursion. For a single pass over serialized syntax, reading the wire
tree directly was cheaper on every measured input. The choice of input
representation mattered much more than the recursion combinator.

## What ran

[Study.hs](Study.hs) uses [the real parser](../../src/Surface/Parser.hs)
and takes the definitions from `modDefs (typedBody parsed)`. It also
takes the linked modules and prelude of [TreeFolds](../../examples/surface/TreeFolds.surface)
from `loadProgram`. The adapter interns each spelling as a small positive
integer within one definition. It preserves the structure of all nine
[expression forms](../../src/Surface/Syntax.hs), all five pattern forms,
clauses, local definitions, header expressions and signatures. It drops
positions, literal values and pattern constructor labels. It sends
the present header expressions in declaration order. Their roles do
not affect this pass. The adapter makes no binding decisions.

The input to each visitor is `(mode, definition)` inside the usual step
envelope with state and node counts. The driver sends 0 for source
dependencies and 1 for executable predicates. A single pass returns the
unchanged state and a list of free name IDs.

[Syntax.surface](Syntax.surface) uses `Fix Pattern` and `Fix Expr`.
A definition, clause or header takes the expression type as a parameter.
Thus the let layer stores `List (Def r)`, and a clause holds a child of
type `r`. No extra primitive or change to recursive field rules was needed.

[Scope.surface](Scope.surface) computes free names. The visitor chooses
the environment **before** visiting a child. For example, it extends
the environment with all names of a simultaneous let before entering
any right-hand side or the body.

```haskell
visit predicates rec env (ELet ds body) =
  let scope = foldr addDef env ds
  in append (collect (visitDef predicates rec scope) ds) (rec scope body)
```

A clause, lambda, case alternative or contract binds its own patterns.
A case scrutinee is outside the alternative scopes. A top-level
definition's own name stays free when used recursively, so dependency
analysis sees the self edge. The final list has no duplicates.
[Cases.surface](Cases.surface) deliberately contains open terms for
the parser, including shadowing, sibling scopes and mutually recursive
locals. Only the parser and the free-name pass consume this fixture.

The two modes match [Surface.Resolve](../../src/Surface/Resolve.hs).

* `fvTypedDef` ignores signatures and the type side of annotations.
  For example, `typed :: typed -> typed` contributes no self edge.
* `fvDef` visits those fields because they can hold executable predicates
  after linking. Both modes visit requires, ensures and decreasing clauses.

At revision `4797b15` with this study added, the three visitors matched
both Haskell functions on **476 parsed definitions in 66 files**. The
modes differed on 54 definitions. They also matched `fvDef` on **419
linked definitions**, including generated code. Each comparison checks
the exact set, absence of duplicates, unchanged nonzero state and
agreement between the IR interpreter and Core. The corpus includes the
visitors themselves. Separate interface and implementation declarations
outside the parser's definition list are not counted as source definitions.

This tests a dependency pass. The Haskell parser and linker still supply
input. It does not implement module lookup, duplicate-binder diagnostics,
source positions, or a general wire validator. A definition uses its own
name table, so a later module-wide graph must share a table or translate
its IDs back to spellings.

## Cost and code size

[Fixed](Fixed.surface) uses the following library-shaped helper.
[Direct](Direct.surface) matches `PackFix` explicitly and passes its
own recursive call into the same visitor. The experiment asserts exact
Core equality, including the decoder. Both steps contained 161,829 Core
tree nodes. The generic traversal requires no map or stored callback.

```haskell
walkWith :: ((e -> Fix f -> a) -> e -> f (Fix f) -> a) -> e -> Fix f -> a
walkWith visitNode env t = visitNode (walkWith visitNode) env (project t)
```

[RawWalk](RawWalk.surface) implements the scope rules again directly on
tags and raw fields in 53,615 Core nodes. [Decode](Decode.surface) returns
the typed tree alone in 63,223 nodes. [FixedBoth](FixedBoth.surface)
decodes once and runs both modes. [RawBoth](RawBoth.surface) walks the
wire twice. The latter two programs run the two interpretations on
identical syntax to test reuse. Actual linking can change the syntax.

Digits model, **time / peak space**. Each row is one parsed definition
with the same wire input and initial state `(2,1)`. The single pass is
`fvTypedDef`. Costs include the whole step. Separate runs cannot be
subtracted to obtain an exact traversal-only cost.

| Input | Decode only | Typed | Raw | Typed, both | Raw, both |
| --- | ---: | ---: | ---: | ---: | ---: |
| Recursion.cata | 24,156 / 361 | 43,802 / 508 | 11,750 / 297 | 88,673 / 637 | 39,813 / 311 |
| Cases.shadow | 15,858 / 272 | 25,985 / 329 | 10,368 / 205 | 33,609 / 329 | 21,045 / 211 |
| Cases.branch | 37,137 / 358 | 54,656 / 418 | 22,400 / 276 | 67,637 / 418 | 45,121 / 282 |
| Cases.group | 52,312 / 449 | 92,430 / 542 | 38,405 / 329 | 126,056 / 542 | 77,431 / 336 |
| Fixed.step | 59,078 / 549 | 127,394 / 732 | 53,510 / 402 | 186,082 / 773 | 107,663 / 443 |
| Scope.visit | 250,545 / 2,198 | 516,909 / 2,909 | 199,372 / 1,424 | 771,076 / 3,121 | 448,380 / 1,527 |

The raw visitor can skip entire type subtrees in source mode. The typed
decoder constructs them first. Reusing the tree for a second pass reduced
the ratio of typed to raw time on all six samples, from 2.4–3.7× for
one pass to 1.5–2.2× for two passes. A bootstrap parser
that constructs typed syntax directly can avoid this wire conversion.
The sample uses lists for environments and deduplication. Lookup is
linear in scope depth and deduplication can take quadratic time.

The driver separately rechecks each specialized entry on its existing IR
without a cache. One GHC 9.12.4 development build with `-O1` took about
12 ms of CPU for each typed visitor and 7 ms for RawWalk. These timings
exclude front-end checks, specialization and lowering. Treat them as
local observations. This study makes no change to the
[separate proof-search issue](../fixed-points/proof-search.md).

## Structural descent

1. **Resolved — the search limit hid valid descent.** At `4797b15`,
   changing only `name x = readNat 0 x` to `name = readNat 0` in Syntax
   caused a rejection. In a trace of [Lower.classify](../../src/Surface/Lower.hs),
   the decoder group had six specializations with five parameters each.
   The strict self calls force zero-based positions `[4,0,4,4,4,4]`.
   This was candidate 13,125 of 15,625 in enumeration order. The checker
   stopped at 4,096. Replacing the local `collect` with prelude `concatMap`
   also triggered this limit. Neither spelling is inherently unsafe.

   The compiler now tries at most five choices for this group. Once a
   callee's decreasing parameter is known, the origin of that argument
   determines the caller's parameter. [Following incoming calls](../../proofs/termination-and-fuel.md)
   determines all six positions or exposes a conflict. This also works
   [without any self calls](../../test/cases/ok_mutual_positions.surface).
   Both spelling variants pass the same differential tests.

2. **The checker loses child origins after rebuilding a layer.**
   [Fused](Fused.surface) uses the typed visitor with `readNode id` to
   decode one layer on demand. In the specialized recursive calls the
   child origin is missing. The checker still rejects this program.
   The raw visitor succeeds by keeping calls on projections of the input.
   The [child origin study](../child-origins/README.md) recovered all
   13 direct recursive calls in an experimental compiler. The two calls
   on rebuilt lists still lack input paths. Passing the visitor into the
   reader and leaving these lists on the wire works in the stock compiler.

## Reproduce

Run from the repository root with GHC and the project's dependencies
available. Build outputs and source variants go to a temporary directory.

```sh
sh experiments/scoped-traversal/run.sh
```

The driver checks both spelling variants and expects the fused attempt
to fail structural descent. Counts vary as files are added under `lib`,
`examples/surface` and this directory.

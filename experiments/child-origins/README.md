# Following children through a constructed layer

[Scoped traversal study](../scoped-traversal/README.md) · [Termination and fuel](../../proofs/termination-and-fuel.md)

**A constructor match can recover the input path of a field.** It cannot
supply that path for a list built by a separate recursive call. For
one pass over serialized syntax, the current compiler can already check
a reader that passes its view to the visitor and postpones decoding
list elements. The bootstrap parser can still construct typed syntax
directly for later passes.

## Where an origin disappears

In the historical elaborator at `a27a7b3`, a parameter starts with an empty
path. A successful pair match extends the path by a left or right edge.
A known `VPair` retains its fields through construction and matching.
The break occurs at `branchIf`. Each arm returns an atom from `inBlock`,
and the joined result has no origin, even for two identical atoms.
Later matches can no longer see which payload goes with which tag.

[Origins.hs](Origins.hs) is an experimental analysis of specialized IR.
It leaves instructions alone and fills gaps in call origins.

1. Track each constructed pair by its two fields. A pair itself gets no
   origin. Retain a set of alternative results at each conditional.
2. Remember projections back to the joined value. Only follow a projection
   if a dominating nonzero test established that its parent is a pair.
   Testing the projected constructor tag filters the alternatives for the
   whole value. An unknown tag always remains possible.
3. Recover a parameter and path only when every remaining alternative
   supplies the same one. A primitive or call result is opaque. If an
   intermediate set exceeds 32 alternatives, forget the whole set.
   This experimental limit bounds the width of a set. Total work can
   still grow with the number of joins and path lengths.
4. Leave strict descent, overlap and fuel selection to the existing
   [classifier](../../src/Surface/Termination.hs). Two fields carrying the same
   input child must count as two visits to that child.

| Fixture | Stock | Recovery | Reason |
| --- | --- | --- | --- |
| [Known](Known.surface) | Pass | Pass | Construction and immediate match |
| [Agree](Agree.surface) | Reject | Pass | Both arms return the same child |
| [Tagged](Tagged.surface) | Reject | Pass | A tag distinguishes left and right origins |
| [Duplicate](Duplicate.surface) | Reject | Pass | The same child occurs twice, requiring exponential fuel |
| [Mixed](Mixed.surface) | Reject | Reject | One arm returns the parent |
| [Parent](Parent.surface) | Reject | Reject | The reconstructed value equals the parent |
| [Unchecked](Unchecked.surface) | Reject | Reject | The second projection of zero is zero |
| [Ambiguous](Ambiguous.surface) | Reject | Reject | One tag can carry either child at a single call site |

The last example terminates. The [current compiler](../../docs/compiler.md#choosing-among-children)
can keep both paths and combine their masks by pointwise maximum for
one call. Picking either path arbitrarily could hide two calls on the
same subtree. The experiment preserves the original single-path rule.

## What blocked the original visitor

[Check.hs](Check.hs) inspects calls from [Fused.walkWith](../scoped-traversal/Fused.surface)
inside its recursive group. The counts below are call sites in the
specialized body. The driver checks both the recorded paths and the
expected rejection of the whole group.

| Compiler and source | Direct recursive sites with strict origins | Calls on lists with origins |
| --- | ---: | ---: |
| Stock, either constructor order | 0 / 13 | 0 / 2 |
| Recovery, original order | 0 / 13 | 0 / 2 |
| Recovery, `ENat` first | 13 / 13 | 0 / 2 |
| Recovery plus constant captures, original order | 13 / 13 | 0 / 2 |

**A constant becomes an unknown parameter.** The nullary `ENat` in
[Syntax](../scoped-traversal/Syntax.surface) is a closed pair. The
specializer keeps captured numerals in its key but passes this pair as
a runtime parameter. Its tag can then appear to match every branch.
Putting `ENat` first makes its encoding a numeral. The harness changes
the declaration only in a temporary copy. Alternatively, [capture.patch](capture.patch)
includes closed pairs up to depth four in the specialization key and
rebuilds them without caller-local names. This isolates the effect
without requiring a particular constructor order. This probe can change
code size and sharing and needs a separate review before production use.

**Two lists are genuinely new.** The let reader uses `map (readDef id)`
and the case reader uses `collect (alt id)`. The resulting lists need
not be subtrees of the input. Claiming their input paths would invalidate
the premise of the structural fuel proof. A reader's round-trip laws
alone cannot justify this step.

## A working reader on the current compiler

[Wire.surface](Wire.surface) exposes all nine expression forms. It leaves
the two lists of local definitions and case alternatives in their original
representation, opening elements as the visitor reaches them. This reuses
[RawWalk](../scoped-traversal/RawWalk.surface) for those fields and the
top-level definition. Both versions use the same reader and visitor.

```haskell
-- Delayed returns the view across a branch join. Requires recovery.
walkWith visitNode env t = visitNode (walkWith visitNode) env (withView id t)

-- Consumer applies the visitor inside the selected branch. Works today.
walkWith visitNode env t = withView (visitNode (walkWith visitNode) env) t
```

[Consumer](Consumer.surface) and [Delayed](Delayed.surface) each matched
both Haskell free-name modes on 476 parsed definitions and the linked
mode on 419 definitions. The driver also checks uniqueness, state
preservation and IR/Core agreement. Consumer generated 76,851 Core
nodes and Delayed generated 92,584 with recovery alone.

Digits time / peak space, one source-mode pass on the same wire inputs.
RawWalk values come from the [earlier study](../scoped-traversal/README.md).

| Input | RawWalk | Consumer, stock | Delayed, recovery | Delayed, recovery and captures |
| --- | ---: | ---: | ---: | ---: |
| Recursion.cata | 11,750 / 297 | 12,864 / 318 | 20,147 / 326 | 18,495 / 305 |
| Cases.group | 38,405 / 329 | 42,066 / 354 | 53,469 / 363 | 49,559 / 338 |
| Scope.visit | 199,372 / 1,424 | 213,091 / 1,477 | 329,308 / 1,487 | 306,590 / 1,425 |

With constant captures, Delayed passed the same corpus with 76,932 Core
nodes. Consumer used less modeled time on each sample. Delayed with
constant captures used slightly less peak space.

The current compiler accepts both Consumer and Delayed. The
[match specialization study](../match-specialization/README.md) shows
how moving a direct match into the producer branches also handles
Ambiguous. Delayed matched Consumer's measured costs. The stock column
above records the behavior before this change.

## Reproduce

From the repository root with GHC, the project dependencies and GNU
patch available, run `sh experiments/child-origins/run.sh`. The script
copies sibling modules, builds three versions of the driver in a temporary
directory and uses no persistent compiler store. It reads Elab from Git
revision `a27a7b3` to isolate this experiment from later match specialization.

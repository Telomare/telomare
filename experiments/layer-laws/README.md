# Which laws should a recursive view guarantee?

[Associated layers](../associated-layers/README.md) · [Recursive data proposal](../../docs/recursive-data.md)

**Generate the usual reader and builder. Keep both interfaces open to
user implementations. Require a checked pair before relying on a
round trip.** A private tree can offer a fold without giving clients
a general constructor. A custom traversal can change what a fold sees
without promising a way to undo it.

This is a compiler experiment, run entirely in a temporary directory.
The [interface definitions](Views.surface) separate four guarantees.

| Evidence | What the caller gets |
| --- | --- |
| `Recursive t` | An observation `t -> Layer t t` and a verified `Functor (Layer t)`. |
| `Corecursive t` | A builder `Layer t t -> t`. |
| `LayerIso t` | Both directions in one implementation, checked as mutual inverses. |
| `Canonical t` | Both directions also preserve the original constructor layout and every field position. |

Only the first two need be everyday APIs. `LayerIso` is useful when
writing a generic function that relies on both directions. The stronger
canonical guarantee could stay internal to the compiler. The prototype
puts it in an interface to test it independently.

## What should the owner publish?

The [generator](Generated.hs) derives one checked implementation from the
owner's layer, then exposes its parents as ordinary static operations.

```haskell
implementation Tree.canonical :: Canonical (Tree a) where
  observe = Tree.project
  build = Tree.embed
  layerOps = Tree.Layer.functor

Tree.recursive :: Recursive (Tree a)
Tree.recursive = Tree.canonical

Tree.corecursive :: Corecursive (Tree a)
Tree.corecursive = Tree.canonical
```

The [read-only module](Sealed.input) exports `Tree.recursive`. Its
[client](SealedClient.surface) can write `cata Tree.recursive add`.
Neither `build` nor `roundTrip` accepts the reader. The
[builder module](Builder.input) exports `Tree.corecursive` instead.
Its [client](BuilderClient.surface) can build a tree and pass it to
the owner's total function, but cannot recover `observe` from the
builder. Both modules keep the original constructors and
`structure Tree` private. Publishing the structure would also make
`layer` and `roll` available.

The experiment allows [handwritten conversions](Handwritten.surface)
that pass the same checks as the generated ones. It also accepts a
[reader that summarizes a whole tree as one leaf](Pruned.surface) and
a [builder that always returns 42 in a leaf](Custom.surface) at their
respective one-way types. The builder fails the stronger inverse check.

## Why the identity of the pair matters

For the *same* implementation `p`, the verifier checks both equations.

```haskell
build p (observe p tree) = tree
observe p (build p node) = node
```

A [mirrored view](Trees.input) exchanges the left and right children
in each direction. Both equations hold. It fails the canonical check,
which compares each operation independently with the original layout.

On `Node (Leaf 7) (Leaf 1)`, [using the mirror twice](Matched.surface)
returns 7 as the leftmost label. [Combining the mirror reader with
the ordinary builder](Mixed.surface) returns 1. Both pairs are valid
individually. Even a shared carrier and two inverse certificates do
not justify canceling operations from different implementations.
A rewrite would need the identity of the same checked pair, including
its implementation arguments, or a separate compatibility proof.

[Half](Half.input) demonstrates why the two equations need independent
checks. The reader always adds a `Next` and the builder removes it.
Reading and then building returns the original stack. Building from
the empty layer and reading again produces a `Next` layer.

## Even a perfect round trip can loop

[Loops](Loops.input) exchanges exactly two trees, `End` and
`Join End End`. It leaves all other trees unchanged. Applying this
exchange twice is the identity. The verifier establishes both laws by
splitting on the root and its immediate children.

Yet `observe flipped End` returns `Bit.Layer.Join End End`. Folding
either child calls the fold on `End` again. The [round trip](Inverse.surface)
passes and the [fold](LoopsClient.surface) fails termination checking.
This counterexample rules out using inverse laws alone as a structural
recursion principle.

The current checker is conservative. It also rejects the
[mirrored fold](MirrorFold.surface), whose two arguments really are
smaller. The reader has reconstructed the layer before passing it to
the map. For this case, [moving the swap into the algebra](MirrorAlgebra.surface)
lets the ordinary reader expose both children to the termination checker.
The fold then selects the rightmost label. This works because swapping
the two children commutes with applying the same function to each.

## How the check works

The [temporary hook](verify.patch) checks implementations at the
provider, including descendants of the two experimental interfaces.
[LayerLaws.hs](LayerLaws.hs) uses the compiler's existing
[symbolic evaluator](../../src/Surface/Typed/Symbolic.hs) on resolved
method bodies. It first tries an arbitrary opaque value. When a
visible description is needed, it tries each root constructor with a
distinct unknown in every field. If a pattern needs to inspect a child,
it splits all immediate recursive fields by constructor once more.
Deeper subtrees and payloads remain arbitrary. Every case must succeed.
The check allows 64 cases per split and 4,096 evaluation ticks per case.
Unsupported expressions or exhausted budgets cannot establish a law.

The paired check compares the composition with the original symbolic
input. The canonical check also compares each direction with its input
in the common erased representation. This uses the earlier layer
experiment's validation of constructor order and recursive positions.
For [generic Fix](Fixed.surface) both conversions preserve an opaque
value directly.

The prototype recognizes the specific interfaces in `Views` by
resolved name. A production design needs first-class law declarations
or compiler-owned evidence, validation of interface identities and
signatures, and proof cache versioning. It must also track which exact
pair supplied a method after projection. This experiment adds no
optimizer rewrite. Extensional equality alone says nothing about
evaluation cost, proof obligations or termination.

## Reproduce

From the repository root with GHC, Git, `tar` and `patch`, run

```sh
sh experiments/layer-laws/run.sh
```

[LawStudy.hs](LawStudy.hs) compares the compiler at `df15c06` with the
associated-layer prototype before and after the provider check. All
73 existing cases retained their Core IDs or rejection diagnostics.
All 11 positive examples retained their step IDs between experimental
builds and matched independent expected answers under IR and Core on
five inputs and two initial states. The fixed-point and read-only folds
also matched the original [named fold](../base-functors/Named.surface).

Four claims passed ordinary type checking and failed the new check.
They were a constant builder, a mismatched pair, the one-sided stack
inverse and the mirror claiming canonical layout. The runner separately
checks the two termination failures and five access failures.

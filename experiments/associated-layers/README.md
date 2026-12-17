# Layer t and qualified constructors

[Recursive data proposal](../../docs/recursive-data.md) · [Generating base functors](../base-functors/README.md) · [Primitive Fix](../fix-foundation/README.md)

**Use `Layer t` in signatures and qualify the constructors by their
owner.** A reader can tell which type defines `Tree.Layer.Node` even
when the original `Node` is private. A generic fold can mention the
layer without knowing the name of the recursive type.

This study runs on a temporary compiler. Here is the proposed client API
for `data Tree a = Leaf a | Node (Tree a) (Tree a)`.

```haskell
add :: Layer (Tree Nat) Nat -> Nat
add (Tree.Layer.Leaf n) = n
add (Tree.Layer.Node l r) = l + r

total :: Tree Nat -> Nat
total = cata Tree.recursive add
```

The first `Nat` is the payload of a leaf. The second is the answer
substituted for each immediate child. [Bundled](Bundled.surface) infers
both. Its [provider](Reader.input) keeps the tree constructors, raw
structure description and embedding private.

## One type operation, two reductions

| Expression | Meaning |
| --- | --- |
| `Layer (Tree a)` | The generated unary constructor `Tree.Layer a` |
| `Layer (Tree a) r` | One node with a payload of type `a` or two children of type `r` |
| `Layer (Fix f)` | The original unary constructor `f` |
| `Layer (Fix (Layer t))` | `Layer t`, even when `t` is abstract |

The prototype uses the [existing generator](../base-functors/Generate.hs)
with qualified names. Compare [the input](Trees.input) with
[the generated module](Trees.surface). The unrelated names `TreeF`,
`LeafF` and `NodeF` remain available. The compiler checks that the
associated declaration belongs to the same owner and preserves the
parameter kinds, constructor order and field positions. It builds the
association table from visible domains for each module. The two sides of
a hidden association cannot be reconnected by defining a lookalike in a
client module.

The carrier is the complete recursive type. **A layer does not determine
its carrier.** Both `Tree Nat` and `Fix (Layer (Tree Nat))` have the
same layer. The type checker rejects a direct cast between them. It
must also avoid inferring `t = u` from `Layer t = Layer u`.

## What inference has to do

The first [patch](layers.patch) is enough for [this function](Folds.surface).

```haskell
fold :: Functor (Layer t) -> (t -> Layer t t) -> (Layer t a -> a) -> t -> a
fold ops out alg = cataWith ops out alg
```

In `fold Tree.Layer.functor Tree.project add`, the first argument tells
us the layer. The second identifies the carrier. In the corresponding
[fixed-point call](Explicit.surface), the second argument is `project`
on `Fix`. The checker defers the first equality until it has seen more
arguments, then reduces the layer at the known carrier. A [local let
in the second argument](Nested.surface) has its own pending equalities.

The experiment rejects `mystery = fold Tree.Layer.functor` because the
carrier remains unknown. It also rejects equating the layers of two
unrelated abstract types. It can check a [generic signature](Reduction.surface)
when the carrier is independently anchored by an argument. It has no
facility to export an unresolved equality as a constraint. This is a
conservative inference policy. The simpler [two-parameter scheme](../base-functors/Schemes.surface)
remains useful when the caller wants to choose an arbitrary decomposition.

## What should an interface promise?

The [second patch](access.patch) permits the two directions of access
in ordinary interfaces that declare no equations or parents. It also
allows polymorphic implementations for these operations.

```haskell
interface Recursive t where
  observe :: t -> Layer t t

interface Corecursive t where
  build :: Layer t t -> t
```

[Access](Access.surface) passes `Functor (Layer t)` separately.
[ReadOnly](ReadOnly.input) exports a reader and no writer. Its
[client](Read.surface) can fold a tree. Passing the reader to `build`,
opening `structure Tree`, naming `Tree.embed` or matching the original
`Leaf` fails.

The [third patch](bundle.patch) lets a method supply static evidence
about the layer. [Bundle](Bundle.surface) gives a shorter call site.

```haskell
interface Recursive t where
  observe :: t -> Layer t t
  layerOps :: Functor (Layer t)

cata :: Recursive t -> (Layer t a -> a) -> t -> a
cata reader = cataWith (layerOps reader) (observe reader)
```

The owner provides the verified map from the generated layer.
Publishing this reader also makes the map available through
`layerOps Tree.recursive`, even when the name `Tree.Layer.functor` is
private. [BundledFix](BundledFix.surface) uses that map to construct a
reader for `Fix`. An implementation supplying the list map for a tree
fails. Storing a `Functor` in a data field still fails.

**Recommendation.** Offer the bundled form for folds. Keep direct
projection and embedding available separately. `Layer (Fix f) = f`
makes sense even when the caller has no verified map for `f`.
A visitor that chooses children directly can still be useful there.

### Why the inverse law needs separate evidence

[Liar](Liar.surface) implements `build _ = Leaf 42`. It satisfies the
type and discards the entire layer. Observing `Leaf 7` then rebuilding
it yields `Leaf 42`. The existing functor laws say nothing about that
choice. Never simplify an arbitrary `build writer (observe reader t)`
to `t`. A safe optimization needs a known matching pair generated from
one declaration or a proof relating those specific implementations.
Likewise, a well-typed projection can return its input as a child. The
ordinary termination check rejects the resulting recursive fold.

The [follow-up experiment](../layer-laws/README.md) checks both inverse
laws for a single implementation and generates separately exportable
readers and builders. A reversible view that swaps two finite trees
passes both equations but makes the fold revisit its input.

## Reproduction and limits

Run from the repository root with GHC, Git, `tar` and `patch`.

```sh
sh experiments/associated-layers/run.sh
```

The [runner](run.sh) uses the compiler at `df15c06` as a baseline and
applies the earlier primitive and erasure patches followed by each of
the three patches above in a temporary directory. At `df15c06` each
stage preserved the step IDs or diagnostics for 73 existing cases.
[LayerStudy.hs](LayerStudy.hs) checks IR and Core against expected
answers on five inputs and two initial states. The six folds below
all share the original [baseline fold's](../base-functors/Named.surface)
1,363-node Core term.

| API | Named tree | Explicit fixed point |
| --- | --- | --- |
| Map and projection | [Named](Named.surface) | [Explicit](Explicit.surface) |
| Reader and map | [Views](Views.surface) | [ExplicitView](ExplicitView.surface) |
| Reader with map | [Bundled](Bundled.surface) | [BundledFix](BundledFix.surface) |

These patches are a feasibility test. Dotted names are tokens in the
existing namespaces. A production design needs proper qualification,
shadowing rules, diagnostics and cache versioning. The prototype lets
an existing domain named `Layer` take precedence over the type operation.
It supports the generator's directly recursive examples and an explicit
primitive `Fix`. General associated types, residual equality constraints,
recursive groups and proof rules for arbitrary reader/writer pairs are
outside the experiment. The production compiler and language remain
unchanged.

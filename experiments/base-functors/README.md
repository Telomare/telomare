# Sharing recursion schemes between named data and Fix

[Recursive data](../../docs/recursive-data.md) · [Library Fix](../fixed-points/README.md) · [Primitive Fix](../fix-foundation/README.md)

**Make `Fix` public and let the owner of a recursive declaration opt
into generating its base functor.** Keep the named type and its
constructor API. Use ordinary functions to connect the two styles of
programming. This works today with the library version of `Fix`.

The useful common interface for a fold is a function `t -> f t`. For
`Tree a` it opens one layer of a tree. For `Fix f` it is the ordinary
`project`. The algebra sees the same constructors either way.

```haskell
add (LeafF n) = n
add (NodeF l r) = l + r

named :: Tree Nat -> Nat
named = cataWith treeFOps projectTree add

explicit :: Fix (TreeF Nat) -> Nat
explicit = cataWith treeFOps project add
```

[Named](Named.surface) and [Explicit](Explicit.surface) build trees of
arbitrary depth from input lists. Both compile to the same Core term.
A client can choose either representation without a conversion pass.

## Generating a base functor

For `data Tree a = Leaf a | Node (Tree a) (Tree a)`, the
[generator](Generate.hs) appends the following declarations to the
owner's module. Here the child parameter is shortened to `r`.

```haskell
data TreeF a r = LeafF a | NodeF r r

projectTree :: Tree a -> TreeF a (Tree a)
projectTree x = roll (structure TreeF) (layer (structure Tree) x)

embedTree :: TreeF a (Tree a) -> Tree a
embedTree x = roll (structure Tree) (layer (structure TreeF) x)

implementation treeFOps :: Functor (TreeF a) where
  fmap h = deriveMap (structure TreeF) id h
```

The [original](Trees.input) and [generated module](Trees.surface) also
demonstrate two independent maps. `Functor Tree` changes every payload
in a complete tree. `Functor (TreeF a)` changes only the immediate
children, leaving the payload alone. [TwoMaps](TwoMaps.surface) uses
both. The generator uses the checker's field order to place the child
operation. For [Chain](Chains.input), the inferred order is `h id`
because the child parameter precedes the concrete `Nat` field.

The existing [description](../../src/Surface/Typed/Data.hs) already has
the constructors, parameter kinds and resolved field types. Substitute
a fresh child slot at direct self references. Check constructor order,
field types and equality of the two sum-of-products layouts before
instantiation. This last check explains why `layer` followed by `roll`
works in either direction. Both erase to identity. The existing
[mapping checker](../../src/Surface/Typed/Mapping.hs) proves the
functor laws for the generated implementation. It rejects a candidate
map that exchanges the children.

The layout check is specific to these generated definitions. A pair of
user-supplied functions with the same signatures need not be inverses.
[RoundTrip](RoundTrip.surface) exercises both directions. A standalone
`law inverse t = embedTree (projectTree t) === t` is outside the current
interface equation language. The prototype grants no new rewrite law.

## Who can see a layer?

Generation happens in the declaring module. The existing export list
controls what crosses the boundary.

| Owner | What a client can do |
| --- | --- |
| [Opaque](Opaque.input) | Build a sample and use the provided total. The fold runs inside the owner. |
| [ReadOnly](ReadOnly.input) | Inspect a layer, write a new algebra and fold a tree. The tree constructors, `structure Tree` and `embedTree` stay private. |
| [Trees](Trees.surface) | Construct, match, project and embed. Both descriptions are public. |

The [opaque client](ClosedClient.surface) and [read-only client](ReadClient.surface)
produce identical Core. The read-only client can construct a `TreeF`
value but cannot turn it back into a `Tree`. Publishing `structure Tree`
would also publish access to `roll`, so keep it private in this case.
Exposing a layer reveals constructor choices and fields even if the
tree constructors stay hidden.

## Naming proposal

Let the owner opt in to a layer associated with the declared type.
Use `Tree.Layer` to refer to it. The examples above use the generator's
current names. The following qualified names are proposed syntax.

```haskell
add :: Tree.Layer Nat Nat -> Nat
add (Tree.Layer.Leaf n) = n
add (Tree.Layer.Node x y) = x + y

total :: Tree Nat -> Nat
total = cataWith Tree.Layer.functor Tree.project add

explicit :: Fix (Tree.Layer Nat) -> Nat
explicit = cataWith Tree.Layer.functor project add
```

`Tree.Layer a r` preserves the parameters of `Tree a` and adds the
child type last. Thus `Tree.Layer a` is already a unary constructor
suitable for `Functor` or `Fix`. For a parameterless `Expr`, that
constructor is simply `Expr.Layer`. The owner can still declare an
unrelated `TreeF` or `LeafF`.

Resolve the path through the original declaration's identity. Keep
separate export permissions for the layer type, its constructors,
`Tree.Layer.functor`, `Tree.project` and `Tree.embed`. A read-only
client can match `Tree.Layer.Node` while `Node` remains private.
The path need not grant access to `structure Tree`.

The [associated layer study](../associated-layers/README.md) tests
both spellings in a temporary compiler. It reduces `Layer (Tree a)`
to `Tree.Layer a` and `Layer (Fix f)` to `f`. This lets a generic fold
mention `Layer t` while keeping constructor patterns qualified. A
reader can supply both the projection and the verified map.

## What the shared recursion schemes guarantee

[Schemes](Schemes.surface) implements both a fold and an unfold with
one function. Its type allows different source and destination types.

```haskell
hylo :: Functor f -> (f b -> b) -> (a -> f a) -> a -> b
hylo ops alg out t = alg (fmap ops (hylo ops alg out) (out t))
```

With `out = projectTree` this folds a named tree. With `alg = embed`
it constructs a fixed point from a seed. [Convert](Convert.surface)
uses both at once. [Original](Original.surface) uses `paraWith` and
the [paired worker](../fixed-points/proof-search.md) to retain original
subtrees. A convenience `cata ops` for `Fix` can simply mean
`cataWith ops project`.

These functions still require the checker to bound each specialization.
An `out` that returns `NodeF x x` on input `x` fails that check.
A productive list unfold also fails here. Even with `split (x:xs) =
LinkF (readNat 0 x) xs`, the checker cannot establish a smaller argument
through the constructed layer. [Bounded](Bounded.surface) passes the
input list as a separate depth bound, taking one tail per step. At
exhaustion `anaBounded` returns the caller's fallback subtree. Here the
bound is sufficient to consume the entire list. In general this is
truncation. Keep ordinary structural recursion and `descend` available.

## Cost and reproducibility

On four repetitions of `[2,1,3,0]` with state zero, these programs sum
the same values. Time and peak space are measured `digits` units at
`df15c06`.

| Program | Core nodes | Time | Peak space |
| --- | ---: | ---: | ---: |
| Fold a named tree directly | 1,363 | 18,910 | 225 |
| Fold an explicit fixed point directly | 1,363 | 18,910 | 225 |
| Convert a named tree to Fix, then fold | 2,268 | 30,589 | 499 |

The last program materializes a second tree. A one-layer projection
avoids that work. The result concerns these specializations. An
arbitrary user-defined projection can do additional work.

Run from the repository root with GHC, Git, `tar` and `patch`.

```sh
dir=experiments/base-functors
sh "$dir/run.sh" generate Tree "$dir/Trees.input"
sh "$dir/run.sh"
```

The first command prints the augmented source. The full [runner](run.sh)
checks the generated example and builds the remaining inputs in a
temporary directory. It runs first on the compiler at `df15c06` with
the library `Fix`, then repeats with the temporary primitive and early
erasure patches. [Study.hs](Study.hs) compares each step's Core ID
between runs, checks IR and Core against expected answers on eight
inputs and two states, and checks both standard resource predictors
on empty and singleton lists. It also checks rejection cases and
verifies that adding the layer leaves the existing
[Tree example](../../examples/surface/Tree.surface) unchanged.

This generator handles directly recursive declarations with fields
resolved from local and prelude domains. It assumes the usual prelude
bindings and fixed generated names. It rejects indirect cycles through
the target and retains the current restriction on nested recursion.
Group-wide base functors, imported field domains, naming policy and
general proofs about unfolds remain open. For list children a
[handwritten layer](../fixed-points/CallLayer.surface) works today.

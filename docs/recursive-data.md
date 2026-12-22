# Recursive data and recursion schemes

The compiler provides `Fix`,
`PackFix` and named layer derivation. The bundled [Recursion](../lib/Recursion.surface)
module enables `Layer t` and supplies `Recursive`, `Corecursive`, `LayerIso`,
the generic `fixed` pair, and folds. See the [expression example](../examples/surface/Expressions.surface)
and [shared tree fold](../examples/surface/TreeFolds.surface).
The production language is described in the
[language guide](../surface-language.md#recursion-and-representations)
and [specification](../spec.txt).

Use a named tree when clients need its constructors. Use an explicit
fixed point for a node with a variable number of children. Both forms
support the same folds, and every recursive specialization still has
to satisfy the termination and resource rules.

## Using the feature

### Give a named tree a fold

The [working version](../examples/surface/TreeFolds.surface) uses
`Tree.recursive` to pass both `Tree.Layer.functor` and `Tree.project`
to the fold.

```haskell
import Recursion

data Tree a = Leaf a | Node (Tree a) (Tree a)
derive Layer Tree

add :: Layer (Tree Nat) Nat -> Nat
add (Tree.Layer.Leaf n) = n
add (Tree.Layer.Node l r) = l + r

total :: Tree Nat -> Nat
total = cata Tree.recursive add

explicit :: Fix (Layer (Tree Nat)) -> Nat
explicit = cata (fixed Tree.Layer.functor) add
```

`Tree.recursive` supplies a reader and the verified map for one node.
The fold replaces the children with their answers before calling `add`.
In `Layer (Tree Nat) Nat`, the first `Nat` describes a leaf's payload.
The final `Nat` describes a child's answer. They can differ.

`total` and `explicit` share the same algebra. Neither converts the
whole input to another representation. The carrier types remain
distinct, so passing a `Tree Nat` directly to `explicit` is a type error.

### Write a layer for variable numbers of children

A compiler needs this shape for [constructor patterns](../src/Surface/Syntax.hs)
and [type applications](../src/Surface/Typed/Types.hs). The author chooses
the name of a handwritten layer.

```haskell
import Recursion

data ExprNode r = Lit Nat | Call (List r)
mapNode _ (Lit n) = Lit n
mapNode h (Call xs) = Call (fmap listOps h xs)
implementation exprOps :: Functor ExprNode where
  fmap = mapNode

add (Lit n) = n
add (Call ns) = sum ns
total :: Fix ExprNode -> Nat
total = cata (fixed exprOps) add
```

Here `embed (Lit 2)` is a complete expression. A call takes a list of
such expressions. Proving the map for one node can use the list
implementation's laws. This representation requires no change to
the direct recursive field rule.

## Type and representation rules

### The fixed point

`Fix` takes a unary data constructor `f` and produces an ordinary data
type. Introduce and eliminate one layer explicitly.

```haskell
PackFix :: f (Fix f) -> Fix f

embed :: f (Fix f) -> Fix f
embed = PackFix

project :: Fix f -> f (Fix f)
project (PackFix x) = x
```

* `PackFix` is the single primitive constructor and pattern. A match
  exposes a value of type `f (Fix f)`. The library defines `embed` and
  `project`. Unification never unfolds a fixed point implicitly.
* Apply the existing kind and storage checks. Reject `Fix Nat`, a
  stored function or implementation, and treating a `Fix List` as a
  different fixed point. A partially applied data constructor must leave its final
  ordinary argument open. Different nominal layer constructors remain
  distinct even when their representations coincide.
* Values are finite. No map, base case or inhabitant is required to
  form the type. For example, `data Id r = Id r` gives no finite leaf
  for `Fix Id`. This feature provides no fixed point for functions.
* Erase a checked, saturated pack and its matching wrapper before
  scheduling fields. A partial application still behaves as an ordinary
  constructor function. The layer supplies the entire representation.
  No new Core form, allocation, runtime type tag or host wire encoding
  is introduced. Existing codecs remain responsible for persisted data.

### Deriving a layer

The top-level directive is `derive Layer T`, where `T` is a
local data declaration named without its parameters. It is distinct
from the existing expression `derive unit both choice named`. The
derivation is opt-in. Reject duplicate requests and requests for an
imported type.

For the first implementation accept a single directly recursive type
with at least one direct self field. Resolve the declaration group
before testing eligibility. A self field must be exactly the declared
type applied to its parameters in order. Reject a request involving
a return through another declaration, a nested self reference or a
changed parameter. Report the field or cycle that prevents derivation.
Keep all existing legal declarations, including mutually recursive
groups, usable without the directive.

For `Tree`, the generated public names have these types. The data
declaration below illustrates the generated shape. Users cannot bind
qualified names in source.

```haskell
data Tree.Layer a r = Tree.Layer.Leaf a | Tree.Layer.Node r r

Tree.project       :: Tree a -> Layer (Tree a) (Tree a)
Tree.embed         :: Layer (Tree a) (Tree a) -> Tree a
Tree.Layer.functor :: Functor (Layer (Tree a))
Tree.recursive     :: Recursive (Tree a)
Tree.corecursive   :: Corecursive (Tree a)
Tree.iso           :: LayerIso (Tree a)
```

1. Copy the parameters and their kinds. Append one fresh ordinary
   child parameter. Preserve constructor order, labels, arities and
   field order. Replace every direct self field with the child
   parameter. Leave all other fields unchanged, including fields that
   happen to coincide with a child type at a later instantiation.
2. Give the generated domain a stable identity derived from the
   original declaration. Generate its constructors in the owner's
   layer namespace. Validate the resolved field positions and the
   sum-of-products layout against the original description.
3. Implement `Tree.project` by opening the original representation
   with `layer (structure Tree)` and closing it with
   `roll (structure Tree.Layer)`. Reverse these operations for
   `Tree.embed`. Keep the original `structure`, `layer`, `roll`,
   `derive` and `descend` behavior unchanged. Lowercase `layer` exposes
   the structural sum of products. Uppercase `Layer` names a type
   constructor.
4. Derive the child map using the checker's field order. Apply the
   supplied function to each child and identity to other fields.
   Require the usual functor identity and composition proofs. Mapping
   children of `Tree.Layer a` is independent of mapping leaf payloads
   throughout a whole `Tree`.
5. Generate one checked pair, `Tree.iso`, and its two parent views.
   Reject the derivation if any generated definition or proof fails.
   The original `Tree` retains its nominal identity, constructor
   signatures and ability to occur as a unary argument such as
   `Functor Tree`. Its implementation need not be rewritten via `Fix`.

### Resolving Layer

`Layer t` takes an ordinary carrier type and denotes a unary data
constructor. It can occur anywhere such a constructor is required,
including `Functor (Layer t)`, `Fix (Layer t)` and `Layer t r`.
The checker reduces known carriers during type parsing and retains
abstract applications during inference.

| Known carrier | Reduction |
| --- | --- |
| `Tree a` with a visible derived layer | `Layer (Tree a)` reduces to `Tree.Layer a`. |
| A parameterless derived type `Term` | `Layer Term` reduces to `Term.Layer`. |
| `Fix f` | `Layer (Fix f)` reduces to `f`, including when `f` is abstract. |
| Abstract `t` | Keep `Layer t` abstract. Reconsider it when `t` becomes known. |
| Concrete type with no visible association | Reject the use. |

Reduction runs from carrier to layer only. For example,
`Layer (Fix (Layer t))` reduces to `Layer t`. Consequently an equality
between `Layer t` and `Layer u` does **not** imply that `t` and `u` are
equal. Do not search for a carrier or an implementation.

Delay unsolved layer equalities while checking an application and its
binding group. Revisit them after ordinary unification and interface
selection, including the rigid check of a declared signature. A
nested binding must not discharge or discard its caller's pending
equalities. At generalization, retain well-formed abstract uses such as
`Recursive t -> (Layer t a -> a) -> t -> a`. Reject unresolved equalities
and ambiguous carriers that occur only beneath `Layer`. Report the
unresolved types and suggest supplying a carrier signature or reader.
The first implementation exports no residual equality constraints.
For example, partially applying a generic fold to just
`Tree.Layer.functor` leaves both `Tree a` and `Fix (Tree.Layer a)`
as candidates. Supplying `Tree.project` as the next argument chooses
the named tree. A binding ending at the map alone needs a signature
that fixes the carrier.

## Operations and laws

### Interfaces

The bundled module `Recursion` exports three interfaces. The third
requires proofs at two types, the carrier and its layer.

```haskell
interface Recursive t where
  observe :: t -> Layer t t
  layerOps :: Functor (Layer t)

interface Corecursive t where
  build :: Layer t t -> t

interface LayerIso t extends Recursive t, Corecursive t where
  law treeRoundTrip x = build (observe x) === x
  law layerRoundTrip y = observe (build y) === y
```

| Evidence supplied by a caller | What a client may assume |
| --- | --- |
| `Recursive t` | It can inspect one layer and map children using the supplied verified implementation. |
| `Corecursive t` | It can build a value from a layer. |
| `LayerIso t` | The two specified operations of this very implementation are mutual inverses. |

All three are open to user implementations. Static selection,
inheritance and checking of unused implementations follow the existing
interface rules. A reader can summarize a subtree. A builder can
normalize or discard information. Those are legitimate choices when
no inverse is claimed. Neither interface alone implies a particular
encoding, preservation of child positions or structural descent.

The initial interface extension admits the two directional signatures
above, a static implementation for the associated constructor, and
polymorphic providers for them. Check every method at the full declared
type. Allow a constructor implementation argument to a carrier
implementation builder when it supplies the required layer evidence,
as in `fixed` below. The evidence is a static argument eliminated by
specialization. It cannot be stored in a data field.

### Readers and builders for Fix

Every verified functor supplies a checked pair through `fixed`.
The separate `fixWriter` supplies a builder for any layer.

```haskell
fixed :: Functor f -> LayerIso (Fix f)
fixed ops = implementation
  observe = project
  layerOps = ops
  build = PackFix

implementation fixWriter :: Corecursive (Fix f) where
  build = PackFix
```

Because `Layer (Fix f)` reduces to `f`, the argument supplies exactly
the map the reader needs. The constructor and pattern establish both
round trips for an arbitrary `f`. Check this builder once. By ordinary
parent projection, `fixed ops` can be used wherever either
`Recursive (Fix f)` or `Corecursive (Fix f)` is expected. No per-functor
registration or implicit instance search is needed. For construction
alone, `fixWriter` works even without a map.

### What counts as a proof?

Check both directions on the actual resolved methods of one
implementation. At the provider, first try an arbitrary opaque input.
Where the representation is visible, the [provider checker](../src/Surface/Typed/LayerLaws.hs)
can split on the root and then its immediate recursive fields. Every
alternative must pass with distinct unknowns for the payloads and
remaining subtrees. Each split allows 64 cases and each case allows
4,096 symbolic evaluation ticks. Unsupported proof steps and exhausted
budgets reject the claim.

A caller may use a round-trip equation only for the same implementation
and the same ordered implementation arguments, including through
parent views. Two independent parent parameters grant no such equation.
A [mirrored pair](../test/cases/ok_layer_iso.surface) that swaps children in both directions passes both
laws. Mixing its reader with the ordinary builder swaps the tree.

The compiler can erase generated operations that preserve layout.
A user-supplied inverse pair receives only the laws it proves. An
optimizer must preserve evidence identity, proof obligations,
evaluation semantics and applicable cost constraints.

## Names and module boundaries

The primitive environment reserves `Fix` and `PackFix`, following the
precedent of `List` and `Cons`. Programs declaring either name need
to rename it. Use an explicit `import Recursion` for library operations,
`Layer` and derivation. Apply normal
name conflict checks on import. Resolve compiler-recognized operations
by their declaration identities. A sibling module with the same filename
or an interface with the same spelling cannot grant compiler privileges.

Treat `Tree.Layer.Node` as a path rooted in the type declaration.
Resolution checks each member in the appropriate namespace. Paths do
not create ordinary unqualified names such as `TreeF` or `NodeF`.
Reject attempts to add a member to another module's type, collisions
with generated members and ambiguous imports. An importer uses the
original association, never a locally regenerated copy.

The owner controls each exported member. With default exports, the
generated public declarations follow the same rules as handwritten
declarations. An explicit list can publish a read-only API.

```haskell
export (Tree, Tree.Layer, Tree.Layer.Leaf, Tree.Layer.Node,
        Tree.recursive, sample)
```

This reader exposes inspection and the map through `layerOps`. Keeping
the name `Tree.Layer.functor` private does not hide the map itself.
The client can build a layer value, but this interface supplies no
way to turn that layer into a `Tree`. Keep the ordinary constructors,
`Tree.embed`, `Tree.corecursive`, `Tree.iso` and `structure Tree`
private to maintain that boundary. Publishing the original structure
also grants access to `roll`. A builder-only API can instead export
`Tree.corecursive` and withhold the reader.

Exporting the carrier alone does not reveal its association. Export
`Tree.Layer` with the carrier to make `Layer (Tree a)` available.
Reject signatures, generated members and evidence that would expose
an unpublished domain or association. An opaque module can use its
private layer internally and publish only a specialized operation.

## Traversal, termination and costs

[Recursion](../lib/Recursion.surface) defines the folds in surface code.

```haskell
cata :: Recursive t -> (Layer t a -> a) -> t -> a
cata reader = cataWith (layerOps reader) (observe reader)
```

Use `para` for algebras that need original children alongside their
answers. Both `cataWith` and `paraWith` take an explicit map and
projection. The latter pairs each child with its answer.
Keep visitors with a changing environment, unfolds
and fused folds as library functions subject to the same checks. An
unfold that maps over seeds needs a map even though `build` alone
does not. An explicitly depth-bounded unfold must specify what it
returns at exhaustion.

After specialization, prove termination, fuel sufficiency and resource
bounds as for any other program. Neither `Functor` nor `LayerIso`
authorizes a recursive call. Keep the fresh child type and escape
checks of existing `descend`. A child recovered at the original type
or a reconstructed parent gains no special permission to recurse.

A counterexample to termination uses `data Bit = End | Join Bit Bit`. Exchange `End` with
`Join End End` and leave all other trees alone. The exchange is its
own inverse. Observing `End` now supplies two copies of `End` to the
fold. Either recursive call repeats the original input. Accept the
inverse proof and reject the fold. Conversely, some productive folds
and unfolds also fail today's conservative check. Preserve that limit
until a sound descent and fuel rule covers them.

## Nested recursive fields

A single-constructor wrapper can represent a variable number of children.
It contributes no tag or pair to the internal representation.

```haskell
data Expr = Var Nat | Call Args
data Args = Args (List Expr)

total (Var n) = n
total (Call (Args xs)) = sum (map total xs)
```

Use a [handwritten layer](#write-a-layer-for-variable-numbers-of-children)
with `Fix` when clients need a generic fold. Generating layers for mutual
groups or nested fields would require a map for each enclosing constructor
and a proof that the traversal reaches actual children. For example, in
`data Rose = Rose (List Rose)`, the wrapper erases, so projecting the
list alone makes no progress. The traversal needs a bound that accounts
for taking a list cell before recurring on a child. See the
[descent and fuel rules](../proofs/termination-and-fuel.md).

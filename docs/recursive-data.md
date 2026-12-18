# Recursive data and recursion schemes

**Status** — All five stages implemented and tested. The compiler provides `Fix`,
`PackFix` and named layer derivation. The bundled [Recursion](../lib/Recursion.surface)
module enables `Layer t` and supplies `Recursive`, `Corecursive`, `LayerIso`,
the generic `fixed` pair, and folds. See the [expression example](../examples/surface/Expressions.surface)
and [shared tree fold](../examples/surface/TreeFolds.surface).
The production language is described in the
[language guide](../surface-language.md#recursion-and-representations)
and [specification](../spec.txt).

[Self-hosting plan](self-hosting.md) · [Experimental results](#evidence)
· [Implementation and acceptance](#implementation-and-acceptance)
· [Deferred work on nested fields](nested-recursive-fields.md)

## Decision

Keep named recursive declarations. Add a public fixed point `Fix` and
a type operation `Layer t` for one node of a recursive type. Let the
owner of a named type generate its layer and publish observation and
construction independently. Users can also implement either direction.
Require proof for a pair that claims to be mutually inverse.

This lets the compiler author choose how to represent syntax. A binary
tree can keep its existing constructors and acquire a fold. A node with
a list of children can use an explicit fixed point. The same library
handles both forms, and every recursive specialization still has to
satisfy newlang's termination and resource rules.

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
laws. Mixing its reader with the ordinary builder swaps the tree. A
[one-sided stack example](../experiments/layer-laws/Half.input) passes
one equation and fails the other.

Keep the stronger layout guarantee internal. The prototype calls it
`Canonical`. The compiler establishes it for generated operations
by validating the layout and proving that each direction independently
preserves the erased value. A user-supplied inverse pair receives only
the laws it proves. The first release introduces no cancellation or
fusion rewrite. A future optimizer must preserve the evidence identity,
proof obligations, evaluation semantics and applicable cost constraints.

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

The library defines recursion schemes in surface code using the
[shared fold](../experiments/base-functors/Schemes.surface).

```haskell
cata :: Recursive t -> (Layer t a -> a) -> t -> a
cata reader = cataWith (layerOps reader) (observe reader)
```

Use `para` for algebras that need original children alongside their
answers. Both `cataWith` and `paraWith` take an explicit map and
projection. The latter uses the [paired worker](../experiments/fixed-points/proof-search.md).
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

The decisive [counterexample](../experiments/layer-laws/Loops.input)
uses `data Bit = End | Join Bit Bit`. Exchange `End` with
`Join End End` and leave all other trees alone. The exchange is its
own inverse. Observing `End` now supplies two copies of `End` to the
fold. Either recursive call repeats the original input. Accept the
inverse proof and reject the fold. Conversely, some productive folds
and unfolds also fail today's conservative check. Preserve that limit
until a sound descent and fuel rule covers them.

## Evidence

The [compiler tests](../test/Main.hs) compile four separate clients of
[TreeFolds](../examples/surface/TreeFolds.surface) and compare their
Core steps for exact equality. Each client applies one of these
expressions to the same raw input list `xs`.

```haskell
total (tree xs)
cata Tree.iso add (tree xs)
explicit (fixedTree xs)
cataWith Tree.Layer.functor Tree.project add (tree xs)
```

All four produced identical resource reports on
`0`, `[2,3,4]`, `[1,2,3,4,5,6,7,8]` and `[(1,2),5]` with initial state
`(1,2)`. For example, the eight-element case returned 36. The digits
interpreter measured 10,651 time and 142 peak-space units. The checked
arena predicted 3,008 work units and 13,173 logical bytes. These figures
describe the separate clients. The example's own step runs two folds.

The [saved-state test](../test/cases/ok_layer_state.surface) uses one
codec to save a fixed point and read it back as a named tree. The
[CLI tests](../test/cli/Typed.hs) resume the stream at `[3,2]` and check
the remaining output against the uninterrupted run on both backends.
The [cache test](../test/cli/Main.hs) changes one helper in a mirrored
pair after a warm build. The method types stay the same and the
compiler rejects the broken round trip.

The earlier results below come from temporary builds based on `df15c06`. They
establish feasibility for the tested fragments. The module packaging,
the directive, the public name `Tree.iso` and the typed interface law
syntax above are design choices. The experiments invoke a generator,
use several library modules, expose a stronger experimental
`Tree.canonical` and attach the law checks through a compiler hook.

| Question | Result |
| --- | --- |
| Can a named tree and a fixed point share a fold? | [Six variants](../experiments/associated-layers/README.md) produced the same 1,363-node Core term. |
| Why keep nominal types? | [Direct substitution](../experiments/fix-foundation/README.md) broke a caller expecting `f a`. The nominal wrapper restored the original Core across a module boundary. |
| Does a conversion pass matter? | [Summing 16 elements](../experiments/base-functors/README.md) took 18,910 time and 225 peak-space units with either direct fold. Converting the whole tree before folding took 30,589 and 499 in the same digits model. |
| When should packs erase? | [Early erasure](../experiments/fix-foundation/README.md) restored the original Core for a scoped traversal and reduced measured peak space from 521 to 488. |
| Do the laws reject bad implementations? | [Provider checks](../experiments/layer-laws/README.md) rejected four false claims, preserved all 11 positive step IDs and left the 73 existing compiler cases unchanged. |

From the repository root with GHC, Git, `tar` and `patch`, run the studies
independently. They extract the original compiler and test cases from
the Git tree shared by `df15c06` and `8b51cfa`. This keeps the library
encoding and the primitive comparable after the introduction of `Fix`.

```sh
sh experiments/fixed-points/run.sh
sh experiments/fix-foundation/run.sh
sh experiments/base-functors/run.sh
sh experiments/associated-layers/run.sh
sh experiments/layer-laws/run.sh
```

## Implementation and acceptance

The [specification](../spec.txt) defines the language rules. Run
`cabal test all` to exercise the implementation.

| Stage | Work and acceptance criteria |
| --- | --- |
| 1. Fixed points (implemented) | §§9.3, 9.9 and 9.12 specify the public primitive and checked conversions. Tests cover both round trips, kinds, pattern coverage, storage, `Fix List` boundaries, early erasure and explicit folds. |
| 2. Named layers (implemented) | §§9.3 and 13 specify derivation, qualified names and visibility. Tests cover parameterless and polymorphic trees, constructor parameters, repeated children, fixed fields, read-only and opaque modules, collisions, cycles, reordered declarations and cache invalidation. The two [tree folds](../examples/surface/TreeFolds.surface) compile to identical Core when run separately. |
| 3. Associated types and evidence (implemented) | §§9.6 and 9.10–9.15 cover delayed equality checking, static map evidence and the two open interfaces. Tests cover abstract and concrete layers, nested lets, ambiguous partial applications, mismatched maps, independent readers and builders, and the generic `Fix` providers. The named, fixed-point and explicit folds compile to identical Core. |
| 4. Verified pairs and library (implemented) | §§9 and 12 specify the two typed laws and bounded provider checks. Tests cover inherited and unused implementations, one-sided and mismatched claims, parent projections, ordered arguments, restricted exports and invalidation. The looping inverse passes both laws and fails termination checking. |
| 5. Integration (tested) | The suite compares IR and Core execution, checks both resource predictors, and exercises saved-state round trips on both backends. CLI tests cover published names, diagnostics, proof identity, cold and warm caches and invalidation. |

Inference cache keys include the visible domains, descriptions and
interface methods. The compiler checks layer laws on the resolved
methods on every build, including when inference hits the cache.
Client proofs use public evidence. Core content addressing and the
host ABI are unchanged.

### Scope limits and self-hosting

The first implementation does not relax nested recursive fields,
generate layers for mutual groups, support arbitrary associated type
families, infer structural progress from custom readers or replace
all recursive declarations internally. Existing mutual declarations
remain legal. [Nested fixed points](../experiments/fix-foundation/Double.surface)
express several distinct sorts in the prototype. The
[separate investigation](nested-recursive-fields.md) records the
field, mapping and fuel questions to revisit.

The [scoped traversal study](../experiments/scoped-traversal/README.md)
tested free-name collection on parsed and linked compiler syntax.
With `Fix Expr` and `Fix Pattern`, a visitor that chooses the environment
for each child compiled to the same Core as direct recursion. The study
records peak space, time and entry proof costs. For
[self-hosting](self-hosting.md), build the typed tree directly when possible.

Two equivalent decoder variants exceeded the old structural descent
search limit. Both pass with [backward propagation of parameter
choices](../proofs/termination-and-fuel.md). A reader that reconstructs
one layer at a time still loses the evidence that recursive calls use
children of the input. The separate [proof-search issue with inline
`para`](../experiments/fixed-points/proof-search.md) was resolved by
restricting symbolic execution to computations needed by the proof.

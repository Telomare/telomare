# What does a mapping operation need?

Design study, 2026-12-16. This follows [lexical defaults](surface-defaults.md).
All the [programs](experiments/surface/constrained) use today's surface
language. The production compiler and prelude are unchanged.

**Ask for the ability to produce the result.** The caller can supply a
mapping operation with the appropriate evidence already bound. That
allows the same algorithm to work with a list, a set with a public
enumeration order, and a collection that promises only uniqueness.

There are two separate questions. What does it take to *build* a result?
What *equations* can the client use? Supplying an order answers the
first for sorted sets. It cannot establish the traversal laws.

## One algorithm, three requirements

Suppose we want both the predecessors and the parities of some naturals.
The [client](experiments/surface/constrained/Study.surface) uses the
same operation at two different result types.

```haskell
lists = projectBoth (fmap listOps) (fmap listOps) pred even
sets = projectBoth (mapSetBy natLe) (mapSetBy boolLe) pred even
unordered = projectBoth (mapUniqueBy (==)) (mapUniqueBy iff) pred even
```

For input `[0,1,1,2]` the list results are `[0,0,0,1]` and
`[True,False,False,True]`. The ordered set results enumerate as `[0,1]`
and `[False,True]`. The unordered version lets us count or sum the
distinct results, keeping the enumeration private.

| Operation | Evidence for the result | Public observation |
| --- | --- | --- |
| `fmap listOps` | None | Position and multiplicity |
| `mapSetBy le` | A total order on the output elements | Unique members in the selected order |
| `mapUniqueBy eq` | Equality on the output elements | Commutative reductions of the unique members |

Here is the entire generic algorithm from [Images](experiments/surface/constrained/Images.surface).

```haskell
projectBoth :: ((a -> b) -> f a -> f b) -> ((a -> c) -> f a -> f c) -> (a -> b) -> (a -> c) -> f a -> (f b, f c)
projectBoth left right f g xs = (left f xs, right g xs)
```

The generic code cannot compare two elements. If it had received a
comparison directly, it could branch on an ordering that only the
collection provider needs. This is a useful application of the
[constraints principle](spec.txt). A callback of this type alone
guarantees no mapping laws. This algorithm merely applies the supplied
operations.

## Where the evidence goes

[Sets](experiments/surface/constrained/Sets.surface) keeps a sorted
list behind a private constructor. Building a fresh result needs an
order on `b`. Enumerating the existing input needs nothing extra on `a`.

```haskell
mapSetBy :: (b -> b -> Bool) -> (a -> b) -> Set a -> Set b
intoSet  :: Foldable t -> (b -> b -> Bool) -> (a -> b) -> t a -> Set b
```

The provider chooses a private insertion operation. It folds directly
into an initially empty result. A caller cannot insert under a different
order into an existing sorted list. `intoSet listOps natLe pred` also
works directly on a list. There is no intermediate list of mapped values.

[Unordered](experiments/surface/constrained/Unordered.surface) chooses a
different insertion operation. It tests membership by equality and
hides its `Foldable` implementation. Exporting `foldRight` would let a
client reconstruct a list with `Cons` and observe the private order.
Instead the public reduction has this type.

```haskell
reduceUnique :: CommutativeMonoid b -> (a -> b) -> Unique a -> b
```

Associativity, identity and commutativity make a permutation harmless.
They do not make duplication harmless. The provider still has to remove
duplicates. For example, adding two copies of `1` gives `2`.

Both providers use the same [fold](experiments/surface/constrained/Images.surface).
Its effectful form asks independently for a source, an effect and a
way to add each result to an accumulator.

```haskell
imageA :: Foldable t -> Applicative g -> (b -> r -> r) -> r -> (a -> g b) -> t a -> g r
imageA t app put z f = foldRight t (\x acc -> liftA2 app put (f x) acc) (pure app z)
```

The pure form specializes this operation to `Identity`. The accumulator
may be a different collection altogether. A fold of elements alone
cannot in general recover tree shape or distinguish different empty
branches. Keep `Functor` for ordinary polymorphic mapping.

## What if the algorithm needs many result types?

There is a real cost to passing a specialized operation. An ordinary
callback parameter is monomorphic within the definition. The
[rejected client](experiments/surface/constrained/BadReuse.surface)
tries to use one callback at both `Nat` and `Bool`.

The study also implements a second design. It takes advantage of the
independent polymorphism of interface methods.

```haskell
interface OrderedImage f where
  mapOrdered :: (b -> b -> Bool) -> (a -> b) -> f a -> f b

projectOrdered op leB leC = projectBoth (mapOrdered op leB) (mapOrdered op leC)
```

One implementation works at both result types. All three collections
produce the same observations as before. But `orderedList` ignores the
order, and `orderedUnique` extracts just equality from it. Clients of both
must now supply unnecessary evidence. A type with equality and no available
order would be excluded. This interface makes sense for an algorithm
that already has the orders.

### Would an associated constraint help?

Yes, when the client must *name and pass on* the varying requirement.
Here is a possible signature in design notation only.

```haskell
interface Mappable f where
  constraint Element f b
  cmap :: Element f b -> (a -> b) -> f a -> f b
```

The list implementation could choose a trivial requirement, the set a
lawful order and the unordered collection lawful equality. An abstract
client could forward `Element f b` without knowing how to compare two
values. At two output types it would still need two pieces of evidence.
If a client invents a new output type internally, it must have a way
to construct evidence for that type too.

There are two design costs. First, each requirement belongs to the
**selected implementation**. With explicit choices, two implementations
for the same `f` might require different evidence. An associated
constraint indexed only by `f` would need a uniqueness rule. The
alternative is to qualify it by the actual implementation, for example
`Element m b` with `m : Mappable f`. Second, the language would need
rules for comparing, abstracting and projecting these requirements
through module boundaries. The [lexical defaults](surface-defaults.md)
study intentionally uses a known interface name as its lookup key.

For the clients above the two specialized operations already carry
exactly what the client needs. I would defer an associated-constraint
mechanism until a client needs to reuse opaque evidence across several
different operations, such as mapping, union and membership.

## Which laws survive?

For genuine total orders that agree on element equality, taking the
image under `f` and then `g` has the same members as taking the image
under `compose g f`. With the same final order the enumerations agree
too. Identity requires care. If an ascending set is rebuilt with a
descending order, the members agree but `toList` can tell the difference.
An identity claim about observable enumeration must preserve the order.

A total preorder can lose even pure composition. Comparing by parity
identifies `1` and `3`. Building an intermediate set that way and then
mapping `id` with ordinary numeric order leaves one member. The direct
numeric image has two. To work with such a quotient, later operations
must respect its equivalence.

The [counterexamples](experiments/surface/constrained/Counterexamples.surface)
also check composition of effectful visits. Start with `{1,2,3}`. First
map with `Identity` and then record each visit with `Trace`. Compare
with recording during the mapping pass. This is traversal composition
specialized to an identity effect followed by a logging effect.

| Mapping | Separate passes | Fused pass |
| --- | --- | --- |
| `const 0` | `[0]` | `[0,0,0]` |
| `\x -> 4 - x` | `[1,2,3]` | `[3,2,1]` |

Both comparisons return equal final sets. Even a commutative count of
visits distinguishes the first pair. Even an injective map can reverse
the trace in the second. Therefore `visitSetBy` describes a particular
effectful construction. Granting it the usual `Traversable` composition
law would permit a false equation.

## Evidence and limits

The compiler proves reflexivity, totality, antisymmetry and transitivity
for the [two chosen orders](experiments/surface/constrained/Orders.surface).
It also checks the four closed counterexamples and three properties of
singleton or two-element inputs. A comparison's function type does not
require those laws. An arbitrary caller can still supply an invalid
comparison. Neither the full set invariant nor the general composition
theorem has been proved.

Run the [driver](experiments/surface/CheckConstrained.hs) from the
repository root.

```sh
cabal build exe:newlang --offline
runghc -isrc experiments/surface/CheckConstrained.hs "$(cabal list-bin exe:newlang)"
```

It compares both designs to Haskell `Data.Set` and list operations on
all 341 lists of length zero through four over `[0,1,2,3]`, checks both
traces on the arena and interpreter, and expects six rejections. Those
cover a specialized `fmap`, an invalid order law, insufficient fold
evidence, private enumeration, an order on the wrong element type and
reuse of one callback at incompatible types.

**Prelude recommendation.** Keep polymorphic `fmap` and `traverse`.
Offer collection images with explicit destination builders. Give a
collection an ordinary `Foldable` only when its enumeration order can
be public. Use a commutative reduction for an unordered abstraction.
The [interface proof guide](surface-obligations.md) shows how to require
verified `TotalOrder` evidence at the boundary. The experiment above
still accepts a bare callback to illustrate the original problem.

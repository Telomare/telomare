# Constructing lawful implementations

The [prelude](lib/Prelude.surface) can compute a sum, a product and a
count in a single pass. On `[2,3,4]` the result is `((9,24),3)`. On
the empty list it is `((0,1),0)`.

```haskell
summary = productMonoid (productMonoid addition multiplication) addition
summarize = mapFold summary (\x -> ((x,x),1))
```

The three fields all have type `Nat`. Their operations are independent.
The compiler proves the construction once while the inputs are abstract.
A caller can pass the result to any ordinary client of `Monoid`.

## The introduction rule

Here is a direct spelling of the prelude operation.

```haskell
productMonoid :: Monoid a -> Monoid b -> Monoid (a,b)
productMonoid m n = implementation
  empty = (empty m,empty n)
  combine (x,y) (u,v) = (combine m x u,combine n y v)
```

The signature fixes the input assumptions and the result interface.
Use one top-level definition with distinct named arguments, each an
implementation over an ordinary carrier for this example. A builder can
also take and return implementations over unary constructors.
The block is the function body.
An implementation with no parameters still uses
`implementation name :: Monoid Nat where`.

The [checker](src/Surface/Typed/Interface.hs) requires one definition
for each declared and inherited method. It checks the full method
signatures and verifies totality even when there are no callers. The
[result proof](src/Surface/Typed/Product.hs) substitutes those actual
methods into every law. Only the inputs supply assumptions. The new
implementation cannot assume its own laws.

For example, left identity at the arbitrary input `(x,y)` reduces to

```text
(combine m (empty m) x, combine n (empty n) y) === (x,y)
```

Pair equality gives two scalar goals.

```text
combine m (empty m) x === x
combine n (empty n) y === y
```

Each goal follows from the left identity of its own input. Right
identity and associativity work the same way. The checker follows the
resolved selectors and parent views, so `combine` and `empty` can come
from different parents. Reversing the second operation to `combine n v y`
also passes. It gives the opposite monoid in that coordinate.

A monoid supplied for a whole pair stays opaque, even when its carrier
is a field of a larger product. Its operation need not act componentwise.

| Change | Obligation that fails |
| --- | --- |
| Accept only `UnitalMagma` for either factor | Associativity |
| Promise `CommutativeMonoid` with only one commutative factor | Commutativity in the other coordinate |
| Return the left operand in the second coordinate | Left identity |
| At equal carrier types, use `empty m` with `combine n` | No single witness supplies this identity |
| Substitute one field for another at the same type | The two arbitrary field values are independent |

## What a client sees

The result is an ordinary static implementation. A client can use the
public laws of a fully applied builder on the same named arguments,
including when it imports only the builder.

```haskell
law unit m n p = combine (productMonoid m n) (empty (productMonoid m n)) p === p
```

Changing the order of the arguments to just one occurrence invalidates
that reasoning. The [CLI tests](test/cli/Typed.hs) exercise both cases.
`UseBuilder` proves an identity using an imported builder, while
`ReorderedBuilder` tries to combine the operation of one product with
the unit of the reversed product and fails.

## Building a record

The same argument works for a visible, nonrecursive type with one
constructor. The checker opens its payload and supplies a fresh input
for each field.

```haskell
data Two a b = Two a b

make :: Monoid a -> Monoid b -> Monoid (Two a b)
make m n = implementation
  empty = Two (empty m) (empty n)
  combine (Two x y) (Two u v) = Two (combine m x u) (combine n y v)
```

An imported opaque type stays opaque. A provider can export
`structure Two` to let clients use `layer` and `roll` to inspect and
rebuild the payload. See the `UsePayload` and `OpenPayload` tests for
the effect of that choice.

## Limits

The construction proof handles unconditional carrier equalities. Each
scalar goal may use the laws of one bound implementation. A separate
[client proof](surface-equations.md) may use several. Evaluation
and equation search are bounded. Inspecting opaque arguments, calling
arbitrary imported helpers, or exhausting the proof budget can prevent
a valid construction from checking.

Inequality of pairs is a disjunction. Both `(1,0)` and `(0,1)` are
nonzero, yet their componentwise product is zero. Splitting a nonzero
premise into two nonzero premises would strengthen the assumptions and
could admit a false theorem. The checker rejects guarded, unequal and
predicate obligations in open constructions. Closed implementations
retain their existing checks.

[Constructor interfaces](surface-language.md#interfaces-over-type-constructors)
have separate mapping proofs. The [composition library](lib/Composition.surface)
builds a functor for `data Compose f g a = Compose (f (g a))` from the
two input functors.

## Specialization and cost

The [prelude](lib/Prelude.surface) defines the product operation as
`combine = zipPairWith (combine m) (combine n)`. This selects just the
binary operations. Likewise, `foldMapWith` forms its callback from
`combine m` and the mapping function, keeping `empty m` outside the loop.
Two implementations can satisfy the same laws and have different costs.

To inspect the specialized fold, add this step to the opening example
and save the program as `Summary.surface`.

```haskell
step (_, (s,i)) = (s, summarize (map (readNat 0) (rawList i)))
```

```sh
newlang ir Summary.surface
printf '[2,3,4]\n' | newlang stream Summary.surface --backend interpreter --cost --measure
```

The output is `((9, 24), 3)`. The interpreter reports the bound and
measured cost of the whole step, including decoding the input.

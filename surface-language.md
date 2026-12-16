# Writing a typed surface program

Write source modules in `.surface` files. Programs compile to a step
and a predictor for the requested cost model. Saved `.core` terms
can also run directly.

## Run a program

From the repository root in the development shell, build the executable
and try the [examples](examples/surface).

```sh
cabal build exe:newlang
compiler=$(cabal list-bin exe:newlang)
"$compiler" types examples/surface/Compare.surface
"$compiler" check examples/surface/Main.surface
printf '(1,3)\n(2,3)\n(3,3)\n' | "$compiler" run examples/surface/Main.surface
printf '3\n1\n' | "$compiler" run examples/surface/Tree.surface --backend interpreter --cost --measure
"$compiler" build examples/surface/Main.surface -o /tmp/newlang-example
```

The comparison returns `(False, True)`, `(False, False)` and `(True, True)`.
The host prints their tree encodings `2`, `1` and `(1, 1)`. A pair
`(0,n)` is the numeral `n+1`. The tree program prints `(2, 1)` and
`(2, 0)`. The build writes `Main.core` and `Main.cost.core`.

`types` shows the inferred public interface. `check` also checks the
closed values and the specialized program, if present. Libraries can
omit `step`. Use `ir` to see the executable first-order program after
erasure. The [prelude](prelude.md) is available in every source module.
Use `newlang types lib/Prelude.surface` to explore it.

## One declaration, several policies

[Edits](examples/surface/Edits.surface) declares the data.

```haskell
data Edit a = Keep | Set a | Replace a a
```

[Compare](examples/surface/Compare.surface) chooses a library and gives
its partial application a name.

```haskell
import Edits
import Equality

equalEdit = equal (structure Edit)
parity x y = (x % 2) == (y % 2)
exact = equalEdit (==)
byParity = equalEdit parity
```

The compiler infers `equalEdit : (a -> b -> Bool) -> Edit a -> Edit b -> Bool`.
Different fields can be related across types. The library author supplies
four handlers in [Equality](examples/surface/Equality.surface).

```haskell
equal = derive unit both choice named

unit _ _ = True
both f g (x,y) (u,v) = f x u && g y v
choice f _ (L x) (L y) = f x y
choice _ g (R x) (R y) = g x y
choice _ _ _ _ = False
named _ f = f
```

`derive` interprets the empty payload, product, alternative and constructor
name. A declaration's fields form a right-associated product, and its
constructors a right-associated sum. A singleton needs no wrapper.
`L` and `R` introduce the two alternatives of `Sum a b`. Constructor
labels have type `Text`, an alias of `List Nat`.

The compiler infers the operation family and rechecks the handlers at
independent abstract domains. If they ignore too much information, give
the `derive` binding a signature such as `forget :: a -> Nat`. In this
position its variables name the independent indices of the family.
Each ordinary field supplies an interpretation at those indices. Pass
one operation per distinct field domain, starting with bare parameters
in declaration order, then the remaining domains in first occurrence
order. A repeated field reuses the operation. For example, a declaration
with both `a` and `Nat` fields can be compared with
`equal (structure Record) compareA (==)`.

[Every](examples/surface/Every.surface), [Some](examples/surface/Some.surface)
and [Transform](examples/surface/Transform.surface) use the same interface.
They decide how to combine fields, short circuit, or rebuild results.
The compiler has no registry of instances or access to user code that
rewrites files.

## Public and private names

An import finds a sibling `Name.surface` file. Every file has its own
scope. Cyclic imports and ambiguous imported names are errors. Without
an export list, local declarations, constructors, descriptions and
definitions are public, except for the named handlers of `derive`.

[Private](examples/surface/Private.surface) exposes just this interface.

```haskell
export (Edit, keep, set, replace, equalEdit)
```

The [client](examples/surface/Client.surface) can build values and choose
a comparison policy. It cannot match a private constructor or interpret
`structure Edit`. Add `structure Edit` to the exports to permit structural
interpretation. Export a constructor by name, or use `constructor Box`
when the domain is also named `Box`. An exported operation cannot expose
an unexported domain, a hidden description or a private condition.

## Types and requirements

Use equations, local `let` bindings, lambdas, pairs, lists, `case` and
`if`. List patterns include `[]` and `(x:xs)`. Conditions require `Bool`.
`()` has type `Unit`. A signature uses `::` and arrows associate to the
right. Parenthesize an applied data field, as in `Node (Tree a) a (Tree a)`.
Generic operations are static parameters. Products, lists, constructors
and step outputs contain data only.

Recursive groups are checked together, with ordinary rank-one
generalization at definition boundaries. An explicit type variable is
universal. In `pick :: a -> a -> a`, testing `if x` on an argument
would grant an observation of `a` and fails even if every use supplies
a Boolean.

A partial operation can impose a requirement on a whole call. For example,

```haskell
first (x:_) = x
pick b xs d = if b then first xs else d
use xs d = pick (nonempty xs) xs d
```

`first` consumes `NonEmpty a`. The requirement on `pick` is
`b implies nonempty xs`. The guard in `use` discharges it. Passing
`first` to `map` requires a list of nonempty lists. The
[lists example](examples/surface/Lists.surface) also shows `Positive`
as the divisor domain of `%`, `/`, `mod` and `div`.

Use a complete signature to promise admissibility throughout a domain,
or state a narrower contract in a header.

```haskell
divide :: Nat -> Nat -> Nat
divide x y requires y > 0
divide x y = x / y
```

An `ensures` clause takes a predicate on the result, for example
`ensures \r -> r < y` for remainder. The verifier checks declared
top-level promises on symbolic inputs, including arbitrary callback
answers. A use at one convenient value cannot establish a universal
promise. The whole program is checked again after specialization.

A `law` names a Boolean proposition with zero or more universally
quantified parameters. For example, `law cancel n = pred (succ n) == n`
asks the compiler to check every natural number. The checker verifies
the law when it checks its module, including when no program uses it.
Laws are private proof obligations and supply no runtime definitions or
rewrite rules. A failed proof rejects the module.

Use `assert predicate value` for a local proof. It evaluates to the same
value and requires the predicate to hold. A type annotation such as
`(65 :: Char)` also checks a refinement. A `Char` is a Unicode scalar value.
Text literals and `Text` use lists of natural code points. Use `isText`
to check a list from an untrusted source.

## Recursion and representations

Recursive equations can match constructors and call themselves on
subtrees. For arithmetic recursion the checker tries structural descent,
then natural argument projections. [GCD](examples/surface/Gcd.surface)
reports `gcd decreasing argument 2`. A computed measure can be written
explicitly, as in the [measured driver](examples/surface/Measured.surface).
The compiler verifies decreases and retains the rank for fuel analysis.

A recursive `structure Tree` describes one layer. Supply the child
operation last. The [tree example](examples/surface/Tree.surface) uses
the ordinary comparison and transformation libraries for both comparison
and folding.

```haskell
sameTree eq = descend (structure Tree) (visit eq)
visit eq original call here other =
  equal (structure Tree) eq call here (layer (structure Tree) other)
```

`visit` receives `original`, `call`, the current layer, and a changing
argument. The first two operations consume a fresh child type. The
checker rejects calls on the partner tree, a rebuilt parent or a child
already converted back by `original`. `layer` opens one visible layer
and `roll` rebuilds it. Both erase to identity in this representation.

## Boundary and limits

The input to `step` is `((Nat, Nat), (Raw, Raw))`. The sizes come first.
Decode the state and input using `RawPair` and `RawZero`, test `Nat x`
to use a raw variable as a numeral in the successful branch, or use
`readNat fallback x`. Every raw input is admissible. The result is a
pair of new state and output. See [Main](examples/surface/Main.surface).

For generated bindings declare `data Input` and `data Output`, or give
a wire alias such as `wire Output = List Action`. These names describe
the host protocol. Write the conversions at `step`, as in
[Tic-Tac-Toe](examples/tictactoe.surface). A nullary enumeration uses
bare tags. Other host constructors use `(tag, [fields])` with tags
numbered from zero. See [binding generation](README.md#host-bindings-haskell-and-c).

This implementation supports regular direct recursive fields and
structural interpreters with first-order residual operations. Inference
of guarded conditions covers simple equations and binder-free tests.
Some obligations, especially through local binders and higher-order
parameters, are checked at specialization. Give an explicit contract to
publish a stable boundary. The symbolic proof can reject a valid program
when it lacks a necessary fact. Independent callback answers can lose
correlations between repeated calls.

The [design studies](surface-design.md) also explore optional proof
interfaces for laws, traversal permissions, persistence and resource-aware
rewrites. These remain separate experiments. The [CLI tests](test/cli/Typed.hs)
exercise the implemented language on both backends.

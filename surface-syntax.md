# A first pass at concrete syntax

Design experiment, 2026-12-15. This tries the [calculus](surface-calculus.md)
on a small program with three authors. The [.surface files](experiments/surface/syntax)
are inputs to an [experimental checker](experiments/surface/SyntaxStudy.hs)
and its [test driver](experiments/surface/CheckSyntax.hs).
The [command-line compiler](surface-language.md) now supports this fragment
in `.surface` files.

To try these forms, follow the [runnable example](surface-design.md#try-it).
It uses the later [inference rule](surface-mapping.md) that lets the two
field types vary independently.

**Give the result of a derivation an ordinary name.** The most useful
place to stop applying arguments turns out to be *after* choosing a data
declaration and *before* choosing how to interpret its fields.

```haskell
equalEdit = equal (structure Edit)

exact    = equalEdit (==)
byParity = equalEdit parity
```

Here `exact` and `byParity` have the very same signature. On `Set 1` and
`Set 3` they give different answers. A reader can tell which comparison
is in use from the name at the call site. Adding another comparison to
an imported library cannot change the meaning of either definition.

## 1. The data author

Here is all of [Edits](experiments/surface/syntax/Edits.surface).

```haskell
data Edit a = Keep | Set a | Replace a a
```

The checker supplies these constructor interfaces.

```
Keep    : Edit a
Set     : a -> Edit a
Replace : a -> a -> Edit a
```

The proposed form `structure Edit` refers to the declaration's
[open description](surface-structure.md). It selects the type name even
when a constructor has the same spelling. The reference is explicit
because access to a description is a real permission. A library could
print every constructor label. Possessing a value of type `Edit a` alone
should give no such permission.

There is one field operation to supply. The parameter `a` occurs three
times, and every occurrence refers to the same binding. Here is the
equivalent open definition, for readers curious about the translation.

```haskell
editStructure unit both choice named field =
  choice (named "Keep" unit)
         (choice (named "Set" field)
                 (named "Replace" (both field field)))
```

The front end builds this definition once from the declaration. It
preserves the distinction between an empty payload and an opaque field.
The data author never has to anticipate which libraries will use it.

## 2. The library author

Here is all of [Equality](experiments/surface/syntax/Equality.surface).

```haskell
equal = derive unit both choice named

unit _ _ = True
both f g (x,y) (u,v) = f x u && g y v
choice f _ (L x) (L y) = f x y
choice _ g (R x) (R y) = g x y
choice _ _ _ _ = False
named _ f = f
```

The library decides what to do with unequal alternatives, whether to
short-circuit a product comparison and whether names matter. It sees
neither `Edit` nor a particular field comparison. Its two product
components can have different domains.

The proposed prelude binding `derive` has a short implementation.

```haskell
derive u b c n shape = shape u b c n
```

Its **signature** does important work. It asks for the four operations
of [Algebra K](surface-inference.md), so the checker knows which inputs
must work at arbitrary domains. The checker infers `K D = D -> D -> Bool`
from Equality's handlers and rechecks them with independent abstract
domains. The prototype recognizes this binding form directly. Inferring
the higher-rank signature of `derive` from its body remains outside the
experiment.

To see which choices really belong to the library, here is a second
one, [Every](experiments/surface/syntax/Every.surface).

```haskell
every = derive unit both choice named

unit _ = True
both f g (x,y) = f x && g y
choice f _ (L x) = f x
choice _ g (R y) = g y
named _ f = f
```

This time `K D = D -> Bool`. For any visible declaration `T a` in this
fragment the description takes `K a` to `K (T a)`. Substitution gives
both public interfaces.

```
equal (structure T) : (a -> a -> Bool) -> T a -> T a -> Bool
every (structure T) : (a -> Bool) -> T a -> Bool
```

These signatures say what operations the client can supply. A proof
that `equal` preserves equivalence relations, or that `every` tests
every field, needs a separate [law](surface-refinement.md). For example,
a library could give `True` on mismatched tags and still typecheck.

## 3. The client

The [client](experiments/surface/syntax/Client.surface) can name a partial
application or supply everything at once.

```haskell
import Edits
import Equality
import Every

equalEdit = equal (structure Edit)

parity x y = (x % 2) == (y % 2)
positive x = x > 0

exact = equalEdit (==)
byParity = equalEdit parity
valid = every (structure Edit) positive

example = (exact (Set 1) (Set 3), byParity (Set 1) (Set 3))
```

The checker uses the library interfaces and the declaration. The
handlers of the two libraries even have identical local names. None
of those names enter the client's checking environment.

```
equalEdit : (a -> a -> Bool) -> Edit a -> Edit a -> Bool
exact     : Edit Nat -> Edit Nat -> Bool
byParity  : Edit Nat -> Edit Nat -> Bool
valid     : Edit Nat -> Bool
example   : (Bool, Bool)
```

For `Replace 1 2` and `Replace 3 4`, `byParity` runs the chosen comparison
on each corresponding pair. For `Set 1` and `Keep` the mismatch settles
the question before either field comparison runs.

The [wrong callback](experiments/surface/syntax/Bad.surface) illustrates
the benefit of naming the intermediate result. The client writes
`broken = equalEdit positive`. With directory prefixes omitted, the
checker reports

```
Bad.surface:6:10  equalEdit expects a -> a -> Bool
  Bad.surface:6:20  positive supplies Nat -> Bool
```

## 4. Where does a precondition appear?

The last three lines of the client exercise the [callback rule](surface-callbacks.md).

```haskell
dividesTwelve x = (12 % x) == 0
allDivide = every (structure Edit) dividesTwelve
divisors = (allDivide Keep, allDivide (Replace 3 4))
```

The second argument of `%` must be positive. This constrains the field
domain chosen at the application of `every`.

```
dividesTwelve : Positive -> Bool
allDivide     : Edit Positive -> Bool
```

Compare `valid` and `allDivide`. On `Set 0`, `valid` returns `False`.
Calling `allDivide` on that same input would attempt a remainder by
zero. Its interface rules the call out. Both operations accept `Keep`,
which has no fields to check.

In the [failing client](experiments/surface/syntax/BadField.surface),
`broken = allDivide (Replace 3 0)` gives

```
BadField.surface:6:10  allDivide expects Edit Positive
BadField.surface:6:21  Replace argument 2 expects Positive
  0 is not positive
```

Check the constructor result against the expected domain first. That
gives each field its own obligation. Starting with the numeral `3` and
committing to `Edit Nat` too early would lose the precise explanation.
The old parser preserves the position of `Replace` but drops the location
of `0`. A new parser should preserve both.

## 5. What the experiment establishes

Run from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckSyntax.hs
```

The checker reads one nonrecursive declaration with one parameter and
fields of that parameter. It checks one `derive` binding per library,
then checks simple client equations in dependency order. The refinement
fragment handles positive literals and direct requirements on parameters.
The prototype fixes the public exports for these examples. It has no
general module signature syntax or coverage checker for library equations.

The driver builds constructors and the description as syntax trees,
using the sum and product view directly as the internal representation.
The existing compiler specializes the bindings, checks its obligations
and produces core code. A test wrapper supplies four naturals ranging
from 0 to 3. For each of the 256 inputs the evaluator checks all nine
constructor pairs under both comparisons, all three alternatives under
`valid` and the client's closed examples against independent answers.
The driver repeats the test after reordering the constructors and
renaming the parameter. It also checks the two diagnostics, a missing
import, a private helper and a duplicate constructor.

The [module experiment](surface-modules.md) publishes `equalEdit` while
keeping `structure Edit` private. It tests what a client can still
distinguish when the provider changes the representation.

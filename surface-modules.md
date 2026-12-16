# Publishing a derived operation

Design experiment, 2026-12-15. This extends the [syntax study](surface-syntax.md)
with a small module boundary. The [examples](experiments/surface/modules)
run through an experimental checker. The command-line language is unchanged.

**Exporting `Edit` makes a domain available. Exporting `structure Edit`
lets clients interpret the declaration.** Give those permissions separate
names. An author can then derive a comparison privately and let every
client choose its own field comparison.

## 1. The provider chooses what to publish

Here is the [first implementation](experiments/surface/modules/Direct.surface)
of `Edits`.

```haskell
export (Edit, keep, set, replace, equalEdit)
import Equality

data Edit a = Keep | Set a | Replace a a

keep = Keep
set = Set
replace = Replace

equalEdit = equal (structure Edit)
```

The export list names the public bindings. The checker infers their types
and prints the following interface.

```
type Edit a
equalEdit : (a -> a -> Bool) -> Edit a -> Edit a -> Bool
keep : Edit a
replace : a -> a -> Edit a
set : a -> Edit a
```

Here `type Edit a` introduces an abstract domain constructor. The lowercase
operations can construct edits. A client cannot pattern match on them.
That distinction lets a future implementation change how it constructs a
value. The checker needs no special export form for a derived operation.

The [client](experiments/surface/modules/Client.surface) writes

```haskell
import Edits

exact = equalEdit (==)
parity x y = (x % 2) == (y % 2)
byParity = equalEdit parity

example x y = (exact (set x) (replace x x), byParity (set x) (set y))
```

The module author has fixed how edits are traversed. The client still
chooses what it means for two fields to agree. It needs no dependency
on the [Equality library](experiments/surface/syntax/Equality.surface).

What if the client imports a [second library](experiments/surface/syntax/Every.surface)?

```haskell
import Edits
import Every

inspect = every (structure Edit)
```

The checker reports `Inspect.surface:4:28  no visible structure for Edit`.
It gives the same answer for all three providers below. A smaller control
experiment changes `export (Edit, set)` to
`export (Edit, structure Edit, set)`. The very same [inspector](experiments/surface/modules/Inspect.surface)
then checks and runs. Exposing the description lets any library interpret
the shape and labels, including libraries written later.

## 2. What can a client still observe?

Suppose the callback always returns true. The derived comparison now asks
whether two edits have the same constructor. So the client can observe a
partition of values even though it has no constructor names.

This matters when choosing a public comparison. For example, an
implementation might store a cached and an uncached version of the same
logical edit in different alternatives. A comparison derived directly on
those alternatives would expose the cache distinction. If caching is
private, compare the logical edits or supply a hand-written comparison
that ignores the cache.

For our example, the intended contract of `equalEdit p` is this table.
The row supplies the first edit and the column supplies the second.

| | `keep` | `set c` | `replace c d` |
|---|---|---|---|
| `keep` | True | False | False |
| `set a` | False | `p a c` | False |
| `replace a b` | False | False | `p a c && p b d` |

Every entry is an equation using public names. The table makes sense
for **any total binary predicate**. No reflexivity, symmetry or
transitivity assumption is needed.

## 3. Change the representation

The [second implementation](experiments/surface/modules/Reversed.surface)
keeps the export list, import and derivation. Only the following lines change.

```haskell
data Edit a = Change a a | Idle | Write a a

keep = Idle
set x = Write x x
replace old new = Change new old
```

Pair each publicly constructed edit with its counterpart. Mismatched
forms still have different tags. Two `keep` values agree. Comparing two
writes gives `p a c && p a c`, which equals `p a c`. Comparing two
changes gives `p b d && p a c`, which equals `p a c && p b d`.
Each call preserves the direction of its arguments, even for an
asymmetric predicate. This proves the table for both implementations
given the equations of the comparison library. Evaluation order and
cost can change.

Now consider a [third implementation](experiments/surface/modules/Merged.surface)
with the very same inferred public signature.

```haskell
data Edit a = Idle | Change a a

keep = Idle
set x = Change x x
replace = Change
```

Here `set x` and `replace x x` construct the same value. The first
component of `example 1 3` changes from `False` to `True`. No comparison
on that representation can both distinguish those two calls and agree
that `set x` equals itself. The information has already been lost.

The export list determines which observations a client can make. A law
specifies the answers the client can depend on. The prototype infers the
same types in all three cases, so checking the law is a separate task.
The [law experiment](surface-laws.md) lets the author state these
equations once and checks them at each provider before any clients
are known.

## 4. How the boundary works

1. Check a provider with its constructors and description in scope. Use
   the ordinary [family inference](surface-inference.md) for the imported
   library. Collect the inferred signatures of just the exported names.
2. If the description is private, reject any outward signature that
   mentions it. Both `leak = structure Edit` and
   `leak f = f (structure Edit)` fail. The second hides the dependency
   inside a callback argument. The body of `equalEdit` can use the
   description because its public signature needs only `Edit`.
3. Check the client from that interface. Give all uses of one opening
   the same rigid identity and instantiate the field variables afresh.
   [Aliases share the identity](surface-binding.md), independent openings
   do not. Check the outward scope before supplying implementations.
4. At linking, forward only exported names. The earlier compiler exports
   every top-level definition, so the driver generates a small forwarding
   module in its syntax tree. This keeps a private helper from shadowing
   a public import. Specialization can then see the implementation.

## 5. Reproduction and limits

Run from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckModules.hs
```

The [driver](experiments/surface/CheckModules.hs) checks the two clients
once and links the resulting definitions against all three providers.
The [comparison client](experiments/surface/modules/Comparison.surface)
uses distinct field values 0 and 1 on the left, 2 and 3 on the right.
There are four cross-pairs, so it can independently choose the four
answers of `p` in 16 ways. For each choice the core evaluator computes
all nine cells of the table. The first two providers agree in every
case. The third disagrees on 6 of the 16 choices. The executable check
is finite. The argument in section 3 explains the general result.

The [module checker](experiments/surface/Sealing.hs) handles one
nonrecursive, single-parameter declaration per provider, an explicit
one-line export list and simple equations in dependency order. The driver
supplies the module name and selects the implementation. The sharing and
escape tests use [scope checking](experiments/surface/Scope.hs) directly.
Opening multiple providers, contracts, nested modules and an escape
analysis for arbitrary higher-order code remain outside this experiment.

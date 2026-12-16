# Library laws by structural induction

Design experiment, 2026-12-15. This follows [proving the functor laws
once](surface-functor-laws.md). The command-line language is unchanged.

**Let the library author write the equation. Let the description
determine the induction cases.** The same rule proves the functor laws
and equations that connect several independently written libraries.

Here is one useful [library law](experiments/surface/induction/Relations.laws).

```haskell
law p f g x y . equal p (transform f x) (transform g y) = equal (through p f g) x y
```

The [helper](experiments/surface/induction/Helpers.surface) is an ordinary
function on fields.

```haskell
through p f g x y = p (f x) (g y)
```

The left side maps both inputs and compares the results. The right side
compares the original inputs, applying the maps when the comparison
requests a pair of fields. For `keep` versus `replace a b` the comparison
can decide from the alternatives alone. The right side never needs
`g a` or `g b`. The equation establishes agreement of the answers for
total functions. The cost of the two computations is a separate question.

## 1. What does the library author supply?

The [mapping laws](experiments/surface/induction/Mapping.laws) use the
same equation syntax as the [public law study](surface-laws.md).

```haskell
law x . transform identity x = x
law f g x . transform g (transform f x) = transform (compose g f) x
```

Along with the map–comparison equation, the second law file supplies

```haskell
law p f x . every p (transform f x) = every (compose p f) x
law p x . equal p x x = every (diagonal p) x
law p x y . equal p x y = equal (flipped p) y x
```

Here are the remaining helpers used in those equations.

```haskell
identity x = x
compose g f x = g (f x)
diagonal p x = p x x
flipped p x y = p y x
```

Every derived operation in one law uses the same arbitrary description.
The study leaves that argument implicit inside the law file. The
[inferred signatures](surface-mapping.md) distinguish structured values
from field functions. For instance, in the first equation of this study,

```text
f : A -> B       g : C -> D       p : B -> D -> Bool
x : T A          y : T C          through p f g : A -> C -> Bool
```

The shape `T` is shared. The four field domains can all differ. In
particular the last law reverses the arguments of `p`. Omitting
`flipped` would assume symmetry of an arbitrary relation.

## 2. One rule for all six equations

The [checker](experiments/surface/Induction.hs) takes the actual derived
definitions, ordinary helpers and equations. It has no list of operation
names or recognized functor laws. Each equation is proved independently.
A proof of one equation cannot quietly assume another from the same file.

For the map–comparison law, consider these cases.

| Description | What the checker does |
|---|---|
| Field | Both sides reduce to `p (f x) (g y)` by the helper definition. |
| Unit | Both comparisons return `True`. |
| Product | The two sides are conjunctions. Each pair of corresponding conjuncts agrees by the equation for the respective child. |
| Left and left | The two maps retain the left tag. Use the equation for the left child. |
| Right and right | Use the equation for the right child. |
| Left and right | The comparison returns `False` on each side. |
| Right and left | Check this case separately. There is no symmetry assumption. |
| Named | Apply the actual naming handlers to an opaque label and use the equation for the payload. |

For a product, write the inputs as `(a,b)` and `(c,d)`. The checker
assumes the proposed equation at `a,c` in the left child and at `b,d`
in the right child. Each assumption concerns a strictly smaller
description. It has no assumption about the enclosing product. For
a mixed pair of tags neither child has both inputs, so neither
assumption is available.

The checker evaluates the handlers on symbolic values. Calls on
children retain the child identity, operation, field action and
ordered arguments. It compares field actions by evaluating them on
fresh formal arguments. In particular `f` and `g` cannot become
interchangeable just because their types happen to coincide.
Boolean conjunctions use the [existing symbolic representation](experiments/surface/Symbolic.hs).
Only a child equation between individual Boolean atoms permits
replacing one atom with the other inside a conjunction.

For `n` independently quantified structured inputs there are `2^n`
sum cases plus field, unit, product and naming. The six equations
generate 40 obligations in total. This count is independent of the
number of declarations that later use the proof.

## 3. Which mistakes does each law catch?

Change [Every](experiments/surface/syntax/Every.surface) to
[ignore the second component](experiments/surface/induction/FirstOnly.surface).

```haskell
both f _ (x,_) = f x
```

Surprisingly, this still commutes with mapping. Both sides of the
map–predicate law check the same subset of fields. The equation
relating `every` to `equal` fails at the product case.

Take `x = replace 3 0` and `p a b = a > 0`. Then `equal p x x` checks
both positions and gives `False`. The changed `every (diagonal p) x`
checks only the first and gives `True`. Which fields a library visits
is a different promise from how it composes with a map.

A [biased comparison](experiments/surface/induction/Biased.surface)
accepts a left alternative against a right one and rejects the reverse.
The checker reports `choice L R` for the equation with `flipped`. The
earlier [incomplete map](experiments/surface/functor/Incomplete.surface)
fails at `choice R`. Failure to establish an equation can also mean the
proof fragment is too weak. A concrete counterexample settles the
specific cases above.

## 4. From a proof to a client

The opaque proof retains the checked definitions, signatures and
equations. The driver can instantiate both sides at an ordinary
declaration or a [verified public view](surface-views.md). In the latter
case the operation signature tells the checker where to insert conversions.

* Project each structured argument.
* Leave the field action alone.
* Rebuild a structured result. Return a Boolean result directly.

For example, the abstract comparison projects both inputs. When one
input is a mapped value, the adjacent `project (rebuild v)` cancels.
An equation returning an abstract input unchanged also uses
`rebuild (project x) = x`. These two verified equations justify the
translation by induction on the expressions in a law. Field actions
are restricted to helpers and field parameters so they are unchanged
by the translation.

This route generates applications of the verified operations. It
does not grant the same laws to an arbitrary handwritten wrapper
with a matching type. The [earlier experiment](experiments/surface/FunctorLaw.hs)
checks a particular kind of handwritten wrapper separately.

## 5. Reproduction and limits

Run the [driver](experiments/surface/CheckInduction.hs) from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckInduction.hs
```

The driver proves all six equations before reading a data declaration.
It then compiles both sides from the law files and [executes them](experiments/surface/StudyHosts.hs)
on 441 input pairs for each of two ordinary constructor orders and two
abstract providers. Reversed has duplicated and reordered fields.
Merged uses its smaller view in which `set x` denotes `replace x x`.
The four Boolean equations also have an independent reference on
ordered lists of fields.

The proof engine is still experimental Haskell code. It supports
finite nonrecursive descriptions, fully applied operations with one
field action, structured or Boolean results, application-only helpers
and the existing positive conjunction fragment. It enumerates every
sum assignment and tries only the child hypotheses described above.
Library authors supply equations, with no facility for arbitrary
proof scripts or source transformations.

[When should a library equation change the program?](surface-fusion.md)
compiles both sides of the map–comparison law. The study checks how
short circuiting affects preconditions and shows why a caller's time
and space promises can favor different implementations.

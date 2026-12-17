# Algebra in the surface language

Use `import Algebra` for the [interfaces and algorithms](lib/Algebra.surface).
Add `import AlgebraInstances` to choose from the [checked implementations](lib/AlgebraInstances.surface).
These modules ship with the compiler. A
sibling source file takes precedence over a bundled module of the same name.

## One polynomial, two meanings

The [polynomial example](examples/surface/Polynomial.surface) evaluates
`1 + 2x + 3x²`. The coefficients start with the constant term.

```haskell
import Algebra
import AlgebraInstances

evaluate :: Semiring a -> a -> a
evaluate r x = polynomial r x (map (fromNatural r) [1,2,3])
```

At `x = 3`, `evaluate naturals 3` gives 34. In the field with two
elements, the coefficients become `[True,False,True]` and 3 becomes
`True`. The same code gives `False` because 1 + 1 is 0 in that field.

```sh
newlang types lib/Algebra.surface
newlang check lib/AlgebraInstances.surface
printf '0\n1\n2\n3\n' | newlang stream examples/surface/Polynomial.surface
printf '0\n1\n2\n5\n10\n' | newlang stream examples/surface/Fibonacci.surface
```

The [Fibonacci example](examples/surface/Fibonacci.surface) uses `pow`
with two-by-two matrices. It prints 0, 1, 1, 5 and 55. Its multiplication
depends on factor order. The same exponentiation algorithm works for
numbers because it requires only a multiplicative monoid.

## Choosing a constraint

The [prelude](prelude.md) supplies `Semigroup`, `Monoid`, `Commutative`
and `CommutativeMonoid`. It also includes `addition`, `multiplication`,
`fold`, `mapFold`, `foldNonEmpty`, `prefixes` and `repeatCombine`.
The original interface modules re-export those same interfaces.
See [interface inheritance](surface-language.md#adding-laws-and-combining-parents)
for how a stronger implementation supplies a weaker interface.

| Operations or laws needed | Interfaces |
| --- | --- |
| One binary operation | `Magma`, `IdempotentMagma`, `UnitalMagma` |
| Associativity, then optional identity or commutativity | `Semigroup`, `Monoid`, `Commutative`, `CommutativeMonoid` |
| Idempotent associative operation | `Band`, `Semilattice`, `BoundedSemilattice` |
| Left and right cancellation | `CancellativeSemigroup`, `CancellativeMonoid` |
| Unique left and right solutions | `Quasigroup`, `Loop` |
| Inverses in a monoid | `Group`, `AbelianGroup` |
| A second operation | `MultiplicativeSemigroup`, `MultiplicativeMonoid`, `CommutativeMultiplication` |
| Distributivity and zero | `NonUnitalSemiring`, `Semiring`, `CommutativeSemiring`, `IdempotentSemiring` |
| Additive inverses | `Rng`, `Ring`, `CommutativeRing`, `BooleanRing` |
| Nontriviality and no zero divisors | `Domain`, `IntegralDomain` |
| Multiplicative inverses away from zero | `DivisionRing`, `Field` |
| Closure or a Lie bracket | `KleeneAlgebra`, `LieRing` |
| Meet and join | `MeetSemilattice`, `JoinSemilattice`, `Lattice` |
| Top or bottom elements | `BoundedMeetSemilattice`, `BoundedJoinSemilattice`, `BoundedLattice` |
| Modular and distributive laws | `ModularLattice`, `DistributiveLattice`, `BoundedDistributiveLattice` |
| Complements and implication | `ComplementedLattice`, `BooleanAlgebra`, `HeytingAlgebra` |

`Commutative` includes associativity. `Ring` has a multiplicative unit.
Use `Rng` when a unit is unnecessary. `Domain` permits noncommutative
multiplication, and `IntegralDomain` adds commutativity. A `Field`
inherits both `IntegralDomain` and `DivisionRing`.

## Choosing an implementation

| Carrier | Implementations | Meaning |
| --- | --- | --- |
| `Nat` | `addition`, `multiplication`, `largest`, `smallest` | Different ways to combine values. `smallest` has no identity on all naturals. |
| `Nat` | `naturals`, `minMax` | Ordinary semiring and distributive lattice |
| `Bool` | `xorGroup`, `xorLoop` | Exclusive or with inversion or explicit division |
| `Bool` | `bits` | Field of two elements with XOR and AND |
| `Bool` | `reachability` | Kleene algebra with OR, AND and reflexive closure |
| `Bool` | `logic`, `material` | Boolean algebra and Heyting algebra |
| `((Nat,Nat),(Nat,Nat))` | `matrices` | Two-by-two matrices stored by row |

For example, `fold addition [2,3,4]` gives 9, `fold multiplication [2,3,4]`
gives 24 and `fold largest [2,3,4]` gives 4. `foldNonEmpty smallest`
accepts a nonempty list. The caller chooses every implementation.

## Operations

* Use `fold`, `foldNonEmpty`, `mapFold`, `prefixes` and `repeatCombine`
  for a single operation. `leftDivide g x z` solves `x * y = z` for y.
  `rightDivide g z y` solves it for x. `conjugate g x y` computes
  `x y x⁻¹` and `commutator g x y` computes `x y x⁻¹ y⁻¹`.
* The additive methods of a ring are `combine`, `empty` and `inverse`.
  The library also spells them `plus`, `zero` and `negate`. Multiplication
  uses `times` and `one`. Use `pow` for binary exponentiation and
  `fromNatural` for repeated addition of one.
* `dot` returns `Nothing` for lists of different lengths. On pairs use
  `add2`, `scale2` and `dot2`. For matrices use `apply2`, `addMatrix2`,
  `multiplyMatrix2`, `identityMatrix2`, `transpose2` and `determinant2`.
  Only the determinant requires a commutative ring.
* `meetAll` and `joinAll` return top and bottom on empty inputs.
  `difference`, `symmetricDifference` and `pseudoComplement` use
  complement or implication.

## Division and guards

`===` and `!==` state equality and inequality in a proof. They grant
no runtime test. For example, a generic right inverse law can be used
only with evidence about the divisor.

```haskell
import Algebra

law restore f x y requires y !== empty f =
  times f (times f x (reciprocal f y)) y === x
```

Removing the premise fails verification. Multiple premises are
comma-separated and must all hold under one substitution. Generic laws
use the public method names. The checker can expand simple definitions
in the current module. It has a finite search budget.

`reciprocal` is total with `reciprocal f (empty f) === empty f`.
`divideOrZero` uses this convention. `divideMaybe f isZero` accepts
an explicit zero test and returns `Nothing` when that test succeeds.
For `bits` the zero test is `not`.

The library currently covers interfaces with **one abstract carrier**.
Vector and matrix operations use products or lists of that carrier.
A general module or vector space with independent scalar and vector
types would need an interface with multiple carriers.

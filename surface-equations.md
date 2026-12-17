# A small calculus for interface equations

**Attach each use of a law to a witness. Let the rest of the equation
mention any well-typed inputs.** This one change admits useful mixed
equations while keeping two implementations of the same type distinct.

The [compiler](src/Surface/Typed/Calculus.hs) checks unconditional
client equalities using the [proof checker](src/Surface/Typed/Proof.hs)
in [spec section 9.16](spec.txt). Try the [monoid](examples/surface/Monoids.surface)
and [nested mapping](examples/surface/Lawful.surface) examples.

## Two monoids, one assumption

Compare these three claims with `m` and `n` ranging over monoids on the
same carrier.

```haskell
law twoUnits m n = combine m (empty m) (empty n) === empty n
law twoSteps m n x = combine m (empty m) (combine n x (empty n)) === x
law wrongUnit m n x = combine m (empty n) x === x
```

The first claim uses only `m.left`. Its statement is universal in `x`,
so substitute `empty n` for `x`. The proof needs no law of `n`. In the
second claim, first use `m.left`, then `n.right`. The checker replays
both proofs. Taking away `n.right` leaves the first proof intact and
blocks the second.

The third claim fails. Set `m = multiplication`, `n = addition` and
`x = 3`. It would say `0 * 3 = 3`. The compiler accepts the first two
claims and rejects the third.

## Four forms of proof

Write `Γ ⊢ s = t : A` when both sides have type `A` under the same
bindings and available laws. The terms are typed variables,
constants and applications. A method constant identifies the selected
operation **and** the witness supplying it. Type variables and term
variables in a goal are rigid. The only matchable variables belong to
the universally quantified rule being applied.

| Certificate | What replay checks |
| --- | --- |
| `Same` | Both sides are the same typed term after definitional reduction. |
| `Cong p q` | For `f x = g y`, check `p` for `f = g` and `q` for `x = y` at their respective types. |
| `Point p` | For `f = g : A -> B`, introduce a fresh rigid `z : A` and check `p` for `f z = g z : B`. |
| `Use side key p q` | Choose an end of the goal. Instantiate one named law of one witness. Check `p` from the chosen end to the instantiated left side and `q` from the instantiated right side to the other end. |

`Use` combines instantiation, symmetry of the goal and transitivity in
one certificate. Replay reconstructs the substitution, checking types
and repeated variables consistently. Search may suggest that the
callback it found equals the one a law requires. The first subproof
must still establish that equality. Replacing that subproof with
`Same` fails on nested identity.

The checker introduces the variable for `Point` itself. The certificate
cannot choose a convenient argument. For example, an idempotent operation
satisfies `combine m x x = x`. That proof fails when replay tries to use
it to show `combine m x = id`. The latter needs `combine m x z = z` at
an independent `z`. Taking the minimum of two naturals illustrates the
difference.

This rule concerns pointwise results of total functions. It grants no
runtime comparison, equality of costs or permission to rewrite a
program's execution. The compiler reduces saturated `id` and `compose`
according to their checked prelude definitions. It verifies those
definitions before using the reductions. It does not interpret arbitrary
source lambdas as rewrite rules.

## How composition falls out

The [composition argument](surface-composition.md) uses equations
between functions. The [prelude](lib/Prelude.surface) states the
original laws pointwise.

```haskell
law identity xs = fmap id xs === xs
law composition p q xs = fmap q (fmap p xs) === fmap (compose q p) xs
```

Let `F` and `G` abbreviate `fmap outer` and `fmap inner`. The nested
operation maps `h` with `F (G h)`. Consider its composition obligation.

```text
F (G q) (F (G p) xs) = F (G (compose q p)) xs
```

1. Use outer composition at `G p`, `G q` and `xs`. The new left side is
   `F (compose (G q) (G p)) xs`.
2. By congruence the remaining callback equality is
   `compose (G q) (G p) = G (compose q p)`.
3. Apply both to the same fresh `z` and unfold the application of
   `compose`. This gives `G q (G p z) = G (compose q p) z`.
4. Use inner composition.

Identity takes the opposite order. To apply outer identity to
`F (G id) xs`, first justify `G id = id` by checking inner identity at a
fresh argument. Both orders work without a special rule for nested maps.
The [Lawful example](examples/surface/Lawful.surface) checks both
pointwise and function forms of these equations.

## First fix the claim, then expand the methods

This is a valid ordinary function.

```haskell
unchanged :: Functor f -> (a -> b) -> f a -> f a
unchanged m h xs = xs
```

Suppose we try it as `fmap`. If we substitute its body first, both sides
of composition become `xs`. That calculation loses the requirement
that the result have type `f c` for independent `a`, `b` and `c`.
The compiler first checks the method against the advertised signature.
`unchanged` fails because it returns `f a` even when the callback
changes the element type.

## Compiler boundary

The compiler fixes the types of client parameters after inference. It
identifies a method by its original selector and the implementation
supplying it, including through a checked parent view. For a builder
such as `productMonoid m n`, the builder name and ordered implementation
arguments identify the result. Its public type must fix the carrier
once the arguments are known. The proof uses only its published laws.

Local helpers with one clause, variable parameters and no contract can
unfold when supplied with all their arguments. Selected methods can
stay partially applied. For example, `fmap m (combine n (empty n)) === id`
first needs a proof that `combine n (empty n) === id`. It obtains that
proof pointwise, then uses the identity law of `m`.

Search works from either end, preferring the smaller side as the
result of a scalar rewrite. A failed search can mean the strategy
ran out of moves. Replay uses the same fixed rules as search. The
compiler discards certificates before specialization. For
[proof-directed optimization](surface-language.md#optimizing-maps) it
can retain the name and shape of a successfully replayed mapping
equation to propose an alternative step. The existing
carrier, product and mapping checkers can still establish equations
independently. Providers, structural induction, predicates, guards and
inequalities keep their existing checks.

The [proof checker](src/Surface/Typed/Proof.hs) limits each side to
512 syntax nodes and 8,192 nodes across the attached types. The
compiler gives search 512 goals and replay accepts at most 512 proof
nodes.

## Check the examples

```sh
newlang check examples/surface/Monoids.surface
newlang check examples/surface/Lawful.surface
cabal test cli-test
```

The [typed CLI tests](test/cli/Typed.hs) accept `twoUnits`, `twoSteps`
and the partially applied identity `combine m (empty m) === id`.
They also reject a unit from the wrong monoid, a builder with reversed
arguments and a composition that mixes two mapping implementations.

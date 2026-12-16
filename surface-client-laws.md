# What can a client prove from public laws?

Design experiment, 2026-12-15. This follows [checking public equations](surface-laws.md).
The new [client checker](experiments/surface/LawClient.hs) receives a verified
interface, client definitions and claims. It has no argument for the
provider's implementation or the generic library.

**Keep coverage a separate, optional promise.** The nine comparison
equations suffice to reason about edits built with `keep`, `set` and
`replace`. They leave open whether every edit has one of those forms.
There is a working example where that distinction changes the answer.

## 1. Proofs without opening the module

Consider this [client claim](experiments/surface/modules/Questions.laws).

```haskell
law p x y . equalEdit p (replace x x) (replace y y) = equalEdit p (set x) (set y)
```

Applying two [published equations](experiments/surface/modules/Edits.laws)
leaves `p x y && p x y` on the left and `p x y` on the right. The terms
agree because the predicate is pure and total. The client needs no
knowledge of the field domain, the predicate's definition or the
representation of edits.

An arbitrary edit can even occur in a claim that needs no case analysis.
Here is part of [Questions.surface](experiments/surface/modules/Questions.surface).

```haskell
always x y = True
sameForm = equalEdit always
```

The following equation holds for any `e`. The first comparison settles
the conjunction.

```haskell
law e x . sameForm (set x) keep && sameForm e (set x) = False
```

Use a published equation by matching its left side against an existing
call. Only the equation's variables may be filled in. An unknown client
input `e` cannot be made to match `set x` by guessing its shape. A
variable repeated in an equation must match the same term each time.
For instance, a promise about `set x` compared with itself says nothing
about `set x` compared with an independent `set y`.

## 2. A client that needs more

The rest of the client asks whether an edit has one of the familiar
forms. The sample supplies a field of the right type. Its value is
irrelevant to `always`.

```haskell
recognised e sample =
  if sameForm e keep then True
  else if sameForm e (set sample) then True
  else sameForm e (replace sample sample)
```

Compare these two claims.

```haskell
law x y . recognised (replace x y) x = True
law e x . recognised e x = True
```

In the first claim the three tests reduce to `False`, `False` and
`True`. The second claim stays open. To see why, add one private
alternative to the [original provider](experiments/surface/modules/Direct.surface).

```haskell
data Edit a = Keep | Set a | Replace a a | Reset
```

This [extended provider](experiments/surface/modules/Extended.surface)
exports exactly the same operations and proves all nine equations.
A host inside the provider's scope can supply `Reset` to the client.
The compiled recogniser returns `False`. The client never learns the
name `Reset`. Its diagnostic is simply `no public coverage for e`.

This example distinguishes an arbitrary argument of the advertised
domain from a value a particular client can build unaided. It does not
assert that a client with just the three builders can manufacture the
fourth form.

## 3. A proposed coverage declaration

```haskell
covers Edit = keep | set | replace
```

Read this [declaration](experiments/surface/modules/Edits.cover) as
a promise that for every field domain `A`, every value of `Edit A` is
the result of at least one listed operation on some arguments in `A`.
The operation signatures give the number and domains of those arguments.

The promise justifies proof by cases. It implies neither uniqueness of the
arguments nor disjointness of the images. It supplies no executable way
to recover the arguments. Permission to call `structure Edit` remains
a separate [export decision](surface-modules.md).

For a claim about `e`, prove the claim separately after substituting
`keep`, `set u` and `replace v w` for **every** occurrence of `e`, with
fresh arbitrary fields in each branch. Do this only if the direct proof
left an obligation. The checker derives the following results.

| Client claim | Equations alone | With coverage |
|---|---|---|
| `recognised (replace x y) x = True` | Proved | Proved directly |
| `recognised e x = True` | Open | Proved in 3 cases |
| `sameForm e e = True` | Open | Proved in 3 cases |
| `sameForm e f = sameForm f e` | Open | Proved in 9 cases |
| `equalEdit p e e = True` for arbitrary `p` | Open | Open |

The last claim needs a property of `p`. In the `set` branch it reduces
to `p u u = True`. A constant false predicate refutes it. An unresolved
obligation alone is not a counterexample.

## 4. Checking coverage at the provider

The [provider checker](experiments/surface/PublicLaw.hs) evaluates each
public builder once on distinct symbolic fields. It checks that each
private alternative is obtained with an arbitrary payload. In this
fragment a permutation of the fields suffices. Repeating or dropping a
field falls outside the accepted proof rule. More general surjective
functions could require a different proof.

| Provider | Nine equations | Coverage | Reason |
|---|---|---|---|
| [Direct](experiments/surface/modules/Direct.surface) | All proved | Proved | Each builder supplies its whole payload |
| [Permuted](experiments/surface/modules/Permuted.surface) | All proved | Proved | Reversing the two inputs still reaches every pair |
| [Reversed](experiments/surface/modules/Reversed.surface) | All proved | Rejected | `set x = Write x x` cannot produce `Write 0 1` |
| [Extended](experiments/surface/modules/Extended.surface) | All proved | Rejected | No builder produces `Reset` |

The two rejections teach different lessons. The recogniser fails on
`Reset`. It **succeeds** on `Write 0 1` because `sameForm` ignores
fields. A client asking only for recognition would be demanding more
than it needs by insisting on full coverage.

The [representation invariant experiment](surface-generated.md) lets the
author of Reversed restrict the public domain to values obtained from
the builders. It checks every export and tests an invalid write on a
client that can distinguish the two copies.

## 5. Reproduction and limits

Run from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckClients.hs
```

The [driver](experiments/surface/CheckClients.hs) checks the proofs above,
withholds an equation, tests repeated variables and invalid coverage
declarations, and exercises a unary predicate on a separate `Box` module.
It also runs the recogniser through the existing compiler and core
evaluator. Only the test host supplies private values.

The prototype uses a separate law file and optional coverage file.
Publication fails if a requested promise fails. The client receives
the public signatures, checked equations and any certified builder
names and arities. The proof pass orients a restricted class of
observation equations whose right sides contain Boolean constants,
calls of the supplied predicate and conjunctions. It unfolds simple
client helpers and splits only whole abstract inputs to a claim.
Several independent inputs can multiply the number of proof cases.
There is no runtime case split or change to the production compiler.

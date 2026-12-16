# What can a caller learn from either answer?

Design experiment, 2026-12-15. This follows [inferring a fact about
success](surface-success.md). The command-line language is unchanged.

**Check a call before using its answer. Then check each continuation
with the facts promised for that answer.** This one rule handles
conjunction, disjunction and conditionals. The library can promise
different things about True and False without specifying exactly when
either answer occurs.

## A choice between two potentially illegal calls

Here is a [predicate](experiments/surface/answers/Larger.surface)
on natural numbers. It accepts any pair except two zeros.

```haskell
choose a b requires a + b > 0
choose a b = a > b
```

If the answer is True, `a` is positive. If the answer is False, then
`a ≤ b`. Since at least one argument is positive, `b` is positive.
The following contract expresses exactly the two implications we need.

```haskell
choose a b requires a + b > 0
           ensures \ok -> if ok then a > 0 else b > 0
```

This is a useful abstraction of a choice. When both arguments are
positive, either answer is permitted. For example, a [second
implementation](experiments/surface/answers/First.surface) always
chooses the first positive argument. At `(1,2)` it answers True
while the comparison answers False. Both satisfy the contract.

A [client](experiments/surface/answers/Client.surface) supplies the
predicate to a library operating on abstract boxes.

```haskell
trial x y =
  if x + y > 0 then route choose (box x) (box y) (box 0) else False
```

The only fact we need about `route` is its [ordered equation](experiments/surface/answers/Observations.laws).

```haskell
law p a b c . route p (box a) (box b) (box c) = if p a b then p a c else p c b
```

The initial guard justifies `choose x y`. The next two calls each
have a zero argument.

| Earlier answer | What the client learns | Next call | Requirement |
|---|---|---|---|
| True | `x > 0` | `choose x 0` | `x + 0 > 0` |
| False | `y > 0` | `choose 0 y` | `0 + y > 0` |

Neither later requirement follows from the initial guard alone.
The proof uses only the public contract and the ordered equation.

## One rule for the calculus

For a predicate `p` write `D u` for its requirement on the argument
tuple `u`. Write `T u` and `F u` for necessary conditions on receiving
True and False. A missing condition means `True`. Let `K₁` and `K₀`
be the rest of the computation following the respective answers.

```text
Γ                         ⊢ D u
Γ, D u, p u = True,  T u  ⊢ safe K₁
Γ, D u, p u = False, F u  ⊢ safe K₀
────────────────────────────────────────────────
Γ                         ⊢ safe (if p u then K₁ else K₀)
```

The arguments must themselves be safe to evaluate. The two lower
branches of the computation have separate obligations. A returning
constant has no further callback obligations.

| Expression | True continuation | False continuation |
|---|---|---|
| `p u && e` | `e` | Return False |
| `p u || e` | Return True | `e` |
| `if p u then e else f` | `e` | `f` |

Recording the actual answer matters even when `T` and `F` say
nothing. Consider this [additional case](experiments/surface/answers/Boxes.surface)
with `c = 0`.

```haskell
if p a b then (if p a b then True else p c c) else False
```

The same pure predicate on the same arguments must give its earlier
answer. The call on two zeros is unreachable. The repeated request
still counts as a call. The checker proves this case with both
result facts withheld.

Conversely, the two facts cannot justify their own call. At `(0,0)`
both necessary conditions are false. It would be unsound to discard
both branches and conclude safety. The first premise rejects the call.

## Inferring the facts

The [predicate checker](experiments/surface/Success.hs) starts from
the public requirement `D a b`. For each answer independently, it
tries the three other ways of filling the two argument positions from
the two parameters.

| Candidate | Interpretation for this predicate | Proof outcome |
|---|---|---|
| `D b a` | `b + a > 0` | Already known before the call |
| `D a a` | `a + a > 0` | Follows from True |
| `D b b` | `b + b > 0` | Follows from False |

The compiler proves the last two inequalities directly. Over natural
numbers they simplify to the conditions in the contract above. The
checker first establishes safety of the implementation, omits facts
already implied by the requirement, and verifies the combined
postcondition. A library can withhold either implication independently.

There is no rule that turns the absence of a True fact into a
False fact. When both inputs are positive, both necessary conditions
hold. A caller cannot use them to predict the answer.

## How much does the client need?

The [law parser](experiments/surface/PublicLaw.hs) now accepts `||` and
`if` in addition to `&&`. The [order checker](experiments/surface/OrderLaw.hs)
checks the public equations and records the possible sequences of
requests and answers. The [client checker](experiments/surface/Answers.hs)
joins common prefixes of those sequences into a decision tree. At a
request it asks the ordinary compiler to check the precondition and
each permitted continuation. Pairing the branch proofs forces both
obligations to be checked independently. The proof tree is discarded.

For the same arguments `x`, `y`, `0` and the same initial guard, the
driver varies which implications are visible.

| Public observation | True fact alone | False fact alone | Both |
|---|---|---|---|
| `p x y && p x 0` | Pass | Fail | Pass |
| `p x y || p 0 y` | Fail | Pass | Pass |
| `if p x y then p x 0 else p 0 y` | Fail | Fail | Pass |

Both failures in the last row have concrete witnesses.

* With only the True fact, an implementation that always returns
  False is admissible. At `(1,0)` the client next asks for `(0,0)`.
* With only the False fact, an implementation that always returns
  True is admissible. At `(0,1)` the same illegal request follows.

The ordinary compiler rejects the original program with each of
these replacements. A diagnostic from the separate check identifies
the public calls involved, for example `choose a b = False, choose c b`.

## Scope and decision

The rule relies on the [earlier argument for partial predicates](surface-guarded.md).
Each legal request permits using its answer to check the next one.
A first illegal call would therefore occur on a prefix that the
proof already checked. Strict field arguments retain their own
obligations even if the library never visits those fields.

The prototype handles a binary predicate on naturals, one observation
with an optional input guard, and finite ordered laws. It remembers
repeated questions on identical public variables. Distinct variables
can become equal at a call site, so the checker may consider extra
paths. The number of paths can still grow exponentially. The private
implementations are checked independently and the original program
is compiled with the ordinary compiler.

For safety, the client in this example needs to know **under what
conditions each call can occur**. The [permissions study](surface-permissions.md)
checks that weaker interface and admits providers that reorder independent
requests or reuse an earlier answer.

## Reproduce

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckAnswers.hs
```

The [driver](experiments/surface/CheckAnswers.hs) checks five ordered
equations, including mixed connectives and repeated questions. It
also compiles the original clients with both predicates and checks
810 executions on pairs from 0 through 8. The symbolic client proofs
range over arbitrary natural inputs.

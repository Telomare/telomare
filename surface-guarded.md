# When does a callback precondition have to hold?

Design experiment, 2026-12-15. This follows [ordered public equations](surface-order.md)
and [guarded obligations](surface-contracts.md). The command-line
language is unchanged.

**Prove the precondition before each call, using only what is known
when that call is reached.** A library can give a caller enough
information to do this without disclosing how it stores or traverses
the data.

Consider this [client](experiments/surface/guarded/Factor.surface).

```haskell
factor n d requires d > 0
factor n d = n > 0 && mod n d == 0

trial x = equalEdit factor (replace x 12) (replace 1 x)
```

The [host](experiments/surface/StudyHosts.hs) supplies an arbitrary
natural `x`. In particular, `x` can be zero. The second field on the
right is a perfectly good natural and a potentially illegal divisor.

One [public equation](experiments/surface/modules/Edits.laws), checked
with calls to `p` preserved, settles the question.

```haskell
law p a b c d . equalEdit p (replace a b) (replace c d) = p a c && p b d
```

The caller needs to justify `factor x 1 && factor 12 x`.

1. The divisor of the first call is 1. Its precondition holds.
2. A false answer ends the comparison.
3. A true answer implies `x > 0` by the definition of `factor`. This
   establishes the precondition of the second call.

At zero the result is False. At a positive input the result says
whether `x` divides 12. No new test of the divisor is needed.

There is an important asymmetry here. The first call cannot use its
own result to justify its precondition. Even though `factor 0 0` would
stop at `n > 0` if we ignored its contract, the call is illegal.

## A rule for the calculus

Write `D a c` for the requirement of `p a c`. Once the builder arguments
have been evaluated, the equation above gives two obligations.

```text
Γ                         ⊢ D a c
Γ, D a c, p a c = True    ⊢ D b d
```

In the second judgment the fact about the answer is available because
the first obligation has already been met. More generally, walk the
public computation in evaluation order. At each request prove the
predicate's requirement, then add the corresponding result facts to
each successor branch. A branch with no requests adds no callback
obligations.

This uses the ordinary rule for conditionals. A comparison, a unary
test of all elements and a hand-written conditional can share it.
The additional question is what justifies using the public computation
in place of a hidden implementation for this proof.

## Why an equation about total predicates suffices

The [order checker](experiments/surface/OrderLaw.hs) proved the equation
only for total predicates. Applying it directly to a partial predicate
would assume the conclusion. Instead, fix the input and reason as follows.

1. Prove the right side safe with the actual predicate, using the
   guarded obligations above.
2. In the mathematical argument, extend the predicate to a total
   function by choosing False outside its domain. The right side asks
   only legal questions, so its calls and result are unchanged.
3. Apply the ordered equation to this total function. The hidden
   implementation now has exactly the same calls, all legal.
4. Restore the original predicate. If there were a first illegal
   call, every earlier call would have returned the same answer as
   the extension. The implementation would therefore make that same
   illegal request with the extension, contradicting step 3.

The extension exists only in the proof. It introduces no fallback
answer in the program. This argument uses purity, termination on legal
inputs and the restriction that the library can learn about the
predicate only by applying it. The predicate in the experiment takes
all its arguments before executing its body.

For safety alone, exact order is a stronger promise than necessary.
The proof needs every actual request to be legal. It could tolerate a
library that skips a redundant legal call. Exact order is useful here
because it is already checked and also supports reasoning about cost.

## What the client checker does

The [prototype](experiments/surface/Guarded.hs) takes a sealed ordered
interface, the client and its host. It gets no library handlers, private
constructors or provider body. It matches the public call to one
certified equation and builds a helper for the existing compiler's
proof pass. For the example the helper is equivalent to

```haskell
check p a b c d = p a c && p b d
trial x = check factor x 12 1 x
```

Keeping the actual fields as **strict arguments** matters. Consider
changing the client to

```haskell
trial x = equalEdit factor (replace x (mod 12 x)) (replace 1 1)
```

At zero the first comparison will fail. But building the first
`replace` already requires `mod 12 x`. Substituting the expression
directly into the second branch would make the program appear safe.
The helper preserves this obligation and the compiler rejects the
client. Even comparing `set (mod 5 0)` with `keep` fails, although
the comparison calls no predicate at all.

The checker discards the helper after verification. The driver
independently compiles the original program with its real provider.
The implementation retains its own evaluation and cost program.
An equation checked for answers alone cannot be used here.

## Results

| Public calls in order | Verdict | Reason |
|---|---|---|
| `factor 0 1 && factor 12 0` | Accept | The first call fails its test legally. |
| `factor 1 1 && factor 12 0` | Reject | The second call is reached. |
| `factor x 1 && factor 12 0` | Reject | The first call can succeed. |
| `factor 0 0 && factor 12 1` | Reject | The first call already violates its contract. |
| `factor x 1 && factor 12 x` | Accept | Success establishes the next requirement. |
| `factor 12 x && factor x 1` | Reject | Zero is possible at the first call. |

The last two rows are the same client with different public promises.
A [right-first library](experiments/surface/use/RightFirst.surface)
on the ordinary layout satisfies all nine value equations. Its
[actual ordered equation](experiments/surface/guarded/Reverse.laws)
leads the client checker to reject the example. The same library on
the [permuted layout](experiments/surface/modules/Permuted.surface)
restores the original public order and passes.

The same checker handles a unary predicate `small d` which requires
`d > 0` and returns `d < 3`. For a two-field box, testing `x + 3`
before zero is safe for every natural `x`. Testing `x + 1` before
zero is unsafe. No rule mentions either data type.

## Scope and next question

This experiment handles one imported interface, a named predicate on
natural arguments, one client observation and a host. The public law
must use each field variable once in the builders on the left. Its
right side may use Boolean constants, conjunctions and calls to the
predicate on those fields. The checker validates the predicate's
arity and the field expressions even for skipped calls. It requires
a matching ordered law. Missing evidence leaves the proof open.

The proof here still sees the client's predicate body.
[What does a successful callback tell its caller?](surface-success.md)
infers the implication that a true answer entails `n > 0` and checks
the same client with both imported implementations hidden.

## Reproduce

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckGuarded.hs
```

The [driver](experiments/surface/CheckGuarded.hs) checks the symbolic
example at arbitrary natural inputs, checks the rejection cases and
executes the original compiled program on two private layouts. Each
run covers 0 through 32 and one non-numeral tree. Expected rejection
diagnostics precede the final success message.

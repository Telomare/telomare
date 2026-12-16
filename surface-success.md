# What does a successful callback tell its caller?

Design experiment, 2026-12-15. This follows [guarded callback
preconditions](surface-guarded.md). The command-line language is unchanged.

**A caller can know enough to make the next call safely without
knowing how the predicate decides its answer.** Here is the entire
[client](experiments/surface/success/Client.surface).

```haskell
import Edits
import Policy

trial x = equalEdit factor (replace x 12) (replace 1 x)
```

The client imports two promises. The first is an [ordered equation](surface-order.md)
from `Edits`. The second is a contract inferred independently for
`Policy`.

```haskell
law p a b c d . equalEdit p (replace a b) (replace c d) = p a c && p b d

factor a b requires b > 0
           ensures \ok -> if ok then a > 0 else True
```

The first call is `factor x 1`. Success tells us `x > 0`, precisely
what the second call `factor 12 x` requires. Failure stops the
comparison. The proof works for every natural `x`, including zero.
Neither imported implementation is an input to the client checker.

## Where the implication comes from

The [predicate author](experiments/surface/success/Factor.surface)
wrote just this definition.

```haskell
factor n d requires d > 0
factor n d = n > 0 && mod n d == 0
```

An interface already contains a useful source of questions for the
prover. If the operation requires something of one input, can success
establish the same thing about another input? This is particularly
useful when today's input becomes tomorrow's divisor, index or
collection to inspect.

The [prototype](experiments/surface/Success.hs) tries one candidate
for a binary predicate. Write `D a b` for the stated precondition.
Exchange the two argument roles in that requirement and ask whether

```text
D a b,  p a b = True  ⊢  D b a
```

The proof has three stages.

1. Verify that the requirement itself can be evaluated on arbitrary
   natural arguments and that the implementation is safe whenever it
   holds. A failure here rejects the implementation.
2. Try the candidate with a predicate that always returns True. If it
   passes, the requirement alone already supplies the fact. Omit it.
3. Ask the ordinary compiler to prove the conditional postcondition
   of a wrapper calling the real predicate. If this succeeds, the
   interface can publish the implication. Otherwise keep just the
   checked requirement.

The argument exchange happens in the **requirement**. Nobody calls
`factor d n` or assumes that `factor` is symmetric. In this example
`D b a` reduces to `a > 0`. The remainder calculation stays private.

For a second test the predicate requires `b > 1` and returns `a > b`.
The prover establishes `a > 1` on success using arithmetic. That test
never appears in the body. A symmetric domain such as `a == b` adds
no fact. These are examples of a deliberately small inference rule,
with no claim of finding every useful postcondition.

## Checking the client with both bodies hidden

There is a shortcut specific to conjunctions. Suppose `S a b` is the
necessary condition for a true answer. Use `True` for `S` when the
library publishes no result fact. For the safety proof alone, consider
this predicate.

```haskell
possible a b requires D a b
possible a b = S a b
```

It succeeds whenever the contract permits success. In a left-to-right
chain of tests joined by `&&` it visits the longest possible prefix.

To see why, fix the input. Any implementation reaching the next test
must have returned True at every preceding test. Each of those answers
implies its instance of `S`. So `possible` passes all the same tests
up to that point and must also reach this request. Checking its
precondition at each request covers every legal implementation. The
[earlier argument about total predicates](surface-guarded.md) then
transfers safety across the ordered equation to the hidden traversal.

For our client the proof reduces to the following two obligations.

| Call | Known before the call | Required |
|---|---|---|
| `possible x 1` | `x` is a natural | `1 > 0` |
| `possible 12 x` | `x > 0` | `x > 0` |

Withhold the success fact and the second row loses `x > 0`. The
checker rejects the client. Withhold that same fact from a client
whose second divisor is always 2 and the proof still succeeds.

A positive first argument only permits success. It does not guarantee
it. The proof host returns the result without branching on it, and the
checker discards the proof program. Every execution and cost program
uses the real predicate. The [guarded checker](experiments/surface/Guarded.hs)
still checks strict field expressions before the comparison. It also
checks the first call's requirement before assuming any answer.

## A concrete limit on what the client knows

The inferred interface admits several implementations. Here are the
results of checking replacements against that same interface.

| Implementation | Decision | Reason |
|---|---|---|
| [Positive multiple](experiments/surface/success/Factor.surface) | Accept | Success entails a positive first argument. |
| [Greater than](experiments/surface/success/Larger.surface) | Accept | `a > b` and `b > 0` imply `a > 0`. This implementation also accepts zero as its second input. |
| [Divisibility including zero](experiments/surface/success/IncludesZero.surface) | Reject | `0` is divisible by `1`, violating the success promise. |
| Greater than with `requires b > 1` | Reject | The interface admits calls with `b = 1`. |

The first two disagree at `trial 1`. The first returns True and the
second returns False. A client that needs divisibility as part of its
functional specification must ask for a stronger law.

There is also a client that is safe with the first implementation and
cannot be justified from the public contract.

```haskell
trial x = equalEdit factor (replace 3 12) (replace 2 0)
```

The positive-multiple test answers False at `(3,2)`, skipping the zero
divisor. Now supply `factor a b = a > b` with the same `requires b > 0`.
It meets the published contract, succeeds at `(3,2)` and reaches
`factor 12 0`. The ordinary compiler accepts the first program and
rejects the second. The separate client check rejects the dependency
on a private answer before choosing either implementation.

I would keep inference and publication separate. The inferred fact is
a candidate promise. Publishing it commits future implementations to
the implication. The library can leave it private when its clients
only require the input domain.

## Scope and next question

This study handles a closed binary predicate over naturals with a
binder-free requirement, and one public observation on a natural
input. It reuses the existing law and contract syntax. The proof
relies on the right side of the ordered equation containing only
predicate applications, Boolean constants and short-circuit conjunction.
The executable is still checked by the ordinary whole-program compiler.

[What can a caller learn from either answer?](surface-answers.md)
generalizes the rule to disjunctions and conditionals. The predicate
publishes independent implications for True and False, and each
continuation gets the facts for its branch.

## Reproduce

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckSuccess.hs
```

The [driver](experiments/surface/CheckSuccess.hs) prints the inferred
contract and expected rejections. It pairs two implementations of
the predicate with two private layouts of `Edit`, compiling each
original program and checking its results on inputs 0 through 32.
Those executions cross-check the independent symbolic proofs.

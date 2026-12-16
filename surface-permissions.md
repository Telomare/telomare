# Which calls may a library make?

**Publish permissions when a client needs callback safety.** An exact
[order](surface-order.md) also suffices, but commits the provider to
details such as asking the same question twice. A result equation alone
can miss an illegal call entirely.

## A partial comparison

The [client](experiments/surface/answers/Client.surface) supplies a
comparison that requires a strictly positive sum.

```haskell
choose a b requires a + b > 0
choose a b = a > b

trial x y = if x + y > 0 then route choose (box x) (box y) (box 0) else False
```

For `route p (box a) (box b) (box c)`, publish three permissions.

| The implementation may ask | Provided it has already learned |
| --- | --- |
| `p a b` | Nothing required |
| `p a c` | `p a b` returned True |
| `p c b` | `p a b` returned False |

The client guard establishes the first call's precondition. By the
[checked answer facts](surface-answers.md), True implies `x > 0` and
False implies `y > 0` on that domain. The second and third calls are
therefore safe with `c = 0`. Neither fact is available before the first
answer. At `x = 0, y = 1`, speculatively asking `choose x 0` would be
illegal even if the implementation discarded the answer.

The provider can omit a request or reuse an earlier answer. A permission
places no lower or upper bound on the number of calls. A client that
needs the right Boolean result still needs a value law.

## Obtaining and checking the interface

[Permissions.hs](experiments/surface/Permissions.hs) starts from
[verified reference equations](experiments/surface/permissions/Reference.laws).
For every reachable request it records the set of question/answer pairs
strictly preceding it. Each such set suffices independently. Drop supersets
and combine two sets that differ only in opposite answers to one question,
eliminating that question. Repeat to a fixed point. The resulting permission
can be weaker than either path in isolation. This is a deliberate choice
of contract, with no claim of a unique smallest interface.

For example, `compareBoth p (box a) (box b) (box c) (box d)` asks `p c d`
following either answer to `p a b`. Both requests thus become unconditional.
A client must establish both preconditions independently. A provider can
then reverse the calls.

The public interface retains the signature, observation patterns and
permissions. It drops the reference bodies. To check a replacement, explore
its paths on those patterns and check each request against the facts
already in hand. One satisfied permission suffices. To check results
separately, compare the two sets of paths for every pair that agrees on
all shared answers. Such paths can run under a common deterministic
predicate on the symbolic arguments. Their results must agree.

[Answers.hs](experiments/surface/Answers.hs) checks the client once per
permission. Assuming each guard call was legal and its answer possible,
prove the target call legal. These assumptions are justified by induction
on actual request prefixes. If there were a first illegal request, every
earlier answer would come from a legal call. Extend those answers to a
total predicate arbitrarily, as in the [guarded study](surface-guarded.md).
The provider check covers this prefix, and the client proof for its
permission rules out that first failure. Strict builder arguments still
have to be valid even when the callback never runs.

## Substitution test

| Provider | Preserves results | Respects permissions | Preserves exact order and counts |
| --- | --- | --- | --- |
| [Original](experiments/surface/permissions/Original.surface) | Yes | Yes | Yes |
| [Revised](experiments/surface/permissions/Revised.surface) | Yes | Yes | No |
| [Early](experiments/surface/permissions/Early.surface) | Yes | No | No |
| [Skip](experiments/surface/permissions/Skip.surface) | No | Yes | No |

Revised removes a repeated question from `route` and reverses the two
independent questions in `compareBoth`. Early asks `p a c` too soon.
Skip ignores a result that can change the answer. The result column
compares total predicates. Only the permissions column justifies using a
partial predicate under the client's proof.

```sh
runghc -Wno-x-partial -isrc -iexperiments/surface experiments/surface/CheckPermissions.hs
```

The [driver](experiments/surface/CheckPermissions.hs) also checks missing
facts, illegal initial requests and invalid strict arguments. It compiles
the original clients and runs both accepted providers on all 81 pairs of
naturals from 0 through 8 for each of two clients, 324 executions in total.

The symbolic check covers finite observations of a pure deterministic
Boolean callback, with a binary natural predicate in the client. Path
enumeration can grow exponentially. Distinct public variables that alias
at a use site can introduce extra proof obligations. This study uses no
runtime monitor. Keep permissions optional, and check [field use](surface-field-use.md)
and [whole-program cost](surface-fusion.md) independently when either
matters to the client. See the [design recommendation](surface-design.md).

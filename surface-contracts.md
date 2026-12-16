# Inferring what a caller must establish

Design study for [the surface calculus](surface-calculus.md), 2026-12-15.
The [prototype](experiments/surface/Contracts.hs) is separate from the compiler.

**Infer the requirements of a helper. Check the promises of an interface.**
A programmer can leave both the domain and the precondition of a helper
open. Once the programmer publishes a complete interface, a replacement
implementation must meet it without silently changing what callers owe.

## 1. Start with an ordinary partial match

```haskell
first (Cons x _) = x
```

The pattern tells us two different things. The input is a list whose element
domain is the result domain. A successful match also requires the list to
contain at least one element. Generalize the element domain and preserve the
second fact as a precondition.

```
first : [A domain, xs : List A] A
    requires length xs > 0
```

Once inferred, that interface is enough to check other definitions. Here
are results from the experiment. The lengths of append, rest and map are
supplied by their interfaces.

| Body | Inferred obligation |
|---|---|
| `first (rest xs)` | length xs > 1 |
| `first (append xs ys)` | length xs + length ys > 0 |
| `if nonempty xs then first xs else d` | None |
| `if b then first xs else d` | b implies length xs > 0 |
| `first (map f xs)` | length xs > 0 |
| `if positive b then divide a b else 0` | None |

The append example is why a list of refinements on individual arguments
would be too weak. Either list may be empty. Requiring the left list to
be nonempty would exclude valid calls. Attaching a condition to the
**whole binding** handles this case and the one involving b.

Now name the conditional helper.

```haskell
pick b xs d = if b then first xs else d
try xs d = pick (nonempty xs) xs d
```

The precondition at the second call becomes
`nonempty xs implies length xs > 0`. The solver discharges it. A less precise
summary of pick would force its callers to repeat the case analysis.

## 2. Inference and checking

Use a context of domain schemes, operation contracts and facts. For each
expression synthesize a domain, the facts available about its result, and
a collection of guarded obligations. Each obligation means that whenever
its guard holds, its goal must hold. Track the source operation for
diagnostics. The prototype tracks the formulas only.

### Domains

1. Give missing argument domains fresh unification variables. Solve
   structural constraints from patterns, operations, calls and bodies.
   Reject cyclic types. An opaque name is rigid.
2. Type-check predicates in the same context. Even an argument ignored
   by the body can receive a structural constraint from a contract.
   Check that evaluating a precondition is valid before assuming it.
3. For an inferred nonrecursive binding, apply the substitution to both
   its domain and the surrounding environment. Quantify exactly the free
   domain variables of the binding that are absent from the environment.
   Instantiate only these variables at each use. Keep term dependencies
   in obligations attached to their original lexical binders.
4. To check an advertised polymorphic signature, use fresh rigid names
   for its quantified domains. Check the body and predicates against this
   promise. Instantiate the published scheme afresh for each consumer.

For example, `ignore xs requires nonempty xs` together with `ignore xs = 0`
infers `List a → Nat` with a nonempty requirement. Advertising `a → Nat`
would fail. The predicate itself would inspect an arbitrary a as a list.

The prototype infers the body's structure before comparing it with the
rigid signature. This suffices for the simple signatures tested. More
expressive signatures, including the polymorphic members of
[Algebra](surface-inference.md), supply an expected interface during checking.

### Obligations

For a call, collect the obligations of its arguments and instantiate the
callee's precondition by simultaneous substitution. Check each argument
once. A callee's result facts are conditional on meeting its requirements.
They must never justify that same call's precondition.

For a conditional or match, keep the obligations of the test. Guard each
branch's obligations by the facts needed to reach it. A missing arm adds
the obligation that some present arm matches. In a local function these
requirements travel with the function. A shared value binding in the
prototype incurs its requirements on entry to the binder.

For a linear goal G under facts F and guard H, ask whether
`F ∧ H ∧ ¬G` is unsatisfiable. Discard goals proved this way. An
unconditional requirement that must already hold may make a second
requirement redundant. When removing one, exclude it from its own proof
and retain the facts used. For second, requiring length > 1 subsumes the
length > 0 requirement of rest. The conjunction remains equivalent.

### Publication

| What the author supplies | What callers see |
|---|---|
| No signature or precondition | Generalized structure and the remaining public obligations |
| An explicit precondition alone | Inferred structure and the stated precondition |
| A complete signature with a precondition | Exactly that interface |
| A complete signature alone | That interface with precondition true |

The last row is a **proposed design choice**. It gives an author a way to
promise totality on the whole advertised domain. Under this rule, adding
`first :: List a → a` to the original definition fails. The diagnostic
should show the inferred requirement and the missing case. If we later
want a structural annotation that still invites precondition inference, it
needs a distinguishable meaning.

For a declared precondition, check that it suffices for every remaining
obligation. Retain it in the public interface even if this implementation
does not need it. For an inferred condition, admit only well-formed public
observations of the parameters. Report impossible unconditional demands,
such as division by literal zero. The prototype does not decide consistency
of arbitrary conjunctions of guarded demands.

## 3. Two ways an abstraction can leak

### A captured unknown becomes spuriously polymorphic

```haskell
clash y =
  let f x = y
  in (positive (f 0), nonempty (f 1))
```

The two calls can instantiate x independently. They always return the same
captured y. The checker rejects the contradictory observations of y as a
natural and a list. By contrast, a local identity function can operate on
a numeral and an arbitrary input in the same scope.

The same restriction applies to static families. If a module supplies
a private S and a library infers `K D = (D × S) → S`, only D varies.
Generalizing S would give callers permission to choose a representation
that the provider already fixed. Before hiding the module, check the
entire outward signature for S, including aliases, contracts and remaining
requirements. The [capture study](surface-capture.md) integrates private
domains into family inference and checks for escapes through solutions
of outer unknowns.

### A private decision becomes a public obligation

```haskell
pick xs d = if privateFlag then first xs else d
```

The result can be completely public while the inferred guard mentions a
private name. Publishing that guard would disclose an implementation detail.
Silently dropping the guard and demanding a nonempty list on every call
would choose a stricter interface on behalf of the programmer.

Instead, discharge the goal inside the scope or request a public contract.
For example, fix the following boundary.

```haskell
pick :: List a -> a -> a
pick xs d requires nonempty xs
```

Both the private conditional above and `pick xs d = d` meet it. A caller
sees identical domains and obligations in both cases. A replacement using
`first (rest xs)` fails at the provider. These implementations can return
different results. The signature here promises admissibility and result
domain only. A behavioral guarantee would take a postcondition or law.

## 4. Where automation stops

The prototype checks `first (map f xs)` using only the length postcondition
of map. Remove that fact while keeping the structural signature, and the
checker lacks a public expression for the result's length in its small
arithmetic language. It reports an unresolved obligation. A richer system
could express `nonempty (map f xs)` directly if map is public and the call
is well-defined. Such an interface can become unwieldy quickly.

A separate issue arises with `map first xss`. The original map accepts
an operation total on its element domain. The checker must not discard
first's requirement to make it fit. A natural candidate is to instantiate
map at the refined domain `{xs : List a | nonempty xs}`, leaving the caller
to establish `all nonempty xss`. This can be supplied by a refined input
or a producer's guarantee. The [callback study](surface-callbacks.md)
extends the prototype to infer this choice. It also shows why the
ordinary interface of twice cannot accept rest as a callback.

In both examples the desired automation comes from **a reusable fact about
a library function**. Rechecking a caller by privately unfolding a particular
implementation would undermine independent verification.

## 5. Executable scope

Run from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial experiments/surface/Contracts.hs
```

The test parses small examples with the current parser, shares the
[unifier](experiments/surface/Unify.hs) with the structural inference study,
and uses the compiler's [linear solver](src/Surface/Linear.hs). In its report
`arg1` means the first argument's typed observation, such as a list length,
a natural value or the truth of a Boolean. There is no observation for an
arbitrary abstract value.

The fragment includes one-clause definitions, Cons patterns, pairs, natural
literals, conditionals, ordered nonrecursive lets, simple top-level
signatures and requires clauses. Imported operations use trusted summaries.
Only a limited set of linear observations is modeled. Fresh unknowns stand
for unavailable facts. The experiment omits full staging checks, arbitrary
predicates, recursive binding groups, inference of postconditions, general
higher-order contracts and a complete module system. Passing the tests
does not establish soundness of a future compiler.

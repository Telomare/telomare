# A small calculus for the surface language

First proposal, 2026-12-15. The [design principles](spec.txt) guide this
draft. Sections 9–13 of the spec describe the earlier design. This document
uses mathematical notation to explore a replacement. See the
[compiler guide](surface-language.md) for the implemented fragment.

The [design recommendation](surface-design.md) collects the decisions
from the experiments below and includes a runnable example.

**A definition must make sense with only the information in its interface.**
Check it before supplying any particular implementation. Specialize it
afterward. For example, a client that needs an ordering can run with either
of two orderings of the same domain without changing its definition or proof.

The starting point is an **open expression**. It has a result and a list of
things it needs. Here is a complete example.

```
A domain, x : A, y : A, less : A × A → Bool
    ⊢ if less (x,y) then x else y : A
```

Reading from left to right, we need a domain, two inhabitants, and one
operation. We can supply these in stages. Nothing here establishes that
`less` is an ordering. The expression can select an argument without that
law. A claim that it selects a minimum would need more.

## 1. Domains and observations

Start with one opaque case and three finite structural forms. Section 4
adds finite inductive data.

```
A, B ::= α             a domain named in the context
       | 1             unit
       | A × B         product
       | A + B         tagged sum
```

A domain describes how to construct and use a value. The judgment
`Γ ⊢ e : A` means that under the requirements and facts in Γ, expression
`e` produces an inhabitant of A. Each entry in Γ may use earlier entries.
Renaming bound names consistently changes nothing.

| Domain | Introduction | Elimination |
|---|---|---|
| α | Receive a value from the context or an operation | Pass it to a consumer of α |
| 1 | `()` | The only inhabitant is `()` |
| A × B | `(x,y)` given x : A and y : B | `fst` and `snd` recover the respective components |
| A + B | `left x` or `right y` | Match both arms, binding the payload in each |

A variable has its declared domain. Variables may be reused or ignored.
Both arms of a case must give the same result domain. Each arm gains the
fact that the scrutinee has the matched form. Define `Bool = 1 + 1` with
`false = left ()` and `true = right ()`. An `if` is a case on Bool.

An abstract name is **rigid**. Two different abstract names remain distinct
even if a later binder supplies the same representation for both. There is
no generic test for truth, equality, size, or domain membership on α. The
same restriction applies inside contracts and to values recovered from
containers. For example, `fst (x,())` still has domain α when `x : α`.

Here is the expression grammar before adding inductive structure. A case
binds its payload name only in the corresponding arm. Write `v` for a
value. These equations specify which payload is available to a client.

```
e ::= x | () | (e,e) | fst e | snd e | left e | right e
    | case e of left x ⇒ e | right y ⇒ e
    | f e | let x = e in e

fst (v,w)                                    ↦ v
snd (v,w)                                    ↦ w
case (left v)  of left x ⇒ e | right y ⇒ d   ↦ e[v/x]
case (right w) of left x ⇒ e | right y ⇒ d   ↦ d[w/y]
let x = v in e                               ↦ e[v/x]
```

Use the expected sum to check an injection. A case with an unknown
scrutinee checks both arms. At runtime only the selected arm runs.

## 2. Binding

There are three kinds of requirements, with one rule for supplying them.

| Requirement | Supply | What the body learns |
|---|---|---|
| `A domain` | A domain D | A fresh name A |
| `x : A` | An expression of domain A | An inhabitant x |
| `f : A → B` | Code taking A to B | The operation f and its advertised contract |

An operation may close over an earlier context. Arrows describe code.
Products and sums hold inhabitants only. Thus a list of functions is
outside this fragment. An operation of several arguments takes a product.
A predicate is an operation returning Bool.

Write `[Δ] e` for a definition that leaves requirements Δ open. A definition
can also refer to its lexical environment Γ. The following rules omit
contracts until §3.

```
Γ, Δ ⊢ e : B
──────────────────────────────  abstract
Γ ⊢ [Δ] e : [Δ] B

Γ ⊢ d : [Δ, Θ] B       Γ ⊢ σ supplies Δ
────────────────────────────────────────  bind
Γ ⊢ d[σ] : [Θσ] Bσ
```

The empty list of requirements disappears. Check supplies in dependency
order, substituting each supplied domain into the remaining requirements.
Substitution avoids capture. Independent requirements can be reordered.
A supplied expression is shared as in spec §13.8. Substituting a name
does not authorize duplicating its evaluation.

An implementation of `f : A → B` is an open definition `[x : A] e` with
result B. Calling f on a value v binds x to v. While f is still required,
checking the call uses only its interface. This handles a named operation
and an ordinary function parameter.
A store groups named supplies. A class-like interface groups requirements
and laws. Neither grouping needs a runtime representation.

```
select = [A domain, less : A × A → Bool, x : A, y : A]
           if less (x,y) then x else y

smaller = select[A = Nat, less = natLess]
larger  = select[A = Nat, less = natGreater]

smaller[x = 4, y = 7]  ↦ 4
larger [x = 4, y = 7]  ↦ 7
```

Names in the examples identify lexical bindings. An omitted supply can be
inferred from other arguments or an unambiguous local binding. If both
orders are available with no lexical choice, require a choice. Never pick
an operation by inspecting the tree encoding.

### Hiding a representation

Consider a client with these requirements.

```
probe = [S domain, empty : S, insert : Nat × S → S,
         member : Nat × S → Bool, n : Nat]
          member (n, insert (n, empty))
```

The client can be checked once with S rigid. One provider can supply a list
and another a search tree. A provider may use the full structure of its
chosen S. Its client cannot even ask whether `empty` is represented by zero.

Binding a domain openly substitutes it in the result interface. To keep
the choice private in this fragment, discharge the client inside the
provider's scope and require that the private domain disappear from the
public result and remaining requirements. During inference also check
the solutions of unknowns belonging to the surrounding context. A call
can return Bool while forcing an outer input to have domain S. The
[capture study](surface-capture.md) gives the full scope check.
Use a [static module boundary](surface-modules.md) to share a hidden
domain among exported operations. Runtime packages that create a fresh
hidden domain are outside this proposal.

## 3. Predicates, contracts and laws

Keep two questions separate. Does Γ grant the operations used by e?
Given those operations, can the compiler establish a proposition P?
Write the latter judgment `Γ ⊨ P`. A proposition here is a well-formed
Bool expression asserted to be true. The compiler may conservatively fail
to establish a true proposition.

```
{x : A | p x}          an A with the additional fact p x
f (x : A) → B
    requires P(x)
    ensures  Q(x,result)
```

* To introduce a refinement, check A and establish the predicate. Using
  the refinement recovers A and the fact. A fact never reveals a hidden
  domain definition.
* At a call, establish P on the argument before assuming Q on the result.
  In the definition, assume P on a fresh argument and establish Q for
  the body. Missing P or Q means true.
* A provider may require less and promise more. Under the client's P,
  prove the provider's precondition. Under that same P and the provider's
  postcondition, prove the client's Q. Check domains first.
* A law is a fact required of a group of operations for all inputs in its
  stated domains. Check it at binding with fresh arbitrary inputs. Clients
  may use the law. A provider cannot assume the very law being checked.

For example, add the following law to the requirements of `probe`.

```
[n : Nat, s : S] member (n, insert (n,s))
```

Now the compiler can establish that `probe` returns true by instantiating
the law at `s = empty`. With just the original operations, a provider that
always returns false from `member` is admissible. The stronger interface
rejects it. A client that only needs selection or lookup can omit this law.

Use the automatic reasoning of spec §12 as a starting point. An unresolved
obligation is a diagnostic. Report the goal, relevant facts and origin.
There are no proof terms or implicit runtime checks. An explicit test of
a predicate still runs and contributes a fact in the successful branch.

## 4. Finite inductive structure

Add `μR.F`, the least fixed point of a single layer F. Initially allow
only the following layers, requiring an outer sum and at least one
occurrence of R. D is an already formed domain independent of R.

```
F ::= R | D | F × F | F + F
```

The outer sum restriction keeps the first layout and descent argument
simple. Every inhabitant is built by finitely many constructor steps.
A layer with no terminating choice has no inhabitants.

```
T = μR.F
roll   : F[T/R] → T
unroll : T → F[T/R]

Bool    = 1 + 1
Nat     = μR. 1 + R
List A  = μR. 1 + (A × R)
Raw     = μR. 1 + (R × R)
Tree A  = μR. 1 + (R × (A × R))
```

Here `F[T/R]` replaces recursive positions R by T. Rolling and unrolling
are inverse operations. They are available only where the definition of
T is visible. For lists, `nil = roll (left ())` and
`cons (x,xs) = roll (right (x,xs))`.

One recursion rule suffices for the first examples. Given a total step
`k : F[B/R] → B`, form `fold k : T → B` with the computation rule

```
fold k (roll layer) = k (mapF (fold k) layer)
```

The layer action `mapF h` applies h at R, leaves D alone, acts on both
components of a product and follows the chosen arm of a sum. Compute it
by traversing the finite layer description at specialization. It never
looks inside D. Recursive calls visit only proper children. This provides
the induction rule for the checker and structural descent for spec §11.2.

### Deriving an interface from equations

```
map f nil           = nil
map f (cons (x,xs)) = cons (f x, map f xs)
```

The input pattern gives `List A`, with x : A and xs : List A. The output
constructor gives `List B`, so f must take A to B. The recursive use has
the same f and visits the tail. Abstract the unconstrained domains.

```
map : [A domain, B domain, f : A → B, xs : List A] List B

map = [A domain, B domain, f : A → B, xs : List A]
        let step (left ())       = nil
            step (right (x,ys))  = cons (f x,ys)
        in fold step xs
```

Here `step : 1 + (A × List B) → List B`. The recursive result ys has
already been computed. To check `length result = length xs` using Nat
equality, the empty case gives zero on each side. In the cons case the
induction hypothesis equates the tail lengths and both sides add one.
This proof needs no observation of A or B and no unfolding of f.

### Choosing when to descend

The [structural recursion study](surface-descent.md) proposes one more
general rule from which the fold above follows. Fix P and B outside
the step. P collects the data arguments that may change on each call.

```
visit : [C domain, original : C → T, call : C × P → B] F(C) × P → B
descend visit : T × P → B

descend visit (roll layer, p) =
  visit [C = T, original = id, call = descend visit] (layer, p)
```

Check visit with C fresh and rigid. Only the layer supplies children of
domain C. The operation original lets the step retain an untouched
subtree. There is no operation for promoting an arbitrary T to C.
The equation unfolds at runtime after the step has been checked.
This lets the step decide whether to recurse. For a fold, set P to unit
and apply call to every recursive position with mapF before invoking k.
Retain the separate origin and fuel checks of spec §11.2 after specialization.

When the function has a contract, check its step at the matched input
`roll (mapF original layer)`. Give call the same contract at
`(original c, q)` for each child c and new parameter q. Establish its
precondition before using any guarantee about the result.

The [measured recursion study](surface-measure.md) uses this rule on
Nat. A library with a total rank from X to Nat can offer a step at x
the callback `{y : X | rank y < rank x} → B`. Structural descent on
a numeral above the current rank suffices. Keep the rank for the
sharper fuel analysis of spec §11.3. An unrestricted fixed point of
computations would break totality.

## 5. What inference may learn

During inference use fresh unknowns for missing domains. Unify them with
the structure required by constructors, patterns and calls. Generalize
remaining independent unknowns at a definition boundary. During checking
of an advertised interface, its universally bound domains are rigid.
Only the former unknowns may be solved by unification.

| Expression or claim | Expected decision |
|---|---|
| `id x = x` | Infer `[A domain, x : A] A` |
| `choose x y = if x then x else y` | Infer Bool for both arguments and result |
| The same body advertised as `[A domain, x : A, y : A] A` | Reject the condition, even if every use supplies Bool |
| `first (cons (x,xs)) = x` | Infer `List A → A` with a nonempty precondition from the missing arm |
| `first (map f xs)` given a nonempty xs | Accept using the length contract of map |
| `sameRaw (x,y)` with x and y in opaque A | Reject if the helper requires Raw, even when that requirement was inferred |
| `map f xs` where f requires positive arguments | Require evidence for every input element or reject the binding |

In the last row, plain map requires a total operation on A. One way to
meet the requirement is to choose A as the positive refinement and
establish that xs inhabits a list of that domain. Inferring arbitrary
refinement predicates is outside this initial inference rule.

## 6. Connection to binary trees

Here is one concrete witness that these domains fit spec §2. It is a
candidate layout for the calculus, independent of the earlier data tags
in §9.3. Choose layouts **after** specialization. Substitute all domain
arguments, expand transparent aliases and erase refinements. Keep each
μ binder intact when inspecting the outer form of a domain. Only the
backend sees the concrete definitions of private domains at this point.

* Unit encodes as zero. Products encode as pairs.
* In a sum with left arm 1, encode left as zero. Encode right as the
  payload itself if its specialized domain is a product, which guarantees
  a pair. Otherwise encode right as a pair of zero and the payload.
* Other sums use a pair of a numeral tag and payload. Rolling adds no
  storage. Refinement keeps the underlying encoding.

For example, `1 + A` specialized at `A = Nat × Nat` must use the same
layout as `1 + (Nat × Nat)`. Both encode `right (2,3)` as the pair of
numerals. Deciding too early would wrap the generic result in an extra pair.

This gives exactly the existing numeral, list and raw tree encodings.
Every recursive position lies strictly below a pair. For example, numeral
two and the list of two units both encode as `(0,(0,0))`. Their interfaces
remain different. There is no conversion from an arbitrary A to Raw.
A boundary decoder can inspect Raw and construct a value in a public
domain, with an explicit failure branch for invalid input.

After checking, supply code statically, erase domain arguments and proven
assertions, preserve sharing, and lower cases and folds to the existing
first-order pipeline. Concrete size bounds may guide fuel and prediction.
Giving a client the size of a private state would grant an extra observation.
Keep that information with the compiler unless the interface supplies it.
The host can still observe encoded state and cost. The abstraction claim
below concerns functional results of clients using the declared interface.

## 7. The claim to test

Interpret each abstract domain by an arbitrary relation between two
implementations' inhabitants. Relate units always, products componentwise,
sums by matching tags and related payloads, and inductive values by the
finite repetition of their layer relation. Restrict refinements to valid
inhabitants on both sides. Two operations are related when they take
related admissible inputs to related results.

**Target theorem.** Supplying related values and operations satisfying
the requirements to a checked expression produces related results.
In particular, Bool results agree.

The intended argument is induction on the checking rules. Variables use
the supplied relation. A case takes the same branch on both sides.
Application uses the operation premise. Binding composes related supplies.
A fold adds induction on the finite input layers. Contracts restrict the
admissible inputs and justify calls. The compiler must preserve these
properties through specialization and lowering. This is a proof outline.

For a useful test, take a closed selector `[A domain, x : A, y : A] A`.
Run it on false and true. For arbitrary x and y use the relation containing
just `(false,x)` and `(true,y)`. Its Bool answer fixes which argument it
returns in every instantiation. Unary membership predicates alone cannot
establish this result.

The [selector test](experiments/surface/CheckRelations.hs) checks four
selectors after lowering on the 676 choices of x and y from trees of
depth at most three. It finds a counterexample for a selector that
branches on the raw encoding of x. The rigid signature rejects that
definition before lowering. This finite check exercises the proof outline
without establishing the general theorem.

## 8. Design tests

[How far does binding take us?](surface-binding.md) works through
structural derivation and abstract modules. It proposes two additions
to elaboration while keeping the three kinds of requirements in §2.

* **Scoped hiding.** Check that a private name is absent from the entire
  public interface before substituting the provider. One scope shares a
  domain among operations and can include the adapter for saved state.
* **Structural interpretation.** Expand a visible finite layer description
  into applications of named library definitions. Ordinary binding handles
  the resulting code. A [working example](experiments/surface/Equality.surface)
  specializes recursive equality by hand using two first-order folds.

[A declaration as an open definition](surface-structure.md) explores a
second approach. A single [description](experiments/surface/TreeLayer.surface)
serves independent libraries for rendering, counting and equality through
ordinary application. Checking that description once requires abstracting
over open definitions and domain-indexed operation signatures.

[Inferring structural operations](surface-inference.md) checks the shared
description against an abstract algebra. The prototype reconstructs the
concrete families from their handlers. A library whose handlers leave
the choice ambiguous can supply a single signature.

[Inferring what a caller must establish](surface-contracts.md) adds
guarded obligations to rank-one domain inference. It tests local
generalization, partial matches, public contracts and private guards.
The proposal treats a complete signature without a precondition as a
promise that every input of the advertised domain is admissible.

[Passing a function with a precondition](surface-callbacks.md) shows how
to infer a refined domain for a callback. When two callbacks share an
input domain, the prototype combines their lower bounds before choosing
that domain. A callback result must still meet every promised guarantee.

[From a result law to an element domain](surface-selection.md) tests the
equivalence of a list satisfying every p and a list of elements refined
by p. For the list fragment, the checker establishes the producer's law
once and uses it across independently checked clients.

[Deriving refined fields from a structural predicate](surface-refinement.md)
generalizes this equivalence to finite sums and products with recursive
positions. The library uses the same layer description as rendering and
equality. Checking its handlers once lets the argument apply to new
declarations.

[Inferring a family that uses a private domain](surface-capture.md)
infers a tree summary with a private accumulator. It checks the same
scope condition when opening a provider and when checking a handler
at arbitrary domains.

[Structural recursion with a changing argument](surface-descent.md)
derives a comparison that can stop at the first mismatch. It checks
the recursive step using an abstract child domain and compares costs
with direct equations and two strict folds.

[Measured recursion as a library](surface-measure.md) tests the same
structural rule on [tree insertion](examples/tree.surface) and a library
implementation of [Euclid's algorithm](examples/gcd.surface). It also shows
why the compiler should preserve a proved rank through specialization.

[Inferring a callback contract from private state](surface-dependent-callbacks.md)
checks the measured driver once and derives the permitted calls from
its fuel invariant. Euclid and the branching split example then check
against the same public condition, independently of the driver.

[A first pass at concrete syntax](surface-syntax.md) puts a declaration,
two independent libraries and a client together. A client can bind a
structure once and supply different field operations at different uses.
A failed positivity obligation points to the offending constructor
argument using only names the client can see.

[Publishing a derived operation](surface-modules.md) separates the
export of an abstract domain from the export of its description.
Three implementations have the same inferred signature. A comparison
law stated with public names distinguishes the one that loses information.

[Checking public equations](surface-laws.md) verifies the same nine
laws against each provider. The checker treats calls to an arbitrary
field predicate symbolically and produces executable counterexamples
using only public operations.

[What can a client prove from public laws?](surface-client-laws.md)
uses verified equations without access to the implementation. A separate
coverage promise permits proofs by cases over arbitrary abstract inputs.
A fourth private alternative demonstrates why the equations alone are
insufficient.

[Representation invariants by construction](surface-generated.md) uses
the images of public builders to define a valid subset of the private
representation. The provider establishes closure at exported results
and callback arguments without an equality operation on the fields.

[What should survive a save and restore?](surface-persistence.md) checks
reconstruction without field equality and verifies public observations
across providers. Two adapters can each read their own saves correctly
and still disagree on the order of fields in the same saved format.

[Case analysis through public builders](surface-cases.md) derives a
case function from a provider's choice of public builders. A single
library defines persistence and mapping for two private layouts.
Overlapping builders show why the case function is a separate promise.

[A public structural view for an abstract domain](surface-views.md)
supplies a separate description of the selected public cases. Two
conversions let ordinary generic libraries read and rebuild abstract
values. Counting fields observes only the public arguments.

[Changing the field type in a generic map](surface-mapping.md) infers
which field types must agree. The existing transformation and comparison
libraries can both use one description at two independent field types.

[Proving the functor laws once](surface-functor-laws.md) checks five
local equations for the four mapping handlers. Structural induction
gives identity and composition for every supported declaration. Each
round trip of a public view discharges one step of the client proof.

[Library laws by structural induction](surface-induction.md) lets a
library state equations involving independently derived operations.
One induction rule proves six equations, including a way to move two
maps into the field comparison.

[When should a library equation change the program?](surface-fusion.md)
checks both implementations in the caller's context and selects one
step and its corresponding predictor. Repeating a field test preserves
the equation but can make fusion more expensive.

[How many times may a library call me?](surface-field-use.md) checks
an optional bound of one call per public field position. Together
with the comparison equation and a check of its helper, this bounds
the field work of fusion for arbitrary input sizes.

[Can a library promise short circuiting?](surface-order.md) interprets
selected equations as promises about the sequence of calls to a
parameter. Two private layouts can implement the same public order.

[When does a callback precondition have to hold?](surface-guarded.md)
uses an ordered equation to check a partial predicate at each
reachable call. An earlier success can establish a later precondition.

[What does a successful callback tell its caller?](surface-success.md)
infers a necessary condition for success from the predicate's input
requirement. The client can use it with both the predicate and the
comparison implementations hidden.

[What can a caller learn from either answer?](surface-answers.md)
checks each continuation with the facts promised for that answer.
Conjunction, disjunction and conditionals share one rule.

[Which calls may a library make?](surface-permissions.md) publishes just
the conditions under which each request may occur. A provider can reuse
an answer or reorder independent calls. Result equations remain separate.
The [design recommendation](surface-design.md) concludes the exploration.

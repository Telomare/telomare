# Inferring a family that uses a private domain

Design experiment, 2026-12-15. This combines [scoped hiding](surface-binding.md)
with [family inference](surface-inference.md).

**A definition can use a private domain throughout its implementation
and still have an entirely public interface.** Check what the caller
must know, including what inference learned about the caller's own
parameters. The latter matters even when the result is a plain Nat.

## 1. A tree total with a private accumulator

Suppose a library offers just these requirements.

```
S       domain
z       : S
merge   : S → S → S
inject  : Nat → S
finish  : S → Nat
```

We want to total the labels of a tree. The [prototype](experiments/surface/Capture.hs)
interprets an abstract layer. The [typed program](experiments/surface/Summary.surface)
builds the same reduction by composing handlers for sums and products.

```haskell
base z _                    = z
combine _ merge a b (x,y)   = merge (a x) (b y)
selectArm _ a _ (L x)       = a x
selectArm _ _ b (R y)       = b y
ignoreName _ p              = p

summaryLayer z merge =
  treeLayer (base z) (combine z merge) (selectArm z) ignoreName

total layer inject finish t = finish (foldTree (layer inject id) t)
```

Open the provider once and bind z and merge. As in the previous
experiment, comparing the product and sum handlers reveals the varying
input. Both results are the **same rigid S**. The inferred operation
family is `K D = D → S`. The caller can change D. Only the provider
chooses S.

| Inside the opening | Inferred interface |
|---|---|
| `layer` after supplying the four handlers | `(A → S) → (R → S) → Layer A R → S` |
| `layer inject id` | `Layer Nat S → S` |
| `foldTree (layer inject id)` | `Tree Nat → S` |
| `total layer inject finish` | `Tree Nat → Nat` |

Identity fixes R to S because the fold supplies each child's summary.
The last line can leave the opening. The preceding line still asks its
caller to accept a value of the private domain. The programmer can move
the call to finish inside the opening without exposing a representation
or writing a family signature.

There are two independent choices here. The **declaration** supplies the
positions at which to combine results. The **provider** supplies what
is combined. The same tree description already serves [four other
interpretations](surface-inference.md).

## 2. What exactly leaves a scope?

Here is the counterexample that changed the proposed check.

```
f x = use C as Summary in finish x
```

Before the opening, x has an unknown domain α. Inside it, finish has
domain S → Nat. Application succeeds by solving α = S. The result Nat
passes a check that looks only at the expression. But the enclosing
function now has domain S → Nat. The opening has silently constrained
its caller to provide a private value. Checking after supplying a
provider that uses Nat could even publish Nat → Nat.

Let O be the unknowns live before entering the opening, Δ its local
bindings, I the entire outward interface and σ the solution after
checking the body. Write free for the identities occurring free after
expanding transparent aliases and following solutions.

```
free(σ I) ∩ Δ = ∅          for each α in O, free(σ α) ∩ Δ = ∅
```

Use both conditions before generalization and before substituting any
concrete representation. An implementation can track the oldest scope
that can reach each unknown. The prototype simply walks the solved
older unknowns. Following a chain matters if α became List β before
a later constraint solved β = S. Solving α to List Nat is fine.

* Include inputs and results, family definitions, remaining requirements,
  refinements, contracts, laws and undischarged obligations. Recurse into
  the interface of each remaining requirement.
* Include free **term** identities. For example, `result == finish z`
  has domain Bool and still mentions private operations. If the provider
  laws establish `finish z == 0`, the public statement `result == 0`
  is available by substitution. A proof may use private facts internally.
* Opening another provider introduces a fresh identity, even when both
  providers use the same representation. An alias of the first binding
  shares its identity. An inner opening may return something involving
  the outer S to the still active outer scope.
* A family index, a captured name and a flexible unknown play different
  roles. Substitute only for the index when applying the family. Use
  binding identity even where the printed names happen to agree.

The same check handles a second problem. Suppose a handler captured
outside the library has type `α → Nat` for one unknown α. Checking it
against `[P domain] P → Nat` by unification alone can solve α = P and
declare success. That would let callers use a monomorphic handler at
arbitrary domains. Open the arbitrary P as a fresh rigid name and check
the older solutions on exit. This time the escaping name is the
universal parameter. The remedy is the same.

## 3. What representation independence buys us

The two providers in the example have the following definitions on
well-formed inputs.

| Operation | Plain | Counted |
|---|---|---|
| S | Nat | Nat × Nat |
| z | 0 | (0,0) |
| inject x | x | (x,1) |
| merge | Addition | Componentwise addition |
| finish | Identity | First projection |

Relate n to (s,c) whenever n = s. Both seeds are related. Both
injections produce related results on equal labels. Merging related
accumulators preserves the relation, and finish returns equal naturals.
Induction over the tree gives the same total for every finite input.
The extra count needs no invariant for this argument.

The scope check alone says nothing about whether merge adds or
multiplies. To require summation from future providers, advertise laws
for finish on z, inject and merge. The relation above justifies these
two implementations. Execution cost and private storage may differ.

## 4. Reproduction and limits

Run from the repository root with the current compiler at
`result/bin/newlang`.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial experiments/surface/Infer.hs
runghc -Wall -Werror experiments/surface/CheckEquality.hs
```

[The family solver](experiments/surface/Families.hs) discards temporary
probe substitutions and checks the candidate with fresh rigid domains.
[The scope check](experiments/surface/Scope.hs) runs at private openings
and during universal checking. [The tests](experiments/surface/Capture.hs)
read the handlers, client and provider applications from the example.
They check the two providers separately and reject mixing their
operations, crossing openings, guessing Nat, exposing an unfinished
fold, and escaping through aliases, refinements or older unknowns.

The harness supplies the opening, the provider requirements and the
fold signature. For nested contracts and remaining requirements it
supplies elaborated interface fragments, including their free term
references. The family pass rejects source annotations it cannot
elaborate. [Contract inference](surface-contracts.md) remains a separate
experiment. The design assumes accurate name resolution and complete
interfaces. It covers lexical openings with static supplies. Returning
an abstract package would require another rule.

[The runtime check](experiments/surface/CheckEquality.hs) compares both
providers with direct summation on 49 trees over {0,1,2} on each backend.
The current language executes the example with explicit arguments.
Private identities exist only in the experimental checker.

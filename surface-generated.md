# Representation invariants by construction

Design experiment, 2026-12-15. This follows [client reasoning from public
laws](surface-client-laws.md). The experiment adds a way to establish
coverage at the provider boundary. The command-line language is unchanged.

**Let the provider define the valid domain by naming the operations
that generate it.** For example, consider a module that stores a second
copy of a field.

```haskell
export (Copy, copy, load)
data Copy a = Both a a

copy x = Both x x
load x y = Both y y
```

Give the module one more declaration.

```haskell
generated Copy = copy
```

Every valid `Copy a` has the form `copy x` for some `x`. To check `load`,
the compiler can supply the witness `y`. Both occurrences refer to the
same parameter. There is no call to equality, no comparison library to
import and no proof argument to pass.

Change the equation to `load x y = Both x y` and that argument fails.
The two inputs might coincide, but the signature allows them to differ.
The implementation would need a stronger input guarantee or a different
way to construct the result.

## 1. Two ways to justify the same public reasoning

Here is the relevant part of a [provider](experiments/surface/modules/Duplicated.surface)
from the equality experiment.

```haskell
data Edit a = Change a a | Idle | Write a a

keep = Idle
set x = Write x x
replace old new = Change new old
equalEdit = equal (structure Edit)
```

The proposed declarations below are alternatives. The driver reads
the selected one from a companion file.

| Declaration | Provider's obligation |
|---|---|
| [`covers Edit = keep \| set \| replace`](experiments/surface/modules/Edits.cover) | Show that the builders reach every inhabitant of the representation. |
| [`generated Edit = keep \| set \| replace`](experiments/surface/modules/Edits.generated) | Take the union of their images as the valid domain. Show that every operation crossing the boundary respects it. |

The first claim fails on `Write 0 1`. The second succeeds. Fix a field
domain A and write Rep A for the private representation. The second
declaration defines the following subset of Rep A.

```
Valid A = { Idle }
        ∪ { Write x x  | x ∈ A }
        ∪ { Change y x | x ∈ A, y ∈ A }
```

The repeated `x` binds one value used twice. This is a description of
how to build a value. It supplies no decision procedure for membership.
The empty field domain is allowed. In that case only `Idle` remains.

Both successful proof routes give a client exactly the same case rule.
To prove a proposition about an arbitrary edit, prove it for `keep`,
`set x` and `replace x y` with arbitrary fields. The client receives
the public names and arities. The representation, proof route and
field identities remain private. There is no added runtime tag.

## 2. Check each crossing of the boundary

The [checker](experiments/surface/Representation.hs) evaluates each
builder on distinct symbolic inputs using the same [symbolic evaluator](experiments/surface/Symbolic.hs)
as the [law experiment](surface-laws.md). It records the alternative
and the origin of each field. A prospective result has to match one
of those images. Different variables can receive the same value.
Occurrences of one variable must already agree.

For example, `Change x x` is valid because `replace x x` produces it.
The result `Write x y` on independent inputs fails because there is
no single argument to `set` that is guaranteed to fill both positions.
A helper can build `Write y y` directly and still pass.

Inspect the inferred signature of **every export**, including operations
that appear in none of the public laws. The direction in which data
flows matters.

| Crossing | Check |
|---|---|
| Edit supplied by a client | Assume validity. Check the operation on every generator with fresh symbolic fields. |
| Edit returned to a client | Establish validity, including inside products. |
| Edit passed to a client callback | Establish validity at the call, even if the final result contains no edit. |
| Function passed to a callback | Check what it can return on fresh future arguments, keeping captured inputs distinct. |
| Host input or restored state | Enter through a checked operation that constructs a valid result. An arbitrary private representation carries no such guarantee. |

For instance, suppose `scratch = Write` is private. These exports would
both violate the invariant.

```haskell
send x y k = k (scratch x y)
expose x k = k (scratch x)
```

In `expose` the callback receives a function. It can supply a fresh `y`
later. Treating that argument as the captured `x` would accept an
invalid implementation. The executable test checks this case as well
as direct results, aliases, pairs, a private fourth alternative and
attempts to use the private constructor from a client.

An internal calculation can use the full representation. In particular,
the provider can derive a consumer on it. A consumer correct on all
representations is available on the valid subset. A producer must
establish the invariant before handing its result out. The prototype
also rejects publication of the unrestricted structural description
in this mode. A future public description could instead describe the
generators themselves.

## 3. A consequence the client can observe

In the previous experiment the recogniser answered true even for
`Write 0 1`. That observation alone cannot show whether the duplicated
field invariant matters. Here is a [stronger test](experiments/surface/modules/Rejection.surface).

```haskell
always x y = True
opposite p x y = if p x y then False else True

miss p e sample =
  if equalEdit always e (set sample)
  then if equalEdit p e (set sample) then False else True
  else False
```

The [client law](experiments/surface/modules/Rejection.laws) asks whether
negating the field comparison gives the same answer as negating the
comparison of a single-field edit.

```haskell
law p e x . miss p e x = equalEdit (opposite p) e (set x)
```

The client checker proves this with the public equations and three
cases. Both sides are false for `keep` and `replace`. For `set y` both
reduce to the negation of `p y x`.

Now choose `p = (>)`, `x = 0` and the invalid representation `Write 0 1`.
The two field tests give false and true. Negating their conjunction
gives true. Conjoining their negations gives false. The difference is
observable using only the exported comparison.

The host experiment decodes two naturals and treats the first as
authoritative. It exercises two adapters using the private alias
`staged = Write`.

| Adapter | Result on `0 1` | Left and right sides |
|---|---|---|
| [`restore primary backup = staged primary primary`](experiments/surface/modules/Duplicated.surface) | `Write 0 0` | True, True |
| [`restore primary backup = staged primary backup`](experiments/surface/modules/Unchecked.surface) | `Write 0 1` | True, False |

Both providers satisfy all nine comparison equations. The second fails
the generated-domain check. The driver executes it only under the
earlier interface with no coverage promise. Under that interface the
client law stays open. The choice of the primary copy is application
policy. The proof checks the resulting value's validity and says
nothing about which copy ought to win.

## 4. Reproduction and limits

Run from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckGenerated.hs
```

The [driver](experiments/surface/CheckGenerated.hs) runs the seven earlier
client claims on five providers, proves the new client law, checks the
negative cases and executes both adapters on all 16 pairs of naturals
from 0 through 3 and a malformed input. The same good adapter compiled
with and without the generated-domain proof produces identical core
step terms. Host decoding and the client's chosen comparison still
execute.

The proof handles a finite sum of products over one opaque field domain,
with nonrecursive generators and a restricted set of functions and
callbacks. Each generator must use every input. Untracked callback
results supply no evidence of shared origin. The checker conservatively
rejects unsupported signatures and symbolic computations. It assumes
that clients and the host respect the checked module boundary. The
earlier test harness that deliberately injects private values cannot
be used to justify that assumption.

[What should survive a save and restore?](surface-persistence.md)
follows a valid edit through a writer and a reader. It checks which
copy can be discarded without field equality and shows how a reader
can restore a valid edit while changing a public observation.

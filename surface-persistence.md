# What should survive a save and restore?

Design experiment, 2026-12-15. This follows [representation invariants
by construction](surface-generated.md). The command-line language is
unchanged.

**Check each promised writer and reader pair.** A writer and reader
can agree perfectly with each other while disagreeing with every
previous version. Even an unchanged storage declaration admits that
mistake.

Suppose we save `replace 0 1`, restart the program and ask whether the
last edit matches `replace 0 1`. Here are three readers running on the
same state written by [Direct](experiments/surface/persistence/Direct.surface).

| Reader | Restored edit | Matches? | Reads its own saves correctly? |
|---|---|---|---|
| [Reversed](experiments/surface/persistence/Reversed.surface) | `replace 0 1` | Yes | Yes |
| [Swapped](experiments/surface/persistence/Swapped.surface) | `replace 1 0` | No | Yes |
| [Lossy](experiments/surface/persistence/Lossy.surface) | `replace 0 0` | No | No |

Every result is a valid edit. All three readers use the same public
builders. The distinction we need is which arguments they receive.

## 1. Give the saved value its own declaration

The [shared format](experiments/surface/persistence/Saved.surface) is
an ordinary sum of products.

```haskell
data Saved a = Unchanged | Assigned a | Replaced a a
```

The [second implementation](experiments/surface/modules/Reversed.surface)
reorders the alternatives, stores the new value first and duplicates a
field. Its public builders are

```haskell
keep = Idle
set x = Write x x
replace old new = Change new old
```

The provider supplies these private equations.

```haskell
save Idle = Unchanged
save (Write x _) = Assigned x
save (Change new old) = Replaced old new

restore Unchanged = keep
restore (Assigned x) = set x
restore (Replaced old new) = replace old new
```

Two different domains matter here. A writer need only preserve edits
in the image of `keep`, `set` and `replace`. In particular, saving one
copy of `x` suffices for every valid `Write`. A reader must handle
**every** member of `Saved a`, including states this writer never emits.
Requiring a public builder at each result establishes validity.

The [checker](experiments/surface/Persistence.hs) accepts one flat
pattern per input alternative, with distinct variables or wildcards.
Each result applies one saved constructor or public builder to bound
fields. It can drop, reorder or repeat fields. It cannot inspect a
field or invent one. The driver pairs each provider with its equations
explicitly. Clients gain no access to the private constructors.

## 2. Reconstruct a builder call without field equality

For each generator `b`, introduce a fresh symbol for each argument.
Evaluate both paths into the reader's domain.

```text
restored = restore_reader (save_writer (b_writer xs))
expected = b_reader xs
```

Compare the resulting reader tags and the ordered origins of their
fields. Both results live in the same representation even when the
writer used a different one. Agreement for symbolic arguments implies
agreement for every substitution, including ones that identify fields.
The generated-domain promise covers all valid inputs.

For example, the driver also checks a module exporting only `Copy` and
`copy`, with no observation library.

```haskell
data Copy a = Both a a
copy x = Both x x
generated Copy = copy

data Box a = Entry a
save (Both _ y) = Entry y
restore (Entry x) = copy x
```

Starting from `copy x1`, both paths end at `Both x1 x1`. The checker
compares symbols. The program never has to decide whether two values
of type `a` are equal.

Here are the failed reconstructions, printed with public builder names
and saved constructors.

```text
Direct  → Swapped    replace x1 x2 -> Replaced x1 x2 -> replace x2 x1
Swapped → Direct     replace x1 x2 -> Replaced x2 x1 -> replace x2 x1
Lossy   → Lossy      replace x1 x2 -> Replaced x1 x2 -> replace x1 x1
```

Swapped reverses the fields twice on its own round trip. It passes that
check. Compatibility is directional, so an upgrade promise requires a
check from the old writer to the new reader. Supporting rollback adds
the opposite obligation.

## 3. State what the client can observe

Reconstruction is a useful automatic check. It can be stricter than a
particular observation requires, and on its own it says nothing about
whether a new implementation changed the meaning of an operation.
The [resume laws](experiments/surface/persistence/Resume.laws) express
the client promise directly.

```haskell
law p e y . equalEdit p (restore (save e)) y = equalEdit p e y
law p e y . equalEdit p y (restore (save e)) = equalEdit p y e
```

Read the right side before saving and the left side after resuming.
The experiment gives the two versions distinct abstract domain names,
even when testing one provider against itself. Only `save` consumes
the original `e` on the left. Only `restore` accepts the saved value.
The checker rejects using `e` directly in the reader's comparison,
saving the reader's probe, or mentioning a private constructor.

The probe `y` stands for the same public builder call in both versions,
with arguments independent of `e`. The checker tries all nine pairs of
builders for each law. As in [checking public equations](surface-laws.md),
`p` is an arbitrary total binary predicate. Calls retain their argument
order and repeated conjuncts count once. Neither symmetry nor reflexivity
is assumed.

For `e = replace a b` and `y = replace c d`, the first law requires
`p a c && p b d`. Reading Direct's save with Swapped gives
`p b c && p a d`. The difference is visible with ordinary equality on
naturals, taking `a = c = 0` and `b = d = 1`. Restricting the probe to
`keep` misses the error entirely. Both comparisons then give `False`
for every replacement.

These checks establish the stated equations. A new observation needs
its own argument for preservation.

## 4. Reproduction and limits

Run from the repository root.

```sh
runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial -Wno-name-shadowing -Wno-unused-do-bind experiments/surface/CheckPersistence.hs
```

The [driver](experiments/surface/CheckPersistence.hs) checks the
providers' [public laws](experiments/surface/modules/Edits.laws) and
[coverage](experiments/surface/modules/Edits.generated), then runs the
reconstruction and observation checks separately. It also compiles the
same adapter clauses with a [host step](experiments/surface/StudyHosts.hs)
specialized to `Nat`. The host validates stored state and requests,
falling back to `keep` for the initial state or malformed data.

The core evaluator runs 21 possible edits over `0` through `3` against
21 probes for each of five writer and reader pairs. The 2,205 traces
check the expected answers, including the predicted errors. The
symbolic checks are independent of that finite sample.

This experiment requires matching public interfaces, generators and a
shared saved declaration, including constructor order. It covers flat
data over one abstract field domain and the earlier conjunction fragment
for observations. A change to the saved schema, a change to the encoding
of fields or a guarantee about raw bytes would require additional work.

## 5. Can an ordinary library supply the equations?

The reader looks like a fold over `Saved` with the public builders as
handlers. The writer needs the reverse direction. A provider that
promises every value comes from some builder has established existence.
It has yet to give a client a way to recover a builder and arguments.
Two builders might even produce the same value.

[Case analysis through public builders](surface-cases.md) reduces the
adapter to two library definitions. It shows when the provider can
offer a case function and why coverage alone is insufficient.

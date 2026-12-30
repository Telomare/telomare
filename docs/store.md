# Testing and incremental compilation

[Telomare](../README.md) · [Running and hosting](execution.md) · [Compiler internals](compiler.md)

Use `telomare test` to run a module's Boolean examples. The compiler also
checks the module's laws, even those that no test calls. The store
can reuse work at eight levels.

| What can be reused? | What determines a hit? |
| --- | --- |
| [Test outcome](#content-addressed-tests) | The closed test program and evaluation convention |
| [Compiled test image](#inspect-definition-identities) | The compiler image and the content ID of the test |
| [Native routine](#native-builds) | The compiler image, assembly instance, lowered routine and the symbol numbers it reads |
| [Lowered native body](#native-builds) | The compiler image, translation instance, scheduled body, register order, group labels and next resume label |
| [Proof check](#proof-checks) | The compiler image, verifier instance, specialized proof program, initial facts and verification modes |
| [Proof or entry specialization](#specialization) | The compiler image, instance, declaration, reachable definitions and contracts, inferred requirements and arguments |
| [Checked dependency group](#dependency-groups) | The compiler image, specialized function and all arguments, including earlier interfaces and definitions |
| [Checked plan, module check or native reply](#bundle-cache) | The compiler image, request, entry name and complete source bundle |

**Choose a trusted local store.** Checksums detect accidental damage.
Anyone with write access can influence proof acceptance and execution.
`test` defaults to `.telomare/store`. Use `--store DIR` to opt in with
`check`, `build`, `compile` or `stream`. These commands report reuse on stderr.

Run the examples from the repository root after [building Telomare](../README.md#run-a-terminal-app).

## Inspect definition identities

`telomare graph` shows the computational dependencies of a checked module.
Each line starts with a definition name and its content ID. Indented arrows
list the definitions it refers to directly. Imported names include the
defining module. A recursive definition can point to itself.

```sh
work=$(mktemp -d)
cp examples/surface/CountTests.tel examples/surface/Counts.tel "$work/"
telomare graph "$work/CountTests.tel" > "$work/before"
sed -i 's/1 + tally xs/2 + tally xs/' "$work/Counts.tel"
telomare graph "$work/CountTests.tel" > "$work/after"
diff -u "$work/before" "$work/after"
```

The diff shows changes to `@Counts.tally`, `testEmpty` and `testThree`.
`testSum` stays unchanged. Renaming `tally` consistently in both files
changes the displayed names and leaves all IDs intact.

The [compiler](../self-host/DefinitionGraph.tel) walks the linked bindings
before specialization. It replaces local variables with lexical slots and
resolves references in each definition's own scope. Source positions,
signatures, assertions and contract headers fall away. Clause order,
local `let` group order, nominal constructors and their layout remain.
Only ordinary source definitions in the entry module serve as roots.
The walk includes reachable imported and generated definitions, including
the private methods of an implementation.

The [host](../self-host/GraphReply.hs) hashes components in dependency
order. For each member of a recursive component, it starts at that member
and numbers the others by first use in a depth-first walk. This makes
renaming and reordering top-level declarations harmless. Symmetric members
can share an ID. The cost is a traversal per member of a cycle.

**These IDs are experimental.** They describe resolved bodies and can
change with the encoding. A stronger postcondition can leave an ID intact
and still invalidate a caller's proof. Only a successful check of the
current bundle authorizes the runner to reuse images by ID.

## Content-addressed tests

Run [CountTests.tel](../examples/surface/CountTests.tel) twice with a
fresh store. Copy the files so you can edit them without changing the checkout.

```sh
work=$(mktemp -d)
cp examples/surface/CountTests.tel examples/surface/Counts.tel "$work/"
telomare test "$work/CountTests.tel" --store "$work/store"  # 3 ran, 0 cached
telomare test "$work/CountTests.tel" --store "$work/store"  # 0 ran, 3 cached
```

Each top-level definition named `test` followed by an uppercase letter or
underscore must have type `Bool`. The runner discovers tests in the named
module, including private definitions. A test module can import helpers and
doesn't need a `step`. An empty suite is an error.

The compiler first checks the bundle and returns a plan. The plan lists
tests in declaration order and includes their definition graph. An exact repeat can load the plan
directly. When the bundle changes, the compiler checks it again, including
any preconditions for invoking the tests, before returning a new plan.
The runner requests code only for missing images, using the same source
snapshot. Renaming a test or editing an unrelated definition can therefore
produce `store: tests [miss]` followed by `0 compiled, 3 images reused`.

The final summary counts evaluations separately from compilation.
Change `1 + tally xs` to `2 + tally xs` in the copy of
[Counts.tel](../examples/surface/Counts.tel) under `$work`. Run the same
test command again. The two tests that call `tally` rerun. `testThree` fails and `testSum` stays cached.
Reverting the edit recovers the original results. Even two different
tests that compile to the same constant can share one result.

The runner batches all missing images and shares the checked bundle
between planning and compilation within a single invocation. Computing
the graph can still cost more than recompiling small tests. See the [measurements](self-hosting.md#definition-graph-experiment).
To run the store regression tests, use
`cabal test cli-test --test-options=--content-store`.

The runner prints each test's name, outcome, cache status and result key.
Cached test failures still cause a nonzero exit. Use `--no-cache` to
check every proof and evaluate every test without reading or writing
the store.

## Compilation units

On a bundle miss the embedded compiler can reuse five kinds of
[compilation unit](self-hosting.md#incremental-compilation-units).
The counts describe work reached during this request. A dependency
group hit skips its inner specializations and proofs entirely. A
group miss still allows each of those smaller units to hit.

The compiler image is part of every unit key. After upgrading to a
different image, the first request starts cold. Existing stores can
stay in place.

## Dependency groups

All commands using the same store can share inference and proof results.
The compiler visits modules in dependency order. The leading sequence
of shipped modules forms one group. The remaining imports, including
any local replacements of shipped modules, form a second group. Empty
groups are skipped. The entry module is checked separately.

For example, after the first CountTests run, change only a test name.
The next run prints `store: dependency groups 0 checked, 2 reused`.
Change the body or contract of `Counts.tally` and the next successful
check of the test plan prints `1 checked, 1 reused`. The shipped Prelude
still applies. `check --store` writes the same group counts to stderr.
An exact plan hit normally skips all dependency work,
so there is no group line.

Each group result includes inferred scopes, indexed bodies and obligations.
The compiler has discharged the group's independent proofs. Its cache
key includes parsed source with locations and the earlier inferred
context. Even a comment that shifts source positions can
invalidate a group. Updating one local import repeats inference for
the local group. Individual specializations and proof checks can still
hit. A changed entry still has to satisfy the current contracts of its
dependencies before it can reuse any compiled test.

## Specialization

For the executable entry and each independent proof, the compiler follows references through
definitions and their contracts. It keeps the inferred requirements
attached to the expressions it visits. A hit recovers the specialized
program and the index needed to retry verification. The verifier still
needs to accept that program.

The `tally` edit above reports `store: specializations 2 built, 1 reused`.
Both callers need new programs. Appending a comment usually reuses all
three. Moving declarations or changing expression numbers can cause
misses. A contract edit can reach callers through several helpers even
when their compiled test images stay the same.

The counts cover eligible calls during bundle preparation. A group hit
skips those calls entirely. When dependencies are implicit, as with
generated models and providers, the compiler specializes against the
full environment and skips this cache. The resulting program is still
eligible for proof reuse.

## Proof checks

Each call to the verifier can reuse a previous result for exactly
the same inputs. The specialized program retains proof-only statements
and calls. Changing a precondition can invalidate a caller's proof even
when its test image stays the same.

For example, the `tally` edit above reports
`store: proofs 2 checked, 1 reused`. The two callers have new proof
programs. The check of `testSum` is unchanged. The totals count verifier
calls during bundle preparation. A declaration may require several calls,
and distinct declarations may produce the same proof. The store can reuse
earlier results from the same invocation. Proofs inside a cached group
are skipped and do not appear in these counts. Selecting and generating
test images after planning also falls outside these counts.

Proof keys retain diagnostic positions wherever they occur in the
program. Shifting declarations can cause misses. The [verifier](self-hosting.md#reusing-individual-proofs)
derives its traversal depth from the specialized proof program.
Adding a sibling file, appending a comment or adding an unused function
can invalidate the bundle reply, but the size of the edit alone cannot
invalidate an unchanged specialization or proof.

## Native builds

A check of a module with a `step` function can supply its specialization
and proof to a later build. Try these commands on x86-64 Linux.

```sh
work=$(mktemp -d)
cp examples/surface/Incremental.tel examples/surface/Counts.tel "$work/"
telomare check "$work/Incremental.tel" --store "$work/store"
telomare build "$work/Incremental.tel" --store "$work/store"
telomare compile "$work/Incremental.tel" --store "$work/store"
echo 3 | telomare stream "$work/Incremental.tel" --store "$work/store"
```

The first build reports `specializations 0 built, 3 reused`. The paired
build produces both step and cost code. The default compile requests
just step code, so it has a separate bundle key. The stream then reports
`stream [cached]` and prints `(3, 6)`. It links the cached code and runs
it with the supplied input and state. The store holds compiler replies.
It never replays application output.

The first compile reuses work from the paired build at two stages.

```text
store: native bodies 0 lowered, 4 reused
store: native routines 0 emitted, 2 reused
```

The compiler translates four bodies into native control flow. These
include two built-in helpers, the recursive traversal and the entry.
Only two routines need machine code for this request. Appending a comment
changes the bundle key but preserves both sets of inputs.

Changing `Counts.tally` to add two instead of one rebuilds the
specializations for `nextIndex` and `step`. The entry still calls the
same traversal with the same arguments. Only the traversal body changes.
Running `stream` reports `1 lowered, 3 reused` and `1 emitted, 1 reused`
and prints `(5, 6)` for input `3`. An invalid law anywhere in the checked
modules blocks the build.

Routine counts include the entry and any reachable workers. Identical
routines can be shared across emission modes. Renumbering a referenced
symbol can require new machine code even if the caller's source is
unchanged. An exact bundle hit skips assembly and prints no routine counts.

## Bundle cache

In [Incremental.tel](../examples/surface/Incremental.tel), `nextIndex`
uses the imported `Counts.tally` and `double` is independent of it. Try
changing the imported implementation in a temporary copy.

```sh
work=$(mktemp -d)
cp examples/surface/Incremental.tel examples/surface/Counts.tel "$work/"
telomare check "$work/Incremental.tel" --store "$work/store"
telomare check "$work/Incremental.tel" --store "$work/store"
sed 's/1 + tally xs/2 + tally xs/' examples/surface/Counts.tel > "$work/Counts.tel"
telomare check "$work/Incremental.tel" --store "$work/store"
```

The second check prints `store: check [cached]`. The edit changes the
bundle, so the third check prints `store: check [miss]` and reports
one group checked and one reused. Restoring the original source recovers the original result. Warnings travel with a
successful reply. Failed checks never enter the store.

Each successful request points to its reply by content digest. Different
source bundles that produce identical replies share one object. Missing
or damaged objects cause a miss and are repaired on a successful rebuild.

The [host](../self-host/CompilerCache.hs) hashes the exact request inputs,
including sibling files and shipped modules. This lets the compiler keep
sole ownership of import selection and proof dependencies. It also means
an unrelated sibling edit invalidates the bundle reply. The checked
dependency groups, specializations and proofs can still be reused. Old seed entries
cannot certify the self-hosted compiler's decisions. Existing stores
can be left in place. The new keys start cold.

Only the bundled compiler supports `--store`. To use a pinned
compiler, omit `--store` and use `--compiler PATH`.

# Testing and incremental compilation

[Telomare](../README.md) · [Running and hosting](execution.md) · [Compiler internals](compiler.md)

Use `telomare test` to run a module's Boolean examples. The compiler also
checks the module's laws, even those that no test calls. The store
keeps results at these levels.

| What can be reused? | What determines a hit? | Compiler |
| --- | --- | --- |
| [Test outcome](#content-addressed-tests) | The closed test program and evaluation convention | Any |
| [Compiled test image](#inspect-definition-identities) | The compiler and the content ID of the test | Any |
| [Native routine](#native-builds) | The compiler image, assembly instance, lowered routine and the symbol numbers it reads | Embedded |
| [Lowered native body](#native-builds) | The compiler image, translation instance, scheduled body, register order, group labels and next resume label | Embedded |
| [Proof check](#proof-checks) | The compiler image, verifier instance, specialized proof program, initial facts and verification modes | Embedded |
| [Proof or entry specialization](#specialization) | The compiler image, instance, declaration, reachable definitions and contracts, inferred requirements and arguments | Embedded |
| [Module inference](#module-inference) | The compiler image, parsed declarations, module identity and role, work allowance and imported environment | Embedded |
| [Module verification](#module-verification) | The compiler image, inferred module, proof requests and transitive imported definitions | Embedded |
| [Checked plan, module check or native reply](#bundle-cache) | The compiler, request, entry name and complete source bundle | Any |

The middle six are [units](#compilation-units) of a request. Only the embedded
compiler can reuse them, since the host interprets it. A native compiler
needs less time for a whole small program than for looking them up. The
examples below use `--compiler embedded` where they show units.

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
the graph can still cost more than recompiling small tests. See the [measurements](history.md#identifying-definitions).
To run the store regression tests, use
`cabal test cli-test --test-options=--content-store`.

The runner prints each test's name, outcome, cache status and result key.
Cached test failures still cause a nonzero exit. Use `--no-cache` to
check every proof and evaluate every test without reading or writing
the store.

## Compilation units

On a bundle miss the embedded compiler can reuse six kinds of
[compilation unit](incremental.md#units).
The counts describe work reached during this request. An exact bundle
hit skips all six. The compiler image is part of every unit key.
After upgrading to a different image, the first request starts cold.
Existing stores can stay in place.

## Module inference

The compiler looks up each reachable module separately, including
Prelude and the entry. For example, check
[Incremental.tel](../examples/surface/Incremental.tel) and then build it
with the same store. The build prints `store: modules 0 inferred, 3 reused`.

Changing the increment in `Counts.tally` leaves its type unchanged.
The next build reports `store: modules 1 inferred, 2 reused`. It infers
Counts again and reuses the entry's inferred types and obligations.
The compiler links the new body before checking those obligations.

The [module environment](incremental.md#module-environments) includes
the public names of direct imports and Prelude. It also includes data
descriptions and interface declarations from transitive imports. Changing
an inherited law can require new inference even when method types stay
the same. Changes to an unrelated branch of the import graph leave
the environment intact.

## Module verification

The build after the initial check also prints
`store: module proofs 0 verified, 2 reused`. Prelude and Incremental
both have declarations to verify independently. Counts has none.
The compiler checks `tally` through its callers and checks the specialized
`step` separately.

After the increment changes, the build prints
`store: module proofs 1 verified, 1 reused`. Only Incremental needs
verification again. Each verification key covers the inferred module,
its proof requests and the full definitions and contracts of its
transitive imports. A hit skips the module's specializations and proof
checks. On a miss those smaller units can still hit. Source locations
matter, so a comment that shifts declarations can cause a miss.

The Haskell library returns the same counts in `CacheStats`.

## Specialization

For the executable entry and each independent proof, the compiler follows references through
definitions and their contracts. It keeps the inferred requirements
attached to the expressions it visits. A hit recovers the specialized
program and the index needed to retry verification. The verifier still
needs to accept that program.

After the `tally` edit, CountTests reports
`store: specializations 2 built, 1 reused`. Both callers need new
programs. Appending a comment to CountTests preserves all three through
a module hit. Moving declarations or changing expression numbers can
cause misses. A contract edit can reach callers through several helpers
even when their compiled test images stay the same.

The counts cover eligible calls during bundle preparation. A module
verification hit skips its nested calls. When dependencies are implicit, as with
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
earlier results from the same invocation. Proofs covered by a module hit
are skipped and do not appear in these counts. Selecting and generating
test images after planning also falls outside these counts.

Proof keys retain diagnostic positions wherever they occur in the
program. Shifting declarations can cause misses. The [verifier](incremental.md#proofs)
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
telomare check "$work/Incremental.tel" --store "$work/store" --compiler embedded
telomare build "$work/Incremental.tel" --store "$work/store" --compiler embedded
telomare compile "$work/Incremental.tel" --store "$work/store" --compiler embedded
echo 3 | telomare stream "$work/Incremental.tel" --store "$work/store" --compiler embedded
```

The first build reports `specializations 0 built, 1 reused` for `step`.
The module verification hit covers `nextIndex` and `double`. The paired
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
telomare check "$work/Incremental.tel" --store "$work/store" --compiler embedded
telomare check "$work/Incremental.tel" --store "$work/store" --compiler embedded
sed 's/1 + tally xs/2 + tally xs/' examples/surface/Counts.tel > "$work/Counts.tel"
telomare check "$work/Incremental.tel" --store "$work/store" --compiler embedded
```

The second check prints `store: check [cached]`. The edit changes the
bundle, so the third check prints `store: check [miss]` and reports
one module verified and one reused. Restoring the original source
recovers the original result. Warnings travel with a successful reply.
Failed checks never enter the store.

Each successful request points to its reply by content digest. Different
source bundles that produce identical replies share one object. Missing
or damaged objects cause a miss and are repaired on a successful rebuild.

The [host](../self-host/CompilerCache.hs) hashes the exact request inputs,
including sibling files and shipped modules. This lets the compiler keep
sole ownership of import selection and proof dependencies. It also means
an unrelated sibling edit invalidates the bundle reply. The inferred and verified
modules, specializations and proofs can still be reused.

The key also covers the compiler, by its contents if it was named with
`--compiler`. Two compilers never share a reply.

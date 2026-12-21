# Testing and incremental compilation

[newlang](../README.md) · [Running and hosting](execution.md) · [Resource bounds](optimization.md) · [Compiler internals](compiler.md)

Use `newlang test` to run a module's Boolean examples. The compiler also
checks the module's laws, even those that no test calls. It can reuse
three different results across invocations.

| What can be reused? | What determines a hit? |
| --- | --- |
| [Test outcome](#content-addressed-tests) | The closed test program and evaluation convention |
| [Compiler work](#incremental-proof-checking) | The dependencies of the individual type, specialization or proof |
| [Resource analysis](#sharing-analysis-across-builds) | The specialized code, model and analysis used |

**Choose a trusted local store.** Checksums detect accidental damage.
Anyone with write access can influence proof acceptance and execution.
`test`, `hash` and `show` default to `.newlang/store`. Give `check`, `build`
or `stream --backend interpreter` an explicit `--store DIR` to enable reuse.

Run the examples from the repository root after [building newlang](../README.md#run-a-terminal-app).

## Content-addressed tests

Run [CountTests.surface](../examples/surface/CountTests.surface) twice with a
fresh store. Copy the files so you can edit them without changing the checkout.

```sh
work=$(mktemp -d)
cp examples/surface/CountTests.surface examples/surface/Counts.surface "$work/"
newlang test "$work/CountTests.surface" --store "$work/store"  # 3 ran, 0 cached
newlang test "$work/CountTests.surface" --store "$work/store"  # 0 ran, 3 cached
```

Each top-level definition named `test` followed by an uppercase letter or
underscore must have type `Bool`. The runner discovers tests in the named
module, including private definitions. A test module can import helpers and
doesn't need a `step`. An empty suite is an error.

Each run checks the source and imports and compiles each test to a
closed Core term. The runner caches [compiler work](#incremental-proof-checking)
and evaluation results separately. The summary counts evaluations.
Change `1 + tally xs` to `2 + tally xs` in the copy of
[Counts.surface](../examples/surface/Counts.surface) under `$work`. Run the same
test command again. The two tests that call `tally` rerun. `testThree` fails and `testSum` stays cached.
Reverting the edit recovers the original results. Even two different
tests that compile to the same constant can share one result.

The runner prints each test's name, outcome, cache status and Core ID.
Cached test failures still cause a nonzero exit. Use `--no-cache` to
check every proof and evaluate every test without reading or writing
the store.

## Incremental proof checking

In [Incremental.surface](../examples/surface/Incremental.surface), `nextIndex`
uses the imported `Counts.tally` and `double` is independent of it. Try
changing the imported implementation in a temporary copy.

```sh
work=$(mktemp -d)
cp examples/surface/Incremental.surface examples/surface/Counts.surface "$work/"
newlang check "$work/Incremental.surface" --store "$work/store"
newlang check "$work/Incremental.surface" --store "$work/store"
sed 's/1 + tally xs/2 + tally xs/' examples/surface/Counts.surface > "$work/Counts.surface"
newlang check "$work/Incremental.surface" --store "$work/store"
```

The second check reuses the prelude and all four definitions. The last
check shows which work depends on the implementation of `tally`.

| Definition | Type inference | Specialization | Symbolic proof |
| --- | --- | --- | --- |
| `Counts.tally` | Miss | In caller | In caller |
| `Incremental.nextIndex` | Cached | Miss | Miss |
| `Incremental.double` | Cached | Cached | Cached |
| `step` | Cached | Miss | Miss |

The edit preserves the type of `tally`, so `nextIndex` keeps its inferred
type. The recursive function `tally` has no separate promise. Specializing
`nextIndex` needs the new body of `tally` and checks its descent. Look for
`infer Incremental.nextIndex [cached]` and
`specialize @Incremental.nextIndex [miss]` in the trace.

Renaming `xs` to `items` throughout a clause, moving the file to another
directory or adding comments preserves all three keys. You can also rename
`tally` and update its callers. The trace prints the current name on hits.
Changing a reference to point to a different binder changes the key.

The [type checker](../src/Surface/Typed/Check.hs) stores mutually recursive
definitions together, including their local bindings. It numbers binders
by lexical scope and records the types of referenced definitions,
constructor layouts, visible domains and interfaces. It allocates type
variables and interface adapters relative to the group so earlier edits
can change the compiler's fresh variable counter without invalidating it.
Domain and interface identities remain nominal. The compiler's bundled
prelude has a separate versioned entry tied to its embedded sources.

The compiler constructs a separate proof program for each interface
obligation, including its reachable definitions. It checks a module's
closed bindings together and checks each test, step and rewrite proposal
separately. The [specializer](../src/Surface/Elab.hs) keys the first-order
program by a [graph of definition hashes](../src/Surface/Semantic.hs).
References use graph indices so cycles and shared dependencies survive
renaming. An executable step includes the functions it reaches and
all eagerly evaluated bindings. Editing an unused function can leave
the step cached even when the function needs its own new proof.

The compiler keeps a table of names and source locations for the current
invocation. It uses this table to label cached programs and regenerates
warnings during name resolution. For example, a rename can introduce a
shadowing warning while preserving the compiled program.

The [proof key](../src/Surface/ProofCache.hs) covers the complete
specialized program **before erasure**, including assumptions, assertions,
recursive measures and the prover version. Moving a definition to a
different line preserves its key. Adding an assertion can change the key
even if the emitted Core stays identical.

Only successful symbolic checks enter the cache, along with the set of
recursive instances proved to have a linear path bound. On a hit, the
compiler still checks measure dependencies and termination for the
current program. It parses the source and checks module exports and
equations on each invocation. A failed proof reports the current source
location.

`check`, `build` and `stream --backend interpreter` share these artifacts when
given the same `--store DIR`. The test runner uses its usual store.
Use a **trusted local directory**. Checksums detect damaged records,
but anyone who can write valid records can influence proof acceptance
and the program that runs.

## Inspecting stored terms

```sh
work=$(mktemp -d)
id=$(newlang hash examples/surface/DualCount.surface --store "$work/store")
newlang show "$id" --store "$work/store" > "$work/recovered.core"
newlang hash "$work/recovered.core" --store "$work/store"  # prints the same ID
```

`hash` accepts a Core file or the step of a surface program. You can also
give `show` an ID printed by `test`. The store drops identities in
composition and associates composition to the right. Each canonical node
gets a SHA-256 ID from a version prefix, its constructor and the ordered
IDs of its children. Names and formatting disappear. Equivalent programs
with different canonical trees can still have different IDs.

[Core.Content](../src/Core/Content.hs) keys derived artifacts by a versioned
operation and its input IDs. For tests, the operation specifies the
evaluator, zero input and Boolean result convention. The store checks
each recovered node and binds result checksums to their keys. A damaged
test result triggers fresh evaluation. Use a trusted local directory
because the checksums only detect accidental damage.

## Sharing analysis across builds

Pass `--store DIR` to `build` or `stream --backend interpreter` to reuse
analysis from a trusted local directory. Omit it to recompute everything.
The store can influence resource decisions, so only use a directory whose
writers you trust.

```sh
work=$(mktemp -d)
for program in DualCount Length DualCount; do
  newlang build "examples/surface/$program.surface" --model digits \
    --all-inputs --contracts --store "$work/store" -o "$work"
done
printf '[1,2]\n' | newlang stream "$work/DualCount.core" --state '[7]' \
  --backend interpreter --model digits --cost --store "$work/store"
```

Watch the `store:` lines on stderr. The imported `Counts.tally` and the
prelude's `length` compile to the same standalone traversal. Their callers
construct different results, so they need separate cost programs.

| Invocation | Traversal contract | Step predictor |
| --- | --- | --- |
| Build `DualCount` | Miss | Miss |
| Build `Length` | Cached | Miss |
| Rebuild `DualCount` | Cached | Cached |
| Run `DualCount.core` with `--cost` | Unused | Cached |

Predictor keys include the canonical step ID, model, report schema and
generator version. Changing to `--schema allocation` generates a new
predictor. The contract key uses the specialized traversal ID, model and
analysis version, so it survives a schema change. A change to the model
requires fresh analysis of both.

The compiler also [reuses source proofs](#incremental-proof-checking),
matches each traversal in its caller and checks the current ceilings.
A finite-domain build also checks
state closure and compares plan outputs on every invocation. The
interpreter checks the current budget on each boundary and can
[skip prediction](optimization.md#skipping-prediction-with-a-time-bound)
when bounds settle all requested limits. Damaged entries trigger recomputation.

For reuse across different callers, see [checked equivalences](optimization.md#reusing-checked-rewrites)
and [traversal substitution](optimization.md#reusing-a-traversal-in-another-caller).

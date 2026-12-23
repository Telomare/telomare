# Testing and incremental compilation

[Telomare](../README.md) · [Running and hosting](execution.md) · [Compiler internals](compiler.md)

Use `telomare test` to run a module's Boolean examples. The compiler also
checks the module's laws, even those that no test calls. It can reuse
two different results across invocations.

| What can be reused? | What determines a hit? |
| --- | --- |
| [Test outcome](#content-addressed-tests) | The closed test program and evaluation convention |
| [Compiler work](#incremental-proof-checking) | The dependencies of the individual type, specialization or proof |

**Choose a trusted local store.** Checksums detect accidental damage.
Anyone with write access can influence proof acceptance and execution.
`test` defaults to `.telomare/store`. Use `check --store DIR` for incremental checks.

Run the examples from the repository root after [building Telomare](../README.md#run-a-terminal-app).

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

Each run checks the source and imports and compiles each test to a
closed first-order program. The runner caches [compiler work](#incremental-proof-checking)
and evaluation results separately. The summary counts evaluations.
Change `1 + tally xs` to `2 + tally xs` in the copy of
[Counts.tel](../examples/surface/Counts.tel) under `$work`. Run the same
test command again. The two tests that call `tally` rerun. `testThree` fails and `testSum` stays cached.
Reverting the edit recovers the original results. Even two different
tests that compile to the same constant can share one result.

The runner prints each test's name, outcome, cache status and result key.
Cached test failures still cause a nonzero exit. Use `--no-cache` to
check every proof and evaluate every test without reading or writing
the store.

## Incremental proof checking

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
closed bindings together and checks each test and step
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
even if the erased program stays identical.

Only successful symbolic checks enter the cache. On a hit, the
compiler still checks measure dependencies and termination for the
current program. It parses the source and checks module exports and
equations on each invocation. A failed proof reports the current source
location.

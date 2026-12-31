# Testing and the store

[Telomare](../README.md) · [Running and hosting](execution.md) · [Compiler internals](compiler.md)

Use `telomare test` to run a module's Boolean examples. The compiler also
checks the module's laws, even those that no test calls. The store
keeps three kinds of results, with any [compiler](execution.md#choosing-a-compiler).

| What can be reused? | What determines a hit? |
| --- | --- |
| [Test outcome](#content-addressed-tests) | The closed test program and evaluation convention |
| [Compiled test image](#inspect-definition-identities) | The compiler and the content ID of the test |
| [Checked plan, module check or native reply](#bundle-cache) | The compiler, request, entry name and complete source bundle |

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

## Native builds

`check`, `build`, `compile` and `stream` each keep the reply to their request.
Try these commands on x86-64 Linux.

```sh
work=$(mktemp -d)
cp examples/surface/Incremental.tel examples/surface/Counts.tel "$work/"
telomare build "$work/Incremental.tel" --store "$work/store"    # build [miss]
telomare compile "$work/Incremental.tel" --store "$work/store"  # compile [miss]
echo 3 | telomare stream "$work/Incremental.tel" --store "$work/store"
```

The build produces the step and its forecast. `compile` requests just the
step, so it has a separate key. The stream then reports `stream [cached]` and
prints `(3, 6)`. It links the cached code and runs it with the supplied input
and state. The store holds compiler replies. It never replays application
output.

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
bundle, so the third check prints `store: check [miss]` and checks all of
it again. Restoring the original source recovers the original result.
Warnings travel with a successful reply. Failed checks never enter the store.

Each successful request points to its reply by content digest. Different
source bundles that produce identical replies share one object. Missing
or damaged objects cause a miss and are repaired on a successful rebuild.

The [host](../self-host/CompilerCache.hs) hashes the exact request inputs,
including sibling files and shipped modules. This lets the compiler keep
sole ownership of import selection and proof dependencies. It also means
that an edit to an unrelated sibling causes a miss. There is
[no reuse below a bundle](history.md#dropping-the-unit-cache), because checking
one again is quick.

The key also covers the compiler, by its contents if it was named with
`--compiler`. Two compilers never share a reply.

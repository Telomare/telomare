# Testing and incremental compilation

[Telomare](../README.md) · [Running and hosting](execution.md) · [Compiler internals](compiler.md)

Use `telomare test` to run a module's Boolean examples. The compiler also
checks the module's laws, even those that no test calls. It can reuse
two different results across invocations.

| What can be reused? | What determines a hit? |
| --- | --- |
| [Test outcome](#content-addressed-tests) | The closed test program and evaluation convention |
| [Compiler work](#bundle-cache) | The compiler image, request, entry name and complete source bundle |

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
closed first-order program. The runner caches [compiler work](#bundle-cache)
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
bundle, so the third check prints `store: check [miss]`. Restoring the
original source recovers the original result. Warnings travel with a
successful reply. Failed checks never enter the store.

The [host](../self-host/Telomare.hs) hashes the exact request inputs,
including sibling files and shipped modules. This lets the compiler keep
sole ownership of import selection and proof dependencies. It also means
an unrelated sibling edit invalidates the bundle. The older seed cache
could reuse individual proofs after edits. Its entries cannot certify
the self-hosted compiler's decisions. Existing stores can be left in
place. The new keys start cold.

Only the bundled compiler supports `--store`. To check with a pinned
compiler, omit `--store` and use `--compiler PATH`.

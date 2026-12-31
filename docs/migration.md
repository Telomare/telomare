# Migration

## To native compilers and one checker (December 2026)

The CLI uses a [native compiler](execution.md#choosing-a-compiler) if there is
one, and the Haskell checker in `src/` is gone. No program changes its meaning
and saved state stays valid.

| Before | Now |
| --- | --- |
| The CLI interprets the compiler unless `--compiler` is given | Run `telomare bootstrap` once per version. `--compiler embedded` forces the interpreter |
| `--store` only without `--compiler` | Works with every compiler. Replies of the interpreter and of a native compiler have separate entries, so the first request after switching misses |
| `TELOMARE_COMPILER` ignored with `--store` | Always used, unless `--compiler` is given |
| `--compiler-cells` defaults to 3,000,000 | Defaults to the largest arena |
| `Telomare.checkFileWithStats`, `testFileWithStats` and similar functions | Every function takes `Settings`. Pass `defaults`, or name a compiler and a store |
| `--store` reuses inferred modules, proofs and specializations, with counts in `CacheStats` | It keeps test outcomes, test images and whole replies. `checkFile`, `testFile` and `compilerFor` report a hit as a `Bool`. Old entries are never read again, so delete the store directory to reclaim the space |
| Status 4 without a position covers both limits and bugs | A program that exceeds a [budget](compiler.md#work-limits) gets status 2 and tag 44 to 48, with the definition as payload. Status 4 means a bug in the compiler and has a record with tag 49. Tools that read replies must accept it |
| `Output.encode`, `X86.emitPlan` and `X86.emitMeasured` return a reply | They return `Either Issue` with the rows. `SourceRequest.respond` makes a reply |
| Cabal library `telomare:reference`, suites `telomare-test`, `obligation-test`, `linear-test`, `resolver-test`, `typecheck-test` | Removed. The [suites](compiler.md#checking-the-compiler) test the shipped compiler |
| `import Surface.Prove` and other checker modules | No replacement. Use the queries of the public library |

## From the seven-form Core

Rebuild from `.tel` source. The native compiler and its resource programs
use the same verified calls, continuations and scheduling decisions.
Keeping a translator for saved terms would also keep a second loop,
metering and storage model. A term alone cannot recover the source
proofs or the native plan that a matching forecast needs.

| Previous use | Migration |
| --- | --- |
| `build` followed by reading two `.core` files | Run `build App.tel -o DIR` and invoke `DIR/App.step` and `DIR/App.cost` with matching state, inputs and worker counts. |
| `eval`, `hash`, `show` or a stored term ID | Recover the original source or use the previous release in isolation. There is no term importer. |
| `stream --backend …` | Use `stream App.tel` or the compiled step. `--jobs` schedules work within a record. |
| `--seed`, assembly output or a saved compiler term | Use the default compiler or `--compiler PATH` with a trusted [rebuilt executable](../self-host/README.md). Inspect objects with `objdump -dr`. |
| Reference or digits reports, checked admission and stream certificates | Recalibrate limits in [native units](execution.md#forecasting-a-native-step). Native forecasts cover successful dispatch. No automatic preflight or stream-wide guarantee is provided. |
| Proof-directed rewrites, plan selection or an equivalence store | Keep the laws and choose the implementation in source. Measure it with its own forecast. |
| Haskell arena sessions or C tape descriptors | Regenerate [bindings](execution.md#host-bindings-haskell-and-c). Haskell sessions use the portable evaluator. Link C wrappers with the generated `.native.o` and matching runtime. |

Raw tree encodings and the `step` boundary are unchanged. Keep saved state
only if the application still uses the same encoding. Native outputs target
x86-64 Linux. Source checks, tests, terminal apps and Haskell evaluation do
not require the native target. Compiler cache entries use versioned keys and
rebuild on a miss. Old stored terms and analysis records can be archived.

### Why remove the old execution path?

Simply hiding the term reader would leave every seed build responsible
for constructing and costing a bounded loop. A function can branch twice
on small inputs yet return immediately above 100. At an input of 2^64,
materializing a geometric iteration bound can already be infeasible. The
native plan executes the guard first. The [regression](../test/compiler/BuildCheck.hs)
checks both the cheap exit and refusal on a later expensive record.

The old Bend proofs applied to those retired semantics. The current
[termination argument](../proofs/termination.md) and [native accounting
argument](../proofs/native-recursion.md) are paper arguments supported by
differential tests. There is no machine-checked proof of native code generation.

## From the seed front end

The public Haskell library now exposes [Telomare](../self-host/Telomare.hs).
Replace imports of `Surface.Compile (Compiled, compileFile)` with
`Telomare (Compiled, compileFile)` and regenerate Haskell bindings.
Use `schemaFile` for wire declarations, `typesFile` for public interfaces
and `inspectFile` for printable IR. Clients that used the seed AST,
specializer or prover directly must port to queries or stay on the
previous version. The seed library is private.

Scripts that match old diagnostic prose should use the source location
and numeric tag. The checker reports pattern shadowing. The old
seed's unused-name warnings and per-definition cache traces are gone.
See [bundle caching](store.md#bundle-cache) for how edits affect reuse.

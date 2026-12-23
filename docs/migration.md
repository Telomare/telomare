# Migrating from the seven-form Core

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
| `--seed`, assembly output or a saved compiler term | Use the bundled compiler or `--compiler PATH` with a trusted [rebuilt executable](../self-host/README.md). Inspect objects with `objdump -dr`. |
| Reference or digits reports, checked admission and stream certificates | Recalibrate limits in [native units](execution.md#forecasting-a-native-step). Native forecasts cover successful dispatch. No automatic preflight or stream-wide guarantee is provided. |
| Proof-directed rewrites, plan selection or an equivalence store | Keep the laws and choose the implementation in source. Measure it with its own forecast. |
| Haskell arena sessions or C tape descriptors | Regenerate [bindings](execution.md#host-bindings-haskell-and-c). Haskell sessions use the verified seed evaluator. Link C wrappers with the generated `.native.o` and matching runtime. |

Raw tree encodings and the `step` boundary are unchanged. Keep saved state
only if the application still uses the same encoding. Native outputs target
x86-64 Linux. Seed checks, tests, terminal apps and Haskell evaluation do
not require the native target. Seed cache entries use versioned keys and
rebuild on a miss. Old stored terms and analysis records can be archived.

## Why remove the old execution path?

Simply hiding the term reader would leave every seed build responsible
for constructing and costing a bounded loop. A function can branch twice
on small inputs yet return immediately above 100. At an input of 2^64,
materializing a geometric iteration bound can already be infeasible. The
native plan executes the guard first. The [regression](../self-host/BuildCheck.hs)
checks both the cheap exit and refusal on a later expensive record.

The old Bend proofs applied to those retired semantics. The current
[termination argument](../proofs/termination.md) and [native accounting
argument](../proofs/native-recursion.md) are paper arguments supported by
differential tests. There is no machine-checked proof of native code generation.

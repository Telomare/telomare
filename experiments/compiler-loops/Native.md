# Running BuildMain as native x86-64 code

This records the prototype at `2fec4c9`. Use that revision with this
study directory to reproduce the patches. For the integrated version,
see [native loop sharing](../../docs/self-hosting.md#native-loop-sharing).

**Compile a trusted compiler once per release or cache it locally.** Keep
the canonical Core step and predictor for bootstrap checks and portable
execution. On x86-64 Linux the native step was the fastest runner we tried,
even though the compiler's Core was unchanged.

## Results

The [interpreter study](README.md) describes the stage 2 input, host and
measurement boundaries. The [39 new samples](native.csv) are three rounds
on one CPU, reversing order in round two. Other builds ran concurrently.
Each process loaded the same binary request and returned exactly the bytes
from the Haskell Core evaluator. Times below are median execution seconds
after loading and before writing the reply.

| Request | Native | Arena interpreter | Register prototype |
| --- | ---: | ---: | ---: |
| Check with an empty Prelude | 0.002 | 0.003 | 0.003 |
| Check `step = snd` with the library | 0.575 | 2.036 | 1.207 |
| Build CheckedCounter and predictor | 0.630 | 2.240 | 1.328 |
| Reject bad_cyclic | 0.607 | 2.166 | 1.287 |

The native (`cached`) and arena (`lazy`) columns use the same C helpers,
lazy spine cache and collector. The prototype has its own runtime.
**Turning off the native cache** (`plain`) raised the small check to
2.045 seconds. Native instruction selection alone leaves the cost of
repeatedly traversing lists. Rechecking the library is still worth
investigating even with native execution.

In a separate single run the native compiler **rebuilt itself in 56.03 s**
(56.58 s process time, 5.65 GiB peak RSS, 240 million cells, 35 collections).
The entire 104,420,248-byte reply matched the two previous rebuilds,
including the predictor. Those took 82.37 s with the register prototype
and 135.73 s with the arena interpreter using the eager cache.
A smaller CheckedCounter build also matched at one and two million cells,
forcing 280 and 91 collections respectively.

## How it works

Stock `newlang compile --emit obj` exhausted the 5 GiB GHC heap after
91.16 s. Both backends expand loop bodies at every use. [Native.hs](Native.hs)
instead feeds the 716 shared bodies into the existing x86 optimizer,
register allocator, encoder and ELF writer separately. The [backend
patch](native.patch) sends loop calls through the existing two-operand
helper ABI to [Native.c](Native.c). A caller keeps its fuel and live roots
while the callee runs on a separate frame. Native allocations bypass the
C allocator, so the lazy cache records spine lengths on first traversal
and the collector clears entries for reclaimed cells.

Emitting the objects from saved Core took 36.63 s with 1.93 GiB peak RSS.
Compiling the C driver and linking took another 1.40 s. The resulting
executable is 74,138,480 bytes. A repeat build with the script below
took 39.52 s plus 1.40 s and gave byte-identical executables. These
costs exclude building the experimental Haskell driver. Preparing a
fresh compiler for each small check would erase the speedup.

### Independent x86 correctness bug

The initial native build crashed. This small Surface program reproduced
the crash on the stock backend at input 1.

```haskell
import Boundary
transition :: Nat -> Nat -> (Nat,Nat)
transition s i = (s,i - 2)
step = numbers transition
```

The fused monus instruction sequence cleared the borrow flag between
`sub` and `cmovb`, turning underflow into an invalid tagged value.
[monus.patch](monus.patch) moves the zeroing instruction before subtraction.
The regression constructs the operand pair to force fusion. Existing
arithmetic tests pass an opaque pair and can take the unary helper path.
In a separate copy the regression failed before the fix and the full
`cabal test x86-test` passed after it. Inputs 4, 2 and 1 then produced
2, 0 and 0. The production backend is unchanged.

## Reproduce

Use a fresh directory and run the [interpreter study](README.md#reproduce)
through `prepare` and `reference`. Its `self` command supplies the two
large reference replies for the last comparison.

```sh
native=experiments/compiler-loops/native.sh
"$native" "$work" "$compiler" prepare
taskset -c 3 "$native" "$work" "$compiler" bench > "$work/native.csv"
"$study" "$work" "$compiler" self
taskset -c 3 "$native" "$work" "$compiler" self
```

The optional `stock` command attempts ordinary object generation under
the heap limit. The script applies the subtraction fix and experimental
changes to temporary copies only.

This is a trusted single-request driver. It bypasses the CLI, uses global
frames, reserves the arena memo array and has no request-wide instruction
accounting across native calls. Before integration, make calls explicit
in shared lowering, bound the stack, give each session its own frames and
cache, and test resource limits and differential parity on the full corpus.
Cache a native artifact by step ID, target, backend version and runtime ABI.

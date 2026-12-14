# Fixed workspace for native prediction

**Reuse the core predictor's scratch arena for native prediction.**
The [prototype](../arena/Backend/Arena/Prediction.hs) interprets the step's flat
tape and retains the [earlier native report policy](DirectStudy.md).
Its variable-sized simulated values, tree traversal stack and loop
state all have explicit capacities. The generated core predictor
still resolves ambiguous result staging. Production is unchanged.

~~~sh
experiments/run-admission-study.sh --workspace
experiments/run-admission-study.sh --workspace stress +RTS -K128k -RTS
~~~

## How the storage is bounded

Under the session lock, snapshot the staged boundary into the arena
already reserved for the generated predictor. Copy through the active
address prefix, preserving sharing. Trace the boundary to rebuild the
free list. The [admission study](AdmissionStudy.md) accounts for these
arrays and the separate live session. Keep both plans resident.

* Simulate pairs and numeral chains in the snapshot. Reuse the machine's
  arithmetic, projection and construction operations. Staging allocation
  stops on full. No collection occurs during native simulation, so no
  collector can interpret step registers using the fallback's root maps.
  This deliberately trades the ability to recycle garbage for a simple
  cumulative storage limit. Execution with collection may still succeed.
* Use the collector stack for pending right children while measuring a
  tree. At most one child is pending per ordinary ancestor. A path
  through the acyclic heap has at most C ordinary ancestors for C cells.
  Repeated edges contribute separately to the unshared size and work.
* The program counter iterates over the flat tape. Reuse the fallback's
  register and fuel vectors if sufficiently large. If a vector is short,
  allocate a separate one at preparation. For step lengths F and D and
  fallback lengths Fp and Dp, additional array bytes are
  8 F when F > Fp, plus 8 D when D > Dp. Include those bytes in any
  future opening check even when fallback is rare.
* Restore from the live session before fallback or a retry. Scratch
  references are private and expire after each attempt. No predictor
  pointer escapes into the live machine.

The meter charges each simulated instruction, each visited tree node
and each scanned ordinary operand link. Reserve a full ordinary addition
prefix before constructing it. Numeral scans are limited to a fixed
1,024-bit range. Measurement counts children separately at the result
root. Copying and resetting the scratch prefix remain separate work
bounded by configured capacity. These units differ from the boxed
prototype's prediction fuel. Reported step time retains its meaning.

The implementation still uses host Natural scalars and a constant
number of strict counters. Numeral and node totals are checked against
the width limit. Other totals are bounded by the fuel, tape size and
capacities. Arithmetic temporaries, closures, runtime stack, garbage
and compilation are outside the array formula. No physical RSS bound
or §15.1 conversion constants are claimed.

## Checks

[The driver](PredictionMemory.hs) compares the new path with the prior
boxed predictor and the generated core predictor on the same staged
boundary. The live session has 512 cells and eight words per bank.
Prediction has 1,024 cells and 16 words per bank. Every record is
refused once with zero fuel before retry. The driver checks exact fuel
and one less, all six report fields, the staging alternatives and the
original step output. It reruns the portable predictor after native
execution to check that the reused storage still works.

Independent controls interrupt huge repeat fuel, an enormous ordinary
addition, a 1,025-bit numeral and an exponentially shared result.
A 64-cell workspace also refuses during allocation and before an
oversized snapshot. Each control successfully retries a smaller input.

The small-stack test constructs its boundaries directly. A left-nested
tree 100,000 pairs deep completed at 100,002 occupied cells. A million
loop iterations completed with three occupied cells and 24 additional
vector bytes against a minimal fallback plan. Both ran with a 128 KiB
GHC stack limit. These are stress checks, not a general stack proof.

## Measurements and decision

All [168 records](PredictionMemory.csv) agreed. The 164 direct results
were faster than portable prediction alone. The four intentional
fallbacks were slower. The highest observed scratch occupancy was 397
cells. No record needed an extra register or fuel array. A second build
reproduced every non-timing field.

| Sample | Median core | Median boxed | Median workspace | Median core / workspace ratio |
|---|---:|---:|---:|---:|
| 59 fixture records | 14.77 µs | 2.14 µs | 1.80 µs | 7.99× |
| All 168 records | 10.52 µs | 0.88 µs | 1.03 µs | 9.50× |

Each measurement uses six warm batches in rotating order, averaging
the two middle per-call elapsed times. Ratios are medians of paired
measurements. The workspace time includes the snapshot and any fallback.
Parsing, preparation and actual step execution are excluded. Compared
with the boxed path the workspace won 57 of 59 fixture records but
only 73 of 168 overall. On small records the copy can cost more than
building a few host values.

The workspace gives admission experiments an explicit storage limit.
The [shared dispatch study](SharedDispatch.md) compares the integrated
instruction implementation with the original execution and prediction
loops on generated plans. Future admission work should keep workspace
exhaustion distinct from a completed report that exceeds a program budget.

The [hybrid admission study](HybridAdmissionStudy.md) tests that workspace
at the session gate, including independent native and fallback limits.

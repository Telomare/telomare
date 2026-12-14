# Phase 4 — arena conformance review

**Decision — keep the arena experimental.** The opt-in engine has useful
evidence for value and boundary correctness. It cannot yet make the cost
or admission guarantees of [§§14–15](../spec.txt). Keep the interpreter
as default and retain the [CLI restrictions](ArenaIntegration.md#cli-contract).
This review proposes a first predictor design. It publishes no model,
conversion constants or report format.

## Three reproducible admission failures

[ConformanceChecks](../test/arena/ConformanceChecks.hs) exercises the
production policies Deferred and OnFull. Run `cabal test arena-test`.
Each refusal must occur before any output or acknowledgement.

| Assumption being tested | Experiment | Result |
|---|---|---|
| An observed state footprint applies to every equal state | The step returns `((i,i),(s,s))`. Feed `[1,2]`, then `0`. Alternatively resume from the serialized duplicate list and feed `0`. | The first history retains three cells and succeeds in seven. Parsing the same state needs five cells and the next boundary fails in seven. In 16 cells both histories give the same output. |
| Reachable cells cover occupancy | Run identity from zero on the numeral 2^63. Both inner boundary pairs compress to the numeral 2^63 + 1. | The two new limbs and outer pair are reachable. The original input limb still occupies a slot. Three cells fail during construction and four suffice, with three limb allocations and one pair allocation. |
| Completing the tape guarantees completion of the record | Return state 1 and the square of 2^40. Use 16 cells and the exact straight-line tape length including halt. | One word per bank suffices for dispatch. Multiplication borrows two banks, but decimal conversion cannot reload 2^80 into one. Two words succeed. One fewer instruction still fails. |

The first example gives the **same step and logical boundary** to any
portable predictor. It must cover both layouts. The second concerns
host construction and space awaiting reclamation. The third separates
the step result from delivery. None of these refusals demonstrates a
violation of a published budget.

## Audit against the specification

| Obligation | Evidence | Remaining requirement |
|---|---|---|
| §§7.4a, 15.1.1–2 | [Graph](../arena/Backend/Arena/Graph.hs) selects branches, shares dominating definitions and removes unused work. [Machine](../arena/Backend/Arena/Machine.hs) runs a flat tape. [Phase 3 checks](ArenaIntegration.md#deterministic-arena-regressions) compare values, arithmetic, lifetimes and collections. | Justify the transformations and all six intrinsics on arbitrary trees. In particular addition can prepend pairs and subtraction or division can return a shared suffix. A numeral-only proof misses these cases. |
| §§8.2–8.9, 15.1.4, 15.4 | [Session](../arena/Backend/Arena/Session.hs) counts repeated edges, pins old state and count, keeps the candidate and output through acknowledgement and reclaims on commit or rollback. The suite covers seeds, shared counts, reset and scratch refusal. | Preserve these invariants in the bounding relation. Allow for count construction and reuse of the old annotation. Output retained by a caller belongs to the host. |
| §§7.6–7.11, 14 | [Core.Report](../src/Core/Report.hs) selects reference or digits rules. Neither consumes the arena plan. [Field analysis](FieldStudy.md) uses additional occupancy information and an instruction cutoff. | Generate a total core predictor from the selected plan. Establish local bounds, composition, termination and a versioned schema with model-specific units. |
| §§15.1.3, 15.2–15.3 | The runtime has fixed arrays and [conditional collector bounds](PauseStudy.md). | Cover all reserved storage and work, then justify and publish all four physical constants for a specified execution environment. |
| §§15.5–15.6 | The CLI reports individual refusals and never silently retries on another engine. | Reserve prediction resources independently and demonstrate that each admitted step fits every applicable limit. |

## Recommended first construction

Start with **cumulative allocation and enough space to avoid dispatch
collection**. It gives a sufficient admission condition that can be
checked without first solving precise loop liveness. Expect conservative
refusals on long loops. Preserve the current collector for ordinary
experimental runs.

1. Bind the predictor to the same intrinsic selection, Branch graph,
   slot schedule, tape and root maps as execution. Use the structured
   blocks before flattening for structural recursion and account for the
   actual jumps emitted by flattening. Fix the capacity and bank profile
   as static model parameters or conservatively bound over the permitted
   profiles. Reject a mismatched profile. The only dynamic predictor
   argument is the §8.2 boundary.
2. Track exact logical values, an instruction sum, cumulative fresh cells,
   maximum bank width and work. Use mathematical naturals throughout.
   Use the physical representation size of an unshared value as a first
   upper bound. An ordinary pair costs one plus its children. A numeral
   below 2^63 costs zero cells, otherwise charge its binary digit count
   divided by 64 rounded up. Count repeated edges independently.
3. For initial occupancy U, separately cover state, input, both counts
   and the three boundary constructions. Charge each construction one
   pair or the full new numeral chain, even when it hides an operand.
   This relies on the session settling to pinned roots before parsing,
   the parser recycling replaced limbs and the host reclaiming input
   count temporaries when counting allocates limbs. Verify these
   assumptions independently. Cover transient parsing and counting peaks
   in host admission even when those cells are gone before dispatch.
4. Derive allocation attempts A for the **complete logical path** without
   a capacity or instruction cutoff. Check U + A ≤ C for capacity C.
   With no releases required, induction on attempts gives a free cell
   before every allocation. This covers delayed reclamation and rules
   out OnFull during admitted dispatch. Failure of this inequality
   leaves actual fit undecided. A later refinement can prove a survivor
   bound strictly below C at every allocation site and charge the
   [collection rule](CollectionBound.hs) including partial results,
   pinned roots, live slots and active fuel.
5. Bound post-dispatch host staging separately. For a simple sufficient
   check, add space for splitting the result and all temporary count
   limbs to U + A. This avoids staging retries. Include any cleanup
   attributable to the step in its time bound even if executed by the
   host. Exact size computation itself is host work under §8.4.

### Local rules to implement and test

| Operation | Required accounting |
|---|---|
| Constant, projections, pair | Charge dispatch and slot access. The tail of a wide numeral can allocate a whole replacement chain. Pairing zero with a numeral increments it and can grow a limb. |
| Primitive | Cover operand traversal, path selection, digit loads, carries, comparisons, multiplication, binary division, saves and any prefix copying. Bound intermediate widths even for a small result. Include a protected remainder while saving a quotient. |
| Test and move | Charge the test, selected arm and join move. Carry the chosen exact result. Bind each shared definition once in its actual scope. |
| Enter and back edge | Charge entry even for zero fuel. Charge the body and back edge on every trip. A continuing flag requires a tail operation even on the last unit of fuel. Preserve the next state during that operation. |
| Halt and return | Include halt, result transfer, retained roots and attributable cleanup. |

Use core repeat on the original logical fuel with early exit and
structural recursion at generation time for nested blocks. Require total
local arithmetic and representation-size helpers on every valid input.
A bounded run ending in InstructionLimit cannot supply the missing
iterations of a §14.3 report. Likewise the existing counters are finite
Int diagnostics and span multiple phases of a record.

### Physical accounting and admission

On a 64-bit build the following **array payload subtotal in bytes** is
visible directly in Machine.newArena, Workspace.new and prepareChecked.
Let F be frame slots, D static fuel depth and W words per bank.

~~~
25 C + 8 (F + D) + 32 W + 32 + bitmapBytes + indexBytes
~~~

The cell arrays use two 8-byte fields, a mark byte and an 8-byte tracing
stack entry per reserved slot. Scratch has four banks and four lengths.
Count the entire reservation even with zero live cells. Separately
include the instruction array, boxed instructions, retained plan and
blocks, array headers, references, locks, stack, transient allocations
and runtime management. Force or charge deferred preparation. The host
also needs parser arrays (9 bytes per slot), memo arrays (up to 8 C
bytes each), decimal buffer (20 W bytes), framing and I/O. Establish
overlap and reclamation bounds before taking maxima across phases.
A high-water counter or a benchmark percentile cannot justify c1–c4.

Keep time and peak space in the model report. Require sufficient
information for the host to check cells, bank width and instructions
independently, for example through additional schema fields. Validate
input framing and parsing before step admission. The same logical input
can have arbitrarily much leading whitespace. Check delivery resources
including canonical output bytes, conversion width and next-state
annotation before promising whole-record success. External I/O errors
remain possible. Reserve the predictor's own work and storage, including
any overlap with the session. An interrupted prediction yields no budget
verdict.

## Implementation follow-up

The [first prototype](PredictionStudy.md) interprets the selected
structured plan and checks instruction, allocation and width estimates
against execution. Its results motivate a second admission check for
programs that fit with collection. Subsequent experiments generated
portable core predictors and compared them with the Haskell prototype.
See the [default backend review](DefaultStudy.md) for current coverage.
Require independent physical accounting and admission tests before
exposing any arena model or cost flags.

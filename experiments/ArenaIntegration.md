# Arena integration design review

Phases 1 through 3 and the [Phase 4 conformance review](ArenaConformance.md)
are complete. Use `newlang run FILE --backend arena`
to select the experimental [arena library](../src/Backend/Arena.hs).
The interpreter remains the default. The arena has no published cost
model and cannot yet claim conformance under [spec §15.1](../spec.txt).

## What was verified

[The arena test](../test/arena/Main.hs) exercises the public and private runtime
without any benchmark modules. With GHC 9.12 it passed all 26 positive
surface fixtures, covering 59 records in order. Each fixture ran from
`cStep` and again after printing and parsing its core term. Each path
used Deferred with both OnFull and forced collection before every
allocation under two configurations, giving **472 successful arena advances**.
The check compares canonical output against the fixture, checks the fixture
against `Core.Eval.eval`, and requires exactly one completion callback.
It keeps a single session across each input sequence. Separate checks
cover invalid limits and two independent sessions using the same program.

Run `cabal test arena-test` or `sh experiments/run-integration-checks.sh`
from the repository root. The standalone script hides undeclared GHC
packages. The [CLI suite](../test/cli/Main.hs) launches the executable
on source files and saved artifacts, including warnings, incompatible
flags, limits, nonzero seeds, UTF-8, CRLF and recovery after refusals.
Run `cabal test cli-test` to exercise that path.

The offline Nix flake check passed on x86_64 Linux using the unpacked
Cabal source distribution with the project's flake and lock file. All
four test suites passed without the experiments directory.

### Deterministic arena regressions

The standalone studies and `cabal test arena-test` share the checks
below. Cabal runs them without timing thresholds or benchmark CSV files.
The standalone drivers still produce their measurement tables.

| Test module | What a regression would break |
|---|---|
| [LifetimeChecks](../test/arena/LifetimeChecks.hs) | Reusing a slot changes a value, or dropping a slot absent from the root map loses a required reference. |
| [MachineChecks](../test/arena/MachineChecks.hs) | The flat and recursive evaluators disagree on results or counters, or a stale reference prevents a second expansion in a tight arena. |
| [ControlChecks](../test/arena/ControlChecks.hs) | A sequence or branch exceeds its static fuel depth, or an exited driver keeps its fuel live. |
| [ScratchChecks](../test/arena/ScratchChecks.hs) | Arithmetic diverges from the primitive definitions at limb boundaries, or scratch exhaustion differs by dispatcher. |
| [BoundaryChecks](../test/arena/BoundaryChecks.hs) | A value fails to round-trip, preflight emits partial output, or a deep or shared value exceeds the traversal budget. |
| [SessionChecks](../test/arena/SessionChecks.hs) | A failed step commits state, an I/O exception gets swallowed or retried, or repeated updates retain dead cells. |
| [ReclaimChecks](../test/arena/ReclaimChecks.hs) | The four collection policies disagree across tight capacities or retain an obsolete sweep range. |
| [ConformanceChecks](../test/arena/ConformanceChecks.hs) | Admission assumptions overlook state sharing, unreclaimed input limbs or output conversion width. |

The tests exercise 256 consecutive doublings and verify the retained
state and exact size annotation after each one. The next doubling
exhausts scratch space. A reset must still observe the previous count
and release the retained cells. A separate public API check resumes a
multi-limb seed and reads back both the value and its node count after
a failed flush.

## Module and build boundaries

The public façade lives in `src/Backend/Arena.hs`. The six private
modules use a separate source root, `arena/`, so the tests can compile
the same code with access to forced collection. Existing study imports
re-export these modules from their original locations.

| Study name | Private module | Responsibility |
|---|---|---|
| [GraphIR](../arena/Backend/Arena/Graph.hs) | Graph | Lower selected code, validate SSA, schedule reusable slots |
| [RootMaps](../arena/Backend/Arena/Roots.hs) | Roots | Compute live roots at allocation sites |
| [Workspace](../arena/Backend/Arena/Workspace.hs) | Workspace | Arithmetic banks, typed failures |
| [Arena](../arena/Backend/Arena/Machine.hs) | Machine | Prepare packed maps and flat instructions, dispatch, trace and reclaim |
| [Boundary](../arena/Backend/Arena/Boundary.hs) | Boundary | Load one record, preflight and stream canonical output |
| [Stateful](../arena/Backend/Arena/Session.hs) | Session | Count shared values, pin roots and commit or restore state |

Keep the dependency direction from the backend to core terms and library
instructions. The frontend still returns a portable term. The CLI owns
file loading, diagnostics, record framing and policy. No backend import
belongs in `Surface.Compile`, `Core.Report` or the reference evaluator.

Prepare once per file using `compile True`, `Graph.lower Branch`,
`prepare` and `flatten`. Reuse the immutable program across sessions.
The façade validates limits when opening a session. It keeps addresses,
mutable arrays, raw dispatch, alternate collectors and probes private.
The session reports statistics separately from `Core.Report.Report`.

[newlang.cabal](../newlang.cabal) shares the private module list and
its array and transformers dependencies between the library and the
arena test. The [Nix source list](../flake.nix) includes `arena/` and
excludes experiments. [linear-test](../test/linear/LinearChecks.hs)
and [arena-test](../test/arena/Main.hs) live under test. Cabal packages
the surface fixtures and examples in the source distribution.

## CLI contract

[Main](../app/Main.hs) loads the step once, preserves compiler warnings
and selects a predictor only for the interpreter. [Options](../app/Options.hs)
rejects unknown, duplicate, missing and incompatible options before
loading the program. The [arena host](../app/ArenaHost.hs) never retries
a refused record on another engine.

| Request | Behavior |
|---|---|
| `run FILE` or `--backend interpreter` | Preserve current interpreter options and behavior |
| `run FILE --backend arena` | Run .surface or .core steps with the streaming session |
| Arena plus `--cost`, `--budget`, `--measure`, `--model` or `--schema` | Reject before reading stdin and explain the interpreter-only option |
| Arena plus `--state VALUE` | Parse and count the seed before the first record |
| Arena resource flags on the interpreter | Reject explicitly |
| `build`, `check`, `eval`, `ir` | Preserve existing artifacts and behavior. Reject unsupported backend flags |

The existing `--measure` branch obtains its result by executing
`Core.Cost.measure`. Reusing it would bypass arena execution. The
`--budget` comparison applies to a named model's time field. A dispatch
limit counts instructions and cannot substitute for that field. Keep
the interpreter's reference and digits metadata unchanged.

### Starting limits

The CLI takes its defaults from `Backend.Arena.defaultLimits`.
These are provisional host policy values for trying the engine. The
fixture run tested these defaults and smaller limits of 4,096 cells, eight words, 4,096 input
bytes, 1,024 parser slots, 4,096 output bytes and two million instructions.

| Flag | Default | Scope |
|---|---:|---|
| `--cells` | 65,536 | Shared arena including state, exact sizes, staging, values and garbage |
| `--bank-words` | 256 | 64-bit words per arithmetic bank, four banks |
| `--input-bytes` | 1,048,576 | UTF-8 bytes per record or seed excluding framing |
| `--parse-slots` | 65,536 | Delimiters and pending values |
| `--output-bytes` | 1,048,576 | Canonical ASCII bytes excluding line feed |
| `--instructions` | 2,000,000 | Flat dispatch including control flow and halt |

Parse using unbounded integers and check each range and derived array
length before conversion to Int. Require at least one bank word. Preserve
zero as a meaningful limit on other resources. Check the machine's
capacity and width guards, parser array sizes, packed bitmap products and
instruction indices. The frame and fuel stack follow the plan. The
instruction limit excludes compilation, input, size counting, arithmetic
within an instruction, GC work and output. These settings provide
neither a wall-clock deadline nor a process memory limit.

### Session and failure behavior

* Both public constructors select Deferred with OnFull. Other collection
  policies remain private.
* Begin at zero (§8.3). Treat an explicit seed as a host-provided resume.
  Reuse the bounded parser and exact count traversal, pin both roots and
  reclaim temporary cells. Failure to initialize is fatal.
* Preserve space/tab-only line skipping without buffering an unbounded
  record. Count leading whitespace toward the input limit for nonblank
  records. Accept a final record without a line feed. Specify UTF-8 and
  test CRLF handling. Preserve the interpreter's fatal syntax-error policy.
* On arena resource refusal before output, retain the old state, drain
  only the unread part of this record, report the line and reason to stderr
  and continue. Return failure at EOF if any record was refused so scripts
  can detect partial processing. Distinguish refusal from a proven budget
  violation. Stop on I/O errors.
* Keep the old state and exact count pinned through output preflight,
  newline and flush. Commit the new pair of roots after acknowledgement.
  Callback exceptions restore the old state and propagate. A partial
  external write cannot be undone. Never replay a record automatically.
  Serialize each session and prohibit callbacks from re-entering it.

## Specification status

| Obligation | Evidence and remaining work |
|---|---|
| §§7.4, 15.1.1–2, values and intrinsics | Differential tests support equivalence. Retain tests on arbitrary trees, canonical numerals, limb boundaries, sharing and branch lowering. Fixture success alone cannot establish universal equivalence. |
| §§8.2–8.9, 15.1.4, 15.4, boundary and ownership | Session counts exact logical nodes, including repeated edges, and preserves shared state through output. Tests cover seeds, rollback, reset and scratch exhaustion. |
| §§7.6–7.11, 14, bounding interpretation | A future arena predictor must use the same implementation plan, cover every permitted representation from the boundary alone and terminate with a core report. Initial occupancy and measured survivors are unavailable as implicit report inputs. |
| §§15.1.3, 15.2–15.3, physical cost | Still missing a published model, schemas, four constants and coverage of retained roots, scratch, control, reserved storage, delayed reclamation and collection work. Account separately for host-owned work such as exact size counting (§8.4). |
| §§15.5–15.6, admission | A failed attempt establishes a host refusal. A future admission path must allow for prediction itself and ensure an admitted step fits. |

Leave the [collection](CollectionBound.hs), [static](StaticGC.hs) and
[field](FieldGC.hs) studies outside the public cost pipeline. Running a
portable predictor as an ordinary core term on the arena is a separate
future feature. Its report would still describe the model in its header.

## Landing order and acceptance checks

1. **Complete.** The library and session façade are packaged.
2. **Complete.** The opt-in host, seed loading, validated options,
   streaming framing and refusal behavior have executable tests.
3. **Complete.** The regular arena suite runs lifetime, forced collection,
   arithmetic, control, streaming, rollback and reclamation checks.
4. **Review complete.** The [conformance review](ArenaConformance.md)
   identifies unresolved cost and admission obligations. Keep the
   interpreter as default. Keep arena cost flags disabled until the
   plan-specific report, physical accounting and admission behavior are validated.

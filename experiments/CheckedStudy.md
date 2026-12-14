# Checked arena sessions

[Backend.Arena.Checked](../src/Backend/Arena/Checked.hs) exposes opt-in
budget checks using the same [session engine](../arena/Backend/Arena/Session.hs)
as ordinary execution. The planner, workspace and admission gate stay
private. The command-line defaults and existing forecast are unchanged.
See the [Haskell example and units](../README.md#checked-arena-sessions).

## Contract

A checked program is immutable and can open independent sessions. It
contains one tape, its typed terminal decisions and the fixed array
charge. The [planner](TerminalStudy.md) can discard the scheduled graph
after preparation. No caller supplies a report or receives a live pointer.
A checked session owns its scratch heap and cannot be passed to ordinary
`advance` to bypass the gate.

* Prepare once. Ask `reservation` for a combined array allowance given
  ordinary arena limits and prediction cells and bank words. Check index
  ranges before allocation, including the separate prediction heap.
* Open at zero or from a serialized seed. A bad profile or a limit one
  byte below the reservation rejects opening before the seed callback.
  The seed parser and node counter are the same ones used by ordinary
  sessions.
* Each advance takes a work limit, a logical arena space limit in payload
  bytes, and native prediction fuel. Bounds are inclusive. The engine
  stages one input and predicts while holding the session lock. A negative
  fuel limit fails before reading input. After staging, a retry requires
  resupplying the record.
* The session lock covers the prediction snapshot, gate, dispatch, output
  and settlement. The internal gate returns its decision and evidence
  directly. Callback exceptions propagate after rollback. The host
  remains responsible for bytes already delivered to a sink.

| Outcome | Meaning |
|---|---|
| InvalidBudget | No input consumed |
| StagingFailed | Input parsing or boundary construction failed before prediction |
| Incomplete | No complete report, including prediction fuel, width or storage exhaustion |
| Declined | Complete six-field report plus all exceeded work, space, instruction, cell and bank limits |
| Admitted | Complete report and either an execution error or a committed step |

Only a successful step commits state. In particular, output length is
checked after admission. A short output allowance can produce an admitted
step with an output error. The report remains available for diagnosis.
A cell or bank shortfall withdraws a sufficient profile guarantee. It
does not prove a collecting execution would fail.

## Evidence

The [driver](CheckedStudy.hs) ran [9,942 records across 612 program cases](CheckedStudy.csv).
For each record it compared a continuing checked session with the
interpreter, serialized the previous state, and opened an independent
session with exactly the reported cell, bank and step instruction limits.
It first refused the record with work and space both zero, then accepted
it at the reported work and space. All six report fields and the output
agreed. Parser, input, output and prediction limits were held separately.
Reopening from text can change sharing and address history.

Additional controls exercised malformed seeds and inputs, invalid and
oversized profiles, snapshot overflow, native fuel and width cutoffs,
simulation cell exhaustion, simultaneous profile and budget failures,
failed acknowledgement and output refusal. A thread interrupted a long
prediction after the input was read and the next call observed the old
state. In a concurrent test, 64 callers shared two sessions opened from
one program. Each attempted one interrupted prediction and one successful
step. Each output identified its previous state, allowing an independent
replay of that caller's report. The histories had no missing or duplicate
commits. This exercises specific schedules and cannot prove every
interleaving safe.

The [permanent arena tests](../test/arena/GateChecks.hs) cover staging,
rejection, post-admission failures and scratch snapshots under all four
storage policies. They also interrupt a blocked gate and mix admissions
and refusals on one shared session. The 168-record native admission
comparison reproduced its CSV.

The [planner comparison](PlannerStudy.hs) checks structural equality of
the generated core accounting terms and the full tree of terminal choices
against [the original generator](BlockPrediction.hs). Both matched for
all 612 program cases above. The [terminal study](TerminalStudy.md)
also covers nested choices, joins and loop exits, with 641 terms and
10,302 records. The two studies overlap. They share the low-level
placement and arithmetic rules, so matching terms alone cannot validate
those rules. The [arena regression tests](../test/arena/PlannerChecks.hs)
evaluate the core terms and compare the six report fields with native
prediction on staged inputs.

~~~sh
cabal test --offline checked-test
experiments/run-checked-study.sh planner
experiments/run-checked-study.sh check
experiments/run-checked-study.sh arena
experiments/run-terminal-study.sh check
experiments/run-terminal-study.sh generated
~~~

## Integration status

1. The private gate, machine snapshot and [workspace constructor](../arena/Backend/Arena/Prediction.hs)
   tied to the step tape are in place. The machine checks the destination
   before copying. Indexed sessions conservatively copy the full capacity
   because occupied cells can be scattered.
2. The [requirements model](../arena/Backend/Arena/Requirements.hs)
   defines the demand record and prediction result. The
   [planner](../arena/Backend/Arena/Planner.hs) specializes the cumulative
   allocation pass and its [survey terms](../arena/Backend/Arena/Planner/Surveys.hs).
   When the last instruction constructs the result pair, the planner
   selects child staging directly. Other graphs use the full descriptor
   analysis. The [startup profile](CheckedProfile.md) measures the effect.
   The Cabal suite imports the exposed modules as a library client.
3. `requirementsModel` identifies the [requirements draft](ReservationStudy.md)
   as `arena-requirements-draft1`. Its work unit is a dispatch score and
   space counts logical array payload bytes. The separate
   [native forecast](ArenaCost.md) can use different staging and bank
   allowances. A forecast cannot be substituted for a checked demand.

The session allowance covers array payloads including temporary memo
tables, parser storage and digit buffers. It excludes compilation, boxed
metadata, host callbacks and GC overhead. Fuel excludes snapshot copying
and reclamation. The tests support experimental checks in model units.
They do not establish the physical conversion constants or management
guarantees in §§15.1–15.2, or a general proof of §15.6.

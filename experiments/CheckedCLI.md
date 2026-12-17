# Checked arena execution in the CLI

The CLI supports `stream --backend arena --checked` through the public
[checked session API](../src/Backend/Arena/Checked.hs). Arena is now the default for plain `stream`. Existing
interpreter `--budget` commands and `arena-cost`
are unchanged. The [runner](run-checked-cli.sh) builds the integrated
CLI. Only the profile command reverses the [patch](CheckedCLI.patch)
in a temporary directory to build the earlier executable for comparison.

~~~sh
experiments/run-checked-cli.sh check
printf '1\n18446744073709551616\n2\n' |
  experiments/run-checked-cli.sh stream examples/counter.surface --backend arena --checked \
    --max-work 11 --max-space 370 --array-bytes 16777216 --show-demand
experiments/run-checked-cli.sh profile
~~~

The counter prints `1` and `3`. The second record needs 15 work units and
552 logical bytes. The host reports both limits on stderr and continues
from state 1. The command exits with status 1 at EOF because it refused
a record. Omitting `--show-demand` suppresses successful reports.

## Interface

All allowances are inclusive. The first three options are required in
checked mode. Explicit limits let the caller decide both the per-step
budgets and how much storage to reserve before reading a seed.

| Option | Meaning | Default |
|---|---|---|
| `--max-work` | Dispatch work units per record | Required |
| `--max-space` | Logical arena payload bytes per record | Required |
| `--array-bytes` | Combined session array allowance including prediction | Required |
| `--prediction-fuel` | Simulation units per record | 2,000,000 |
| `--prediction-cells` | Snapshot and simulation cells | Live cell limit |
| `--prediction-words` | 64-bit words per prediction bank | Live bank width |
| `--show-demand` | Print completed successful reports on stderr | Off |

The six existing arena limits still apply. Work and byte caps accept
arbitrary nonnegative integers. Index and fuel limits are range checked
before conversion. The prediction defaults are starting points. Matching
live storage can still leave too little room for a simulation without
collection. Even a very large work budget cannot force an incomplete
prediction to admit a step.

The opening allowance is independent of per-step space. For the counter
at default capacities the reservation was 5,461,357 bytes. A host can
request `--array-bytes 0` to see the required amount before allocation.
This includes parser and scratch arrays, and excludes compiler, runtime
and callback overhead. The [model](ReservationStudy.md) offers no process
memory or elapsed-time guarantee.

## Results and failure handling

Checked execution shares the ordinary reader, line draining and flush acknowledgement.
It keeps stdout reserved for canonical program outputs. Failure diagnostics
identify the line and phase. Completed reports use `arena-requirements-draft1`
with all six fields. The dispatch forecast has different staging and bank
rules and cannot authorize a step.

| Outcome | Record handling |
|---|---|
| Startup, syntax or I/O failure | Stop immediately |
| Resource failure during staging | Drain the record and continue |
| Prediction interrupted | Report the cutoff without claiming any budget was exceeded |
| Completed report exceeding limits | List every exceeded limit and the report |
| Error after admission | Report the execution failure and completed demand |
| Success | Commit after output acknowledgement |

Recoverable failures preserve the previous state and cause failure status
at EOF. The tests cover source and saved steps, seed validation, exact
and one-unit-short limits, streaming pipes, CRLF, blank lines, an
unterminated last line and rollback after early and late failures.
These checks run in the regular [CLI test suite](../test/cli/Main.hs).

## Local timings

The [raw measurements](CheckedCLI.csv) cover six timed
processes per variant and workload after one unrecorded warmup, with starting order rotated. Times
are median wall milliseconds including program loading, planning,
opening, input and output to a file. The runner compares stdout byte
for byte after each round. Successful demand logging was off.

| Example | Records | Before integration | Ordinary | Checked | Checked / ordinary |
|---|---:|---:|---:|---:|---:|
| counter | 1 | 2.405 | 2.390 | 2.624 | 1.10× |
| gcd | 1 | 2.973 | 2.815 | 3.169 | 1.13× |
| sumlist | 1 | 3.122 | 2.851 | 17.903 | 6.28× |
| counter | 20,000 | 22.968 | 23.299 | 36.051 | 1.55× |
| gcd | 20,000 | 37.886 | 38.135 | 113.096 | 2.97× |
| sumlist | 20,000 | 64.696 | 66.892 | 243.494 | 3.64× |

The short runs include timer and startup noise. The sample cannot
establish a small ordinary-mode regression or isolate the cause of the
sumlist startup cost. The larger checked overhead persists on long
streams. The [follow-up profile](CheckedProfile.md) separates preparation from
per-record prediction and evaluates a shortcut for final pairs.

# Separating step requirements from session reservations

**Keep the program report independent of session settings.** Price a
specific session at the host boundary. A report describes one step
from the exact boundary value. The host also knows the machine limits,
input spelling, inherited addresses and arrays already reserved.

The [experimental generator](ArenaReport.hs) recognizes a second model.
Its header is `-- newlang-cost 1 arena-requirements-draft1 resources`.
The earlier [cumulative draft](ArenaReport.md) retains its model name
and meanings. Each reader rejects the other model's header.

~~~sh
experiments/run-arena-report.sh --requirements examples/gcd.surface standard > /tmp/basic.core
experiments/run-arena-report.sh --requirements examples/gcd.surface resources > /tmp/detail.core
experiments/run-management-study.sh --reservations
~~~

## Program report

The standard schema remains (time, space). The resources schema is the
right-associated tree (time, space, instructions, fresh-cells,
capacity-cells, bank-words). Dispatch work, dynamic instructions, fresh
allocations, sufficient cells K and bank width W follow the cumulative
draft. Its no-collection assumption requires a profile that covers K
and W. These are sufficient capacities. Falling short only withdraws
that guarantee.

Space is **F + 25 K + 32 W** in array payload bytes. F includes the
shared tape references and root maps once, frame and fuel slots,
machine counters and bank lengths. The 25 bytes cover value fields,
marks and the work stack. K already includes inherited storage, garbage
awaiting reclamation and staging. W covers all four scratch banks at
32 bytes per word of bank width. This is the footprint for a sufficient
logical arena, independent of spare capacity and input spelling.

The resources layout is needed to check cells and width independently.
No host GC field travels in this report. A cost term receiving only
the step boundary cannot infer the session's address history or limits.

## Host calculation

[Reservation.hs](Reservation.hs) combines a trusted report from the
same program with configured cells C, words per bank B and parser
slots P. Check C ≥ K, B ≥ W, and P ≥ the adapter's slot allowance first.

| Quantity | Bound |
|---|---|
| Arrays reserved, including one copy of the shared plan | space + 25 (C − K) + 32 (B − W) + 9 P |
| Temporary array bytes over this record | 24 R + 20 B |
| Total array allowance | reserved + temporary |
| Host collection work | 8 + 11 R |

Use R = C without history. With a certified upper bound H on the
highest surviving address, use R = max(H,K) per the
[collector analysis](ManagementStudy.md). Three memo tables may each
span R, and the digit buffer depends on the actual bank configuration.
A host starting empty can carry the maximum K seen since the last
empty settlement. Reset this bound only when no cells remain. For an
unknown seed or an uncovered failed attempt, use C until a reliable
bound is available. The probe reads the actual address before each
step as a tighter comparator.

For a known batch take separate maxima of K, W and parser allowance.
For a stream choose a fixed profile and check each record before relying
on the guarantee. Count the shared plan once across sessions using it.
A budget for the whole session must allow the actual reservation plus
temporaries. Charging the program's space a second time would count
the same arrays twice.

On valid records each opener and decimal token can add one pending
slot. A closer replaces at least the opener. With quotes the experiment
uses the character count to cover escapes and individual digit characters.
This needs the spelling before execution. Input bytes, output limits,
instruction limits, host integer ranges and predictor resources still
require independent checks. This prototype uses finite test inputs,
not a production streaming preflight.

## Results

[The study](ReservationStudy.hs) round-trips both schema artifacts,
compares the resources term across evaluators, checks native forecasts,
then replays complete persistent histories. Instrumentation is confined
to temporary source copies. The [218 replay rows](ReservationStudy.csv)
all passed output, parser, array and host collection checks with zero
dispatch collections. Deliberately short profile limits were also
rejected by the pricing function.

Across the 59 records in 26 existing fixture programs the median program
requirement was **889 bytes** in every profile. The following medians
are per record, including a copy of the shared plan. The last two
columns include temporary arrays.

| Profile (cells, bank words, parser slots) | Reserved bytes | Total without history | Total with running maximum |
|---|---:|---:|---:|
| Per-program batch maxima | 1,017 | 1,377 | 1,377 |
| Fixed small (512, 8, 64) | 14,265 | 26,713 | 14,631 |
| Default (65,536, 256, 65,536) | 2,237,049 | 3,815,033 | 2,242,375 |

The running maximum matched the bound using the actual high address
on 57 of 59 fixture records per profile. A history replacing a 3,000-cell
state exposes the difference. Records 3 and 4 both reported 377 bytes
and six cells. They began with one surviving cell each, at addresses
3,001 and 1 respectively. Observed host work fell from 12,010 to 26.
The maximum remained conservative until the state emptied.

Three additional checks explain why the host needs separate dimensions.

* A list and a subsequent wide numeral needed up to 103 cells and four
  words per bank on different records. The largest program report was
  2,802 bytes. Holding both maxima requires 2,898 bytes before parser
  storage, leaving a 96-byte shortfall if only the largest total is used.
* The numeral 1 with and without 128 parentheses gave identical 252-byte
  reports. Actual parser peaks were 129 and one. A pair of wide numbers
  took 158 characters but only three parser slots. Counting decimal
  tokens avoided an unnecessary refusal by the small profile.
* The fixed small profile covered every fixture plus the quoted and wide
  histories. It declined the complete history, independent-maxima and
  nested-spelling batches before execution. The other two profiles ran
  all five extra histories.

These are array payload estimates. They do not measure process memory,
physical latency or total host work. Keep the current runtime defaults
pending broader workloads. The next integration question is how the host
can check one record against an existing session before advancing it,
including refusals, state preservation and the cost of prediction itself.

The [admission study](AdmissionStudy.md) tests pre-dispatch refusal,
independent predictor limits and retries in a persistent session.

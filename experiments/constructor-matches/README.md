# Repeated constructor matches

The [seed](../../src/Surface/Elab.hs) now skips implicit coverage for
explicit catch-alls and shares selected failure paths. This lets it
check the [original bootstrap guard](guard.patch) without running out
of memory. The earlier prototypes below show why the choice of which
matches to share matters.

## Where the copies come from

The [typed representation](../../src/Surface/Typed/Data.hs) encodes
a variant as nested binary choices. In `Tags`, the last alternative
`End` takes five right choices, each a pair with tag 1. Moving it to
second place gives tags 1 then 0. The payload is zero in both cases.
The seed checks the pairs and their tags structurally, including on
inputs that could never come from a well-typed constructor.

In [`matchRows`](../../src/Surface/Elab.hs), a wildcard or variable
survives both sides of a zero/pair test. Every way of failing the
first field's `End` pattern can lead to a fresh copy of the second
field's test. Its failures in turn duplicate the third. The number
of copies grows as a product, even with a constant final clause.

Then `coverCond` asks whether the arguments match any clause. It
builds that decision tree in an assumption at entry and an obligation
at each recursive call. The body already contains many copies of
those calls. The duplication is visible in the IR **before proof
search starts**.

## Measurements

Local uncached `newlang check` runs with `91a2ad0` as the baseline. Body and proof
count `RIf` nodes in the instance of `go` outside and inside
`SAssume` or `SOblig`, respectively. Memory is GHC maximum residency
in decimal MB. Near moves `End` to second place. [Wide](Wide.surface)
adds a fourth field and one more unused alternative.

| Seed | Input | Body | Proof | MB | Seconds |
| --- | --- | ---: | ---: | ---: | ---: |
| Stock | Near | 404 | 6,457 | 8.0 | 0.18 |
| Stock | Tags | 9,728 | 428,011 | 566 | 4.87 |
| Skip coverage | Near | 404 | 0 | 2.6 | 0.13 |
| Skip coverage | Tags | 9,728 | 0 | 17 | 0.27 |
| Skip coverage | Wide | 406,912 | 0 | 636 | 8.32 |
| Factor | Near | 36 | 0 | 2.6 | 0.14 |
| Factor | Tags | 78 | 0 | 2.6 | 0.13 |
| Factor | Wide | 124 | 0 | 2.6 | 0.13 |
| Paths | Near | 44 | 0 | 2.6 | 0.13 |
| Paths | Tags | 86 | 0 | 2.6 | 0.13 |
| Paths | Wide | 137 | 0 | 2.6 | 0.13 |

The [coverage change](cover.patch) only looks for a row made entirely
of variables and wildcards. It leaves partial matches, explicit contracts
and body selection alone. On the current `self-host/TypeCheck.surface`,
it took 13.2 s and 439 MB against 14.4 s and 514 MB for stock. With
`spineTest` in the last clause of `guardFacts`, this change alone still
ran out of memory under a 3,400,000 KiB virtual memory limit.

On top of this change, [Factor](factor.patch) compiles one row to a
Boolean using the existing structural matcher. On success it projects the bound
fields directly. On failure it compiles the remaining rows once. It
applies to nested pair patterns on dynamic inputs when a later row
ignores or binds the selected column. It keeps clause order and needs
no new IR form. Repeating the structural match on success instead
exceeded the prover's case limit even on Tags.

Sharing only tests that bind no variables got Tags down to 71 body
branches, but still ran out of memory on the bootstrap guard. Applying
the Boolean transformation even to simple pairs increased the optimized
time bound for `examples/surface/Fusion.surface` from 1,499 to 1,812,
exceeding the CLI test's 1,500 budget. Restricting it to nested pairs
restored the original bound and passed `newlang-test` and `cli-test`.

## Why the smaller program still took longer

| Checking TypeCheck | Current guard | Original fallback |
| --- | ---: | ---: |
| Stock | 14.4 s, 514 MB | Out of memory |
| Skip coverage | 13.2 s, 439 MB | Out of memory |
| Factor | 40.3 s, 165 MB | 79 s, 171 MB |
| Paths | 1.9 s, 80 MB | 2.1 s, 94 MB |

With Factor, a recursive call sees projections under a computed Boolean.
The [direct descent pass](../../src/Surface/Descent.hs) needs evidence
that each parent is a pair. The more expensive analysis can recover
those facts by following the Boolean. Forcing the first descent result
before entering the prover moved about 7.6 s of the `guardFacts` check
into elaboration. Its sliced instance consumed zero symbolic execution
steps. Laziness makes timing the prover entry point alone misleading.

[Paths](paths.patch) adds back the pair tests on the paths to bound
fields. A failed test after the predicate succeeds is unreachable.
The direct pass then suffices for both `guardFacts` and `run`. The
extra eight branches in Tags are cheap compared with repeating the
whole pattern. With the original fallback, checking the full
`self-host/CoreMain.surface` took 4.1 s at 168 MB. Both Paths and the
coverage-only change passed `newlang-test` and `cli-test` separately.

There is a cost to keeping these tests in executable code. On
[`Second`](Second.surface) with input `((0,0),((1,0),0))`, stock
and Paths both return `(1,0)`. Measured time in the digits model
rises from 36 to 90. This match has only a trivial fallback to share.

## Integration

The [integrated matcher](../../docs/compiler.md#sharing-the-remaining-clauses)
uses the existing pattern matrix for both the Boolean and the paths to
bound fields. It only separates a dynamic row when the selected pair
tests both fields and tests further inside at least one. A plain list
prefix stays on the direct path. Second again costs 36.

In a fresh comparison during the test runs, the integrated seed produced
the same branch counts as Paths for Near, Tags and Wide. Checking
`TypeCheck.surface` fell from 24.9 s and 514 MB to 4.8 s and 145 MB. With
the original fallback, TypeCheck took 5.6 s and 143 MB and CoreMain
took 12.4 s and 219 MB. Compare timings within a run because other
work on the machine varied between runs.

Three counterexamples narrowed the change.

* Two identical patterns can hide a nondecreasing recursive call in
  the second body. Compiling it separately caused a termination error.
  Keep rows together unless each later pattern in the column can miss
  the first. The [regression tests](../../test/Main.hs) also check
  malformed representations and first-match order.
* The type checker adds an impossible arm to exhaustive matches.
  Dropping coverage for those matches lost the shape evidence used by
  [a bootstrap test](../../self-host/StepChecks.hs) to prove that the
  tail of a mapped list was nonempty. Only an explicit catch-all
  suppresses coverage.
* Replaying binding paths inside a coverage check introduced impossible
  zero results. The prover could no longer see that every leaf was
  positive, and exhausted its budget checking Parse and ResolveMain.
  Replacing variables with wildcards in the coverage rows keeps the
  structural tests and removes the redundant projections.

## Reproduce

From the repository root run `experiments/constructor-matches/run.sh`
to compare the baseline and current seed. Add `--prototypes` to
include the intermediate patches. Add `--bootstrap` to check the
current guard with each variant, the original fallback with Factor,
Paths and the current seed, and CoreMain with Paths and the current
seed. This option requires the self-hosting work that introduced
`guardFacts` with `spineTest` first. Bootstrap counts refer to the
first `guardFacts` instance.
The script builds in a temporary copy, [counts branches](count.patch) at
the prover entry point and uses no artifact store. It skips stock
Wide and bounds each check with `ulimit` and GNU `timeout`.

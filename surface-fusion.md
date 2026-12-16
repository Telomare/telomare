# When should a library equation change the program?

Design experiment, 2026-12-15. This follows [library laws by structural
induction](surface-induction.md). The command-line language is unchanged.

**A proved equation gives the compiler a choice. The caller's contract
determines whether it may exercise that choice.** Check the program as
written, check the proposed implementation in the same context, then
compare the resource guarantees the caller cares about.

Consider the first [comparison law](experiments/surface/induction/Relations.laws).

```haskell
law p f g x y . equal p (transform f x) (transform g y) = equal (through p f g) x y
```

The [helper](experiments/surface/induction/Helpers.surface) is
`through p f g a b = p (f a) (g b)`. Call the left side *eager* and
the right side *fused*. The eager version computes two mapped edits.
The fused version supplies the maps to the field comparison.

On `Set 0` versus `Keep`, the tags alone decide the answer. Fusing the
[ordinary comparison](experiments/surface/syntax/Equality.surface)
reduces measured reference time from 820 to 454 and peak space from
42 to 24 for the whole step. Both return false. It is tempting to
orient the law permanently from left to right. Three experiments
explain why I would leave it as an equation.

## 1. A rewrite can erase a typechecking obligation

Give the maps a real precondition, as in the
[contract test](experiments/surface/StudyHosts.hs).

```haskell
safe x requires x > 0
safe x = 12 % x
```

Compare `Set 0` with `Keep` using `safe` on both sides. The eager
version requires `safe 0`. The compiler rejects it. In the fused
version the comparison never asks for a field, and the ordinary
compiler accepts that call.

The library equation quantifies over total field functions. The
contract makes `safe` total on positive inputs. Nothing licenses
using the equation to silently admit `safe 0`.

The [selector](experiments/surface/Rewrite.hs) therefore treats the
two directions differently at this call site.

* If the programmer wrote the eager expression, the original error
  survives even when the fused version would compile.
* If the programmer wrote the fused expression, it is valid here.
  The proposed eager implementation fails its check, so the compiler
  keeps the original.

This preserves the meaning of an accepted source program across
optimization settings. A programmer who wants to rely on short
circuiting can write the second expression directly.

## 2. The same answer can require more work

Change just one equation in the [comparison library](experiments/surface/fusion/Repeat.surface).

```haskell
both f g (x,y) (u,v) = f x u && f x u && g y v
```

This deliberately redundant implementation is a useful control. It
passes the same structural proof. Repeating a pure Boolean test cannot
change the answer. But if the first test succeeds, the fused version
can run the first field maps twice. The eager version has already
computed their results.

The [host](experiments/surface/StudyHosts.hs) remembers the previous
edit. It adds one to each previous field and doubles each incoming
field, both modulo four, then compares with natural equality. For
`Replace 3 0` followed by `Replace 2 0`, the first two mapped fields
both give zero, so the repeated test runs.

| Comparison | Eager time | Fused time | Eager space | Fused space |
|---|---:|---:|---:|---:|
| Ordinary | 2644 | 2183 | 76 | 70 |
| Repeated first test | 2711 | 2724 | 77 | 71 |

These are exact reference-machine measurements of the two compiled
steps on the same boundary. The second row trades time for space.
The law gives no preference between those resources.

## 3. A lower peak can have a higher bound

Under the `digits` model, compare `Replace 0 2` with itself using
the ordinary library.

| Version | Measured time | Time bound | Measured space | Space bound |
|---|---:|---:|---:|---:|
| Eager | 1978 | 2094 | 77 | 182 |
| Fused | 1451 | 1534 | 60 | 185 |

The fused version uses less space in this run. A client relying on
the published limit of 182 still needs a proof that the new plan fits.
The new predictor offers 185. This is a reason to decline the rewrite
under that promise, even though both predictors are sound on this input.

## 4. Two useful caller promises

The experiment tries two policies. These are choices in the study
driver. Neither requires new source syntax.

* **Preserve each report.** At every admitted boundary, require both
  proposed bounds to be at most their original values. Keep the source
  on a complete tie.
* **Meet a fixed ceiling.** Check both bounds against the caller's
  limits over the whole domain. Among feasible options this experiment
  prefers lower worst-case reported time, then lower worst-case reported
  space. If neither fits, report that the ceiling cannot be established.

For the repeated comparison under the reference model, the largest
reported values are `(3637, 289)` eager and `(3659, 220)` fused. A
caller can make a useful choice without knowing how to implement
either comparison.

| Time ceiling | Space ceiling | Result |
|---:|---:|---|
| 3650 | 290 | Only eager fits |
| 3700 | 225 | Only fused fits |
| 3650 | 225 | Neither plan is certified |

The last row rules out taking the better number in each column.
The program and predictor must describe a single implementation, as
required by [spec section 7.6](spec.txt).

## 5. A finite caller with streams of arbitrary length

An edit is `Keep`, `Set x` or `Replace x y`. The caller supplies fields
from zero through three, giving 21 possible messages. State is initially
zero. A valid step stores the incoming message and returns the comparison
result, or false when there is no previous edit.

The selector checks the initial state and every transition from those
22 states on every message. It rejects a proposed domain that omits the
initial state or a successor. It also checks that both compiled steps
produce the same next state and output. Closure makes the resulting
per-step guarantee apply to streams of any length over this alphabet.

The table shows maxima of the published time and space bounds across
the 462 boundaries. The next two columns count boundaries where fusion
increases a bound. The two maxima in a pair can occur on different
inputs.

| Library | Model | Eager maxima | Fused maxima | Time increases | Space increases | Preserve each report |
|---|---|---|---|---:|---:|---|
| Ordinary | reference | (3594, 289) | (3030, 220) | 0 | 0 | Fused |
| Ordinary | digits | (2424, 194) | (1942, 187) | 0 | 2 | Eager |
| Repeated | reference | (3637, 289) | (3659, 220) | 28 | 0 | Eager |
| Repeated | digits | (2457, 194) | (2052, 187) | 0 | 2 | Eager |

Both `digits` cases select fusion under a fixed ceiling of `(2500, 200)`.
The difference is which promise the caller made. No measurements enter
the selection ranking. The driver separately measures execution and
checks the returned values, next states and reported bounds.

## 6. Reproduction and limits

Run the [driver](experiments/surface/CheckFusion.hs) from the repository root.
Compilation with optimization makes the predictor checks considerably
faster.

```sh
build=$(mktemp -d)
ghc -O1 -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial \
  -Wno-name-shadowing -Wno-unused-do-bind -outputdir "$build" \
  -o "$build/check-fusion" experiments/surface/CheckFusion.hs
"$build/check-fusion" --published
```

The driver proves the equation separately for each comparison library.
It instantiates the two sides in the same host at a designated `offer`
binding. It compiles the complete steps and evaluates the generated
standard reports before simplification. The `--published` option also
checks every result against the final simplified predictor. Selection
happens once before execution, with no dispatch inside the step.

This prototype covers one designated binding and an explicitly
enumerated caller domain. The step still has a cost program for other
inputs, but the extra ceiling and preservation claims stop at the
declared domain. The experiment supplies no general procedure for
proving cost inequalities over arbitrary naturals.

[How many times may a library call me?](surface-field-use.md) checks
a promise of at most one call per position on the structural handlers.
For this equation the promise lets us bound field work without
enumerating inputs. The space example shows why the complete step
still needs its own resource analysis.

# newlang

A compiler for the language described in `spec.txt`: a total, referentially
transparent language whose programs are step functions over binary trees, and
whose compiler emits two artifacts for every program — the program, and a
*cost program* that bounds the program's time and space on a given input.

The pipeline has the three stages of `rough_design.txt`:

    surface language (.nl)  ->  core term (.core)  ->  run on a backend
                                core cost term (.cost.core)

The compiler is written in Haskell and built with nix.

## Building and running

    nix build                 # builds the compiler and runs the test suite
    nix flake check           # same, as a check
    nix develop               # shell with ghc, cabal and HLS; then `cabal build`, `cabal test`

    newlang build FILE.nl [-o DIR]   # writes FILE.core and FILE.cost.core
    newlang check FILE.nl            # errors and warnings only
    newlang run FILE.nl [options]    # act as a host (also accepts a .core file)
    newlang eval FILE.core VALUE     # apply any core term to a value
    newlang ir FILE.nl               # show the first-order intermediate form

`run` is a host in the sense of item 8: it holds the state, reads one input
value per line, supplies exact node counts, and prints one output per line.

    $ printf '(12, 18)\n(1000, 35)\n' | newlang run examples/gcd.nl --cost --measure --model digits
    bound:    time 1926, space 336
    measured: time 177, space 26  (digits model)
    6
    bound:    time 327060, space 11392
    measured: time 304, space 36  (digits model)
    5

(The second bound is far above the measurement because the cost program
bounds the reference model, where arithmetic is unary; see below.)

Options: `--cost` prints the cost program's bound before each step,
`--measure` prints the exact cost under the chosen model, `--model reference`
(default) or `digits`, `--budget N` rejects steps whose time bound exceeds N,
`--state VALUE` sets the first state. Values are written `12`, `(a, b)`,
`[a, b, c]` or `"text"`.

## The surface language

The spec leaves the concrete grammar open. This one is Haskell-like, with a
simplified offside rule (`let` and `of` open blocks).

```haskell
-- data: constructors and a generated predicate (9.3)
data Shape = Circle Nat | Rect Nat Nat

-- a contract in arrow form (9.2); the match need not be exhaustive (9.5)
area :: Shape -> Nat
area (Circle r) = 3 * r * r
area (Rect w h) = w * h

-- a stated measure (11.3) and a contract in long form
gcd a b decreasing b
gcd a 0 = a
gcd a b = gcd b (a mod b)

-- the entry point (8.2, 13.10): step ((|s|, |i|), (s, i)) = (s', o)
step (_, (s, i)) =
  if List Shape i                    -- input is validated explicitly (8.5, 12.3)
    then (s, map area i)
    else (s, 0)
```

* Expressions: numerals, `(a, b)`, `[a, b]`, `x : xs`, strings, `\x -> e`,
  application, `let`, `if`, `case`, `e :: p`, and the operators
  `+ - * / % == /= < <= > >= && ||`, plus infix `mod` and `div`.
  `-` is monus. Nonzero is true.
* Declarations: clauses, `name :: A -> B`, `name args requires e ensures e
  decreasing e`, `data`, `import Module` (the file `Module.nl` alongside).
* The prelude is `lib/prelude.nl`: `Nat`, `Any`, `List`, `Pair`, `Bool`,
  `not`, `min`, `max`, `mod`, `div`, `length`, `map`, `filter`, `foldr`,
  `foldl`, `append`, `reverse`, `sum`, `same`, `fixedBy`, `id`, `const`,
  `compose`.

## How it is put together

| Module | Spec | What it does |
| --- | --- | --- |
| `Core.Term`, `Core.Value` | 2, 3 | terms; values with zero-spines stored as integers |
| `Core.Eval` | 3 | value semantics, optionally with intrinsics |
| `Core.Library` | 7, A | defining terms, intrinsic recognition and native meanings |
| `Core.Cost` | 6, 7 | the reference machine (exact time and space), and the `digits` model |
| `Core.CostProgram` | 14, B | the reference cost translation |
| `Core.Build`, `Core.Opt` | | variables to point-free terms; peephole simplifier |
| `Core.Text` | 3.5 | `.core` files, with repeated subterms named |
| `Surface.Parser`, `Lexer` | | the grammar above |
| `Surface.Resolve` | 13 | lexical resolution, shadowing and unused warnings, recursion detection |
| `Surface.Elab` | 9, 10, 13 | specialization by partial evaluation, match compilation, contracts as obligations |
| `Surface.Prove` | 12 | symbolic execution with linear arithmetic; the six floor rules |
| `Surface.Lower` | 11 | recursion to `iter`: fuel, explicit stacks, threaded size bounds |
| `Surface.Interp` | | direct interpreter of the intermediate form, for testing |

Recursion. Each group of mutually recursive functions becomes one `iter`
running a small machine, one transition per iteration. If every recursive
call is a tail call there is no stack; otherwise frames hold the live
variables of each continuation. With N a bound on the number of calls and c
transitions per call, the fuel is c·N − 1:

| Accepted by | N |
| --- | --- |
| 11.2, right spine only | length of the argument + 1 (the argument itself is the fuel when all calls are tail calls) |
| 11.2, other | 2·bound + 1, where the bound on the argument's node count is threaded from the boundary sizes (11.7) |
| 11.3, one call per path | m + 1 |
| 11.3a, proven automatically | 2·B·m + 1 |
| 11.3b | B^(m+1), with a warning |

Proofs. Contracts, annotations, match coverage and measure decrease all
become "this value is nonzero" obligations in the intermediate form. The
prover runs each body symbolically, forking on tests of unknown values,
keeping recursive calls folded unless the constructors they match on are
known, and deciding arithmetic by Fourier–Motzkin elimination. When a
function with no contract of its own (say `map`) has obligations that depend
on its caller, it is verified at each call against the facts known there,
with hypotheses that recursive calls break dropped (rule 6, 9.8). After
proving, obligations are erased.

## Testing

`cabal test` (run by `nix build`) checks, without external dependencies:

* B.5a: the library against arithmetic, and intrinsics against their
  defining terms on arbitrary trees.
* B.5b: on 4,000 random terms and the named terms, the reference machine
  against the evaluator, the `digits` model never above the reference model,
  the simplifier, text round trips, and **the cost program's bounds never
  below measured cost**. Time bound over measured: median 1.15, maximum 6.0.
  Space: median 1.9, maximum about 600. The cost program for `sum` is 11,853
  term nodes as a tree and 644 distinct subterms.
* 30 surface programs in `test/cases`: expected outputs or expected compile
  errors; cost bounds against both models on each step; and 60 random steps
  each, comparing the compiled term with the direct interpreter, which also
  checks every proven obligation at runtime.

These are tests, not proofs, as in the spec.

## Decisions the spec left open

* **`::` for `e : p`.** The spec uses `:` both for cons (`x : xs`) and for
  annotations (`e : p`). Here cons keeps `:` and annotations use `::`.
* **`==` is the library `eq`**: it compares numerals, and on other trees the
  lengths of their right spines (A.4). Structural equality (2.4) is the
  prelude function `same`, which is tree recursion and therefore needs size
  bounds; `fixedBy` (9.7) uses it.
* **Constructor layout** is the provisional `(tag, [fields])` of 9.3a. A
  consequence worth knowing: `Leaf` in `data Tree = Leaf | Node ...` is
  `(0, [])`, the numeral 1, not 0, so the initial state 0 is not a `Tree`.
* **The step's parameter** is taken to have the shape `((ns, ni), (s, i))`
  with `ns` and `ni` numerals, since the host guarantees it (8.2, 8.4).
  Nothing is assumed about `s` and `i`.
* **A `let` is recursive** (13.7), so `let i = i + 1 in ...` is a cyclic
  definition and an error.
* **The `digits` cost model** (7.3) is this backend's own: each intrinsic
  costs 1, plus a price in binary digits (table in `Core.Cost`), plus the
  cells it creates. It is priced so that it never exceeds the reference
  model, which makes the reference cost program sound for it too.

## Where the spec and the implementation differ, or the spec is wrong

* **11.2 is not linear in general.** `dup (_ : xs) = dup xs + dup xs` is
  structural by 11.2 but makes 2^n calls. The compiler gives linear fuel only
  when the calls of one invocation go to disjoint parts of the argument (or
  there is one call per path); otherwise it uses B^(n+1) and warns.
* **11.4, "loose fuel costs nothing at runtime"**, does not hold under the
  bare reference model: fuel such as c·N or B^(m+1) is built with `mul`,
  whose defining term is unary. It does hold under a model with intrinsics.
* **`core.py` is not in the repository**, so Appendix B was implemented from
  the text. The test results above are this implementation's.
* **The cost program targets the reference model only** (14.1 asks for a
  named model, by default the backend's). It runs the defining terms of the
  library, so on large numerals it is slow even where the program, under
  `digits`, is fast. A translation with intrinsic rules is the natural next
  step (14.5).
* **The simplifier can change space slightly** in either direction, because
  frames hold different values. It never increases reference time in the
  tests, and it runs before the cost program is derived, so bounds stay
  sound.

## Not implemented

* Stores as compile-time values passed to functions (13.6) and contracts on
  required names (13.9). Modules, imports and `let` stores are implemented.
* Measure inference beyond the guaranteed classes (11.5): the error asks for
  a `decreasing` clause.
* Implicit preconditions (9.5) propagate through unfolded (non-recursive)
  callers and one level of recursive function; a recursive caller that
  relies on a callee's partial match needs a stated contract.
* Rule 6 is tried for a predicate of a recursive call's result and for
  obligations inside contract-less functions. Arithmetic properties of
  results (`length (map f xs) == length xs`) need a stated `ensures`.
* The cutoff of 15.5a: `--budget` runs the cost program to completion and
  then compares.
* A native backend. Programs run on the interpreter in `Core.Eval`
  (intrinsics, big integers) or on the reference machine in `Core.Cost`.
* `where`, guards, as-patterns, and the reserved extensions (5.3, 6.7, 10.6,
  13.11, 14.7).

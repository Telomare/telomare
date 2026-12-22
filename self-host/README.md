# A bootstrap compiler written in newlang

The [module compiler](BuildMain.surface) checks a bundle of modules and
emits a Core step and its standard digits predictor, a native x86-64
step or a [native forecast](../docs/execution.md#forecasting-a-native-step).
[FrontMain.surface](FrontMain.surface)
exposes the verified first-order program for inspection. The older
[single-file bootstrap](#single-file-bootstrap) compiles a smaller language.

## Using the CLI

`newlang compile App.surface` uses the bundled BuildMain for `exe`, `obj`
and `native-cost`. No separate compiler installation is needed. Use
`--seed` for the previous executable and object backend. Saved Core
input, Core and assembly listings, `check`, `build` and `stream` still
use the seed by default.

Use `--compiler PATH` to select a trusted BuildMain executable or saved
Core step for a single command. To build an independent first stage
on x86-64 Linux, run these commands from the repository root.

```sh
work=$(mktemp -d)
compiler="$work/BuildMain-stage1"
newlang compile self-host/BuildMain.surface --seed -o "$compiler" +RTS -A384m -M23G -K1G
```

If you already have a [native BuildMain](../docs/self-hosting.md#reproducing-the-native-self-build),
set `compiler` to its path and use a fresh output directory for `work`.
The following commands work with either executable.

```sh
source=examples/surface/CheckedCounter.surface
newlang check "$source" --compiler "$compiler"
newlang build "$source" --compiler "$compiler" --model digits -o "$work"
printf '2\n3\n5\n' | newlang stream "$work/CheckedCounter.core"
printf '3\n' | newlang stream "$source" --compiler "$compiler" --state 2
newlang compile "$source" --compiler "$compiler" --emit obj -o "$work/counter.o"
newlang compile "$source" --compiler "$compiler" -o "$work/counter"
printf '2\n3\n5\n' | "$work/counter"
newlang compile "$source" --compiler "$compiler" --emit native-cost -o "$work/cost"
printf '2\n3\n5\n' | "$work/cost"
```

The saved step and the executable both print `2`, `5` and `10`. Streaming
directly from source with initial state 2 prints `5`. The last command
prints one native resource forecast per step. A library without a
`step` can still be checked.

For a portable bootstrap, the seed can also save the compiler as Core.

```sh
work=$(mktemp -d)
newlang compile self-host/BuildMain.surface --emit core -o "$work/BuildMain.core" +RTS -A64m
newlang check examples/surface/CheckedCounter.surface --compiler "$work/BuildMain.core"
```

With `--compiler` the CLI reads the exact path supplied. A `.core` file always runs in the
reference Core evaluator, as does a file without execute permission.
This can take minutes per command. Other executable files run directly,
with no shell or search of `PATH`. Each command sends the source file,
its siblings and the bundled library once. Compiler failures end the
command without retrying with the seed.

An external native compiler starts with state zero and receives one line on its
own stdin. The CLI expects one reply and a successful exit. The child
discards its final state. The default compiler arena holds 3,000,000
cells. Set `--compiler-cells N` for larger builds, up to 268,435,455.
The child gets a trillion instructions and up to 256 MiB of output.
The bundled compiler uses the CLI heap and has no child arena.
Options such as `stream --cells` and `--state` apply to the application.

* For executable and object output, [X86.surface](X86.surface) writes
  the machine instructions and branch displacements. The host packages
  the bytes and relocations into ELF and links executables with the C
  runtime. Treat the compiler file as executable code. The host checks
  the reply format but cannot establish that the instructions are safe.
  Rebuild older compiler files for request 4, or save the application
  with `--emit core` and compile that file with the built-in backend.
  The `--emit asm` listing describes that built-in Core backend.
* A standard `--model digits` build writes both terms from the compiler.
  For certification, the default reference model, allocation reports or
  builds with `--store`, the host derives or retrieves a predictor for the
  emitted step.
  Interpreter cost options work as they do for a saved Core program.
* `--proof-opt`, `--contracts`, `--state-invariant` and `check --store`
  require the seed. Commands that need source types or intermediate code,
  including `types`, `ir`, `run` and `bindgen`, still use the seed.

## Building a source bundle

From the repository root, compile the driver once and run it on a file.

```sh
cabal build lib:newlang
work=$(mktemp -d)
cabal exec -- ghc -O2 -iself-host -package=newlang -outputdir "$work" self-host/Bootstrap.hs -o "$work/bootstrap"
"$work/bootstrap" --build examples/surface/Tree.surface "$work"
"$work/bootstrap" --check examples/surface/Transform.surface
```

The build writes `Tree.core` and `Tree.cost.core` and prints their canonical
IDs. The check prints `ok` and writes no artifacts. To use a compiler
produced by a previous build, pass its Core file or executable.

```sh
"$work/bootstrap" --build self-host/BuildMain.surface "$work"
"$work/bootstrap" --compiler "$work/BuildMain.core" --build examples/surface/Tree.surface "$work/rebuilt"
"$work/bootstrap" --compiler "$work/BuildMain.core" --check examples/surface/Transform.surface
```

Without `--compiler` the driver loads a seed-built compiler. It uses
the same compiler selection as the CLI, reads the source directory
and supplies the shipped library.
The compiler selects imports, checks declarations and verifies recursion.
`--build` requires a `step` and constructs both artifacts. `--check`
accepts libraries and prints `ok` on success. If the source defines a
`step`, the check includes its specialized body.

## Checking a source bundle

Run the seed-built front end on a file with imports from the repository root.

```sh
cabal build exe:newlang
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs --ir examples/surface/Tree.surface
```

The driver supplies sibling files and the shipped library. For `--ir`
it runs the seed-built front end with the IR interpreter. The compiled
step selects the reachable files, checks the implicit Prelude from source,
checks the entry module and emits first-order instructions. The adapter
validates and prints the resulting program. Use `--build` to lower it
while the verified measures are still available.

[InferMain.surface](InferMain.surface) exposes the intermediate module
interfaces. An inferred interface can still have pending obligations.
[FrontMain.surface](FrontMain.surface) checks declarations and the
specialized program before [Output.surface](Output.surface) erases the
proof expressions. See the [pass boundaries and experiments](../docs/self-hosting.md#the-module-front-end).

### Bundle checks

```sh
cabal test build-test --test-show-details=direct
cabal test build-test --test-options="--compiler $compiler --native"
cabal test build-test --test-options='--examples Tree TreeFolds Gcd PrefixTree Fibonacci'
cabal test build-test --test-options=--examples
cabal test build-test --test-options='--cases bad_closure bad_mutual_closure ok_deep_capture'
cabal test build-test --test-options='--cases ok_induct bad_induct ok_integer_gaps bad_integer_witness'
cabal test build-test --test-options='--cases ok_split ok_fuel_join ok_fib bad_measure'
cabal test build-test --test-options='--cases ok_text_refinement bad_text_range bad_text_surrogate'
cabal test build-test --test-options='--cases ok_layer_iso'
cabal test build-test --test-options=--cases --test-show-details=direct
cabal test build-test --test-options="--rebuild $work/stages" --test-show-details=direct
cabal test build-test --test-options="--compiler $work/stages/two.core --cases" --test-show-details=direct
cabal test build-test --test-options="--cost $work/stages/two" --test-show-details=direct
newlang compile "$work/stages/two.core" -o "$work/build-main" +RTS -M7G -A128m
cabal test build-test --test-options="--native-examples $work/build-main CheckedCounter Tree"
```

The default build checks exercise small programs, rejection, file round
trips and measured costs. They include the `--native` checks, which
verify sharing and run the linked output on x86-64 Linux. For small
forecast fixtures [MeasureNative](MeasureNative.c) reads the instruction
meter and occupied cells around the generated entry. The tests also run
at the predicted instruction limit and one debit below it.
`--native-examples` runs a trusted standalone BuildMain, links each
native reply and compares seven successive outputs with the seed,
starting with state 2. Omit the example names to run every program.
The [native self-build](../docs/self-hosting.md#reproducing-the-native-self-build)
also produces a suitable executable.
The `--examples` check compares eight boundaries
per program with the seed and checks the emitted bounds. The full
[self-build](../docs/self-hosting.md#what-counts-as-success) needs a
new directory. It freezes the sources, runs each stage in a fresh
process, checks both artifacts and repeats the build with one diagnostic
edited. The `--cost` check can also run independently on an existing
compiler. Supply the path without the `.core` or `.cost.core` suffix.
It compares the compiler's own reports with measured time and cumulative
allocation on malformed input, a rejected loop and a factorial program.
Space includes inherited storage. On the stage 2 compiler recorded in
[the self-build results](../docs/self-hosting.md#core-self-build), the
three checks alone took about 12 minutes in the reference evaluator.
GHC reported 39,162 MiB of total memory in use with `+RTS -A64m`.

The optional `--cases` suite runs the [source fixtures](../test/cases)
with both compilers. It uses a seed-built `BuildMain` by default.
Pass `--compiler` to exercise a saved Core step or executable directly. Use fixture
names without the extension to select a subset. The reference evaluator
can take minutes per file.

* A valid program must match each declared output and the seed's full
  result, including the state passed to the next input.
* For invalid programs, check the seed's expected error text and the
  self-hosted compiler's module and diagnostic number. Record the number
  for any new negative case in `negativeTags` in [BuildCheck](BuildCheck.hs).

The [assertion examples](../docs/self-hosting.md#what-an-assertion-needs)
explain when to use value identity, integer bounds, recursive length
equations or the finite tree shapes in [SpineFold](SpineFold.surface).

### Typed CLI comparison

Use a fresh directory for each run. The comparison keeps the generated
files there for inspection. These commands select a few cases, all the
rejection cases, or the entire source comparison.

```sh
cabal test build-test --test-options="--typed $work/sample CrossSort Relay DifferentMaps"
cabal test build-test --test-options="--typed $work/negative --rejects" --test-show-details=direct
cabal test build-test --test-options="--compiler $work/stages/two.core --typed $work/all" --test-show-details=direct
```

[TypedParity](TypedParity.hs) observes the existing [typed CLI tests](../test/cli/Typed.hs)
as they run. It sends the self-hosted compiler each selected source and
its siblings before the next test can overwrite them. The seed runs the
whole typed suite even when names limit the self-hosted checks. Running
the compiler in the reference Core evaluator can take minutes per case.

* For `check`, compare acceptance. On rejection the seed must match the
  expected message. The self-hosted compiler must report a source error
  in the entry module. The log pairs its diagnostic number with the seed
  expectation for review. A failure in an import or a work limit is a
  mismatch.
* For source programs run by the suite's stream helper, decode the
  emitted Core and compare the output and next state with the seed on
  each input, starting at zero. Also check the expected printed output.
* The comparison collects disagreements and fails at the end. The
  installed CLI alone checks type listings, IR text, backend options,
  saved Core files and the separate resumed-state test.

### Other checks

To check earlier passes separately, run the following suites.

```sh
cabal test parser-test inference-test frontend-test --test-show-details=direct
cabal test parser-test --test-options=--modules
cabal test inference-test --test-options='Prelude FrontMain'
cabal test frontend-test --test-options=--prelude
cabal test frontend-test --test-options='--examples Tree TreeFolds Gcd PrefixTree Fibonacci'
cabal test frontend-test --test-options=--self
cabal test frontend-test --test-options=--rebuild
```

These default tests include small requests through both the seed's Core
and IR interpreters. The larger checks use the IR interpreter. The
examples mode executes the emitted program and compares its answers
with the seed on four inputs. The self check reads the compiler sources
as a bundle, compiles them, then runs the resulting front end on a
factorial program and an invalid loop. The rebuild check additionally
compares the complete first-order replies from two successive builds
on that same bundle. Allow extra time for these
checks. A compiler built this way is still a first-order program.

### Bundle protocol

The step input is `(2, entryName, [(origin, moduleName, source)])`.
For a check-only request to `BuildMain`, replace 2 with 3. Success
returns `(0,[])`. Older compiler artifacts reject this request with
status 1. Rebuild the compiler before running the typed comparison.
Names and source text are lists of Unicode scalar values. Origin 0
means a sibling and 1 means a shipped module. Include the named entry
among the siblings and Prelude among the shipped modules. A sibling
wins an ordinary import. The implicit Prelude comes from the library.
Missing modules, cycles, conflicting imports and duplicate files within
one origin give diagnostics.

The state stays zero. The output is `(status, [(line,column,tag,payload)])`.
Status 0 is success, 1 indicates invalid framing, 2 reports a source
error, 3 marks unsupported syntax and 4 indicates a work limit or unsupported internal form. Source
diagnostics start with record 80 naming the module, followed by the
source position, diagnostic number and details. Tags 90 through 99 cover
termination, match coverage, refinements, contracts and laws.
Tag 91 identifies a callback that keeps growing during recursive
specialization. Its payload names the called function.

Request 4 compiles the native step. Request 5 compiles its experimental
forecast. Rebuild BuildMain to enable request 5 and use the same compiler
and source bundle for both. The success header in either case is
`(0,0,10,[2,functionCount])`. Version 2 targets System V x86-64.
Each function has three rows, `(0,0,11,slots:chunks)`,
`(0,0,12,[offset,helper,...])` and `(0,0,13,[mask,...])`.
A chunk packs up to seven bytes in
little-endian order with an extra high byte of 1 to preserve zeros.
Offsets count bytes from the start of
the function to the four-byte displacement following a call opcode.
Helpers 0 through 5 denote `nl_x86_tail`, `nl_x86_cons`,
`nl_x86_prim1`, `nl_x86_call`, `nl_x86_prim2` and `nl_x86_nodes`.
The host still accepts helper 5 from older compilers. The direct
backend erases structural ranks. Function zero is the step. Each
shared function has a higher number than every caller.

Each call has a `MOV ESI,site` immediately before the call opcode.
The site is a zero-based index into the function's masks. Bit `i` marks
physical slot `i` as a root during collection. The host writes each mask
low byte first, padded to `ceil(slots/8)` bytes. A function without calls
has an empty mask list. The runtime descriptor is unchanged.

The CLI still accepts version 1 replies from pinned compilers. These
omit row 13 and use the site number as the length of a rooted prefix.
Rebuild older CLIs before pointing `--compiler` at a version 2 compiler.
Existing linked programs and saved Core artifacts need no conversion.

A successful `--build` reply begins with `(1,1,9,[stepRoot,costRoot])`.
Both indices refer to the same zero-based Core table following the
header. Rows have zero line and column. Tags 0 through 6 encode identity,
zero, first, second, composition, pairing and iteration. Each child index
must precede its parent. The cost root uses the standard digits schema.

On successful inference, record 80 begins a module and includes its
pending obligation count. Record 81 names a domain with its arity,
and 82 names a term with its quantifier count. The following prefix
type uses 83 for a named type, 84 for a quantified slot and 85 for
application.

The verified program uses the following records. Every atom takes two
numbers, `[0,register]` or `[1,literal]`. The four entry registers are
the two input sizes followed by state and input.

| Tag | Payload |
| --- | --- |
| 100 | Instance ID, order, order parameter, arity, parameter registers and name |
| 101–104 | Destination followed by operands for copy, pair, first or second |
| 105 | Destination, primitive number and two atoms |
| 106 | Destination, callee ID and argument atoms |
| 107 | Destination and test, followed by the two arm blocks |
| 108 | Return atom closing the current block |
| 109 | Start of the entry block |

Order 0 means no selected rank, 1 a strict subtree, 2 a shorter spine
and 3 a stated measure. For order 3 the order parameter is 1 when
the verifier proved the [child-rank sum bound](../docs/self-hosting.md#split-recursion)
for the whole group and 0 otherwise. Order 4 names the outer parameter of
a [bounded nested recursion](../docs/self-hosting.md#bounded-nested-recursion).
[FrontReply.hs](FrontReply.hs) checks register
scope and call arities. Its interpreter needs only the executable
instructions. The stream does not carry a replayable proof or the
measure code needed to generate bounded Core loops.

## Single-file bootstrap

The single-file compiler reads one module containing `step` and helpers.
It supports variables, wildcards in patterns, unit, tuples, local
values, natural numbers, strings, lambdas, [tree callbacks](#tree-callbacks), Boolean conditionals, single-arm cases,
two-arm list cases, ordered natural number matches, unary and binary functions
with several equations and tail-recursive traversals. The primitives
are `fst`, `snd`, `extendTree`, `trimTree`, `fewerChildren`, `emptyTree`,
`forest`, `PackFix`, `Cons`, `Nil`, `firstOrLeaf`, `tailOrEmpty`, `reverse`, `length`, `nonempty`, `null` and `not`.
The checker supports guarded calls to `head` and `tail` and specializes `flip`.
The [list traversals](#list-traversal) `foldl`, `foldr`, `map`, `concatMap`,
`filter`, `any`, `all`, `takeWhile`, `dropWhile`, `span` and `break`
accept lambdas and named helpers. The bootstrap also supports `append`,
`concat`, `elem`, `elemBy` and `equalBy`.
The supported fixed point is `Fix List`. Programs
using `import Boundary` still need the seed's module and type checkers.
The first [cost generator](#generating-a-digits-report) handles
straight-line steps, conditionals, list cases and list traversals such
as [SumList](../examples/surface/SumList.surface).
The [self-hosting plan](../docs/self-hosting.md) tracks
the larger language needed to compile the compiler itself.

## Try it

From the repository root, compile swap and run two inputs through it.

```sh
cabal build exe:newlang
out=$(mktemp -d)
printf 'step (_, (s, i)) = (i, s)\n' |
  cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs > "$out/Swap.core"
cat "$out/Swap.core"
printf '2\n3\n' | cabal run -v0 newlang -- stream "$out/Swap.core"
```

The file contains `step = <snd ; snd, snd ; fst>`. The first output
is the initial state `0`. The second is the previous input `2`.
[Bootstrap.hs](Bootstrap.hs) uses the Haskell seed to build
[CoreMain.surface](CoreMain.surface). That newlang program compiles the
source on stdin. The host validates its reply and prints the Core file.

Use the same adapter on the [counter](../examples/counter.surface).

```sh
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/counter.surface > "$out/Counter.core"
printf '2\n3\n0\n4\n' | cabal run -v0 newlang -- stream "$out/Counter.core"
```

The outputs are `2`, `5`, `5` and `9`. Each step saves the new total
and returns it as the output.

The [helper version](../examples/surface/HelperCounter.surface) produces
the same Core file. The helper can appear on either side of `step`.

```haskell
step (_, (s, i)) = (total s i, total s i)

total state input = extendTree state input
```

```sh
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/surface/HelperCounter.surface > "$out/HelperCounter.core"
cmp "$out/Counter.core" "$out/HelperCounter.core"
```

The [reset counter](../examples/surface/ResetCounter.surface) tests
`fewerChildren emptyTree i`. The same inputs now produce `2`, `5`, `0` and `4`.

The [local version](../examples/surface/LetCounter.surface) resets the
previous state on zero before adding the input. Both uses of `total` refer to
the same definition. The reference to `previous` looks forward.

```haskell
step (_, (s,i)) =
  let total = extendTree previous i
      previous = if fewerChildren emptyTree i then s else emptyTree
  in (total,total)
```

```sh
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/surface/ResetCounter.surface > "$out/ResetCounter.core"
printf '2\n3\n0\n4\n' | cabal run -v0 newlang -- stream "$out/ResetCounter.core"
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/surface/LetCounter.surface > "$out/LetCounter.core"
printf '2\n3\n0\n4\n' | cabal run -v0 newlang -- stream "$out/LetCounter.core"
```

The [uncons example](../examples/surface/Uncons.surface) saves the head
and returns the tail. The [sum example](../examples/surface/SumList.surface)
visits every element. The following inputs produce `0`, `5` and `8`.

```sh
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/surface/SumList.surface > "$out/SumList.core"
printf '[]\n[5]\n[3,1,4]\n' | cabal run -v0 newlang -- stream "$out/SumList.core"
```

The [last pair example](../examples/surface/LastPair.surface) uses
`\(a,b) -> (b,a)` to reorder a traversal result. It saves the last
element and outputs its predecessor. The saved state fills in missing
elements for short inputs. This stream produces `0`, `0`, `1` and `4`.

```sh
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs \
  < examples/surface/LastPair.surface > "$out/LastPair.core"
printf '[]\n[5]\n[3,1,4]\n[]\n' | cabal run -v0 newlang -- stream "$out/LastPair.core"
```

The [history example](../examples/surface/History.surface) uses a single
case arm to unpack the same result. It applies `remember` to the two
fields inside the arm and supplies the saved state outside the case.
On the same inputs it outputs `1`, `1`, `(5, 1)` and `(4, 4)`. The first
two outputs encode the pair `(0,0)` as the numeral `1`.

## Lexer protocol

[Lexer.surface](Lexer.surface) exposes
`lexSource :: List Nat -> Either Diagnostic (List Token)` for a parser to
call directly. Pass Unicode scalar values for one file and keep the file
name with the caller. [Scanner.surface](Scanner.surface) produces located
tokens including EOF. [Layout.surface](Layout.surface) inserts virtual
braces and semicolons. Positions start at line 1, column 1. Only LF starts
a new line and a tab occupies one column.

The Haskell seed still builds it with the ordinary checked prelude. The
bootstrap supports the scanner's prefix operations, including `span` and
`break`. [CoreGenTest.hs](CoreGenTest.hs) compiles the actual `sameText`
and `keyword` definitions together and tests all the keywords and several
near misses. It checks the scanner's four `escape` equations on every
ASCII character and two Unicode examples. It also compiles the prelude definitions of `isChar`,
`isDigit` and `isSpace`. A separate check compiles `classify` together
with `findGroup`, `findBucket` and `findClass`. It splits the first four
Unicode runs across two groups to exercise both levels of lookup and
checks every input through the end of that table and two beyond it.
The scanner as a whole needs imports, data declarations and matches
that inspect more than one argument. The bundle front end supports them.

For a larger probe, use `step ((_,c),_) = ((),classify c)`, the four
scanner definitions from `findClass` through `classify`, the prelude's
`isDigit` and `isSpace`, and all of [Classes.surface](Classes.surface).
In the seed's IR interpreter, excluding startup, `TypeMain` inferred
`(Unit, Nat)` in 15.3 CPU seconds and `CoreMain` emitted all 3,635 rows
in 22.4 seconds including the front end. The previous linear search
timed out after 12 minutes. See the [index comparison](../docs/self-hosting.md#core-row-lookup).

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' '(1,"{-")' |
  cabal run -v0 newlang -- stream self-host/Main.surface
cabal test lexer-test --test-show-details=direct
cabal test lexer-test --test-show-details=direct --test-options=--arena
```

[Main.surface](Main.surface) provides a temporary single-file protocol.
It takes `(1, source)`, ignores the saved state and returns state zero.
The output is `(status, records)`. Each record is
`(line, column, tag, payload)` with a list payload. The CLI can display
these right-nested pairs as lists. For example, the second request above
prints `[2, [1, 1, 1]]`, an unterminated comment at line 1, column 1.

| Status | Records |
| --- | --- |
| 0 | Tokens in order. Tags 0–6 denote variable, constructor, natural, string, operator, keyword and symbol. Text is decoded. Naturals and symbols carry one number. Tags 7–9 denote virtual open, virtual close and EOF with empty payloads. |
| 1 | No records. Invalid version or source, including non-numeral elements, surrogate code points and values above U+10FFFF. |
| 2 | One diagnostic. Tag 0 carries the unexpected code point. Tags 1 and 2 point to the opening of an unterminated comment or string. |
| 4 | Scanner bound exhausted. The record points to the remaining input. This would indicate a progress bug. |

The decoder relies on the exact input size supplied by the host (§8.4).
After checking that the version spine has length one, it counts two pairs
for the request and version, then one list cell plus the numeral spine
length for each character. A nonzero head anywhere in a numeral adds
extra pairs to the host count. Every occurrence of a shared value counts
separately. This equality check works only for the complete request.
The decoder checks scalar ranges and builds classified characters in
the same pass. Scanning starts after validation so malformed requests
always take precedence over source diagnostics.

The scanner keeps a second cursor over the classified list as a structural
bound. Each call consumes one unit from that cursor and at least one
character from the input. This lets helpers return arbitrary suffixes
without requiring the prover to infer that `span` made progress. Layout
recurses on the token list and closes blocks by descending the stack.

## Parsing a module

[ReadModule.surface](ReadModule.surface) groups the located tokens
into imports, exports, data declarations, wire aliases, interfaces,
implementations, builders, laws and value declarations. It uses
[Domains.surface](Domains.surface) for types and [Parser.surface](Parser.surface)
for expressions, patterns and declaration groups. [Source.surface](Source.surface)
and [Syntax.surface](Syntax.surface) define the trees.
Definitions are separated by layout or semicolons. A top-level definition
can omit its parameters. Patterns allow unqualified binders, wildcards, naturals,
unit, grouping, tuples, constructors, strings, list literals and cons. Expressions
allow variable references including qualified names, natural and string literals, unit, grouping,
tuples, application, lambdas with one or more patterns, `True`, `False`,
`PackFix`, `Cons`, `Nil`, list literals, infix `:`, `&&`, `||`, `if … then … else …`,
`let … in …` with a block of local declarations and `case … of` with a block
of alternatives. In [nested blocks](../docs/self-hosting.md#nested-let-layout),
an `in` aligned with its `let` closes that binding group and leaves
the enclosing group open.
Both trees use `Fix`. As in the seed, `(a,b,c)`
means `(a,(b,c))` and `f x y` means `(f x) y`. Parentheses can group a
callee or an argument. The parser reads `f x:y:ys` as
`Cons (f x) (Cons y ys)`, giving each `Cons` the position of its colon.
From tightest to loosest, the infix levels are `*`, `/` and `%`, then `+` and `-`,
then `:`, the six comparisons (`<`, `<=`, `>`, `>=`, `==`, `/=`), `&&` and
finally `||`. The numeric operators associate to the left and the others to
the right. A parenthesized numeric operator is a function, as in
`foldl (+) 0 xs`. As in the seed,
`a && b` expands to `if a then b else False` and `a || b` expands to
`if a then True else b`. The conditional and its literal share the
operator's position.
Both expressions and patterns expand `[x,y]` to two cons cells ending in
`Nil`. All three constructors carry the opening bracket's position.
The brackets and commas pay for those leaves within the two-nodes-per-token
budget. A string expression or pattern expands to a list of decoded code points.
Each character adds four nodes at the cost of no extra tokens, so the
adapter adds four units per character. The constructors and naturals
carry the opening quote's position. An empty string has the same
polymorphic type as `[]`.
The parser keeps name positions and the comma for each pattern pair.
Name resolution and type checking come later, so duplicate binders
and unbound references still parse.

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' '(1,"step x = (x,)")' |
  cabal run -v0 newlang -- stream self-host/Parse.surface
cabal test parser-test --test-show-details=direct
```

The [test adapter](Parse.surface) shares the lexer request and record
format. For each definition in source order it emits a definition record,
then the pattern and expression in preorder. The definition payload
starts with the arity followed by the name's code points. The parser
packs multiple parameters into a left-associated pattern. For example,
`f a b c` has arity three and pattern `((a,b),c)`. Pairs,
applications, wildcards and natural patterns use line and column zero in this encoding.

| Tag | Node | Children |
| --- | --- | --- |
| 0 | Definition | Pattern if arity is positive, then body |
| 1, 2, 4 | Binder, wildcard, unit pattern | None |
| 3 | Pattern pair | Left and right patterns |
| 5, 7 | Reference, unit expression | None |
| 6 | Expression pair | Left and right expressions |
| 8 | Application | Callee and argument |
| 9 | Conditional at the `if` position | Guard, then arm, else arm |
| 10 | Empty list pattern | None |
| 11 | Cons pattern | Head and tail patterns |
| 12 | Case with arm count | Scrutinee, then pattern and body of each arm |
| 13 | Let with binding count | Local definitions in source order, then body |
| 14 | Local definition with name | Right-hand side |
| 15 | Lambda at the backslash, with arity | Packed parameter pattern and body |
| 16 | Natural literal with its value | None |
| 17 | Natural pattern with its value | None |
| 18 | Constructor pattern | Field patterns |
| 19 | Annotation | Expression and domain |
| 21 | Named domain | None |
| 22–24 | Domain pair, application or arrow | Two domains |
| 25–27 | Signature, contract or condition | Domains, or parameters and conditions, or expression |
| 28–30 | Import, name or export list | Exported names for tag 30 |
| 31–32 | Data declaration or constructor | Parameters and constructors, or fields |
| 33–34 | Wire alias or layer request | Domain for tag 33 |
| 36–39 | Proposition, equation, equality or disequality | Parameters and body, guards and goal, or operands |
| 40–41 | Interface or method | Parameter, parents and members, or signature domains |
| 42–43 | Implementation or builder | Interface and carrier, or parameters, then definitions |

Status 2 includes lexer errors. Parser diagnostic tags 4–11 indicate
the expected block start, name, argument, equals sign, expression,
comma or closing delimiter, block end and end of file respectively.
The payload holds the actual token tag followed by its payload. Tag 12
reports a qualified binder. Tags 29 and 30 indicate a missing `then`
or `else` respectively. Tags 33 and 34 expect `of` and `->`. Tag 40
expects `in` after a local block. The second example above
returns `[2, [1, 13, 8, 6, 41]]` because the parser found `)` where
it needed another expression.

Status 3 reports a recognized unsupported token. It makes no claim about the
validity of the rest of the source. Status 4 with no records would
indicate that the adapter exhausted its tree traversal bound.

[ParserCheck.hs](ParserCheck.hs) compares both Core and the IR
interpreter with the typed seed parser on 438 syntax trees, including 128
nested pairs, a 128-field tuple, chains of 128 names or colons and 32 nested
conditionals or lambdas. It checks 45 diagnostics and four malformed requests.
The arena forecast for the swap above is
19,897 instructions through lexing and 23,886 through parsing, including
the respective output encodings. Both fit the default limit.

## Resolving names

[Resolve.surface](Resolve.surface) collects all top-level names before
resolving any bodies. Each local use carries
the position of its binder and a path from the root of the argument.
For `step (_, (s, i)) = (i, s)`, the path to `i` is second then second.
The path to `s` is second then first. Binding the whole argument gives
an empty path. Wildcards and unit bind nothing.

The resolver groups equations in source order, even across intervening
definitions. A natural, empty list or cons pattern in the first equation
selects one argument for a single `case`. In a binary function the
other argument must be a variable or wildcard in every equation.
Each row binds both patterns together, so a duplicate name within a row
is an error. The scrutinee uses the first definition's position and the
path to the selected argument. Each arm keeps its own names for the
other argument, including when the caller passes a static callback.

The resolver visits the pattern from left to right before checking the
body. Parameters shadow top-level definitions, which shadow the
primitives. Each definition gets a fresh parameter scope. Each case
arm adds its own bindings after the scrutinee has been resolved. A
pattern can shadow an outer name but cannot bind it twice. A `let`
introduces all its names together. They shadow outer names throughout
the block, including every right-hand side. There are
no imports or implicit prelude names.

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' '(1,"step (x,x) = x")' |
  cabal run -v0 newlang -- stream self-host/ResolveMain.surface
cabal test resolver-test --test-show-details=direct --test-options=--arena
```

The [adapter](ResolveMain.surface) emits each definition record followed
by its resolved body in preorder. It omits the pattern from this test
encoding. Pair and unit records keep tags 6 and 7. Tag 5 carries the
binder line and column followed by the path, with 0 for first and 1 for
second. Tag 8 denotes the definition itself. Tag 9 carries the side of a
kernel projection. Tag 10 denotes `extendTree` and tag 11 an application.
Tag 12 carries another definition's line, column and name.
Tags 13–16 denote `fewerChildren`, a Boolean literal (payload 0 or 1),
`emptyTree` and a conditional in guard, then, else order.
Tag 17 carries the case or lambda position, binder position and
projection path for a name introduced by that pattern. Tags 18 and
19 denote `forest` and `PackFix`.
Tag 20 carries the arm count and precedes the scrutinee and arm bodies.
Tag 21 carries the local binding count and precedes the right-hand
sides and body. Tag 22 carries the line and column of a local definition.
Tag 23 carries the lambda arity and precedes its body. Tag 24 denotes `trimTree`.
Tags 25 and 26 denote `flip` and `foldl`. Tag 27 carries the side of a
list projection, 0 for `firstOrLeaf` and 1 for `tailOrEmpty`.
Tag 28 carries the list test, 0 for `null` and 1 for `nonempty`.
Tag 29 carries the partial list projection, 0 for `head` and 1 for `tail`.
Tags 30 through 34 denote `map`, `reverse`, `foldr`, `Cons` and `Nil`.
Tags 35 through 37 denote `append`, `concat` and `concatMap`.
Tags 38 through 45 denote `filter`, `any`, `all`, `takeWhile`, `dropWhile`,
`span`, `break` and `not`.
Tags 46 through 48 denote a natural literal (value), numeric operator
(spelling) and `length` respectively.
Tags 49 through 51 denote `elem`, `elemBy` and `equalBy`.
Each reference record starts at the use position.

On a duplicate, status 2 with tag 13 points to the second binder and
carries the first binder's line and column followed by the name. Tag 14
points to an unbound use and carries the name. For repeated local names
and top-level equations outside the grouping rule, status 3 with tag 25
reports the conflicting definition and carries the first location and name. The traversal consumes
one unit per pattern or expression node from a shared budget per definition.
The parser adapter supplies two units per token plus four per decoded
string character. A short budget returns status 4 and no partial records.

[ResolverCheck.hs](ResolverCheck.hs) checks scope against the seed and
derives paths independently from the parsed pattern. Both Core and the
IR interpreter matched 227 modules and 21 name errors. The optional arena
probe also checks the output. Before adding `trimTree`, the swap took
26,195 forecast instructions.
For a pattern `(x1,x2,...,xn)`, the following counts include lexing,
parsing and writing the result.

| Binders | Return x1 | Return the whole tuple by name |
| ---: | ---: | ---: |
| 16 | 64,789 | 125,260 |
| 32 | 130,046 | 270,182 |
| 64 | 290,548 | 636,130 |
| 128 | 728,915 | 1,667,003 |

The resolver compares sums of code points before checking full local
names. Equal sums still require identical spellings. The association
list can require quadratic work to check distinct
binders. Wide tuples also have right-associated paths whose combined
length grows quadratically. Revisit both costs before extending this
representation to large scopes.

## Checking a step

[TypeCheck.surface](TypeCheck.surface) publishes a `CheckedStep` only after
both elaboration and verification succeed. The type, error and operand
constructors live in [FirstOrder.surface](FirstOrder.surface). Internal
clients inspecting them should import `FirstOrder` alongside `TypeCheck`.
The request and reply formats are unchanged.

1. [Elaborate](Elaborate.surface) specializes helpers and callbacks, checks
   argument types, and turns patterns and conditionals into decisions.
   It emits saturated operations and a separate trace of the obligations
   they incurred. An unused binding, an empty traversal or a discarded
   branch still contributes its checks.
2. [Obligations](Obligations.surface) translates the first-order operands
   of tests, partial operations and recursive calls to spine measures.
   It can see through a helper without inspecting the helper's syntax.
3. [ProofCore](ProofCore.surface) verifies the trace. It tracks the
   lower and upper bounds of each input field and keeps inequalities
   local to their branch. Each new assumption replays earlier comparisons
   once. This handles either order of `n > 0` and `length xs >= n`.
   It is a bounded analysis and can miss consequences requiring more
   propagation.
4. [Lower](Lower.surface) uses the verified choice of rank for each loop
   and erases proof identities and shape annotations when generating Core.

Elaboration starts at `step`, which takes
one argument of type `((Nat,Nat),(Fix List,Fix List))`. The checker visits
every field in a pattern, including unused ones. A pair pattern needs
a pair type and a unit pattern needs `Unit`. Helpers can receive unit
even though the entry boundary has no unit fields.

For each local use, the checker follows the binder's path through the
input type. Unit expressions have type `Unit`, and a pair combines its
children's types. The result of `step` must be a pair, which can come directly
from a local. For example, `step (sizes,_) = sizes` returns `(Nat,Nat)`.

A numeric operator takes two `Nat` arguments. Arithmetic produces a
`Nat`, with subtraction stopping at zero. Comparisons produce a `Bool`.
The checker accepts `length` on any list, including the empty literal.
For example, `step ((n,m),_) = (n * m, map ((+) n) [m,1])` returns
`(Nat,List Nat)`. The bootstrap keeps a literal as a single node because
it only needs the natural interpretation of the seed's `@literal` call.

Division and remainder require a positive divisor. The checker uses
the same lower bounds for a natural and for the length of a list.
A literal, a comparison with a literal, or the nonempty list passed
to `length` can supply the evidence. A sum is positive if either
operand is positive, and a product if both are. The checker tests
the divisor after accounting for `flip` and callback arguments.
This exposed a [seed proof gap for products](../docs/self-hosting.md#positive-products-as-divisors).

In a natural number match, literal arms must end with a variable or
wildcard fallback. The checker visits the scrutinee once and tests
each literal for equality in order. The first match wins, and every
body is type checked. Matching `length xs` gives the same list evidence
as testing equality in an `if`. For example,
`case length xs of 0 -> i; _ -> head xs` proves the call to `head` safe.
Nested literal patterns still require additional matching rules.

The checker accepts `fst` and `snd` on pairs. Both `extendTree` and `trimTree`
take two `Fix List` arguments and return `Fix List`. The comparison `fewerChildren` takes
the same arguments and returns `Bool`. An `if` requires
a `Bool` guard. Both arms must have the same type down to the last tuple
field, even when the guard is a literal.
The partial call `extendTree s` can be the callee in
`(extendTree s) i`. Functions cannot be stored as data. On success,
`checkModule` returns the entry position and a `CheckedStep` with a first-order body and its
inferred result type. A projection extends a local path, selects
a checked tuple field or stays attached to a conditional until lowering.

A definition without parameters is checked in its own scope at each
use. This allows aliases such as `sameText = equalBy (==)` and gives
each use of `empty = []` a fresh element type. A cycle through these
definitions is unsupported. For `step = snd`, the checker applies the
right-hand side to the boundary argument.

Each helper call collects arguments until it reaches the definition's
arity. The checker then binds the argument types and values, checks the
helper body and substitutes the result at the call. A helper such as
`keep x = x` can be used at different types in one module. Because
checking starts from concrete calls, a helper unreachable from `step`
is reported as unsupported. This avoids accepting an unchecked body.

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' '(1,"step (_,a,b,c) = (a,b)")' |
  cabal run -v0 newlang -- stream self-host/TypeMain.surface
cabal test typecheck-test --test-show-details=direct
```

The [adapter](TypeMain.surface) returns one record at the definition
with tag 0 and the result type in preorder. Codes 0–5 denote
`Nat`, `Fix List`, `Unit`, pair, `Bool` and list. A list has one child, its
element type. Code 6 marks a free type variable and is followed by
its zero-based index in order of first occurrence. Swap returns `[0, [1, 1, 0, 3, 1, 1]]`
for `(Fix List,Fix List)`. The second request tries to split the last raw input at
the third comma. It returns `[2, [1, 12, 16, 1]]`.

| Diagnostic tag | Location | Payload |
| --- | --- | --- |
| 15 | First definition in a module missing `step` | Name |
| 16 | Comma or projection argument that needs a pair | Outer type code |
| 17 | Unit pattern on a different type | Outer type code |
| 18 | Non-pair result | Outer type code |
| 19 | Function used as data | Name |
| 20 | Local with an invalid projection path | Empty, indicates an inconsistent resolved tree |
| 22 | Data value used or supplied as a function | Outer type code |
| 23 | Argument to `extendTree`, `trimTree`, `fewerChildren` or `forest`, or initial accumulator for a tree operation with a type other than `Fix List` | Outer type code |
| 26 | Wrong number of `step` parameters | Arity |
| 31 | Non-Boolean guard or argument to `not` | Outer type code |
| 32 | `if` or `case` whose arms differ in type | First incompatible type codes in source order |
| 35 | List case, projection, test, traversal, `PackFix` or `Cons` requiring a list | Outer type code |
| 37 | Tail call or fold changing a parameter type, list element of the wrong type or non-Boolean predicate result | Expected and actual type codes at the first mismatch |
| 43 | Binding a type variable to a type containing itself | Empty |

Unsupported status 3 includes recursion outside the traversal rule (tag 24 at
the callee), unreachable helpers (27 with the name) and unsupported
function uses (28 with the function name). These include passing a
named helper to another user-defined function and returning arbitrary closures.
Helpers and lambdas can take and return the same tree operations and
partially applied folds that locals can bind. A lambda
uses the backslash as its diagnostic name. Tag 36 covers patterns that require
additional matching or proof rules, including partial list matches.
Tag 41 points to a `let` whose local values depend on each other cyclically.
Tag 42 points to a call to `head` or `tail` without a known nonempty argument.
Tag 44 reports division or remainder without a known positive divisor.

The checker spends one unit per pattern node, expression node,
combination, local binding, guard check and helper return. Comparing the types of two
arms also costs one unit per pair of type nodes visited. Binding a
type variable costs one unit plus the nodes visited by the occurs check.
The adapter gives checking and
lowering separate limits of twice the parser's tree budget for a single
definition and eight times that budget when helpers can expand the tree. The latter is
a work limit, since repeated calls can grow exponentially. Encoding
the result type allows seven type nodes per unit. Exhaustion returns
status 4 with no partial output.

[TypeCheckTest.hs](TypeCheckTest.hs) compares Core and IR with the seed
on result signatures and entry or type errors. It also checks error
precedence, invalid paths and work limits. Before adding `trimTree`, the
swap took 30,681 forecast arena instructions through type checking and
result encoding.

### Lambdas

The checker saves a lambda's lexical scope, including enclosing case
and local bindings. At a complete call it matches the packed arguments
and checks the body in that scope. For example, `(\a (b,c) -> (a,c)) s x`
binds `a` to `s` and `c` to the second field of `x`. A parameter may
shadow an outer name. The argument expressions still use the caller's
bindings. No function value survives into Core.

The bootstrap accepts variable, wildcard, tuple and unit parameters.
A [seed compiler issue](../docs/self-hosting.md#what-did-lambda-patterns-expose)
appeared when matching a tuple returned from a recursive helper.

### Tree callbacks

A nonrecursive helper or lambda can take a tree operation as a parameter.
For example, `twice` applies the same operation twice, with the first
argument of `trimTree` fixed to the caller's state.

```haskell
step (_, (s,i)) = (s,twice (trimTree s) i)
twice f x = f (f x)
```

The checker binds the operation at the parameter's source position.
It leaves a unit in the packed argument so paths to neighboring data
fields stay valid. A wildcard discards the operation. Other patterns
cannot destructure it. The callee can forward the operation, apply it,
or return it for later use. The captured operands and tests survive
as data in the generated step.

[StepChecks.hs](StepChecks.hs) exercises both orders of application,
multiple callbacks, comparisons, guarded list parameters and partial
folds. Returning a callback from a helper with an empty-list
parameter exposed a [seed specialization failure](../docs/self-hosting.md#saving-a-function-returned-by-an-empty-list-helper).

### Guarded list parameters

A direct test of a list can justify an empty or cons parameter pattern
in a lambda or a nonrecursive helper. For example, both calls below
match the shape established by the guard.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if null xs then (\[] -> (s,s)) xs else pick s xs

pick a (x:_) = (a,x)
```

Each argument keeps its identity through specialization.
The checker pairs arguments with their patterns from right to left.
A parameter naming the entire list inherits the fact and can forward
it to another helper. A cons supplies two projections and requires a
nonempty list. Its tail needs a fresh test. A loop checks its parameter
patterns independently of the initial call because later iterations
can supply different lists.

The caller can apply a returned tree operation immediately or save
it in a local. [Saving the result of a guarded lambda](../docs/self-hosting.md#saving-the-result-of-a-guarded-lambda)
exercises the seed's match check and capture of the head.

### Single-arm cases

For `case x of (a,b) -> body`, the checker visits the scrutinee once,
checks the entire pattern and binds its fields in the scope of the body.
Variables, wildcards, unit and nested tuples work here. A lone `[]` or
cons pattern needs evidence of the list's shape. For example,
the `else` branch below establishes that `xs` has a head and a tail.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if null xs then (s,i) else
       let f = case xs of x:_ -> extendTree x
       in (s,f s)
```

Both branches of `null`, `nonempty` and two-arm list cases record the
list shape by binding position. A variable matching the entire list
inherits that shape. The tail and a shadowing binding need fresh evidence.
The checker uses the known shape to bind the fields directly. It reports
unsupported pattern (tag 36) if the proof is missing. Moving `f` above
the guard [exposed a seed issue](../docs/self-hosting.md#eager-matches-that-return-functions).

With one exhaustive arm, the compiler knows which body to use. That
body can supply a partially applied function to an enclosing call, as
in `(case pair of (a,_) -> extendTree a) i`. The argument `i` keeps its
outer scope. Only the fully applied addition reaches Core. This
[exposed a seed error](../docs/self-hosting.md#applying-the-result-of-a-match)
when a recursive call produces the pair.

### Local values

The resolver records each use of a local value by its definition's
position. The checker keeps only dependencies within the current block.
Each round schedules every definition whose dependencies are satisfied
and removes those sites from the pending dependencies. At most one
round per definition is needed. If no definition is ready, the checker
reports a cycle even when the body never uses the cyclic values.

Every right-hand side is checked once per specialization, including
unused values. The checker substitutes checked values at their uses.
The Core table shares identical code, but evaluating two uses can still
cost twice as much. Lowering keeps its work limit because repeated
pairing can expand a small block into an exponential tree.

A local can name `extendTree`, `trimTree` or `fewerChildren` with zero or one argument
supplied. A conditional or list case can select operations with the same
result type and remaining arity. The checker retains the test and any
first operand until the last argument arrives. It then emits first-order
arithmetic and conditional expressions. Storing a function in a tuple or
returning it as state or output remains an error. The [conditional
example](../docs/self-hosting.md#partially-applying-a-conditional)
exposed a seed specialization failure.

### List traversal

`forest` exposes the children of a `Fix List` as a list along its right
spine. This subset supports `PackFix` on that list type. Both erase to identity.
The checker accepts an empty and a cons arm in either order. A final
wildcard or variable may cover the remaining shape.

Both `x:xs` and `Cons x xs` check the full type of `x` against the element
type of `xs` and emit a pair. The checker counts tail projections back to
the constructed cells, including through `reverse`, `map` and callback
captures. For example, [both compilers](../docs/self-hosting.md#taking-the-second-element-after-reversal)
accept `head (tail (reverse (s:i:forest s)))` without a guard. One known
cell would only justify the call to `tail`. The check says nothing about
the elements themselves. [Capturing two cells](../docs/self-hosting.md#capturing-two-cells-in-a-callback)
exposed a limitation in the seed's induction rule.

An empty list starts with a fresh element type. For example, in
`foldr Cons [] (forest i)` the callback constrains that type to
`Fix List`. The checker follows type variable bindings when comparing
types and checks for cycles before saving each binding. It rejects
`map (\x -> x:x) []` even though the input is empty.

A local defined directly as `[]` or `Nil` gets a fresh element type
at each use. A helper parameter keeps one type throughout the call.
Thus `let xs = [] in (s:xs,True:xs)` works, while passing `[]` to a
helper that uses its parameter in both positions fails. Generalizing
arbitrary local definitions is still outside this subset.

In a single-arm case or a helper parameter, `[x,y]` requires evidence
for both cells and the final empty tail. The checker follows the spine
through `map`, `reverse` and captures, then binds the elements using the
actual projections. Both compilers accept a [singleton match inside a
callback](../docs/self-hosting.md#matching-a-captured-singleton).

`firstOrLeaf` returns the first tree in a forest, or `emptyTree` for
an empty forest. `tailOrEmpty` returns the remaining list, or the empty
list. Both compile directly to projections, which return zero on empty
input. The resolver keeps them separate from tuple projections even
when a [local binding shadows `fst` or `snd`](../docs/self-hosting.md#local-names-capturing-list-projections).

The checker accepts `head xs` and `tail xs` in the nonempty branch of
a direct `nonempty xs` or `null xs` test or a two-arm list case on `xs`.
Aliases of a register share its identity. For a computed value whose
shape is unknown, the binding site and invocation together give it a
fresh identity. A captured value keeps that identity across callbacks.
The remaining list bound by a cons pattern needs its own evidence. With it,
the calls compile to the same projections as `firstOrLeaf` and `tailOrEmpty`.

The right operand of `&&` can use facts from the left operand being
true. For `||` it can use facts from the left operand being false.
The same facts reach the body when a conjunction succeeds or a
disjunction fails. This step tests for exactly one child before
capturing the list in a callback.

```haskell
step (_, (s,i)) =
  let xs = forest s
  in if nonempty xs && null (tail xs)
     then (s,map (\_ -> case xs of [x] -> x) (forest i))
     else (s,forest i)
```

A nonempty suffix after `n` tails guarantees at least `n + 1` cells.
An empty suffix limits the length to `n`. The verifier combines these
bounds along the branch and uses them at each obligation. A helper can
use the caller's facts when its arguments refer to the same registers.

Comparing `length xs` with a natural literal uses these same bounds.
For example, `1 < length xs` permits `head (tail xs)`, and
`length xs > 0 && length xs < 2` permits a singleton pattern on `xs`.
A failed equality with a positive number alone gives no minimum.
After specialization the verifier sees what a helper computes. A helper
named `length` returning a constant supplies no evidence about its input.

A strict comparison with a variable threshold proves that the larger
operand is positive. For example, `n < m` permits `n / m`, and the
false arm of `length xs <= n` permits `head xs`. Neither test establishes
that the larger operand is zero on the opposite arm.

A successful `any` or failed `all` also proves the list nonempty.
Tests of `filter`, `takeWhile` and `dropWhile` results can establish a
minimum source length. An empty result says nothing about whether the
source was empty. Both compilers [retain these bounds in a callback](../docs/self-hosting.md#capturing-a-list-after-a-predicate-test).

`map` checks its callback against the list's element type even for an
empty input. It can change that type to any supported data type, including
a pair or another list. For example, this step returns a list of the
children of each input child.

```haskell
step (_, (s,i)) = (s,map forest (forest i))
```

A test or case on `map f xs` establishes the same empty or nonempty
shape for `xs`. Conversely, a guard on `xs` also covers `head (map f xs)`.
The rule follows only fully applied uses of the prelude definition.
It says nothing about the shape of individual elements. The checker
can discard the traversal in `null (map f xs)` and `nonempty (map f xs)`
after checking `f`. Capturing `xs` under such a guard exposed a
[seed proof failure](../docs/self-hosting.md#capturing-a-list-tested-through-map).

The generated `map` saves its input list once. One loop applies the
callback from left to right and prepends each result to an accumulator.
A second loop restores source order. Both use the input spine plus one
final tick as their bound. The first loop keeps captures alongside the
accumulator so nested callbacks can refer to enclosing values. For a
partially applied arithmetic operation, the compiler saves the first
operand and any operation or argument order flags before iteration.
This keeps the [cost report](#generating-a-digits-report) for a choice
between `extendTree s` and `trimTree i` within the template work limit.

`reverse` preserves the element type, including pairs and nested lists.
It uses the same loop that restores source order in `map`. The compiler
evaluates the input once and adds a cell to its spine for the final
stop tick. The tail of that fuel supplies the initial list. Each tick
prepends one element to the result until the remaining list is empty.
The [loop builder](Arithmetic.surface) passes a function returned by
`resultPath` to the loop. This exercises the seed's handling of
[helpers with multiple clauses](../docs/self-hosting.md#passing-the-result-of-a-multi-clause-helper).

The bootstrap checks `null (reverse xs)` and `nonempty (reverse xs)`
directly on `xs`. As with `map`, evidence about emptiness works in
both directions. For instance, this step returns the last child when
one exists. The seed now [proves the empty case](../docs/self-hosting.md#testing-a-reversed-list-for-emptiness)
from the specialized fold.

```haskell
step (_, (s,i)) =
  let xs = forest i
  in if nonempty xs then (s,head (reverse xs)) else (s,i)
```

`foldl` can take a binary tree operation, a `Fix List` accumulator and a
`List (Fix List)`. The operation can be `extendTree`, `trimTree` or a
choice between them. For example, the following step trims the current
accumulator by each child in turn.

```haskell
step (_, (s,i)) = (s,foldl trimTree s (forest i))
```

`flip` reverses the arguments of either operation, `fewerChildren`, `Cons` or `append`.
The checker tracks argument order while specializing a call. For a
fixed operation the loop carries just the remaining list and accumulator.
If the operation or order depends on the caller, the loop also carries
the two tests as data. This supports [deeply nested flips](../docs/self-hosting.md#fixed-callbacks-at-the-specialization-depth-limit)
without building a chain of closures.

A lambda or named helper with two parameters left to supply can fold
over a list with any supported data accumulator. For example, these
two definitions of `step` both keep the last two values, starting with
the saved state in both fields.

```haskell
step (_, (s,i)) = foldl (\(a,_) x -> (x,a)) (s,s) (forest i)
```

```haskell
step (_, (s,i)) = foldl advance (s,s) (forest i)
advance (a,_) x = (x,a)
```

With `foldr` the item comes first. This step returns the first two
children, filling missing positions with the saved state.

```haskell
step (_, (s,i)) = foldr (\x (a,_) -> (x,a)) (s,s) (forest i)
```

Both directions share the [list loop](Arithmetic.surface) with `map`
and `reverse`. A right fold reverses the source once before iterating.
The loop saves the list and initial accumulator together and takes its
fuel from the saved list. An empty input returns the initial accumulator.

The resolver and lowering pass use `foldr Cons ys xs` to put the
elements of `xs` in front of `ys`. This emits the same Core as
`append xs ys`, used in [ReportBuild.surface](ReportBuild.surface).
The loop needs only the reversed left input and the right accumulator.
The bootstrap also accepts
`foldl (flip Cons) ys xs`, which puts them in reverse order.
[Proving that a nested fold is nonempty](../docs/self-hosting.md#proving-that-a-nested-fold-is-nonempty)
exposed a limitation in the seed.

`concat` uses `foldr append []`. In `concatMap f xs`, the loop visits
`xs` from right to left and prepends each list returned by `f` to the
accumulated suffix. This saves building an intermediate list of lists.
For example, this step outputs the grandchildren in order.

```haskell
step (_, (s,i)) = (s,concatMap forest (forest i))
```

With state `7` and input `[[1,2],[2,3],…,[32,33]]`, this took 6,575
digits time units in the bootstrap. Writing `concat (map forest (forest i))`
took 8,476. Both used 76 units of fresh space.

The checker adds the guaranteed lengths for `append` and multiplies
the guaranteed input and segment lengths for `concatMap`. It caches
these bounds to avoid expanding shared expressions. A bound above
the remaining work budget is capped and loses its exactness flag.
Only a proven empty input or a callback known to return an empty list
can eliminate the entire `concatMap` loop. The callback still has to
type check and satisfy its own obligations. The seed can also
[prove this result empty](../docs/self-hosting.md#an-empty-result-for-every-input)
but retains the traversal.

The scanner splits text at the first character that fails a predicate.
The same operation works on trees. If `s` has two children and the
children of `i` have sizes `[4,3,2,5]` measured by child count, the
split comes just before the `2`.

```haskell
step (_, (s,i)) = span (fewerChildren s) (forest i)
```

The predicate uses the same callback scope as `map` and must return
`Bool` even on an empty source. The scan evaluates its source once.
`span` and `break` reverse the collected prefix once and return the
untouched suffix, including the cell that stopped the scan. `takeWhile`
keeps just the prefix. `dropWhile`, `any` and `all` stop as soon as
they have an answer and need no prefix. `filter` visits every cell.
A constant predicate can eliminate the scan entirely. This exposed
[a gap in the seed's emptiness proofs](../docs/self-hosting.md#an-empty-result-without-an-empty-argument).

`elemBy eq x` specializes to `any (eq x)`. The numeric version `elem`
uses `(==)`. The predicate in `equalBy eq xs ys` receives the left
head first and the right head second. The scan stops on a mismatch
or when either list runs out. Both lists must end together for a match.
The checker verifies the predicate even when both lists are empty.
Using the result to justify a captured `head` exposed a
[seed proof limitation](../docs/self-hosting.md#capturing-a-list-after-equalby).

The checker matches the parameters against the accumulator and item,
then compares the full result type with the initial accumulator type.
A named callback follows the same recursion and pattern checks as a
direct call. It can take earlier arguments, including a tree operation
as in `foldl (use (flip trimTree)) s (forest i)` with `use f a x = f a x`.
The loop carries the caller's input alongside the accumulator so
earlier arguments and lambda captures keep their original bindings.
Only these fixed arguments keep evidence that a list is
[nonempty](../docs/self-hosting.md#capturing-a-guarded-list-in-a-fold)
or [empty](../docs/self-hosting.md#capturing-an-empty-list-in-a-named-fold-callback).
The accumulator and item can change on each iteration. A fold with
a named or lambda callback still needs both data arguments before it
can be bound to a local value.

[Traversal.surface](Traversal.surface) locates direct self-calls in
tail position under `let`, `if` and `case`. The callee may have one or
two arguments. Specialization checks the body with fresh inputs, so a
guard at the initial call cannot justify the same assumption on later
iterations. A return supplies the result type. A self-call supplies
new arguments of the invariant types. For example, the scanner
subtracts the width of each run until it finds the requested character.

```haskell
findClass n (r:rs) =
  let width = r / 5
  in if n < width then r % 5 else findClass (n - width) rs
findClass _ [] = 0
```

After specialization the verifier considers each list parameter as a
possible rank. It retains only fields that decrease on every back edge.
A cons tail, a partial `tail` and a total `tailOrEmpty` all remove a
right edge, saturating at zero. A partial projection also has an explicit
nonempty check. A single cons match generates a coverage check, including
when its fields go unused. The same obligations apply outside loops.

Literal comparisons on the length of the parameter can also guard a
loop. For example, this step returns the final singleton, or the empty
list if there were no children.

```haskell
step (_,(_,i)) = ((),f (forest i))
f xs = if length xs > 1 then f (tail xs) else xs
```

The verifier works with strict and non-strict inequalities between
measures. Equality contributes both directions, and disequality with zero
implies positivity. Core comparisons observe right spines, so they can
use the current list directly. Comparing its length to zero can also
reduce to testing the list itself.

The threshold can also be an expression. This step keeps the last
`n` children, or all of them if the input is shorter.

```haskell
step ((n,_),(_,i)) = ((),keep n (forest i))
keep n xs = if n < length xs then keep n (tail xs) else xs
```

The loop evaluates the threshold using the current arguments before
assuming that the list has a cell. A recursive call can change the
threshold. The [strict test](../docs/self-hosting.md#descent-under-a-variable-length-bound)
guarantees one cell on the continuing arm and leaves the stopping arm
unconstrained. The equivalent [computed lower bound](../docs/self-hosting.md#descent-under-a-positive-computed-bound)
`length xs >= n + 1` proves the same fact. With only `length xs >= n`,
both sides could be zero.

The recursive argument may take [several tails](../docs/self-hosting.md#recursion-on-two-tails).
For example, `length xs > 1` permits `f (tail (tail xs))`. Each partial
projection needs its own cell. Once the first step is strict, further
`tailOrEmpty` projections need no extra guard.

The loop starts with the arguments and a fuel value formed by
prefixing a zero to the list. Each continuation consumes at least one
cell of the list. The extra unit pays for the final test and result.

## Generating Core

[Lower.surface](Lower.surface) takes a `CheckedStep`. An empty binding
path emits `id`. Longer paths compose `fst` and `snd` in order from the
root, so reading the input size emits `fst ; snd`. Unit, `emptyTree` and
`False` emit `zero`. `True` emits `<zero, zero>` and tuples emit pairs.
The [fold](TreeFold.surface) threads the node table through children
in source order before adding their parent.

[Arithmetic.surface](Arithmetic.surface) builds the Core definition of
`add` from Appendix A. `extendTree s i` prefixes one zero to `s` for each
pair on the right spine of `i`. This gives addition on numerals and
preserves the original tail on other trees. `trimTree s i` drops that many
pairs from the right spine of `s`, stopping at zero. `fewerChildren s i` compares the
lengths of the two right spines. Adding a list's spine to zero
implements `length` even when the heads are nonzero. Multiplication
and equality use the seed's `mul` and `eq` definitions. Division and
remainder select the first and second fields of `divmod` respectively.
Lowering caches the roots of unary numerals from zero through the
largest one needed, up to 32. Larger literals use base 16. Each digit
uses the same multiplication and addition roots as source expressions.
The first use emits the definition and later uses reuse its row number.
One source literal still costs one expression visit regardless of size.
The conditional builder passes the `else` arm to Core's zero branch
and the `then` arm to its nonzero branch. Only the selected arm runs.

[Core.surface](Core.surface) stores each distinct node once, in first-use
order. Steps and reports use the same index. The four nullary nodes fit
in a short list. A sparse binary tree indexes the other nodes by nine
bits of a hash of their arguments. Each bucket compares whole nodes,
so a collision cannot change row numbers. The predictor can extend
the step's table directly to recognize library definitions.

The [adapter](CoreMain.surface) returns status 0 with a header
`(line,column,7,[root])` at the definition, followed by zero-based rows
`(0,0,tag,children)`. Every child index must refer to an earlier row.

| Tag | Core form | Children |
| --- | --- | --- |
| 0, 1, 2, 3 | Identity, zero, first, second | None |
| 4 | Composition | First function, then second function |
| 5 | Pair | Left and right functions |
| 6 | Iteration | Body |

Swap uses five rows. Row 0 is `snd`, row 1 composes 0 with itself,
row 2 is `fst`, row 3 composes 0 with 2 and root 4 pairs 1 with 3.
[CoreReply.hs](CoreReply.hs) checks the entire table, including the
root and every reference. Earlier diagnostics pass through unchanged.
Status 2 with tag 21 indicates an inconsistent primitive definition.
Status 4 indicates the generator exhausted its expression traversal bound.

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' |
  cabal run -v0 newlang -- stream self-host/CoreMain.surface
cabal test coregen-test --test-show-details=direct --test-options=--arena
```

[CoreGenTest.hs](CoreGenTest.hs) checks sharing and Core file round trips,
then executes the generated steps on 25 boundaries each against the seed's
IR and Core. It also extracts `isChar`, `isDigit` and `isSpace` from
[the prelude](../lib/Prelude.surface) and checks their emitted code on
all ASCII values, the surrogate boundaries and the largest scalar and
its successor. For multiplication, equality, division, remainder, a large literal,
the partial arithmetic call, guarded lambda,
recursion on `tail xs` and shadowed tuple projections it compares the
exact Core produced by both compilers from the same source. Both compilers handle the
same folds with twelve and thirteen flips. The test checks the exact terms
for swap and all four counters and runs them across successive inputs.
Uncons and sum match the seed's
Core exactly. The sum test also checks a list of 128 ones. The identity
map, reversal and right fold tests check order on lists of up to 128 elements.
The seven predicate traversals also run against their Haskell equivalents
on empty lists, mixed inputs and a 128-element list. The last pair and
history tests check state and output across four successive inputs.

Before adding `trimTree`, the default arena ran the compiler at 31,673
forecast instructions for
swap, 113,630 for counter, 142,635 for the helper version, 422,251 for
reset, 546,258 for the local version, 113,589 for uncons, 320,729 for
sum, 610,809 for the last pair, 670,523 for history and 237,593 for
16 nested calls to `extendTree`.
For 128 nested pairs the counts were 765,375 for right nesting and
984,323 for left nesting.

## Generating a digits report

[ReportMain.surface](ReportMain.surface) runs the same front end and
lowering as the step adapter. [Predict.surface](Predict.surface) walks
the emitted Core table backwards to select instructions, then translates
each selected row once in forward order. Reusing a report still charges
both calls when two children share a row.

The translator supports identity, zero, projections, pairs, composition,
and the exact library roots for addition, subtraction and less-than. It recognizes
these roots by interning the definitions in the input table. It matches
the complete Core encoding of a conditional before examining individual
iterators. [ReportLoop.surface](ReportLoop.surface) accounts for each arm
as a loop that exits after at most one trip. [ReportDemand.surface](ReportDemand.surface)
computes which child descriptions the loop retains. The seed infers the
termination measure for `grow` before checking its callers in `Predict`
thanks to [dependency-ordered verification](../experiments/verification-order/README.md).

For a complete traversal loop, [ReportOrigins.surface](ReportOrigins.surface)
tries groups of two to four fields. It tracks which fields must keep
their whole storage in the group and which need only their elements.
Each candidate gets 4,096 work-list transitions, including visits to
nested loops. The [bounded unfolding retry](../experiments/recursive-callbacks/README.md)
requires a known spine, so these runtime iterations still need a shared
budget. [ReportGroup.surface](ReportGroup.surface) computes the shared
limit at entry and refines the storage bounds after each trip. For
`SumList` the seed and bootstrap both select three fields and keep the
whole second field. The resulting report has 1,678 distinct nodes.

Projections after a traversal, `extendTree` or `trimTree` extend the right-associated
Core chain. For a loop, the first `snd` after the iterator belongs to
the loop. For arithmetic, the planner matches the factors of the interned
definition in order. In either case it translates the remaining projections
as a separate sequence, preserving their time and storage costs. The
planner visits only the original rows even when matching against library
definitions added to the table. Unrecognized iterations return status 3,
tag 38.

[ReportBlocks.surface](ReportBlocks.surface) implements the width,
inherited space and fresh storage calculations for the standard digits
report. [ReportBuild.surface](ReportBuild.surface) compiles each fixed
template with a budget of 4,096 visits. Its reversed chains omit identities
and delay composition until a parent needs a single row. A composition
frame can hold two trailing primitives such as consecutive projections.
It adds them in source order after compiling the prefix. This saves
child visits while preserving row order. For the [callback test](StepChecks.hs)
that passes a choice of `flip trimTree` or `extendTree` to a helper
using `foldl`, this reduces the loop template from 4,618 visits to
4,039.

A generated report uses the same row format as a step, with header tag 8. An
inconsistent block or reference gives status 2, tag 39. Budget exhaustion
gives status 4. The host checks the table and prints the unsimplified
predictor with its model and schema.

```sh
out=$(mktemp -d)
printf 'step (_, (s, i)) = (i, s)\n' |
  cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs --digits > "$out/Swap.cost.core"
cabal run -v0 newlang -- eval "$out/Swap.cost.core" '((2,3),(2,3))'
cabal exec -- runghc -package=newlang -iself-host self-host/Bootstrap.hs --digits \
  < examples/surface/LetCounter.surface > "$out/LetCounter.cost.core"
cabal run -v0 newlang -- eval "$out/LetCounter.cost.core" '((2,3),(2,3))'
cabal test report-test --test-show-details=direct
```

Swap returns `(5, 12)`. Its report has 10,722 tree nodes and 845 distinct
nodes before simplification. The local counter returns bounds of
`(89, 20)` for time and total space, including both uses of `total`.
[ReportTest.hs](ReportTest.hs) compares
the generated terms with the seed's translation of the emitted step and
checks bounds on 16 boundaries per program. The cases include one and
two projections after a list traversal and both fields of a list obtained
from `extendTree`. The translator's main expression nests nearly 40,000
bindings. The seed now [eliminates them](../experiments/let-optimization/README.md)
without rescanning each body. The explicit signature
of `predict` exercises the prover's handling of
[unused symbolic inputs](../experiments/predictor-proof/README.md).

For a faster check while editing the translator, run

```sh
cabal test report-test --test-options=--ir
```

This runs the two self-hosted compilers in the IR interpreter. Both modes
compare all reports with the seed, round-trip the predictors and run
them as Core on all 16 boundaries. Run the default test to exercise the
compilers' own lowering to Core as well.

`coregen-test` and `report-test` use a 64 MiB GHC allocation area to
reduce garbage collection during generation. On a memory-constrained
machine, add `--test-options='+RTS -A4m -RTS'` to either test command.

## What the lexer comparison checks

[Check.hs](Check.hs) compiles the step once, supplies exact tree sizes and
a nonzero saved state, and compares its state and output with the expected
encoding of [Surface.Lexer](../src/Surface/Lexer.hs). It checks examples,
library modules, test inputs and the bootstrap compiler, including
malformed edits to each. The comparison matched 58,619 tokens across 200 files.
It also tests the compiled classifier on both ends of every pinned run
and on the remaining suffix, 5,566 checks in all.
Small cases also run through the IR interpreter with obligations enabled.
They cover ambiguous comment starts, qualification, string escapes,
Unicode, layout inside brackets, diagnostics and malformed raw requests.
For nested lets, the lexer test checks the position of each token with
the inner `in` before, at and after the binding column. Both compilers
also run the [same nested example](../test/cases/ok_nested_let.surface).
For well-formed requests a separate client calls `lexSource` directly
and compares both tokens and source diagnostics with the step.

The optional arena probe uses `advanceVal` on the step with the default
65,536 cells. It reports refusals separately and checks each completed
result. The observations below are for the Unicode lexer with 406,569
Core tree nodes. They are capacity observations for these inputs only.

| Instructions per file | Counter | Tic-tac-toe | Prelude |
| --- | --- | --- | --- |
| 2 million (default) | matched | matched | InstructionLimit |
| 7 million | matched | matched | matched |
| Forecast instructions | 38,717 | 1,894,078 | 6,886,797 |

## Design findings

The [lexer experiments](../experiments/lexer-design/README.md) isolate the
constructor-order failure and measure alternatives for validating raw
text and looking up Unicode classes.

* The seed uses Unicode case, alphanumeric and whitespace classes.
  [Classes.surface](Classes.surface) freezes their non-ASCII runs as
  data from GHC 9.12.4. The step classifies each character once in
  newlang. Each group covers up to 24 consecutive runs. Each block
  covers up to 12 groups. The widths let lookup skip whole blocks
  and groups. The current table has ten blocks. When changing the bootstrap
  Unicode version, review the output of
  `runghc self-host/GenerateClasses.hs > self-host/Classes.surface`.
* With `Tok` ordered as in the seed, checking `walk` used to exhaust
  the case budget. [Instance proof slicing](../experiments/proof-search/README.md)
  lets both orders pass. Putting `End`, `Keyword`, `Symbol` and `Op`
  first still gives a smaller Core tree. The explicit token encoding
  keeps this choice invisible to the caller.

## Numeric patterns

The first scanner carried a Boolean to remember a preceding dash.
[The regression case](../test/cases/ok_numeric_patterns.surface) shows
why direct lookahead used to be difficult.

```haskell
comment n (45:125:_) = n
comment n (10:xs) = comment (n + 1) xs
comment n (_:xs) = comment n xs
comment n [] = n
```

At `478de8a`, the compiler expanded 45 and 125 into successive
zero-headed pairs. Checking the example exceeded six seconds. Replacing
the literals with 1, 2 and 3 exposed a separate termination issue. On a
lone dash the first row learns that the tail is empty. The third row
still recurses on that tail. Forgetting its origin caused a spurious
termination error. Preserving the path and using
[checked literal comparisons](../docs/compiler.md#matching-numeric-literals)
let the example pass in about 0.12 seconds. The scanner now uses
lookahead for both block comments and escape sequences.

The comparison trades a cheap early mismatch for much smaller code
on large literals. To reproduce the following measurements, save this
program as `Single.surface`.

```haskell
match 125 = 1
match _ = 0
step (_,(_,i)) = (0,match (readNat 0 i))
```

```sh
newlang ir Single.surface | wc -l
printf '0\n125\n' | newlang stream Single.surface --backend interpreter --model digits --measure
```

The printed IR shrank from 1,276 lines to 27. The table shows execution
costs in the digits model, including the input decoder.

| Input | Structural time | Comparison time | Structural peak space | Comparison peak space |
| --- | ---: | ---: | ---: | ---: |
| 0 | 57 | 251 | 7 | 15 |
| 125 | 112,904 | 5,316 | 903 | 40 |

The structural test can reject zero immediately. Equality builds the
constant even on a miss. With the literal changed to 1,114,111 the old
checker exhausted a 1,500,000 KiB virtual memory limit. The new checker
used about 19 MiB of resident memory. The compact compilation does not
remove the cost of constructing large numbers on the reference machine.

# The self-hosted compiler

The [module compiler](BuildMain.surface) checks a bundle of modules and
emits a Core step and its standard digits predictor, a native x86-64
step or a [native forecast](../docs/execution.md#forecasting-a-native-step).
[FrontMain.surface](FrontMain.surface)
exposes the verified first-order program for inspection. The older
[single-file bootstrap](#single-file-bootstrap) compiles a smaller language.

## Using the CLI

`newlang compile App.surface` uses the bundled BuildMain for `exe`, `obj`,
`native-cost` and [`native-span`](../docs/execution.md#reading-the-parallel-forecast).
No separate compiler installation is needed. Use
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
proof expressions. See the [pass boundaries](../docs/self-hosting.md#the-module-front-end).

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
meter and occupied cells around the generated entry. A linker wrapper
rejects calls to the binary arithmetic helper when the operands and
result fit inline for addition, monus, multiplication, comparisons and
single-result division with a positive divisor. The tests compare raw
division with Core on trees, wide numbers and zero divisors. They count
hardware divisions for adjacent quotient and remainder bindings, including
both result orders and cases where a source changes. They also run at
the predicted instruction limit and one debit below it.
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
Space includes inherited storage. The reference evaluator can require tens of GiB for these checks.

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

Request 4 compiles the native step. Request 5 compiles the cost forecast
and request 6 compiles the work and span forecast. Rebuild older copies
of BuildMain and use the same compiler and source bundle for all three.
The success header is
`(0,0,10,[2,functionCount])`. Version 2 targets System V x86-64.
Each function has three rows, `(0,0,11,slots:chunks)`,
`(0,0,12,[offset,helper,...])` and `(0,0,13,[mask,...])`.
A chunk packs up to seven bytes in
little-endian order with an extra high byte of 1 to preserve zeros.
Offsets count bytes from the start of
the function to the four-byte displacement following a call opcode.
Helpers 0 through 5 denote `nl_x86_tail`, `nl_x86_cons`,
`nl_x86_prim1`, `nl_x86_call`, `nl_x86_prim2` and `nl_x86_nodes`.
The host still accepts helper 5 from older compilers. Helpers 6 and 7
require version 2 and name `nl_x86_offer` and `nl_x86_join`. Link new
objects with the matching runtime and `-pthread`. The direct
backend erases structural ranks. Function zero is the step. Each
shared function has a higher number than every caller.

For helper 6 the low bit of the flags selects a detached internal
transfer. Bits 1 through 5 hold the argument count, bit 6 marks an
ordered map element and the high bytes starting at bit 8 hold the
number of additional operands. Those operands are the local call's
arguments for a pair or the other heads for the first offer of a map
batch. At a batch checkpoint the runtime roots all staged operands
along with the original record boundary and the usual frame roots.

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
values, natural numbers, strings, lambdas, tree callbacks, Boolean conditionals, single-arm cases,
two-arm list cases, ordered natural number matches, unary and binary functions
with several equations and tail-recursive traversals. The primitives
are `fst`, `snd`, `extendTree`, `trimTree`, `fewerChildren`, `emptyTree`,
`forest`, `PackFix`, `Cons`, `Nil`, `firstOrLeaf`, `tailOrEmpty`, `reverse`, `length`, `nonempty`, `null` and `not`.
The checker supports guarded calls to `head` and `tail` and specializes `flip`.
The list traversals `foldl`, `foldr`, `map`, `concatMap`,
`filter`, `any`, `all`, `takeWhile`, `dropWhile`, `span` and `break`
accept lambdas and named helpers. The bootstrap also supports `append`,
`concat`, `elem`, `elemBy` and `equalBy`.
The supported fixed point is `Fix List`. Programs
using `import Boundary` need the module compiler.
The first [cost generator](#generating-a-digits-report) handles
straight-line steps, conditionals, list cases and list traversals such
as [SumList](../examples/surface/SumList.surface).

The [module front end](../docs/self-hosting.md#the-module-front-end)
handles imports and compiles the compiler itself.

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

## Lexer protocol

[Lexer.surface](Lexer.surface) exposes
`lexSource :: List Nat -> Either Diagnostic (List Token)` for a parser to
call directly. Pass Unicode scalar values for one file and keep the file
name with the caller. [Scanner.surface](Scanner.surface) produces located
tokens including EOF. [Layout.surface](Layout.surface) inserts virtual
braces and semicolons. Positions start at line 1, column 1. Only LF starts
a new line and a tab occupies one column.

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
of alternatives. In nested blocks,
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

## Generating a digits report

[ReportMain.surface](ReportMain.surface) runs the same front end and
lowering as the step adapter. [Predict.surface](Predict.surface) walks
the emitted Core table backwards to select instructions, then translates
each selected row once in forward order. Reusing a report still charges
both calls when two children share a row.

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

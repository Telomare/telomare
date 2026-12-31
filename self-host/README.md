# The self-hosted Telomare compiler

[BuildMain](BuildMain.tel) turns a source bundle into native code or a
diagnostic. [FrontMain](FrontMain.tel) exposes the verified first-order
program for tests. See the [implementation guide](../docs/self-hosting.md).

## Checking an edit

```sh
sh self-host/native.sh --bootstrap      # once per checkout, over ten minutes
sh self-host/check.sh native queries    # selected suites
sh self-host/check.sh native:forecast   # matching native checks
sh self-host/check.sh                   # every suite
```

[check.sh](check.sh) runs suites at once against a native build of the
edited compiler. [native.sh](native.sh) makes that build with an accepted
base compiler, which takes about a minute. The embedded compiler runs in an
interpreter and is roughly 20 times slower. After a
[rebuild](rebuild.sh), replace the base with
`sh self-host/native.sh --accept "$work/stages/three"`. Only accept a
compiler that passed its checks, since every later edit trusts it. Do this
when the compiler sources start using a feature the base lacks.

These checks do not establish the three-stage fixed point. Setting
`TELOMARE_COMPILER` to a trusted native compiler makes the CLI and Haskell
library use it wherever they would interpret the embedded image. Requests
with `--store` ignore it and an explicit `--compiler` takes precedence.

## Continuous integration

The [Bootstrap workflow](../.github/workflows/bootstrap.yml) runs two
independent checks on pull requests and pushes to `master`. To reproduce
them locally, run these commands from the repository root on x86-64 Linux
with GHC, Cabal, jq and a C99 compiler available.

```sh
sh self-host/verify.sh quick
sh self-host/verify.sh full
```

**Bootstrap quick** checks the [allowed dependencies](boundary.jq)
against Cabal's resolved build plan. Only the bootstrap library can use
the seed in a production build. The Haskell reference checker stays
outside the production dependency graph. This job also runs the reference
regressions, proof and linear solver checks, embedded compiler queries
and the CLI content store suite.

**Bootstrap full** runs the [three-stage rebuild](rebuild.sh) and all
[bundle checks](#bundle-checks) against stage three. It deletes its scratch
directory on exit. Use the manual commands below to retain the binaries
for investigation.

To block merges on failures, require both check names in the repository's
branch rules.

## Using the CLI

From the repository root on x86-64 Linux, with Cabal, GHC and a C99
compiler available, run the following commands.

```sh
cabal build exe:telomare test:build-test
export PATH="$(dirname "$(cabal list-bin exe:telomare)"):$PATH"
work=$(mktemp -d)
sh self-host/rebuild.sh "$work/stages"
compiler="$work/stages/three"
telomare check examples/surface/SumList.tel --compiler "$compiler"
telomare build examples/surface/SumList.tel --compiler "$compiler" -o "$work"
```

[rebuild.sh](rebuild.sh) requires a fresh directory and several GiB of
memory. It copies the sources, builds three generations, compares the
linked executables and tests an edited compiler diagnostic in the
scratch copy. It also checks stateful builds and resumed forecasts from
stages two and three. The embedded compiler checks its own
sources as it builds stage one. The Haskell seed trusts those sources
when creating the embedded image.
The next stages use `--compiler-cells 260000000` for the large bundle.
Ordinary requests default to 3,000,000 cells. The compiler's capacity
is independent of the application's `--cells`.

Only run trusted compilers. The host validates row counts, slots, masks
and relocations. It cannot determine whether arbitrary machine code is safe.

## Bundle checks

```sh
tests=$(cabal list-bin test:build-test)
"$tests" --compiler "$compiler" --queries
"$tests" --compiler "$compiler" --native
"$tests" --compiler "$compiler" --cases
"$tests" --compiler "$compiler" --typed "$work/typed"
"$tests" --native-examples "$compiler"
```

The query suite checks metadata, portable code, schema-only libraries and
verification failures across requests. The native suite checks the paired build, arithmetic, recursion, parallel
execution, forecasts, tight limits and retries. The fixture and typed
suites compare diagnostics, output and committed state against the Haskell reference
while the relevant siblings are in scope. Append fixture names without
extensions to `--cases` for a subset. The example suite runs application
streams with a resumed state. See [BuildCheck](BuildCheck.hs) and
[TypedParity](TypedParity.hs). The CLI suite has one program for each
kind of outcome and leaves the language cases to the typed suite.

The native suite consists of independent [named checks](Checks.hs), run on
every core. It prints the time each one took and lists every failure at
the end. Append any part of a name to select checks, as in
`--native "filtered pair"`, or pass `+RTS -N1` to run them in order. A
check builds its own programs so that it can run alone.

Running `cabal test build-test` exercises the queries and native emission
through the portable evaluator directly.

Both runners use [Fixtures](../test/Fixtures.hs) to read `test/cases`.
Start case names with a lowercase letter and imported module names with
an uppercase letter. Give each case either one `-- expect-error: ` substring
or one or more `-- input: ` and `-- output: ` pairs. The runners pair the
directives in order and carry state between steps.

## Bundle protocol

The input is `(request, entryName, [(origin, moduleName, source)])`.
FrontMain accepts request 2 for inspection. BuildMain accepts 3 to check
a module, including a library without a step. Success returns `(0,[])`.
Names and source text are lists of Unicode scalar values. Origin 0
means a sibling and 1 means a shipped module. Include the named entry
among the siblings and Prelude among the shipped modules. A sibling
wins an ordinary import, except in a shipped module, which only sees
the library. If a sibling shares its name with a shipped module, results
and diagnostics identify it as `./Name`. The implicit Prelude comes from
the library.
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

Request 18 reports [native optimizations](../docs/self-hosting.md#executable-optimization).
Row `(0,0,123,[helpers])` precedes one `(instance,before,122,after:rule)`
per direct target of the entry block. A change inside another function
adds `(instance,before,124,caller:after:rule)`. Counts are static and
argument indices start at zero. The rules are `[0]` for no
summary, `[1,c,l,r]` for a tree fold, `[2,seed,stride]` for an
initialized spine count, `[3,index]` for a preserved spine and
`[4,i,j]` for the sum of two spine lengths. Fusion of two calls
adds one `(producer,consumer,125,[loop])` row. For a group of independent
folds or searches, the first two fields identify the first two calls
in order. The payload starts with the loop ID and appends the remaining
function IDs.
For example, `(3,4,125,[8,5,6])` records folds 3, 4, 5 and 6 as loop 8.
Readers that assumed a singleton payload for tag 125 should take its
first element as the loop ID. The combined loop can then consume a
shared producer. A generated loop may itself be the consumer of
another fusion. The same function IDs can appear with different loop
IDs for distinct input positions or caller-specific result expressions.
A map kept separate for
parallel batches adds `(producer,consumer,126,[])`. Fusion into a first
projection adds `(producer,0,127,[loop])`. Selecting fields of a function
result adds `(source,0,128,[routine])` once per generated routine. Two
callers selecting the same fields can share a routine if its input
fields are available from the source's current arguments. The compiler
adapts each call as needed. Temporary call targets use IDs but produce
no rows, so routine IDs can have gaps. A wrapper can
request another routine for its callee. These rows appear in dependency
order. Local decisions do not need a routine of their own.
Row `(routine,0,129,slots)` lists the zero-based argument positions
that now carry selected fields or zero for an unused argument. A slot
appears once even if successive worklist visits narrow it further.
The routine ID and arity stay the same. Readers that handle request 18
must accept these rows and rules before upgrading BuildMain.

Request 4 compiles the native step. Request 5 forecasts cost and cells,
request 6 forecasts work and span, and request 7 forecasts just the
instruction debit. Rebuild older copies of BuildMain and use the same
compiler and source bundle for the step and its forecasts.
The success header is
`(0,0,10,[5,functionCount])`. Version 5 targets System V x86-64.
Each function has three rows, `(0,0,11,slots:chunks)`,
`(0,0,12,[offset,helper,...])` and `(0,0,13,[mask,...])`.
A chunk packs up to seven bytes in
little-endian order with an extra high byte of 1 to preserve zeros.
Offsets count bytes from the start of
the function to the four-byte displacement following a call opcode.
A helper above 16 is a direct call of function `helper - 16`, which must
have a higher number than the caller. The others are entry points of the
[runtime](../runtime/c/newlang_arena.c) whose names start with `nl_x64_`.

| Helper | Entry point | Purpose |
| ---: | --- | --- |
| 0, 1 | `tail`, `cons` | Second projection, construction |
| 2, 4 | `prim1`, `prim2` | Unary and binary primitives |
| 5 | `nodes` | Logical size |
| 7 | `claim` | Join a fork that became a task |
| 8, 9, 10 | `cells`, `state_cells`, `record_reserve` | Forecast storage |
| 12 | `meter` | The debit counter ran out |
| 13 | `exhausted` | The continuation stack is full |

The forecast helpers measure input and state separately and
stage a successor payload bound for [stream forecasts](../docs/execution.md#forecasting-a-native-step).
An embedding can opt in with `nl_session_set_stream_reserve(s, true)`
before starting a matching stream. Committing a directly marshalled
input with `nl_session_step_val` disables counting distinct pairs until
the next successful `nl_session_seed_str`. The carried bound still applies.
Link new objects with the matching runtime and `-pthread`. The direct
backend erases structural ranks. Function zero is the step. Each
shared function has a higher number than every caller.

All functions share one register convention. RBX holds the session, RBP
the function's frame, R12 and R14 the arrays of first and second fields
and R15 the tag of a wide limb. R13 holds the next free cell with the tag
of an ordinary pair. Every other register is volatile. A function finds its
arguments in the first slots of its frame, or a single value in RAX, and
returns its result in RAX. It has no prologue. The entry points take the
site in ESI and operands in RCX, RDX and R8. If one refuses it drops the
whole native stack and returns the status to the host.

Forks need no helper. The code writes a 160-byte record at the address
held at session byte 112 if it is below the limit at 120. The record holds
zero, the fork's level, a word for the target, the frame pointer and up to
16 arguments. The low 26 bits of that word are the function number. Bits 26
through 30 hold the argument count and bit 31 marks a detached internal
transfer. When a debit exhausts the counter at byte 32, the code calls
helper 12, which preserves RAX.

The site is a zero-based index into the function's masks. Bit `i` marks
physical slot `i` as a root during collection. The host writes each mask
low byte first, padded to `ceil(slots/8)` bytes. A function without calls
has an empty mask list. Helpers 12 and 13 have no site. Before any other
helper the code has a `MOV ESI,site`. A direct call pushes a
[record](../proofs/native-recursion.md#records-of-pending-calls) that ends in
`PUSH site`. In both cases the 32-bit immediate comes right before the call
opcode. The host checks it and adds the number of sites in all earlier
functions, so a site alone identifies a function and a mask.

The descriptor of such a function has the number of its first site at
byte 8 and the address of its code at byte 24. Its `dispatch` is
`nl_x64_dispatch`, which takes the usual C arguments and sets up the
registers. Call a step through its descriptor. The `_dispatch` symbol of a
version 5 object denotes the generated code, which C cannot call.

The CLI still accepts replies of versions 1 to 4 from pinned compilers, and
the runtime still links their objects. There the
helpers 0 through 10 are C functions whose names start with `nl_x86_`,
helper 3 calls another function, each function has its own prologue
and the counter at byte 32 rings through a pointer at 128. Version 1
omits row 13 and uses the site number as the length of a rooted prefix.
Code of versions 1 to 3 announces every fork, so the host links helpers 6
and 7 to stubs and the program runs on one worker.
Rebuild older CLIs before pointing `--compiler` at a version 5 compiler.

Request 8 builds the native step and cost forecast from one shared plan.
After status zero the first row is `(0,0,14,[n])`. The next `n` rows
are the step reply including its version header. The remaining rows
are the forecast reply including its header. Both must pass the usual
native validation. An older compiler can reject the request with status 1.

### Portable and inspection requests

All requests use the same source bundle and status envelope. The
original check request 3 still has an empty success body. Request 13
adds shadow warnings as rows with tag 119, source position and name.

| Request | Successful body |
| --- | --- |
| 9 | Verified first-order stream in the [FrontMain format](Output.tel), tags 100–109. |
| 10 | One tag 110 carrying the test name before each closed first-order stream. |
| 11 | Exported schemes (111), data parameters (112), interface and law locations (113), contract locations (114) layer parameters (120) and structures (122). |
| 12 | Input (115), output (116), then each reachable data name (117) followed by its constructors (118) in tag order. The first row carries the step flag in its first field. |
| 14 | A schema followed by separator 121 and a portable program from the same verification. |
| 15 | A schema with native code after separator 121 for C bindings. Libraries without a step return the schema alone. |
| 16 | [Definition graph](../docs/store.md#inspect-definition-identities) with node headers (123), references (124) and data tokens (125). |
| 17 | With zero state, checked test names (110) in declaration order followed by their graph. With a nonempty list of distinct test names as state, request 10 streams for just those tests in declaration order. |

Request 17 returns zero successor state in both cases. The embedded
host fixes the input bundle and varies the state to [share the bundle
check](../docs/self-hosting.md#definition-graph-experiment). A standalone
compiler can take the same selection via `--state`.

In request 16 each header `(n,0,123,label ++ key)` starts a node. The
first `n` scalars carry its entry-module label, empty for dependencies.
A reference carries a key in this reply. Data tokens contain ordered
natural numbers. [GraphReply](GraphReply.hs) checks that keys are unique
and references resolve, then replaces the keys with slots or dependency
IDs for hashing. The order and multiplicity of references are significant
even though the CLI lists each direct dependency once.

[QueryReply](QueryReply.hs) decodes these prefix types. A name inside a
type starts with its scalar count. A scheme includes a flag for each
variable used at constructor kind. Locations for interface text include
the defining module and its origin so a re-export can show inherited laws.
Diagnostics 81–84 report a non-Boolean test, an empty test suite, an
unavailable wire declaration and an unsupported wire type respectively.

## Single-file checks

The following protocols are used by individual compiler tests. They
cover a smaller language than the module front end.

## Lexer protocol

[Lexer.tel](Lexer.tel) exposes
`lexSource :: List Nat -> Either Diagnostic (List Token)` for a parser to
call directly. Pass Unicode scalar values for one file and keep the file
name with the caller. [Scanner.tel](Scanner.tel) produces located
tokens including EOF. [Layout.tel](Layout.tel) inserts virtual
braces and semicolons. Positions start at line 1, column 1. Only LF starts
a new line and a tab occupies one column.

```sh
printf '%s\n' '(1,"step (_, (s, i)) = (i, s)")' '(1,"{-")' |
  cabal run -v0 telomare -- stream self-host/Main.tel
cabal test lexer-test --test-show-details=direct
```

[Main.tel](Main.tel) provides a temporary single-file protocol.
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

[ReadModule.tel](ReadModule.tel) groups the located tokens
into imports, exports, data declarations, wire aliases, interfaces,
implementations, builders, laws and value declarations. It uses
[Domains.tel](Domains.tel) for types and [Parser.tel](Parser.tel)
for expressions, patterns and declaration groups. [Source.tel](Source.tel)
and [Syntax.tel](Syntax.tel) define the trees.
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
  cabal run -v0 telomare -- stream self-host/Parse.tel
cabal test parser-test --test-show-details=direct
```

The [test adapter](Parse.tel) shares the lexer request and record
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
| 15 | A schema with native code after separator 121 for C bindings. Libraries without a step return the schema alone. |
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

[Resolve.tel](Resolve.tel) collects all top-level names before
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
  cabal run -v0 telomare -- stream self-host/ResolveMain.tel
cabal test resolver-test --test-show-details=direct
```

The [adapter](ResolveMain.tel) emits each definition record followed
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

[TypeCheck.tel](TypeCheck.tel) publishes a `CheckedStep` only after
both elaboration and verification succeed. The type, error and operand
constructors live in [FirstOrder.tel](FirstOrder.tel). Internal
clients inspecting them should import `FirstOrder` alongside `TypeCheck`.
The request and reply formats are unchanged.

1. [Elaborate](Elaborate.tel) specializes helpers and callbacks, checks
   argument types, and turns patterns and conditionals into decisions.
   It emits saturated operations and a separate trace of the obligations
   they incurred. An unused binding, an empty traversal or a discarded
   branch still contributes its checks.
2. [Obligations](Obligations.tel) translates the first-order operands
   of tests, partial operations and recursive calls to spine measures.
   It can see through a helper without inspecting the helper's syntax.
3. [ProofCore](ProofCore.tel) verifies the trace. It tracks the
   lower and upper bounds of each input field and keeps inequalities
   local to their branch. Each new assumption replays earlier comparisons
   once. This handles either order of `n > 0` and `length xs >= n`.
   It is a bounded analysis and can miss consequences requiring more
   propagation.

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
a checked tuple field or stays attached to a conditional until type checking finishes.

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
  cabal run -v0 telomare -- stream self-host/TypeMain.tel
cabal test typecheck-test --test-show-details=direct
```

The [adapter](TypeMain.tel) returns one record at the definition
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
The adapter gives checking a limit of twice the parser's tree budget for a single
definition and eight times that budget when helpers can expand the tree. The latter is
a work limit, since repeated calls can grow exponentially. Encoding
the result type allows seven type nodes per unit. Exhaustion returns
status 4 with no partial output.

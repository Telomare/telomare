# Working on the compiler

[BuildMain](BuildMain.tel) turns a source bundle into native code, a schema or
a diagnostic. [FrontMain](FrontMain.tel) stops after the verified first-order
program. How the parts fit together is described in the
[compiler guide](../docs/compiler.md) and in [self-hosting](../docs/self-hosting.md).

## Testing

```sh
sh self-host/native.sh --bootstrap      # once per checkout, takes about eight minutes
sh self-host/check.sh native queries    # selected suites
sh self-host/check.sh native:forecast   # matching checks of one suite
sh self-host/check.sh                   # every suite, before a commit
```

[check.sh](check.sh) builds a native compiler from the edited sources and runs
the suites with it. The list of [suites](../docs/compiler.md#checking-the-compiler)
says what each compares. All of them together take about four minutes on 16
cores and up to 14 GB of memory. Suites that use every core take turns.

[native.sh](native.sh) makes the compiler, with an accepted **base** compiler
in `.telomare/native`. It takes 20 seconds and is skipped if nothing changed.
After a [rebuild](#rebuilding), replace the base with stage three:

```sh
sh self-host/native.sh --accept "$work/stages/three"
```

Only accept a compiler that passed its checks, since every later edit trusts
it. Do this when the sources start to use a feature that the base lacks.

Set `COMPILER` to test an executable that already exists. The test programs
also run without the script:

```sh
tests=$(cabal list-bin test:build-test)
"$tests" --compiler "$compiler" --native "filtered pair"
"$tests" --compiler "$compiler" --cases ok_layer_state
"$tests" --compiler "$compiler" --typed "$(mktemp -d)"
"$tests" --queries        # interprets the embedded compiler
```

| File | Contents |
| --- | --- |
| [test/cases](../test/cases) | Small programs with `-- expect-error: (N)` and the diagnostic number, or pairs of `-- input: ` and `-- output: `. A case name starts with a lowercase letter, the name of an imported module with an uppercase one. State carries over between steps |
| [test/corpus](../test/corpus) | Generated programs, each with a [verdict](../test/compiler/Corpus.hs). A `gap` is a correct program that the verifier rejects. If a change closes one, change it to `accept` |
| [test/compiler](../test/compiler) | The suites. [Checks](../test/compiler/Checks.hs) runs named checks on every core, prints their times and lists all failures at the end |
| [test/oracle](../test/oracle) | The interpreter that says what a program should do |

## Rebuilding

Do this for major milestones, and after changes to the seed. It needs x86-64
Linux, a C99 compiler, about 7 GB of memory and ten minutes.

```sh
cabal build exe:telomare
work=$(mktemp -d)
TELOMARE=$(cabal list-bin exe:telomare) sh self-host/rebuild.sh "$work/stages"
COMPILER="$work/stages/three" sh self-host/check.sh
```

[rebuild.sh](rebuild.sh) requires a fresh directory. It copies the sources,
builds three generations, compares the executables and checks that an edited
diagnostic reaches a running compiler. It also checks stateful builds and
resumed forecasts from stages two and three.

## Continuous integration

The [Bootstrap workflow](../.github/workflows/bootstrap.yml) runs two checks
on pull requests and pushes to `master`. Both also run locally, with `jq`.

* `sh self-host/verify.sh quick` checks the
  [allowed dependencies](boundary.jq) in Cabal's build plan. Only the
  bootstrap library may use the seed in a production build. It then runs the
  queries and the store tests with the embedded compiler, which the other
  check does not cover.
* `sh self-host/verify.sh full` runs the rebuild and then every suite with
  stage three.

To block merges on failures, require both check names in the branch rules.

## Bundle protocol

The input is `(request, entryName, [(origin, moduleName, source)])`.
FrontMain accepts request 2 for inspection. BuildMain accepts 3 to check
a module, including a library without a step. Success returns `(0,[])`.
A list `[request,bytes]` instead of a request number [limits the size](../docs/optimizer.md#limiting-the-size)
of the step. If that is impossible, the reply has tag 85 and the smallest size as text.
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
error, 3 marks unsupported syntax and 4 a bug in the compiler. Statuses 2 to 4
start with record 80 naming the module, followed by the
source position, diagnostic number and details. Tags 44 through 48 mean
that a valid program ran out of a [budget](../docs/compiler.md#work-limits).
Their payload names the definition. Status 4 always has tag 49, whose payload
names the code that found the bug. Tags 90 through 99 cover
termination, match coverage, refinements, contracts and laws.
Tag 91 identifies a callback that keeps growing during recursive
specialization. Its payload names the called function.

Request 18 reports [native optimizations](../docs/optimizer.md).
Row `(0,0,123,[shared])` gives the number of
[shared definitions](../docs/optimizer.md#sharing-expansions) and `(0,0,130,[p])` the setting
that decided which code to share. They precede one `(instance,before,122,after:rule)`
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
adapts each call as needed. A wrapper can
request another routine for its callee. These rows appear in dependency
order. Local decisions do not need a routine of their own.
Row `(routine,0,129,slots)` lists the zero-based argument positions
that now carry selected fields or zero for an unused argument. A slot
appears once.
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
host fixes the input bundle and varies the state to share the bundle
check. A native
compiler takes the same selection via `--state`.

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
validity of the rest of the source. Status 4 has one record with tag 49,
which names the code that found a bug in the compiler.

# Self-hosting

[Compiler](compiler.md) · [Rebuilding and testing](../self-host/README.md) ·
[History](history.md)

The compiler is written in the language it compiles. This page explains how a
checkout gets a working compiler without an earlier binary, and which parts
have to be trusted.

## Three compilers from one source

| Compiler | Made by | Used for |
| --- | --- | --- |
| Embedded | The Haskell seed, during `cabal build` | Making the first native one |
| Native | `telomare bootstrap`, which runs the embedded one on the same sources | Everything else |
| Stage three | The native one, compiling itself twice | Showing that nothing depends on where it started |

**The seed** ([Seed](../self-host/seed/Seed.hs)) reads one program,
[BuildMain](../self-host/BuildMain.tel), and the modules it imports. It
resolves names, drops types and contracts, and specializes what `step`
reaches. A Template Haskell splice in
[BundledCompiler](../self-host/bootstrap/BundledCompiler.hs) puts the
resulting first-order [image](../runtime/hs/Runtime/Image.hs) into the
executable. The seed checks nothing. It is private, and nothing else in a
production build may use it. `self-host/boundary.jq` enforces that.

**The embedded compiler** is that image and an interpreter for it. It gives
the same answers as a native one but takes about 50 times as long. When it
compiles its own sources it also type checks them, proves their obligations
and shows that they terminate.

**The native compiler** is an ordinary Telomare program. `telomare bootstrap`
stores it under a key made of the compiler, the library, the runtime
and the linking procedure. A new version of the CLI therefore looks for a new
one. See [choosing a compiler](execution.md#choosing-a-compiler) for the
search order.

A native reply is machine code from a program the host runs. The host checks
its shape: row counts, slots, root masks and relocations. It cannot tell whether
the code does what it should. Only use a compiler that you or someone you
trust has built.

## What counts as success

[rebuild.sh](../self-host/rebuild.sh) freezes the sources and builds stage one
with the embedded compiler, stage two with stage one and stage three with
stage two. All three have to be identical, byte for byte.

A fixed point alone could still reproduce a bug. The rebuild therefore also
changes a diagnostic in a copy of the sources and checks that it reaches a
running compiler. The [test suites](compiler.md#checking-the-compiler) then run
stage three against expected results and an independent interpreter.

## What the compiler may use

The seed covers the part of the language that BuildMain and its imports use.
Applications can use all of it. A few features need work in the seed before
the compiler can use them:

* implementations with parameters. The library implementations it reaches are
  closed, with a fixed slot for each method;
* generated layers (`structure`).

When the seed gets in the way, reduce the case to a small example first. It
may be a gap in the language, and then a workaround in the compiler would hide
it.

The compiler also has to pass its own verifier. A list of units bounds a
search that has no better measure. [Work](../self-host/Work.tel) has the
helpers.

# Working on Telomare

- Be ambitious. Make breaking changes when they lead to a better design.
  Explain what breaks, who bears the cost, and what migration would involve.
- Look for a simpler model that eliminates special cases. Count complexity
  across the whole system, including what it would take to implement the
  compiler in Telomare itself.
- **Make the important properties structural.** When bugs cluster around
  an analysis, reconsider its semantic domain. Look for a representation
  in which the properties the analysis needs are explicit, irrelevant
  distinctions have disappeared, and previously troublesome cases follow
  from the same general rule. Consider introducing an intermediate
  representation whose sole purpose is to make that particular task simple.
- Use self-hosting to test the language design. When the seed gets in the
  way, reduce the problem to a small example and investigate the cause
  before building a workaround into the self-hosted compiler.
- Select suites explicitly during routine self-hosting work. Run
  `self-host/check.sh native queries` for native lowering and forecast
  changes, and `native:NAME` while iterating on one check. It tests a
  native build of the edited compiler. Avoid running `build-test` without
  `--compiler`, which interprets the compiler and is far slower. Run
  `self-host/check.sh` with no arguments before a commit. Use
  `self-host/rebuild.sh` and the comparisons in `self-host/README.md`
  for major milestones.
- Test ambitious ideas against the simplest change that might deliver the
  same benefit. Look for counterexamples. Record why an idea succeeded or
  why we decided to drop it.
- Treat questions as invitations to investigate. Use your own judgment,
  challenge assumptions, and give a clear recommendation. Work independently
  until you reach the agreed stopping point or a decision that needs input.

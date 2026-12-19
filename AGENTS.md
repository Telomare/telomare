# Working on newlang

- Be ambitious. Make breaking changes when they lead to a better design.
  Explain what breaks, who bears the cost, and what migration would involve.
- Look for a simpler model that eliminates special cases. Count complexity
  across the whole system, including what it would take to implement the
  compiler in newlang itself.
- Use self-hosting to test the language design. When the seed gets in the
  way, reduce the problem to a small example and investigate the cause
  before building a workaround into the self-hosted compiler.
- Test ambitious ideas against the simplest change that might deliver the
  same benefit. Look for counterexamples. Record why an idea succeeded or
  why we decided to drop it.
- Treat questions as invitations to investigate. Use your own judgment,
  challenge assumptions, and give a clear recommendation. Work independently
  until you reach the agreed stopping point or a decision that needs input.

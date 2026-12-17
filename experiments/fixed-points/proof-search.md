# Proof search when a fold inspects the original child

The compiler now checks both worker variants in about 0.12 seconds
each on the machine used for this study. During standalone verification,
[backwards demand analysis](../../proofs/obligations.md#demand-in-recursive-instances)
skips computations used only to produce the answer. Both versions still
inspect the original child at runtime.

The [original-child example](OriginalChild.surface) adds the left
leaf's value to the two recursive answers. The [paired worker](Fixed.surface)
returns each original subtree alongside the answer. Moving the pairing
inside the callback leaves the binary-tree calculation unchanged.

```haskell
para ops alg t =
  alg (fmap ops (\child -> (child, para ops alg child)) (project t))
```

From the repository root with GNU `timeout` and a built compiler, run

```sh
NEWLANG=$(cabal list-bin exe:newlang) sh experiments/fixed-points/reproduce-para.sh
```

The [script](reproduce-para.sh) uses the current primitive `Fix` for
both variants in a temporary copy. The [regression suite](../../test/Main.hs)
also checks the inline callback's result in Core and with obligations enabled.

## Before instance proof slicing

At `df15c06`, both variants passed `types`. The paired worker passed
`check` in about 0.13 seconds here. The inline callback hit the
10-second timeout (exit 124). Set `LIMIT` to change the cutoff.
This is a timeout observation, not a claim of divergence.

In a separate driver, loading, elaboration and measure dependency
checking completed. I stopped the inline version after 25 seconds in
[`Surface.Prove.prove`](../../src/Surface/Prove.hs). In a diagnostic
build with 16 unfolds per verification instead of 2,000, `wake`
reopened suspended recursive calls 16 times while checking the inline
recursive function. The paired worker triggered none there. Both
completed with that diagnostic budget. Removing the inspection of the
original child also let the inline version finish quickly.

Proofs that need the answer still use the original unfolding rules.
If those become expensive, trace the facts added at `bindAtom`, the
arguments passed from `wake` to `shouldUnfold`, and the ancestry in
`cxUnfolded` to determine which retries reveal new information.

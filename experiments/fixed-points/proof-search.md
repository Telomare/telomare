# Open issue: proof search when a fold inspects the original child

The [original-child example](OriginalChild.surface) adds the left
leaf's value to the two recursive answers. The [paired worker](Fixed.surface)
returns each original subtree alongside the answer. Moving the pairing
inside the callback leaves the binary-tree calculation unchanged but
causes a large increase in proof work.

```haskell
para ops alg t =
  alg (fmap ops (\child -> (child, para ops alg child)) (project t))
```

From the repository root with GNU `timeout` and a built compiler, run

```sh
NEWLANG=$(cabal list-bin exe:newlang) sh experiments/fixed-points/reproduce-para.sh
```

The [script](reproduce-para.sh) uses the current primitive `Fix` for
both variants in a temporary copy. The paired version still passes
quickly and the inline callback still hits a three-second cutoff. At
`df15c06`, both variants passed `types`. The paired worker passed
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

Use the paired worker for now. To investigate, trace the facts added
at `bindAtom`, the arguments passed from `wake` to `shouldUnfold`, and
the ancestry in `cxUnfolded`. Determine which retries reveal new
information. A fix should preserve the original-child result, continue
to reject invalid obligations and leave useful concrete unfolding
available. Test the cases that actually need it before changing a
global budget.

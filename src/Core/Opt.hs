-- | Peephole simplification of core terms. Every rewrite preserves the
-- function denoted. Time under the reference model never increases; space
-- can shift slightly, because frames hold different values.
module Core.Opt (simplify) where

import Core.Library (matchPrim)
import Core.Term

simplify :: Term -> Term
simplify = fixpoint (3 :: Int) . canon
  where
    fixpoint 0 t = t
    fixpoint n t = let t' = pass t in if t' == t then t else fixpoint (n - 1) t'

-- Subterms are already canonical. Rebuild compositions with (>>>)
-- or comps so subsequent passes need no further normalization.
pass :: Term -> Term
pass t = comps (goChain (subs (chain t)))
  where
    -- the library's defining terms are left exactly as they are, so that
    -- backends can still recognize them (7.1)
    subs ts = case ts of
      [] -> []
      _ | Just (_, n) <- matchPrim ts -> take n ts ++ subs (drop n ts)
      u : rest -> sub u : subs rest
    sub u = case u of
      Pair a b -> Pair (pass a) (pass b)
      Repeat h -> Repeat (pass h)
      IfZero p f g -> cond (pass p) (pass f) (pass g)
      Iter f -> Iter (pass f)
      _        -> u

goChain :: [Term] -> [Term]
goChain ts = case ts of
  [] -> []
  _ | Just (_, n) <- matchPrim ts -> take n ts ++ goChain (drop n ts)
  -- anything followed by zero is zero (terms are total)
  _ : rest | Zero : _ <- rest -> goChain rest
  Pair a b : rest
    | Nothing <- matchPrim rest
    , Just t' <- absorb a b (comps rest) -> goChain (chain t')
  t : rest -> t : goChain rest

-- | Push a pair into the term consuming it, when that term reaches each
-- component only through projections and no work is duplicated.
absorb :: Term -> Term -> Term -> Maybe Term
absorb a b t = do
  (t', na, nb) <- push t
  if ok a na && ok b nb then Just t' else Nothing
  where
    ok u n = n <= (1 :: Int) || trivial u
    push u = case chain u of
      Fst : rest -> Just (a >>> comps rest, 1, 0)
      Snd : rest -> Just (b >>> comps rest, 0, 1)
      Zero : rest -> Just (comps (Zero : rest), 0, 0)
      Pair f g : rest -> do
        (f', fa, fb) <- push f
        (g', ga, gb) <- push g
        Just (Pair f' g' >>> comps rest, fa + ga, fb + gb)
      _ -> Nothing

-- | Terms that cost nothing worth sharing: projection paths and zero.
trivial :: Term -> Bool
trivial u = all proj (chain u) && length (chain u) <= 2
  where proj x = x == Fst || x == Snd || x == Zero

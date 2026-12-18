-- | Peephole simplification of core terms. Every rewrite preserves the
-- function denoted. Time under the reference model never increases; space
-- can shift slightly, because frames hold different values.
module Core.Opt (simplify) where

import Core.Library (matchPrim)
import Core.Term
import Core.Sharing (foldShared)

-- Three passes as before. Testing for a fixed point by structural
-- equality would expand all shared subterms in the common stable case.
simplify :: Term -> Term
simplify = pass . pass . pass . canonShared

-- Subterms are already canonical. Rebuild compositions with (>>>)
-- or comps so subsequent passes need no further normalization.
pass :: Term -> Term
pass = foldShared $ \rec t -> comps . goChain <$> subs rec (chain t)
  where
    -- the library's defining terms are left exactly as they are, so that
    -- backends can still recognize them (7.1)
    subs rec ts = case ts of
      [] -> pure []
      _ | Just (_, n) <- matchPrim ts -> (take n ts ++) <$> subs rec (drop n ts)
      u : rest -> (:) <$> sub rec u <*> subs rec rest
    sub rec u = case u of
      Pair a b -> Pair <$> rec a <*> rec b
      Repeat h -> Repeat <$> rec h
      IfZero p f g -> cond <$> rec p <*> rec f <*> rec g
      Iter f -> Iter <$> rec f
      _        -> pure u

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

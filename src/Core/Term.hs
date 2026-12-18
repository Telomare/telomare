{-# LANGUAGE PatternSynonyms, ViewPatterns #-}
-- | The core term grammar (spec item 3) and the derived forms of Appendix A.1.
module Core.Term
  ( Term (.., Repeat, IfZero)
  , (>>>), comps, canon, canonShared, chain, termSize
  , one, suc, swap, cond, go, stop, bool
  , natT
  ) where

import Data.Functor.Identity (Identity(..))
import Numeric.Natural (Natural)
import Core.Sharing (foldShared)

-- | Core terms. Every term denotes a total function from values to values.
data Term
  = Id
  | Comp Term Term      -- ^ @f ; g@: f then g
  | Zero
  | Pair Term Term      -- ^ @\<f, g\>@
  | Fst
  | Snd
  | Iter Term           -- ^ @iter(f)@: once per right-spine node
  deriving (Eq, Ord, Show)

infixr 1 >>>

-- | Composition, f then g. Identities are dropped (6.6a: equal cost).
(>>>) :: Term -> Term -> Term
Id >>> g = g
f >>> Id = f
Comp a b >>> g = a >>> (b >>> g)
f >>> g = Comp f g

-- | Canonical form: compositions nested to the right, identities dropped.
-- By 6.6a this changes neither meaning nor cost.
canon :: Term -> Term
canon = runIdentity . normalize (Identity . canon)

-- Whole-term consumers can afford a strict traversal to preserve sharing.
-- Keep ordinary normalization lazy so the interpreter can skip unused arms.
canonShared :: Term -> Term
canonShared = foldShared normalize

normalize :: Applicative m => (Term -> m Term) -> Term -> m Term
normalize go t = case t of
  Comp a b -> (>>>) <$> go a <*> go b
  Pair a b -> Pair <$> go a <*> go b
  Iter h -> Iter <$> go h
  _ -> pure t

-- | Keep derived control forms together even in a reassociated chain.
-- Match three factors at a time before simplification can erase the encoding.
chain :: Term -> [Term]
chain (Comp a (Comp b (Comp c r)))
  | control t = t : chain r
  where t = Comp a (Comp b c)
chain t | control t = [t]
chain (Comp a b) = a : chain b
chain Id         = []
chain t          = [t]

comps :: [Term] -> Term
comps = foldr (>>>) Id

termSize :: Term -> Integer
termSize = foldShared $ \go t -> case t of
  Comp a b -> (\x y -> 1 + x + y) <$> go a <*> go b
  Pair a b -> (\x y -> 1 + x + y) <$> go a <*> go b
  Iter h -> (1 +) <$> go h
  _ -> pure 1

one, suc, swap, bool :: Term
one  = Pair Zero Zero
suc  = Pair Zero Id
swap = Pair Snd Fst
bool = cond Id Zero one

control :: Term -> Bool
control (Repeat _) = True
control (IfZero _ _ _) = True
control _ = False

-- A leading projection may be the entire composition after canonicalization.
afterSnd :: Term -> Maybe Term
afterSnd Snd = Just Id
afterSnd (Comp Snd t) = Just t
afterSnd _ = Nothing

-- These patterns construct and recognize ordinary seven-form trees.
-- Iter Zero preserves its seed only on empty fuel, so the first counter
-- below is one iff the test is zero. Exactly one arm runs.
pattern IfZero :: Term -> Term -> Term -> Term
pattern IfZero p f g <-
  Comp (Pair (Comp (Pair p (Pair Zero Zero)) (Iter Zero)) (Pair (Pair Zero Zero) Id))
       (Comp (Iter (Pair Zero (afterSnd -> Just f))) (Iter g))
  where IfZero p f g =
          Pair (Pair p one >>> Iter Zero) (Pair one Id)
          >>> Iter (stop (Snd >>> f)) >>> Iter g

cond :: Term -> Term -> Term -> Term
cond = IfZero

-- A stopped tagged state is a fixed point. Project out the final payload.
pattern Repeat :: Term -> Term
pattern Repeat h <-
  Comp (Pair Fst (Pair (Pair Zero Zero) Snd))
       (Comp (Iter (IfZero Fst Id (afterSnd -> Just h))) Snd)
  where Repeat h = Pair Fst (Pair one Snd)
                   >>> Iter (cond Fst Id (Snd >>> h)) >>> Snd

-- | Continue a loop with state f / stop it with result f.
go, stop :: Term -> Term
go f   = Pair one f
stop f = Pair Zero f

-- | The constant numeral n, built in unary.
natT :: Natural -> Term
natT 0 = Zero
natT n = Pair Zero (natT (n - 1))

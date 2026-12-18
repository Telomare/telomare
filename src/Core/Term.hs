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
import Core.Syntax
import qualified Core.Dag as D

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
canon t = case t of
  Comp a b -> canon a >>> canon b
  Pair a b -> Pair (canon a) (canon b)
  Iter h -> Iter (canon h)
  _ -> t

-- Whole-term consumers can afford a strict traversal to preserve sharing.
-- Keep ordinary normalization lazy so the interpreter can skip unused arms.
canonShared :: Term -> Term
canonShared = D.toTerm . D.canonical

-- | Keep derived control forms together even in a reassociated chain.
-- Match three factors at a time before simplification can erase the encoding.
chain :: Term -> [Term]
chain = map factorTerm . factors view

factorTerm :: Factor Term -> Term
factorTerm = runIdentity . assemble (Identity . rebuild) (\a b -> Identity (a >>> b))

comps :: [Term] -> Term
comps = foldr (>>>) Id

termSize :: Term -> Integer
termSize = D.treeSize . D.fromTerm

one, suc, swap, bool :: Term
one  = Pair Zero Zero
suc  = Pair Zero Id
swap = Pair Snd Fst
bool = cond Id Zero one

asConditional :: Term -> Maybe (Term,Term,Term)
asConditional (Comp a (Comp b c)) = conditional view a b c
asConditional _ = Nothing

asRepeat :: Term -> Maybe Term
asRepeat (Comp a (Comp b c)) = repeated view a b c
asRepeat _ = Nothing

-- These patterns construct and recognize ordinary seven-form trees.
-- Iter Zero preserves its seed only on empty fuel, so the first counter
-- below is one iff the test is zero. Exactly one arm runs.
pattern IfZero :: Term -> Term -> Term -> Term
pattern IfZero p f g <- (asConditional -> Just (p,f,g))
  where IfZero p f g = factorTerm (Branch p f g)

cond :: Term -> Term -> Term -> Term
cond = IfZero

-- A stopped tagged state is a fixed point. Project out the final payload.
pattern Repeat :: Term -> Term
pattern Repeat h <- (asRepeat -> Just h)
  where Repeat h = factorTerm (Loop h)

-- | Continue a loop with state f / stop it with result f.
go, stop :: Term -> Term
go f   = Pair one f
stop f = Pair Zero f

-- | The constant numeral n, built in unary.
natT :: Natural -> Term
natT 0 = Zero
natT n = Pair Zero (natT (n - 1))

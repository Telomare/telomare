-- | The core term grammar (spec item 3) and the derived forms of Appendix A.1.
module Core.Term
  ( Term (..)
  , (>>>), comps, canon, chain, termSize
  , one, suc, swap, cond, go, stop, bool
  , natT
  ) where

import Numeric.Natural (Natural)

-- | Core terms. Every term denotes a total function from values to values.
data Term
  = Id
  | Comp Term Term      -- ^ @f ; g@: f then g
  | Zero
  | Pair Term Term      -- ^ @\<f, g\>@
  | Fst
  | Snd
  | Iter Term Term      -- ^ @iter(z, h)@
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
canon t = case t of
  Comp a b -> canon a >>> canon b
  Pair a b -> Pair (canon a) (canon b)
  Iter a b -> Iter (canon a) (canon b)
  _        -> t

-- | The chain of a canonical composition.
chain :: Term -> [Term]
chain (Comp a b) = a : chain b
chain Id         = []
chain t          = [t]

comps :: [Term] -> Term
comps = foldr (>>>) Id

termSize :: Term -> Integer
termSize t = case t of
  Comp a b -> 1 + termSize a + termSize b
  Pair a b -> 1 + termSize a + termSize b
  Iter a b -> 1 + termSize a + termSize b
  _        -> 1

one, suc, swap, bool :: Term
one  = Pair Zero Zero
suc  = Pair Zero Id
swap = Pair Snd Fst
bool = cond Id Zero one

-- | @cond(p, f, g)@: f if @p x = 0@, else g.
cond :: Term -> Term -> Term -> Term
cond p f g = Pair p Id >>> Iter f (Pair Zero (Snd >>> g))

-- | Continue a loop with state f / stop it with result f.
go, stop :: Term -> Term
go f   = Pair one f
stop f = Pair Zero f

-- | The constant numeral n, built in unary.
natT :: Natural -> Term
natT 0 = Zero
natT n = Pair Zero (natT (n - 1))

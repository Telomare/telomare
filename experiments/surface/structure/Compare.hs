-- The two first-order folds from surface-binding.md, independent of Tree.
module Compare (Count, counting, ignoreField, childCount,
                Match, matching, fieldBy, enqueue, compareWith) where

import Numeric.Natural (Natural)
import Structure

newtype Count a = Count { getCount :: a -> Natural }

ignoreField :: Count a
ignoreField = Count (const 0)

childCount :: Count Natural
childCount = Count id

counting :: Algebra Count
counting = Algebra
  { unit = ignoreField
  , both = \p q -> Count $ \(x,y) -> getCount p x + getCount q y
  , choice = \p q -> Count (either (getCount p) (getCount q))
  , named = const id
  }

type Work t = Maybe [(t,t)]
newtype Match t a = Match { check :: a -> a -> Work t -> Work t }

fieldBy :: (a -> a -> Bool) -> Match t a
fieldBy eq = Match $ \x y w -> if eq x y then w else Nothing

enqueue :: Match t t
enqueue = Match $ \x y w -> ((x,y) :) <$> w

matching :: Algebra (Match t)
matching = Algebra
  { unit = Match $ \() () w -> w
  , both = \p q -> Match $ \(x,y) (u,v) w -> check p x u (check q y v w)
  , choice = \p q -> Match $ \x y w -> case (x,y) of
      (Left a, Left b) -> check p a b w
      (Right a, Right b) -> check q a b w
      _ -> Nothing
  , named = const id
  }

compareWith :: ((sizes -> Natural) -> t -> Natural) -> Count sizes
            -> (t -> layer) -> Match t layer -> t -> t -> Bool
compareWith foldSizes counts view matches x y = loop visits (Just [(x,y)])
  where
    visits = foldSizes ((1 +) . getCount counts) x
    loop 0 (Just []) = True
    loop 0 _ = False
    loop n w = loop (n-1) (advance w)
    advance (Just ((a,b):rest)) = check matches (view a) (view b) (Just rest)
    advance _ = Nothing

-- Historical solver used only by run-completeness.sh.
module Surface.Linear
  ( Lin, lconst, lvar, ladd, lsub, lscale, lvars, isConst, polynomialZero, unsat, cone ) where

import qualified Data.IntSet as IS
import qualified Data.Map as M
import qualified Data.Set as S

-- | A linear expression: coefficients by variable, and a constant.
data Lin = Lin (M.Map Int Integer) Integer
  deriving (Eq, Ord, Show)

lconst :: Integer -> Lin
lconst = Lin M.empty

lvar :: Int -> Lin
lvar v = Lin (M.singleton v 1) 0

ladd, lsub :: Lin -> Lin -> Lin
ladd (Lin a c) (Lin b d) = Lin (M.filter (/= 0) (M.unionWith (+) a b)) (c + d)
lsub a b = ladd a (lscale (-1) b)

lscale :: Integer -> Lin -> Lin
lscale 0 _ = lconst 0
lscale k (Lin a c) = Lin (M.map (* k) a) (k * c)

isConst :: Lin -> Maybe Integer
isConst (Lin a c) | M.null a = Just c
                  | otherwise = Nothing

lvars :: Lin -> IS.IntSet
lvars (Lin a _) = IS.fromList (M.keys a)

-- | Tighten @l >= 0@ over the integers.
tighten :: Lin -> Lin
tighten l@(Lin a c)
  | M.null a = l
  | otherwise = let g = foldr gcd 0 (M.elems a)
                in Lin (M.map (`div` g) a) (c `div` g)

-- | Is the conjunction of @l >= 0@ unsatisfiable over the naturals?
-- Sound (True is always right) but not complete.
unsat :: [Lin] -> Bool
unsat cs0 = go (S.fromList (map tighten (cs0 ++ [ lvar v | v <- IS.toList vars0 ])))
  where
    vars0 = IS.unions (map lvars cs0)
    go cs
      | any (\l -> maybe False (< 0) (isConst l)) (S.toList cs) = True
      | S.size cs > 400 = False
      | otherwise =
          let live = S.filter (\l -> isConst l == Nothing) cs
              vs = IS.toList (IS.unions (map lvars (S.toList live)))
          in case vs of
               [] -> False
               _ ->
                 let coeff v (Lin a _) = M.findWithDefault 0 v a
                     cost v = let ks = map (coeff v) (S.toList live)
                              in length (filter (> 0) ks) * length (filter (< 0) ks)
                     v = snd (minimum [ (cost x, x) | x <- vs ])
                     pos = [ l | l <- S.toList live, coeff v l > 0 ]
                     neg = [ l | l <- S.toList live, coeff v l < 0 ]
                     rest = [ l | l <- S.toList live, coeff v l == 0 ]
                     new = [ tighten (ladd (lscale (negate (coeff v n)) p) (lscale (coeff v p) n))
                           | p <- pos, n <- neg ]
                 in go (S.fromList (rest ++ new))

-- | The constraints connected to a goal through shared variables.
cone :: [Lin] -> IS.IntSet -> [Lin]
cone cs vs0 = pick vs0 cs []
  where
    pick vs pending acc =
      let (hit, miss) = foldr (\l (h, m) -> if IS.null (IS.intersection (lvars l) vs)
                                              then (h, l : m) else (l : h, m)) ([], []) pending
      in if null hit then acc
         else pick (IS.unions (vs : map lvars hit)) miss (hit ++ acc)

-- This solver predates polynomial identities. Decline that proof shortcut.
polynomialZero :: [((Lin,Lin),Int)] -> Lin -> Bool
polynomialZero _ _ = False

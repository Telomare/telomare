-- | Decision procedure for finite conjunctions of linear inequalities.
module Surface.Linear
  ( Lin, lconst, lvar, ladd, lsub, lscale, lsubst, lvars, isConst, polynomialZero, unsat, cone ) where

import Control.Monad (foldM, guard)
import Control.Monad.State.Strict (StateT, evalStateT, get, put)
import qualified Data.IntSet as IS
import qualified Data.IntMap.Strict as IM
import Data.List (sort)
import qualified Data.Map.Strict as M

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

-- Simultaneous substitution. A partial lookup can reject a row
-- containing local variables that have no corresponding parameter.
lsubst :: Monad m => (Int -> m Lin) -> Lin -> m Lin
lsubst f (Lin terms c) = foldM add (lconst c) (M.toList terms)
  where
    add acc (v,k) = ladd acc . lscale k <$> f v

isConst :: Lin -> Maybe Integer
isConst (Lin a c) | M.null a = Just c
                  | otherwise = Nothing

lvars :: Lin -> IS.IntSet
lvars (Lin a _) = IS.fromList (M.keys a)

-- Product atoms record exact multiplications in this symbolic world.
-- Expand only to certify an identity. A nonzero polynomial, or a
-- budget overrun, tells us nothing about its value at a particular input.
polynomialZero :: [((Lin,Lin),Int)] -> Lin -> Bool
polynomialZero products difference = case evalStateT (expand difference) 256 of
  Nothing -> False
  Just terms -> all (== 0) (M.fromListWith (+) terms)
  where
    definitions = IM.fromList [(v,ab) | (ab,v) <- products]
    spend n = do
      fuel <- get
      guard (n <= fuel)
      put (fuel - n)
    expand :: Lin -> StateT Int Maybe [([Int],Integer)]
    expand (Lin xs c) = do
      spend (1 + M.size xs)
      parts <- mapM replace (M.toList xs)
      pure ([([], c) | c /= 0] ++ concat parts)
    replace (v,k) = case IM.lookup v definitions of
      Nothing -> pure [([v],k)]
      Just (a,b) -> do
        as <- expand a
        bs <- expand b
        spend (length as * length bs)
        pure [(sort (x ++ y), k * i * j) | (x,i) <- as, (y,j) <- bs]

-- | Tighten @l >= 0@ over the integers.
tighten :: Lin -> Lin
tighten l@(Lin a c)
  | M.null a = l
  | otherwise = let g = foldr gcd 0 (M.elems a)
                in Lin (M.map (`div` g) a) (c `div` g)

coeff :: Int -> Lin -> Integer
coeff v (Lin a _) = M.findWithDefault 0 v a

-- Initially all variables range over naturals. After a change of basis
-- variables are unrestricted integers, with the original domain encoded
-- by the transformed inequalities. Never reintroduce nonnegativity.
unsat :: [Lin] -> Bool
unsat cs = not (feasible (cs ++ map lvar vars))
  where vars = IS.toList (IS.unions (map lvars cs))

feasible :: [Lin] -> Bool
feasible rows
  | M.findWithDefault 0 M.empty bounds < 0 = False
  | all (>= 0) (M.elems bounds) = True  -- zero witness
  | any ((< 0) . fst) opposite = False
  | eq : _ <- [l | (0,l) <- opposite] = eliminateEquation eq live
  | otherwise = project live
  where
    -- Among parallel bounds keep the strongest. Opposite bounds with
    -- zero width give an equation whose coefficients are coprime.
    bounds = M.fromListWith min [(a,c) | Lin a c <- map tighten rows]
    live = [Lin a c | (a,c) <- M.toList bounds, not (M.null a)]
    opposite = [(c+d,l) | l@(Lin a c) <- live, Just d <- [M.lookup (M.map negate a) bounds]]

-- A primitive equation admits a unit pivot after Euclidean reduction.
-- Replace x by x - q(other variables), a bijection on integer tuples.
-- The selected coefficient stays positive and each other coefficient
-- becomes its remainder. At least one is smaller and nonzero if k > 1.
eliminateEquation :: Lin -> [Lin] -> Bool
eliminateEquation eq@(Lin a _) rows
  | k == 1 = feasible (map (subtractPivot positive) rows)
  | otherwise = eliminateEquation (subtractPivot q positive) (map (subtractPivot q) rows)
  where
    (k,v) = minimum [(abs n,i) | (i,n) <- M.toList a]
    positive@(Lin terms c) = lscale (signum (coeff v eq)) eq
    q = Lin (M.filter (/= 0) (M.map (`div` k) (M.delete v terms))) (c `div` k)
    subtractPivot t row = lsub row (lscale (coeff v row) t)

-- Project one variable. With integral endpoints on either side the
-- ordinary Fourier-Motzkin projection is exact. Otherwise use the
-- ordinary projection to refute, a tightened one to establish a witness,
-- and the boundary equations below to decide the remaining cases.
project :: [Lin] -> Bool
project rows
  | exact = feasible (shadow False)
  | not (feasible (shadow False)) = False
  | feasible (shadow True) = True
  | Just (hi,v) <- smallRange =
      any (\n -> eliminateEquation (lsub (lvar v) (lconst n)) rows) [0..hi]
  | otherwise = any boundary side
  where
    split v = ([(c,l) | l <- rows, let c = coeff v l, c > 0],
               [(-c,l) | l <- rows, let c = coeff v l, c < 0])
    unit = all ((== 1) . fst)
    cost v = let (ps,ns) = split v
             in (not (unit ps || unit ns), length ps * length ns, v)
    (inexact,_,x) = minimum (map cost (IS.toList (IS.unions (map lvars rows))))
    exact = not inexact
    (pos,neg) = split x
    rest = filter ((== 0) . coeff x) rows
    shadow strong = rest ++
      [ lsub (ladd (lscale b p) (lscale a n))
             (lconst (if strong then (a-1)*(b-1) else 0))
      | (a,p) <- pos, (b,n) <- neg ]
    -- At the least feasible x some lower bound has slack < its
    -- coefficient. The greatest feasible x gives the dual upper case.
    -- Opposite rows also cap the slack by the width of their strip.
    -- A narrow interval with large coefficients should stay cheap.
    bounds = M.fromList [(a,c) | Lin a c <- rows]
    cap (k,l@(Lin a c)) = case M.lookup (M.map negate a) bounds of
      Just d -> (min k (c+d+1),l)
      Nothing -> (k,l)
    lower = map cap pos
    upper = map cap neg
    side = if sum (map fst lower) <= sum (map fst upper) then lower else upper
    -- Signed coordinates after elimination may no longer be naturals.
    -- Use a small interval only when explicit bounds justify it.
    nonnegative v = maybe False (<= 0) (M.lookup (M.singleton v 1) bounds)
    ranges = [(c `div` negate k,v) | Lin a c <- rows, c >= 0
             , all (< 0) (M.elems a), all nonnegative (M.keys a)
             , (v,k) <- M.toList a]
    smallRange = case ranges of
      [] -> Nothing
      _ -> let best@(hi,_) = minimum ranges
           in if hi+1 < sum (map fst side) then Just best else Nothing
    boundary (k,l) = any (\r -> eliminateEquation (lsub l (lconst r)) rows) [0..k-1]

-- | The constraints connected to a goal through shared variables.
cone :: [Lin] -> IS.IntSet -> [Lin]
cone cs vs0 = pick vs0 cs []
  where
    pick vs pending acc =
      let (hit, miss) = foldr (\l (h, m) -> if IS.null (IS.intersection (lvars l) vs)
                                              then (h, l : m) else (l : h, m)) ([], []) pending
      in if null hit then acc
         else pick (IS.unions (vs : map lvars hit)) miss (hit ++ acc)

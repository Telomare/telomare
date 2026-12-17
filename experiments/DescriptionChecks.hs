-- Check the local simulation relation on explicitly shared runtime heaps.
module Main (main) where

import Control.Monad (forM_, unless)
import Control.Monad.State.Strict (runState)
import qualified Data.IntMap.Strict as Map
import Numeric.Natural (Natural)
import qualified Core.Cost as M
import Core.Cost (CV(..))
import qualified Core.CostProgram as B
import Core.Eval (preparePredictor, run)
import Core.Library
import qualified Core.Report as R
import Core.Term
import Core.Value

-- Ids below the cut are inherited. Values are topologically numbered.
type Cells = Map.IntMap Natural

cells :: Int -> CV -> Cells
cells _ CZ = Map.empty
cells cut (CN i n) = cell cut i (digits n)
cells cut (CP i a b) = Map.unions [cell cut i 1,cells cut a,cells cut b]

cell :: Int -> Int -> Natural -> Cells
cell cut i n | i < cut = Map.empty
             | otherwise = Map.singleton i n

profile :: Int -> CV -> (Natural,Natural,Natural,Natural)
profile cut v = (sum (cells cut v),maximum (0 : map sum heads),
                 sum (Map.unions heads),sum (back v))
  where
    heads = [cells cut a | a <- elements v]
    elements (CP _ a b) = a : elements b
    elements _ = []
    back (CP i _ b) = Map.union (cell cut i 1) (back b)
    back u = cells cut u

width :: Val -> Natural
width (N n) = n
width x@(P a b) = maximum [spineLen x,width a,width b]

-- For a compressed pair the stored tail is logical. Use an inherited
-- witness, which costs zero fresh storage. Actual snd must reprice it.
children :: CV -> (CV,CV)
children (CP _ a b) = (a,b)
children (CN _ n) | n > 1 = (CZ,CN (-1) (n-1))
children _ = (CZ,CZ)

infixr 5 .:
(.:) :: Val -> Val -> Val
(.:) = pairV

description :: Int -> Int -> CV -> Val
description cut depth v =
  x .: (N m .: N d .: N (2^d)) .: ((N f .: N h) .: N u .: N b) .: kids
  where
    x = M.unload v
    m = width x
    d = digits m
    (f,h,u,b) = profile cut v
    (l,r) = children v
    kids | depth <= 0 || isZero x = zeroV
         | otherwise = description cut (depth-1) l .: description cut (depth-1) r

number :: Val -> Natural
number (N n) = n
number _ = error "expected a numeral"

valid :: Int -> CV -> Val -> Bool
valid cut v desc =
  not (isZero desc) && fstV desc == x && width x <= m && m < big && big == 2^d &&
  and (zipWith (<=) [f,h,u,b] limits) &&
  (isZero kids || (not (isZero x) && valid cut l (fstV kids) && valid cut r (sndV kids)))
  where
    x = M.unload v
    w = fstV (sndV desc)
    m = number (fstV w)
    d = number (fstV (sndV w))
    big = number (sndV (sndV w))
    meta = fstV (sndV (sndV desc))
    (f,h,u,b) = profile cut v
    limits = map number [fstV (fstV meta),sndV (fstV meta),fstV (sndV meta),sndV (sndV meta)]
    kids = sndV (sndV (sndV desc))
    (l,r) = children v

-- Distinct occurrences, equal-but-distinct cells, shared heads and tails
-- and a head that reaches back into the spine of its enclosing list.
graphs :: [CV]
graphs = CZ : [CN 0 n | n <- [1,2,3,4,7,8,9,15,16,17]] ++
  concatMap build [1,2,4,8]
  where
    build n =
      let a = CN 0 n
          b = CN 1 n
          p = CP 2 a b
          q = CP 3 p p
          zs = CP 5 CZ (CP 4 CZ q)
          xs = CP 7 p (CP 6 p CZ)
          state = CP 8 xs p
      in [CP 2 a a,p,q,zs,xs,state,CP 10 (CN 9 3) state,CP 10 (CN 9 2) zs,
          CP 9 (CN 1 3) (CP 8 (CN 0 n) (CN 0 n)),CP 9 (CN 1 1) (CN 0 n)]

terms :: [Term]
terms = atoms ++ [op a b | op <- [Pair,Comp],a <- atoms,b <- atoms] ++
  [Repeat body | body <- atoms ++ map go atoms ++ map stop atoms ++
    [go (Pair tailOfSource move),Pair Fst (Pair tailOfSource move),
     go (Pair (Pair Fst one >>> monusT) move),
     go (Pair tailOfSource (Pair (Pair headOfSource Zero >>> addT) Snd)),
     go (Pair tailOfSource (cond (Pair headOfSource one >>> ltT) Snd move)),
     go (Pair Fst (Pair Fst Snd)),go (Pair tailOfSource (Pair (Pair headOfSource one >>> mulT) Snd)),
     go (Pair (Pair one Fst >>> Repeat (go Snd)) move)]] ++
  [primTerm op >>> k | op <- allPrims, k <- [Id,Fst,Snd,Pair Id Snd]] ++
  [Pair Zero Id >>> Snd >>> Snd,Pair (Pair Id Id) (Pair Snd Id),Repeat (go (Repeat (stop Id)))]
  where
    atoms = [Id,Zero,Fst,Snd,Pair Id Id,Pair Zero Id,Pair Snd Fst]
    tailOfSource = Fst >>> Snd
    headOfSource = Fst >>> Fst
    move = Pair headOfSource Snd

main :: IO ()
main = do
  let samples = [(cut,v,depth,description cut depth v)
                | v <- graphs, cut <- [0,1,3,8,11], depth <- [0,1,4]]
  forM_ [M.Reference,M.Digits] $ \mode -> do
    forM_ terms $ \t -> do
      let code = compile (mode == M.Digits) t
          translated = B.translate mode t
          simulate = run (compile True translated)
          -- Compare the entire internal result before schema projection.
          prepared = preparePredictor (R.Predictor mode R.Standard translated)
      forM_ samples $ \(cut,v,depth,desc) -> do
        let start = M.St 11 0 0 True cut 0
            (y,st) = runState (M.observe [v] >> M.exec code [] v) start
            -- An outer frame keeps x live, as during the first child of Pair.
            (_,retained) = runState (M.observe [v] >> M.exec code [v] v) start
            retainedBound = sum (cells cut v) + min peak alloc
            out = simulate desc
            result = fstV out
            time = number (fstV (sndV out))
            peak = number (fstV (sndV (sndV out)))
            alloc = number (sndV (sndV (sndV out)))
        unless (prepared desc == out)
          (fail (show (mode,t,cut,depth,desc,out,prepared desc)))
        unless (valid cut v desc && valid cut y result &&
                time >= M.stTime st && peak >= M.stPeak st && alloc >= M.stAllocated st &&
                retainedBound >= M.stPeak retained)
          (fail (show (mode,t,cut,depth,desc,out,M.unload y,profile cut y,
                       M.stTime st,M.stPeak st,M.stAllocated st,retainedBound,M.stPeak retained)))
    putStrLn (show mode ++ " local simulations passed: " ++ show (length terms * length samples))

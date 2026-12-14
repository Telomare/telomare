-- Bounds for the flat tape, computed over the structured graph before
-- physical renaming. All cost calculations use unbounded integers.
module StaticGC (Estimate(..),estimate,withoutShapes,fromCharges) where

import Core.Library
import qualified GraphIR as G
import qualified RootMaps as R
import qualified Data.IntMap.Strict as M
import qualified Data.IntSet as S
import Numeric.Natural

data Estimate = Estimate { attempts :: !Natural, survivors :: !Natural,
                           rate256 :: !Natural, burst256 :: !Natural } deriving Show

-- Entry-to-exit surplus and maximum prefix surplus at a proposed rate.
-- A loop with a positive cycle makes the proposed rate infeasible.
data Path = Path !Integer !Integer | Unbounded

instance Semigroup Path where
  Path a b <> Path c d = Path (a+c) (max b (a+d))
  _ <> _ = Unbounded

instance Monoid Path where
  mempty = Path 0 0

eitherPath :: Path -> Path -> Path
eitherPath (Path a b) (Path c d) = Path (max a c) (max b d)
eitherPath _ _ = Unbounded

star :: Path -> Path
star (Path a b) | a <= 0 = Path 0 b
star _ = Unbounded

-- Projections of a constructed pair are exact even when the arena
-- encodes it as a numeral. Keep branch results and loop parameters
-- unknown. Graph identifiers are globally unique across nested blocks.
data Shape = Unknown | Number | Small !Natural | Fields Shape Shape

numeric :: Shape -> Bool
numeric Number = True
numeric (Small _) = True
numeric _ = False

firstOf, secondOf :: Shape -> Shape
firstOf (Fields x _) = x
firstOf x | numeric x = Small 0
firstOf _ = Unknown
secondOf (Fields _ y) = y
secondOf (Small n) = Small (n-min 1 n)
secondOf Number = Number
secondOf _ = Unknown

shapes :: M.IntMap Shape -> G.Block a -> M.IntMap Shape
shapes initial (G.Block ops _) = foldl' step initial ops
  where
    step env (dst,instr) = case instr of
      G.Choose _ a b -> shapes (shapes env a) b
      G.Loop _ _ _ body -> shapes env body
      G.Simple op ->
        let at i = M.findWithDefault Unknown i env
            result = case op of
              G.Const -> Small 0
              G.LeftOf i -> firstOf (at i)
              G.RightOf i -> secondOf (at i)
              G.Cons i j -> case (at i,at j) of
                (Small 0,Small y) -> Small (1+y)
                (Small 0,Number) -> Number
                (x,y) -> Fields x y
              G.Apply p i -> case p of
                PMul -> Number
                PLt -> Number
                PEq -> Number
                PDivmod -> Unknown
                _ | numeric (firstOf (at i)) -> Number
                  | otherwise -> Unknown
        in M.insert dst result env

-- W counts 64-bit arena words per bank. Products can use two banks.
cost :: M.IntMap Shape -> Natural -> Natural -> G.Op -> Natural
cost facts c w op = case op of
  G.Const -> 0
  G.LeftOf _ -> 0
  G.RightOf _ -> w
  G.Cons _ _ -> w
  G.Apply p i -> case p of
    PAdd | numeric (firstOf x) -> w
         | Small k <- secondOf x -> max w (min c k)
         | otherwise -> max c w
      where x = M.findWithDefault Unknown i facts
    PMonus -> w
    PMul -> 2*w
    PLt -> 0
    PEq -> 0
    PDivmod -> 2*w+1

path :: (Int -> G.Op -> Natural) -> Natural -> Integer -> G.Block a -> Path
path charge w rate (G.Block ops _) = foldMap step ops
  where
    tick :: Natural -> Path
    tick n = let v = 256*toInteger n-rate in Path v (max 0 v)
    child :: G.Block b -> Path
    child = path charge w rate
    step (i,G.Simple op) = tick (charge i op)
    step (_,G.Choose _ a b) = tick 0 <> eitherPath (child a) (child b) <> tick 0
    step (_,G.Loop _ _ _ body) = tick 0 <> star (child body <> tick w)

-- Upper bounds on *new* cells reachable from each SSA value. Initial
-- occupancy is added once outside. A failed induction forces the global
-- live estimate to capacity, so speculative body facts cannot escape.
reach :: M.IntMap Shape -> Natural -> Natural -> M.IntMap Natural -> Natural -> R.CodeBlock a
      -> (M.IntMap Natural,Natural)
reach facts c w initial fuel (R.CodeBlock ops _) = foldl' step (initial,0) ops
  where
    step (env,peak) (dst,instr) =
      let at = (env M.!)
          roots rs = fuel + S.foldl' (\n i -> n+at i) 0 rs
          arm b@(R.CodeBlock _ out) =
            let (e,p) = reach facts c w env fuel b in (e M.! out,p)
          (size,local) = case instr of
            R.Do op rs ->
              let n = cost facts c w op
                  result = case op of
                    G.LeftOf i -> at i
                    G.RightOf i -> max w (at i)
                    G.Cons i j -> max w (1+at i+at j)
                    G.Apply PMul _ -> 2*w
                    G.Apply PLt _ -> 0
                    G.Apply PEq _ -> 0
                    G.Apply _ i -> at i+n
                    G.Const -> 0
              in (result,if n == 0 then 0 else roots rs+n)
            R.If _ a b ->
              let (x,p) = arm a
                  (y,q) = arm b
              in (max x y,max p q)
            R.Repeat n s arg rs body@(R.CodeBlock _ (_,z)) ->
              let inv = max (2*w) (at s)
                  driver = max w (at n)
                  (e,p) = reach facts c w (M.insert arg inv env) (fuel+driver) body
                  next = e M.! z
              in if next > inv then (c,c)
                 else (inv,max p (roots rs+driver+next+w))
      in (M.insert dst (min c size) env,min c (max peak local))

estimate,withoutShapes :: Natural -> Natural -> Natural -> Natural -> G.Graph -> Estimate
estimate = analyze True
withoutShapes = analyze False

analyze :: Bool -> Natural -> Natural -> Natural -> Natural -> G.Graph -> Estimate
analyze refine c w occupied limit graph
  | w == 0 || not (G.valid graph) = error "invalid static analysis input"
  | otherwise = fromCharges c w occupied limit graph (const (cost facts c w)) fresh
  where
    facts = if refine then shapes M.empty graph else M.empty
    (_,fresh) = reach facts c w (M.singleton 0 0) 0 (R.programWith (const True) graph)

fromCharges :: Natural -> Natural -> Natural -> Natural -> G.Graph -> (Int -> G.Op -> Natural) -> Natural -> Estimate
fromCharges c w occupied limit graph charge fresh = Estimate a (minimum [c,occupied+fresh,occupied+a]) r b
  where
    search lo hi
      | lo == hi = lo
      | otherwise = case path charge w mid graph of
          Unbounded -> search (mid+1) hi
          _ -> search lo mid
      where mid = (lo+hi) `div` 2
    rate = search 0 (256*toInteger (max c (2*w+1)))
    r = fromInteger rate
    b = case path charge w rate graph of
      Path _ peak -> fromInteger peak
      Unbounded -> error "invalid rate"
    a = min (limit * max c (2*w+1)) ((limit*r+b) `div` 256)

-- Field-sensitive bounds for the structured graph. Values describe
-- semantic projections and separately bound fresh physical reach.
module FieldGC (fields) where

import Core.Library
import Core.Value (Val(..))
import qualified Data.IntMap.Strict as M
import qualified Data.IntSet as S
import qualified GraphIR as G
import qualified RootMaps as R
import Numeric.Natural
import StaticGC

data Value = V !Natural !Form deriving Eq
data Form = Any | Borrowed (Maybe Natural) | NumVal !(Maybe Natural) | PairVal Value Value deriving Eq

size :: Value -> Natural
size (V n _) = n

number :: Value -> Bool
number (V _ (NumVal _)) = True
number _ = False

literal :: Value -> Maybe Natural
literal (V _ (NumVal k)) = k
literal _ = Nothing

known :: Natural -> Value
known k = V 0 (NumVal (Just k))

-- Every head along the right spine reaches only entry cells. New spine
-- cells and numeric tails remain charged to the whole value.
oldHeads :: Value -> Bool
oldHeads (V 0 _) = True
oldHeads (V _ (NumVal _)) = True
oldHeads (V _ (Borrowed _)) = True
oldHeads (V _ (PairVal x y)) = size x == 0 && oldHeads y
oldHeads _ = False

-- Bound the detail retained across joins, including for shared DAGs.
join :: Int -> Value -> Value -> Value
join d (V n x) (V m y) = V (max n m) $ case (x,y) of
  (Borrowed a,Borrowed b) -> Borrowed (max <$> a <*> b)
  (NumVal a,NumVal b) -> NumVal (if a == b then a else Nothing)
  (PairVal a b,PairVal u v) | d > 0 -> PairVal (merge a u) (merge b v)
  _ | oldHeads (V n x) && oldHeads (V m y) -> Borrowed Nothing
    | otherwise -> Any
  where merge = join (d-1)

input :: Int -> Val -> Value
input _ (N k) = known k
input d (P a b) | d > 0 = V 0 (PairVal (input (d-1) a) (input (d-1) b))
input _ x = V 0 (Borrowed (short 128 x))
  where
    short k (N n) | n <= k = Just n
    short k (P _ y) | k > 0 = (1+) <$> short (k-1) y
    short _ _ = Nothing

-- Length is only used as a trip ceiling, never as a literal operand.
trips :: Value -> Maybe Natural
trips (V _ (Borrowed k)) = k
trips (V _ (PairVal _ y)) = (1+) <$> trips y
trips x = literal x

data Summary = Summary !Natural !(Maybe Natural) !(M.IntMap Natural)
instance Semigroup Summary where
  Summary p n a <> Summary q m b =
    Summary (max p q) ((+) <$> n <*> m) (M.unionWith max a b)
instance Monoid Summary where
  mempty = Summary 0 (Just 0) M.empty

choice :: Summary -> Summary -> Summary
choice (Summary p n a) (Summary q m b) =
  Summary (max p q) (max <$> n <*> m) (M.unionWith max a b)

-- A finite total is an independent ceiling on all instruction prefixes.
-- Unknown iteration counts still use the static path analysis.
fields :: Maybe Val -> Natural -> Natural -> Natural -> Natural -> G.Graph -> Estimate
fields value c w u limit graph
  | w == 0 || not (G.valid graph) = error "invalid analysis input"
  | otherwise = est { attempts = a, survivors = min (u+a) (survivors est) }
  where
    initial = maybe (V 0 (Borrowed Nothing)) (input 6) value
    (_,Summary peak bound sites) = walk 2 (M.singleton 0 initial) 0 (R.programWith (const True) graph)
    est = fromCharges c w u limit graph (\i _ -> M.findWithDefault (max c (2*w+1)) i sites) peak
    a = maybe (attempts est) (min (attempts est)) bound
    top = V c Any
    numeric = V (2*w) (NumVal Nothing)
    -- Input descendants cost no fresh cells. A decremented numeric
    -- tail may be fresh, but every head of that numeral is zero.
    left (V _ (Borrowed _)) = V 0 (Borrowed Nothing)
    left (V _ (PairVal x _)) = x
    left x | number x = known 0
           | otherwise = V (size x) Any
    right (V _ (PairVal _ (V n y))) = V (max w n) y
    right (V _ (NumVal k)) = V w (NumVal ((\i -> i-min i 1) <$> k))
    right (V n (Borrowed k)) = V (max n w) (Borrowed ((\i -> i-min i 1) <$> k))
    right (V n Any) = V (max n w) Any
    pair x y = case (literal x,literal y) of
      (Just 0,Just k) -> V w (NumVal (Just (1+k)))
      (Just 0,_) | number y -> V w (NumVal Nothing)
      _ -> V (min c (max w (1+size x+size y))) (PairVal x y)

    simple at op = case op of
      G.Const -> (0,known 0)
      G.LeftOf i -> (0,left (at i))
      G.RightOf i -> (w,right (at i))
      G.Cons i j -> (w,pair (at i) (at j))
      G.Apply p i ->
        let x = at i
            l = left x
            add | number l = w
                | Just k <- literal (right x) = max w (min c k)
                | otherwise = max w c
            inherit n = (n,if number l then numeric
                            else V (min c (size x+n)) Any)
        in case p of
          PAdd -> if literal (right x) == Just 0 then (0,l) else inherit add
          PMonus -> inherit w
          PMul -> (2*w,numeric)
          PLt -> (0,V 0 (NumVal Nothing))
          PEq -> (0,V 0 (NumVal Nothing))
          PDivmod -> (2*w+1,V (min c (size x+2*w+1)) Any)

    walk :: Int -> M.IntMap Value -> Natural -> R.CodeBlock a -> (M.IntMap Value,Summary)
    walk depth env fuel (R.CodeBlock ops _) = foldl' step (env,mempty) ops
      where
        step (e,prev) (dst,instr) =
          let at = (e M.!)
              roots = S.foldl' (\n i -> n+size (at i)) fuel
              arm b@(R.CodeBlock _ out) =
                let (env',s) = walk depth e fuel b in (env' M.! out,s)
              (result,summary) = case instr of
                R.Do op rs ->
                  let (n,v) = simple at op
                  in (v,Summary (if n == 0 then 0 else roots rs+n) (Just n) (M.singleton dst n))
                R.If _ a b ->
                  let (x,p) = arm a
                      (y,q) = arm b
                  in (join 6 x y,choice p q)
                R.Repeat n s arg rs body@(R.CodeBlock _ (flag,z)) ->
                  let driver = max w (size (at n))
                      start = at s
                      run level x =
                        let (m,p) = walk level (M.insert arg x e) (fuel+driver) body
                            next = m M.! z
                        in (next,p <> Summary (roots rs+driver+size next+w) (Just w) M.empty)
                      -- Include zero trips and every early exit. The next
                      -- iteration only receives the continuing state.
                      continuation x y = case splitTail body of
                        Nothing -> y
                        Just (l,r) ->
                          let branch b =
                                let (m,_) = walk 0 (M.insert arg x e) (fuel+driver) b
                                in (literal (m M.! flag),m M.! z)
                          in case (branch l,branch r) of
                            ((Just 0,_),(_,next)) -> next
                            ((_,next),(Just 0,_)) -> next
                            _ -> y
                      bounded 0 _ out acc = (out,acc)
                      bounded k x out acc =
                        let (y,p) = run 0 x
                        in bounded (k-1) (continuation x y) (join 6 out y) (acc <> p)
                      -- Only the final post-fixed pass supplies site charges.
                      induct :: Int -> Value -> (Value,Summary)
                      induct tries guess =
                        let inv = if tries == 0 then top else guess
                            (y,Summary p _ costs) = run (depth-1) inv
                            more = join 6 inv y
                        in if tries == 0 || more == inv
                           then (inv,Summary p Nothing costs)
                           else induct (tries-1) more
                  in case trips (at n) of
                    Just k | k <= 128 && depth > 0 && flat body -> bounded k start start mempty
                    _ -> induct (if depth > 0 then 6 else 0) (join 6 start start)
          in (M.insert dst result e,prev <> summary)

flat :: R.CodeBlock a -> Bool
flat (R.CodeBlock ops _) = all (check . snd) ops
  where
    check (R.Do _ _) = True
    check (R.If _ a b) = flat a && flat b
    check R.Repeat{} = False

-- The lowered surface loop often ends by projecting (flag,state)
-- from a choice. Reanalyze each possible arm with the same root maps
-- to keep a terminal result out of the next iteration's state.
splitTail :: R.CodeBlock (Int,Int) -> Maybe (R.CodeBlock (Int,Int),R.CodeBlock (Int,Int))
splitTail (R.CodeBlock ops out) = case reverse ops of
  z@(_,R.Do (G.RightOf i) _):f@(_,R.Do (G.LeftOf j) _):(d,R.If t a b):rest
    | i == d && j == d && (fst f,fst z) == out ->
        let select arm = R.CodeBlock (reverse rest ++ [(d,R.If t arm arm),f,z]) out
        in Just (select a,select b)
  _ -> Nothing

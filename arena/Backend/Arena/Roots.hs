-- A nonmoving tracing heap for ordinary pair cells. Numerals are immediate.
module Backend.Arena.Roots (Policy(..),program,executeGC,Stats(..),mapStats,programWith,CodeBlock(..),Action(..)) where

import Control.Monad (foldM)
import Control.Monad.State.Strict
import qualified Data.IntMap.Strict as I
import qualified Data.IntSet as S
import qualified Data.Set as Set
import Core.Library
import Core.Value
import Backend.Arena.Graph
import Numeric.Natural

type Slot = Int
type Roots = S.IntSet
data CodeBlock a = CodeBlock [(Slot,Action)] a
data Action = Do !Op !Roots | If !Slot !(CodeBlock Slot) !(CodeBlock Slot)
            | Repeat !Slot !Slot !Slot Roots !(CodeBlock (Slot,Slot))
type Program = CodeBlock Slot
data Policy = Full | Precise | Poison deriving Eq

-- Walk physical locations backwards after layout. Each builder accepts
-- the slots reserved by enclosing continuations. The free set excludes
-- those reservations so that an outer loop can compute its captures once.
maps :: (Op -> Bool) -> (a -> [Slot]) -> Block a -> (Roots,Roots -> CodeBlock a)
maps safe outputs (Block ops out) = foldr plan (S.fromList (outputs out),const (CodeBlock [] out)) ops
  where
    plan (dst,i) (after,rest) = (before,build)
      where
        through = S.delete dst after
        (needed,emit) = case i of
          Simple op -> (S.fromList (uses op),\outer -> Do op (if safe op then S.union outer before else S.empty))
          Choose c l h ->
            let (a,yes) = maps safe (:[]) l
                (b,no) = maps safe (:[]) h
            in (S.insert c (S.union a b),\outer ->
                  let keep = S.union through outer in If c (yes keep) (no keep))
          Loop n s arg body ->
            let (inputs,inside) = maps safe (\(k,z) -> [k,z]) body
                pinned = S.delete arg inputs
            in (S.insert n (S.insert s pinned),\outer ->
                 let keep = S.unions [pinned,through,outer] in Repeat n s arg keep (inside keep))
        before = S.union through needed
        build outer =
          let CodeBlock more result = rest outer
          in CodeBlock ((dst,emit outer):more) result

program :: Graph -> Program
program = programWith site

programWith :: (Op -> Bool) -> Graph -> Program
programWith safe g = snd (maps safe (:[]) g) S.empty

-- Only these instructions can allocate ordinary pairs.
site :: Op -> Bool
site (Cons _ _) = True
site (Apply PAdd _) = True
site (Apply PDivmod _) = True
site _ = False

data V = Num !Natural | Ptr !Int
type Cells = I.IntMap (V,V)
type Frame = I.IntMap V
data Stats = Stats { allocated :: !Int, peak :: !Int, retained :: !Int,
                     collections :: !Int, scanned :: !Int } deriving Show
data Heap = Heap !Cells !Int !Int !Stats
type VM = State Heap

-- The heap never recycles identifiers. A missed root fails on dereference.
traceCells :: Cells -> [V] -> Cells
traceCells heap = walk I.empty
  where
    walk !seen [] = seen
    walk !seen (Num _:vs) = walk seen vs
    walk !seen (Ptr i:vs)
      | I.member i seen = walk seen vs
      | otherwise = let cell@(a,b) = heap I.! i
                    in walk (I.insert i cell seen) (a:b:vs)

pair :: Int -> [V] -> V -> V -> VM V
pair _ _ (Num 0) (Num n) = pure (Num (n+1))
pair interval roots a b = do
  Heap cells left occupied st <- get
  let (heap,budget,size,stats)
        | left > 0 = (cells,left,occupied,st)
        | otherwise =
            let live = traceCells cells (a:b:roots)
            in (live,interval,I.size live,st {collections=collections st+1,
                     retained=max (retained st) (I.size live),scanned=scanned st+length roots+2})
      i = allocated st+1
      st' = stats {allocated=i,peak=max (peak st) (size+1)}
  put $! Heap (I.insert i (a,b) heap) (budget-1) (size+1) st'
  pure (Ptr i)

load :: Val -> VM V
load (N n) = pure (Num n)
load (P a b) = do
  x <- load a
  y <- load b
  pair 1 [] x y

unload :: Cells -> V -> Val
unload _ (Num n) = N n
unload cells (Ptr i) = let (a,b) = cells I.! i in pairV (unload cells a) (unload cells b)

zero :: V -> Bool
zero (Num 0) = True
zero _ = False

split :: Cells -> V -> (V,V)
split cells (Ptr i) = cells I.! i
split _ (Num n) = (Num 0,Num (if n == 0 then 0 else n-1))

primitive :: Int -> [V] -> Cells -> Prim -> V -> VM V
primitive interval roots cells op x = case op of
  PAdd -> prepend lb a
  PMonus -> pure (dropN lb a)
  PMul -> pure (Num (la*lb))
  PLt -> pure (Num (if la < lb then 1 else 0))
  PEq -> pure (Num (if la == lb then 1 else 0))
  PDivmod | lb == 0 -> alloc (Num 0) a
          | otherwise -> let q = la `div` lb in alloc (Num q) (dropN (q*lb) a)
  where
    alloc = pair interval roots
    (a,b) = split cells x
    la = len 0 a
    lb = len 0 b
    len !k (Num n) = k+n
    len !k v = len (k+1) (snd (split cells v))
    dropN 0 v = v
    dropN k (Num n) = Num (n-min k n)
    dropN k v = dropN (k-1) (snd (split cells v))
    prepend k (Num n) = pure (Num (n+k))
    prepend 0 v = pure v
    prepend k v = alloc (Num 0) v >>= prepend (k-1)

runBlock :: Policy -> Int -> [V] -> Frame -> CodeBlock a -> VM (Frame,a)
runBlock policy interval drivers initial (CodeBlock ops out) = do
  final <- foldM step initial ops
  pure (final,out)
  where
    step frame (dst,instr) = do
      Heap cells _ _ _ <- get
      let at = (frame I.!)
      (next,!result) <- case instr of
        Do op live -> do
          let keep = I.restrictKeys frame live
              current = if policy == Poison && site op then keep else frame
              roots = drivers ++ if policy == Full then I.elems frame
                                 else map (frame I.!) (S.toList live)
              readV = (current I.!)
          y <- case op of
            Const -> pure (Num 0)
            LeftOf r -> pure (fst (split cells (readV r)))
            RightOf r -> pure (snd (split cells (readV r)))
            Cons a b -> pair interval roots (readV a) (readV b)
            Apply p r -> primitive interval roots cells p (readV r)
          pure (current,y)
        If c yes no -> do
          (mem,r) <- runBlock policy interval drivers frame (if zero (at c) then yes else no)
          pure (mem,mem I.! r)
        Repeat n s arg _ body -> do
          let loop !mem !fuel !state
                | zero fuel = pure (mem,state)
                | otherwise = do
                    (m,(k,z)) <- runBlock policy interval (fuel:drivers) (I.insert arg state mem) body
                    if zero (m I.! k) then pure (m,m I.! z) else do
                      Heap now _ _ _ <- get
                      loop m (snd (split now fuel)) (m I.! z)
          loop frame (at n) (at s)
      pure $! I.insert dst result next

executeGC :: Policy -> Int -> Program -> Val -> (Val,Stats)
executeGC policy interval code x =
  let (v,Heap cells _ size st) = runState (load x) (Heap I.empty maxBound 0 (Stats 0 0 0 0 0))
      ((mem,r),Heap final _ _ stats) = runState
        (runBlock policy interval [] (I.singleton 0 v) code) (Heap cells 0 size st)
  in (unload final (mem I.! r),stats)

-- Encoded size estimates use the number of distinct maps within one program.
mapStats :: Program -> (Int,Int,Int)
mapStats code = (length ms,sum (map S.size ms),Set.size (Set.fromList ms))
  where
    ms = gather code []
    gather :: CodeBlock a -> [Roots] -> [Roots]
    gather (CodeBlock ops _) acc = foldr (add . snd) acc ops
    add (Do op live) xs | site op = live:xs
                         | otherwise = xs
    add (If _ a b) xs = gather a (gather b xs)
    add (Repeat _ _ _ _ b) xs = gather b xs

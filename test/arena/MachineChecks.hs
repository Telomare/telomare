module MachineChecks (build, tests) where

import Control.Exception (evaluate)
import Control.Monad (forM_, unless)
import Core.Eval
import Core.Library
import Core.Term
import Core.Value
import qualified Backend.Arena.Graph as G
import Backend.Arena.Machine
import Numeric.Natural (Natural)
import System.IO
import System.Timeout (timeout)

build :: Code -> Plan
build = either (error . show) id . prepare . G.lower

verified :: Mode -> Int -> Plan -> Val -> (Either Failure Val, Stats)
verified m n plan = \x ->
  let (res, peak) = bounded x
  in if peak <= depth then res else error (show (x, res, peak, depth))
  where flat = flatten plan
        depth = fuelSlots flat
        bounded = executeFlat m n (defaultWords n) depth flat

smallCases :: IO Int
smallCases = do
  let values = map N [0..7] ++ [pairV (N a) (N b) | a <- [1..3], b <- [0..3]]
      atoms = [Zero, Id, Fst, Snd, one, swap, Pair Fst Snd, Repeat Id]
      terms = atoms ++ [op a b | a <- atoms, b <- atoms,
        op <- [Pair, Comp, \p q -> cond p q swap, \p q -> Repeat (Pair p q),
               \p q -> Pair p q >>> Pair Fst Fst,
               \p q -> Pair (cond Fst p q) (Pair Id Snd),
               \p q -> Pair (Repeat (go (cond Id p q))) Id]]
        ++ map primTerm allPrims
  forM_ terms $ \t -> do
    checkGraph (G.lowerTerm t) (compile True t) values
    check (compile False t) values
  pure (length terms * length values * 2)

-- Temporarily expand a numeral to an ordinary spine ending in (1,0).
-- Multiplication by one reduces it back to a numeral one larger.
expand, roundTrip :: Term
expand = Pair (Pair one Zero) Id >>> addT
roundTrip = expand >>> Pair Id one >>> mulT

stress :: Natural -> String -> (Term, Val)
stress size name = case name of
  "chain" -> (comps (replicate 12 roundTrip), N size)
  "stale" -> (foldr (\k acc -> Pair (natT k) acc >>> addT) (cond expand Zero Id) [2..9] >>> roundTrip, N size)
  "taken" -> (branch, pairV zeroV (N size))
  "skipped" -> (branch, pairV (N 1) (N size))
  "early" -> (Repeat (stop roundTrip) >>> roundTrip, pairV (N 1000000) (N size))
  "loop" -> (Repeat (go roundTrip), pairV (N 12) (N size))
  _ -> error name
  where branch = cond Fst (Snd >>> roundTrip) Snd >>> roundTrip

check :: Code -> [Val] -> IO ()
check c = checkGraph (G.lower c) c

checkGraph :: G.Graph -> Code -> [Val] -> IO ()
checkGraph g c xs = do
  let plan = either (error . show) id (prepare g)
  unless (G.valid g) (fail (show c))
  forM_ xs $ \v -> do
    let got = fst (verified EveryAllocation 512 plan v)
    unless (got == Right (run c v)) (fail (show (c, v, got)))

sharedGraphs :: IO ()
sharedGraphs = do
  -- The graph has one pair per level even though its logical tree has
  -- more occurrences than a machine integer can count.
  let deep = iterate (\x -> Pair x x) Snd !! 70
      code = iterate (\x -> KPair x x) KSnd !! 70
      compact g = G.valid g && G.counts g == [71,70,1,0,0] &&
        (instructionCount . flatten <$> prepare g) == Right 72
  fast <- timeout 5000000 $ evaluate $
    compact (G.lowerTerm deep) && compact (G.lower code)
  unless (fast == Just True) (fail "arena expanded a shared pair tree")
  let leaf = Pair Snd one
      choice = cond Fst leaf leaf
      control = Pair choice (Repeat (stop leaf))
      repeated = Pair control control
      inherited = Pair leaf choice
      distinct = Pair (Fst >>> leaf) (Snd >>> leaf)
      inputs = [pairV (N n) (N 8) | n <- [0,3]]
  -- Both arms may read a dominating definition, never each other's.
  -- Repeating a control still emits both dispatches.
  unless (G.counts (G.lowerTerm inherited) == [7,3,2,0,1] &&
          drop 3 (G.counts (G.lowerTerm repeated)) == [2,2])
    (fail "arena changed control sites or dominating definitions")
  forM_ [choice,repeated,inherited,distinct] $ \t ->
    checkGraph (G.lowerTerm t) (compile True t) inputs

tests :: IO ()
tests = do
  sharedGraphs
  n <- smallCases
  hPutStrLn stderr (show n ++ " forced collection comparisons passed")
  let big = 2^(128::Int)
      boundary = 2^(63::Int)
      nums = map N [0,1,2,3,2^(32::Int)-1,2^(32::Int),
                    boundary-1,boundary,boundary+1,2*boundary-1,2*boundary,
                    big-1,big,big+1,big*big+35]
      mixed = listV [N 0,N big,N 1]
      args = [pairV a b | a <- nums, b <- mixed:nums]
      fuel = listV [N 1,N 2,N 3]
  forM_ allPrims $ \p -> check (compile True (primTerm p)) args
  forM_ [Snd,suc,Pair Id Id,Pair Snd Id,cond Id one Snd] $ \t ->
    check (compile True t) (mixed:nums)
  check (compile True (Iter suc)) [pairV fuel (N big)]
  forM_ [Iter Id, Iter Zero, Iter (cond Fst Id (Pair Zero Snd))] $ \t ->
    check (compile True t) [pairV (N big) (pairV (N 1) mixed)]
  check (compile True divmodT) [pairV (N (big*big+big-1)) (N big)]
  check (compile True (Repeat (go (Pair Id Id >>> Repeat (go (Pair one Id)))))) [pairV fuel fuel]
  -- Huge fuel continues once. Decrement allocates while the new state is live.
  check (compile True (Repeat (Pair Fst (Pair Zero Id)))) [pairV (N big) (pairV (N 1) mixed)]
  let expect n t x result = forM_ [EveryAllocation,OnFull] $ \m -> do
        let (y,s) = verified m n (build (compile True t)) x
        unless (y == result && highWater s <= max 0 n && maxPending s <= max 0 n)
          (fail (show (t,x,n,y,s)))
  expect (-1) Id zeroV (Left InvalidCapacity)
  expect 0 Id (N (boundary-1)) (Right (N (boundary-1)))
  expect 0 Id (N boundary) (Left InputTooLarge)
  expect 2 Id (N big) (Left InputTooLarge)
  expect 3 Id (N big) (Right (N big))
  expect 0 suc (N (boundary-1)) (Left Exhausted)
  expect 1 suc (N (boundary-1)) (Right (N boundary))
  expect 1 (Pair Id Id) (N boundary) (Left Exhausted)
  expect 2 (Pair Id Id) (N boundary) (Right (P (N boundary) (N boundary)))
  expect 8 mulT (pairV (N big) (N big)) (Left Exhausted)
  expect 12 mulT (pairV (N big) (N big)) (Right (N (big*big)))
  expect 16 addT (pairV mixed (N big)) (Left Exhausted)
  -- Partial outputs must never be returned on an exhausted allocation.
  let wide = 2^(4096::Int)
  expect 259 mulT (pairV (N wide) (N wide)) (Left Exhausted)
  expect 260 mulT (pairV (N wide) (N wide)) (Right (N (wide*wide)))
  -- Collection timing must preserve the capacity outcome as slots recycle.
  let reuse = Pair (Pair one Zero) Id >>> addT >>> Pair Id one >>> mulT >>>
              Pair Id Id >>> mulT
  forM_ [0..40] $ \k -> do
    let p = build (compile True reuse)
        go mode = fst (verified mode k p (N 19))
    unless (go OnFull == go EveryAllocation && go OnFull `elem` [Left Exhausted, Right (N 400)])
      (fail ("capacity sweep " ++ show k))
  hPutStrLn stderr "Large numeral, nested driver, and capacity checks passed"

  -- Use an arena that fits one expanded spine but cannot fit two.
  -- Stale slots, branch-only values and completed loop drivers must die.
  forM_ ["chain","stale","taken","skipped","early","loop"] $ \name -> do
    let (term,x) = stress 100 name
        code = compile True term
        plan = build code
        capacity = 160
        expected = run code x
    forM_ [OnFull,EveryAllocation] $ \mode -> do
      let (got,s) = verified mode capacity plan x
          allocated = pairCells s + limbCells s
      unless (got == Right expected && highWater s <= capacity &&
              (allocated <= capacity || collections s > 0))
        (fail (show (name,got,s)))

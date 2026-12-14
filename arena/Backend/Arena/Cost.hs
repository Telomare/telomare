-- Experimental interpretation of the same scheduled blocks as flat dispatch.
-- No runtime limits, measured occupancy or collector observations as inputs.
module Backend.Arena.Cost
  ( Forecast(..), forecast, forecastModel
  , Estimate(..), Envelope(..), predict, envelope, storage
  , Charge(..), tailCost, consCost, primitive ) where

import qualified Backend.Arena.ArithmeticRule as Rule
import Backend.Arena.Graph
import Control.Monad.ST
import Core.Library
import Core.Value
import Data.Array.ST
import Data.STRef
import Data.List (genericLength)
import Numeric.Natural

data Estimate = Estimate
  { answer :: !Val, instructions :: !Natural, fresh :: !Natural
  , bank :: !Natural, work :: !Natural } deriving Show

-- One charge per tape instruction. Work is a structural score including
-- allocation, spine scans and digit work, without physical conversion.
data Charge = Charge !Natural !Natural !Natural

limbs :: Natural -> Natural
limbs n | n < 2^(63::Int) = 0
        | otherwise = (digits n + 63) `div` 64

storage :: Val -> Natural
storage (N n) = limbs n
storage (P a b) = 1 + storage a + storage b

root :: Val -> Natural
root (N n) = limbs n
root P{} = 1

plain :: Charge
plain = Charge 0 0 0

-- Applies to both Snd and a continuing Back. A physical pair already
-- contains its tail. A wide number is loaded even if its tail is small.
tailCost :: Val -> Charge
tailCost (N n) = Charge (limbs (n-min n 1)) (limbs n) (limbs n)
tailCost P{} = plain

consCost :: Val -> Charge
consCost y@(N _) = Charge (root y) (root y) (root y)
consCost P{} = Charge 1 0 0

-- Bound both the spine prefix and the compressed suffix. In particular
-- a wide numeral operand x is implicitly split into (0,x-1). Loading x
-- can require more words than either logical operand.
primitive :: Prim -> Val -> Val -> Charge
primitive p x y = Charge allocated width extra
  where
    a = fstV x
    b = sndV x
    prefix (N _) = 0
    prefix (P _ t) = 1 + prefix t
    pa = prefix a
    pb = prefix b
    la = spineLen a
    lb = spineLen b
    numeric (N n) = limbs n
    numeric P{} = 0
    result = case y of
      N n -> let w = limbs n in Rule.Result w 0 w 0 0
      P q r -> Rule.Result 1 1 0 (root q) (numeric r)
    (allocated,width,extra) = Rule.native p (root x) (Rule.Operand pa la (limbs la))
      (Rule.Operand pb lb (limbs lb)) result

predict :: Graph -> Val -> Estimate
predict graph = evaluate (lastUse Reuse graph)

evaluate :: Graph -> Val -> Estimate
evaluate scheduled input = runST $ do
  mem <- newArray (0,frameSize scheduled-1) zeroV
  totals <- newSTRef (Estimate zeroV 0 0 1 0)
  writeArray mem 0 input
  out <- block totals mem scheduled >>= readArray mem
  tick totals plain -- Halt
  e <- readSTRef totals
  pure e { answer = out }

tick :: STRef s Estimate -> Charge -> ST s ()
tick totals (Charge cells width extra) = modifySTRef' totals $ \e -> e
  { instructions = instructions e+1, fresh = fresh e+cells
  , bank = max width (bank e), work = work e+1+cells+extra }

block :: STRef s Estimate -> STArray s Int Val -> Block a -> ST s a
block totals mem (Block ops result) = mapM_ visit ops >> pure result
  where
    get = readArray mem
    put = writeArray mem
    charge = tick totals
    done c y = charge c >> pure y
    visit (dst,ins) = do
      !v <- case ins of
        Simple Const -> done plain zeroV
        Simple (LeftOf r) -> get r >>= done plain . fstV
        Simple (RightOf r) -> do
          x <- get r
          done (tailCost x) (sndV x)
        Simple (Cons i j) -> do
          y <- pairV <$> get i <*> get j
          done (consCost y) y
        Simple (Apply p r) -> do
          x <- get r
          let y = primVal p x
          done (primitive p x y) y
        Choose c l h -> do
          x <- get c
          charge plain -- Test
          block totals mem (if isZero x then l else h) >>= get >>= done plain -- Move
        Loop n s arg body -> do
          fuel <- get n
          state <- get s
          charge plain -- Enter
          let loop !f !z
                | isZero f = pure z
                | otherwise = do
                    put arg z
                    (k,r) <- block totals mem body
                    flag <- get k
                    next <- get r
                    if isZero flag then done plain next else do
                      charge (tailCost f) -- Back, including the last decrement
                      loop (sndV f) next
          loop fuel state
      put dst v

-- Separate the logical dispatch estimate from host staging. Count each
-- edge even when the arena shares a subtree or reuses an annotation.
data Envelope = Envelope
  { initial :: !Natural, dispatch :: !Estimate, cells :: !Natural
  , staging :: !Natural
  , wordsNeeded :: !Natural, outputBytes :: !Natural } deriving Show

-- Each ordinary node can save a new count. A numeral is its own count.
countCost :: Val -> (Natural,Natural)
countCost (N n) = (n,0)
countCost (P a b) = (n,l+r+limbs n)
  where
    (x,l) = countCost a
    (y,r) = countCost b
    n = 1+x+y

envelope :: Graph -> Val -> Envelope
envelope graph = scheduledEnvelope (lastUse Reuse graph)

scheduledEnvelope :: Graph -> Val -> Envelope
scheduledEnvelope scheduled boundary = Envelope u e capacity host width bytes
  where
    sizes = fstV boundary
    values = sndV boundary
    s = fstV values
    i = sndV values
    (ns,ts) = countCost s
    (ni,ti) = countCost i
    loaded = storage s + limbs ns + storage i
    u = loaded + limbs ni + root sizes + root values + root boundary
    e = evaluate scheduled boundary
    y = answer e
    (next,tn) = countCost (fstV y)
    out = sndV y
    split = case y of N _ -> root out
                      P{} -> 0
    capacity = maximum [storage s+ts,loaded+ti,u+fresh e+split+tn]
    -- Deferred retries a failed split or count after reclaiming garbage.
    -- Keep old roots plus the entire result and all staging allocations.
    retry | split + tn == 0 = 0
          | otherwise = storage s + limbs ns + storage y + split + tn
    host = maximum [storage s+ts,loaded+ti,u,retry]
    -- At zero state the inner size pair increments the input count.
    -- That carry can require another word even when the step ignores it.
    width = maximum [bank e,limbs ns,limbs ni,root sizes,root values,root boundary,
                     limbs next,limbs (nodeCount out),root y]
    bytes = genericLength (showVal out)

-- | Draft native forecast. Units and field meanings are local to this
-- version. No physical conversion or budget decision is implied.
forecastModel :: String
forecastModel = "arena-dispatch-v1"

-- | One forecast per logical step. Work and fresh cells cover dispatch
-- only. Capacity and bank width additionally allow for host staging.
data Forecast = Forecast
  { dispatchWork :: !Natural         -- ^ Structural work units, including halt.
  , dispatchInstructions :: !Natural -- ^ Exact dynamic count on successful dispatch.
  , entryCells :: !Natural           -- ^ Inherited and staged value cells at entry, upper bound.
  , freshCells :: !Natural           -- ^ Cumulative dispatch allocations, upper bound.
  , capacityCells :: !Natural        -- ^ Conservative session cells including staging.
  , scratchWords :: !Natural         -- ^ 64-bit words per bank, upper bound.
  , resultBytes :: !Natural          -- ^ Canonical output bytes without newline.
  } deriving (Eq, Show)

-- | Accept a scheduled graph, never re-run slot assignment here. Construct
-- the boundary with the same canonical pair compression as the host.
forecast :: Graph -> Val -> Val -> Forecast
forecast scheduled state input =
  Forecast (work e) (instructions e) (initial env) (fresh e)
           (cells env) (wordsNeeded env) (outputBytes env)
  where
    sizes = pairV (N (nodeCount state)) (N (nodeCount input))
    env = scheduledEnvelope scheduled (pairV sizes (pairV state input))
    e = dispatch env

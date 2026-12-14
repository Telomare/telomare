-- Candidate array and collector accounting for Deferred, OnFull, 64-bit.
module ManagementBound where

import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Cost as C
import qualified Backend.Arena.Machine as M
import qualified CollectionBound as GC
import Core.Value
import Numeric.Natural

data Budget = Budget
  { reserved, sharedArrays, transientPeak, transientTotal :: !Natural
  , prefix, dispatchPasses, dispatchGC, hostPasses, hostGC :: !Natural
  } deriving Show

pinned :: Val -> Natural
pinned v@N{} = C.storage v -- the numeral is its own annotation
pinned v = C.storage v + C.storage (N (nodeCount v))

-- Supply cells limits for inheritedHigh when history is unknown.
-- result is the predicted step value, never the observed session result.
budget :: M.Layout -> M.Flat -> B.Limits -> Natural -> C.Forecast
       -> Val -> Val -> Val -> Budget
budget layout flat limits inheritedHigh forecast old input result =
  Budget arrays shared peak total
         r (GC.passes gc) (GC.total gc) (1+inputGC+retry) host
  where
    n = fromIntegral :: Int -> Natural
    c = n (B.cells limits)
    w = n (B.bankWords limits)
    f = n (M.slots layout)
    d = n (M.fuelSlots flat)
    arrays = 25*c + 9*n (B.parseSlots limits) + 32*w + 8*(f+d+13+4)
    shared = n (M.bitmapBytes layout) + n (M.indexBytes layout)
           + 8*n (M.instructionCount flat)
    next = fstV result
    out = sndV result
    ordinary :: Val -> Natural
    ordinary P{} = 1
    ordinary N{} = 0
    wideCount v = if C.storage (N (nodeCount v)) == 0 then 0 else ordinary v
    digitsBuf = if C.storage out == 0 then 0 else 20*w
    peak = maximum [8*r*ordinary input,8*r*ordinary next,8*r*ordinary out+digitsBuf]
    total = 8*r*(ordinary input+ordinary next+countRetry+ordinary out)+digitsBuf
    k = C.capacityCells forecast
    r = min c (max inheritedHigh k)
    countRetry = if k <= c then 0 else wideCount next
    splitRetry = if k > c && ordinary result == 0 && C.storage out > 0 then 1 else 0
    retry = countRetry+splitRetry
    gc = GC.predict c (C.entryCells forecast) (C.freshCells forecast) c f d
    -- Counts of subtrees cannot exceed the full input count.
    inputGC = wideCount input
    inputWork = if inputGC == 0 then ordinary input*r else 5+5*r
    terminal = 3+2*r+3*min r (max (pinned old) (pinned next))
    host = inputWork + retry*(5+5*r) + ordinary next*r + terminal

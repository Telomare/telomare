-- Share equal calls of a compiler-recognized numeric recurrence within
-- one record. The original tape handles every failed guard.
module Backend.Arena.Recursive (prepare) where

import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import Backend.Arena.Recursive.Analysis
import Backend.Arena.Session (Specialization)
import Control.Monad (guard)
import Control.Monad.ST (ST)
import Core.Term (Term)
import Data.Array.ST
import Data.Bits
import Data.Maybe (fromMaybe)
import Surface.Recursion

prepare :: Term -> Link -> G.Graph -> Maybe Specialization
prepare term (Link original p) scheduled = do
  guard (finiteBitSize (0::Int) >= 64 && original == term)
  costs <- analyze (linear p) scheduled
  -- Bound all machine-sized cost arithmetic once, before dispatch.
  let worst = toInteger (fixed costs) + 65535 * toInteger (perInput costs)
              + toInteger maxJoins * toInteger (perJoin costs)
  guard (worst <= toInteger (maxBound :: Int))
  pure (execute p costs)

-- At most one new pending key per expansion. Keeping a separate work
-- limit bounds speculation even on inputs the serial tape would reject.
maxSteps, maxJoins :: Int
maxSteps = 256
maxJoins = 2000000

-- The input bound gives 16 bits for the key. At most 2,000,001
-- occurrences are pending (24 bits). Depth costs at most two cells
-- per expansion (16 bits). The fields are unsigned.
pack :: Int -> Int -> Int -> M.V
pack key w depth = fromIntegral key .|. shiftL (fromIntegral w) 16 .|. shiftL (fromIntegral depth) 40

keyOf, weightOf, depthOf :: M.V -> Int
keyOf x = fromIntegral (x .&. 65535)
weightOf x = fromIntegral (shiftR x 16 .&. 0xffffff)
depthOf x = fromIntegral (shiftR x 40)

child :: Child -> Int -> Int
child e v = case e of
  Minus d -> v-d
  Quotient d -> quot v d
  Complement d -> v - quot v d

-- Sorted ascending. A duplicate still fits at capacity. Find the
-- destination first so that a failed insertion cannot write past it.
{-# INLINE insert #-}
insert :: STUArray s Int M.V -> Int -> Int -> Int -> Int -> Int -> ST s Int
insert a !capacity !size !key !w !depth = seek size
  where
    seek i
      | i == 0 = add 1
      | otherwise = do
          x <- readArray a i
          case compare (keyOf x) key of
            GT -> seek (i-1)
            EQ -> writeArray a i (pack key (weightOf x+w) (max (depthOf x) depth)) >> pure size
            LT -> add (i+1)
    add !i
      | size == capacity = pure (-1)
      | otherwise = do
          let move j | j == i = writeArray a j (pack key w depth)
                     | otherwise = readArray a (j-1) >>= writeArray a j >> move (j-1)
          move (size+1)
          pure (size+1)

-- Borrow the idle traversal stack after staging. No arena allocation,
-- callback or collection may occur while its prefix holds pending calls.
-- A failed attempt leaves no roots behind. The collector starts at zero.
execute :: Plan -> Costs -> Specialization
execute p costs budget heap state input
  | state /= 0 || input > 65535 || input < fromIntegral (threshold p) = pure Nothing
  | not (linear p) && input > 60 = pure Nothing
  | otherwise = do
      result <- B.st (solve p costs budget heap (fromIntegral input))
      traverse (B.vm . M.hostPair heap state) result

-- The measured binary machine has two transitions per call. Its counter
-- is 8*n+2 for the linear proof or 2*2^(n+1) otherwise. Both are
-- immediate here. With 16-bit bases and bias, the join cap keeps every
-- partial answer below 2^39. The only multiplication is in fuel setup.
solve :: Plan -> Costs -> Int -> M.Arena s -> Int -> ST s (Maybe M.V)
solve p costs budget heap n
  | capacity == 0 = pure Nothing
  | otherwise = writeArray a 1 (pack n 1 0) >> go 1 0 0 0 0
  where
    a = M.stack heap
    capacity = min maxSteps (M.cap heap)
    counter = if linear p then 8*n+2 else shiftL 1 (n+2)
    base x w = if x < threshold p then fromMaybe x (constantBase p)*w else 0
    push size x w d
      | x < threshold p = pure size
      | otherwise = insert a capacity size x w d

    -- All edges decrease, so the largest key has received every incoming
    -- occurrence. Sum weights for work and output, take max for space.
    go !size !steps !joins !answer !frames
      | frames + extra costs > M.cap heap ||
        fixed costs + perInput costs*n + perJoin costs*joins > budget ||
        4*joins+2 > counter = pure Nothing
      | size == 0 = pure (Just (fromIntegral (answer + bias p*joins)))
      | steps >= maxSteps = pure Nothing
      | otherwise = do
          x <- readArray a size
          let k = keyOf x
              !w = weightOf x
              !l = child (first p) k
              !r = child (second p) k
              -- The tag-zero payload compresses. The other frame needs
              -- both its stack link and a pair holding the saved result.
              !ld = depthOf x + 1
              !rd = depthOf x + 2
          if joins+w > maxJoins then pure Nothing else do
            m <- push (size-1) l w ld
            next <- push m r w rd
            if next < 0 then pure Nothing else
              go next (steps+1) (joins+w) (answer+base l w+base r w) (max frames rd)

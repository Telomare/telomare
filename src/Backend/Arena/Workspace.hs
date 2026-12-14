-- Fixed scratch for one arithmetic operation. Digits are little-endian
-- base 2^32. A digit product, an accumulated digit and a carry fit Word64.
module Backend.Arena.Workspace
  ( Failure(..), VM, Work, Bank(..), new, load, save, tiny, compareN
  , add, subtractN, multiply, divide, divideInPlace, increment, decrement, predecessor, checkChain
  , appendDecimal, popDecimal, decimalBound
  ) where

import Control.Monad (when)
import Control.Monad.ST
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.Array.ST
import Data.Bits
import Data.Word

data Failure = InvalidCapacity | InputTooLarge | Exhausted | ScratchExhausted | ControlTooSmall
  | InstructionLimit | InvalidSyntax | InputLimit | ParseStackFull | OutputLimit
  deriving (Eq,Show)
type VM s = ExceptT Failure (ST s)
data Bank = A | B | C | D deriving (Eq,Enum)
data Work s = Work !Int !(STUArray s Int Word32) !(STUArray s Int Int)

-- C and D can instead be used together for a double-width product.
new :: Int -> ST s (Work s)
new w = Work w <$> newArray (0,4*w-1) 0 <*> newArray (0,3) 0

size :: Work s -> Bank -> VM s Int
size (Work _ _ ns) r = lift (readArray ns (fromEnum r))

setSize :: Work s -> Bank -> Int -> VM s ()
setSize (Work _ _ ns) r n = lift (writeArray ns (fromEnum r) n)

reserve :: Work s -> Bank -> Int -> VM s ()
reserve (Work w _ _) r n =
  when (n > (if r == C then 2*w else w)) (throwE ScratchExhausted)

digit :: Work s -> Bank -> Int -> VM s Word64
digit (Work w mem _) r i = fromIntegral <$> lift (readArray mem (fromEnum r*w+i))

store :: Work s -> Bank -> Int -> Word64 -> VM s ()
store (Work w mem _) r i d = lift (writeArray mem (fromEnum r*w+i) (fromIntegral d))

trim :: Work s -> Bank -> Int -> VM s ()
trim w r = go
  where
    go 0 = setSize w r 0
    go n = do
      x <- digit w r (n-1)
      if x == 0 then go (n-1) else setSize w r n

at :: Work s -> Bank -> Int -> Int -> VM s Word64
at w r n i | i < n = digit w r i
           | otherwise = pure 0

-- The caller supplies the limb count and a traversal of the big-endian
-- arena chain. An immediate is represented as a single input limb.
{-# INLINE load #-}
load :: Work s -> Bank -> Int -> (Word64 -> VM s (Word64,Word64)) -> Word64 -> VM s ()
load w r n next start = do
  reserve w r (2*n)
  let go 0 _ = trim w r (2*n)
      go i v = do
        (x,t) <- next v
        store w r (2*i-2) x
        store w r (2*i-1) (shiftR x 32)
        go (i-1) t
  go n start

{-# INLINE tiny #-}
tiny :: Work s -> Bank -> VM s (Maybe Word64)
tiny w r = do
  n <- size w r
  if n > 2 then pure Nothing else do
    lo <- at w r n 0
    hi <- at w r n 1
    pure (Just (shiftL hi 32 .|. lo))

{-# INLINE save #-}
save :: Work s -> Bank -> (Word64 -> Word64 -> VM s Word64) -> VM s Word64
save w r emit = do
  small <- tiny w r
  case small of
    Just v | v < bit 63 -> pure v
    _ -> do
      n <- size w r
      let go i !acc | i >= n = pure acc
                    | otherwise = do
                        lo <- digit w r i
                        hi <- at w r n (i+1)
                        emit (shiftL hi 32 .|. lo) acc >>= go (i+2)
      go 0 0

compareN :: Work s -> Bank -> Bank -> VM s Ordering
compareN w x y = do
  nx <- size w x
  ny <- size w y
  let go 0 = pure EQ
      go i = do
        a <- digit w x (i-1)
        b <- digit w y (i-1)
        if a == b then go (i-1) else pure (compare a b)
  if nx == ny then go nx else pure (compare nx ny)

-- Carry can be a whole word when adding an ordinary spine prefix.
increment :: Work s -> Bank -> Word64 -> VM s ()
increment w r k = do
  n <- size w r
  let go _ 0 = pure ()
      go i carry = do
        reserve w r (i+1)
        x <- at w r n i
        let s = x + (carry .&. 0xffffffff)
        store w r i s
        when (i >= n) (setSize w r (i+1))
        go (i+1) (shiftR carry 32 + shiftR s 32)
  go 0 k

decrement :: Work s -> Bank -> VM s ()
decrement w r = do
  n <- size w r
  let go i = do
        v <- digit w r i
        store w r i (v-1)
        if v == 0 then go (i+1) else trim w r n
  when (n > 0) (go 0)

checkChain :: Work s -> Int -> VM s ()
checkChain w n = reserve w A (2*n)

-- Borrow A to reverse a nonempty big-endian chain of payloads. Check
-- capacity before emitting anything. No arena pointer is kept in A.
{-# INLINE predecessor #-}
predecessor :: Work s -> (Word64 -> VM s (Word64,Word64))
            -> (Word64 -> Word64 -> VM s Word64) -> Word64 -> VM s Word64
predecessor w next emit = gather 0
  where
    gather !i 0 = setSize w A 0 >> build (i-2) 1 0
    gather !i v = do
      reserve w A (i+2)
      (x,t) <- next v
      store w A i x
      store w A (i+1) (shiftR x 32)
      gather (i+2) t
    build !i !borrow !acc = do
      lo <- digit w A i
      hi <- digit w A (i+1)
      let x = shiftL hi 32 .|. lo
          y = x-borrow
      if i == 0 then
        if y == 0 then pure acc
        else if acc == 0 && y < bit 63 then pure y
        else emit y acc
      else do
        z <- emit y acc
        build (i-2) (if x < borrow then 1 else 0) z

-- Binary sums and saturated differences replace the left operand.
add :: Work s -> Bank -> Bank -> VM s ()
add w x y = do
  nx <- size w x
  ny <- size w y
  let n = max nx ny
      go i carry
        | i == n = do
            when (carry /= 0) (reserve w x (n+1) >> store w x n carry)
            setSize w x (n+fromIntegral carry)
        | otherwise = do
            a <- at w x nx i
            b <- at w y ny i
            let s = a+b+carry
            store w x i s
            go (i+1) (shiftR s 32)
  reserve w x n
  go 0 0

subtractN :: Work s -> Bank -> Bank -> VM s ()
subtractN w x y = do
  nx <- size w x
  ny <- size w y
  let go i borrow
        | i == nx = if borrow == 0 then trim w x nx else setSize w x 0
        | otherwise = do
            a <- digit w x i
            b <- at w y ny i
            store w x i (a-b-borrow)
            go (i+1) (fromIntegral (fromEnum (a < b+borrow)))
  if nx < ny then setSize w x 0 else go 0 0

multiply :: Work s -> VM s ()
multiply w = do
  nx <- size w A
  ny <- size w B
  let clear i | i == nx+ny = pure ()
              | otherwise = store w C i 0 >> clear (i+1)
      row i | i == nx = trim w C (nx+ny)
            | otherwise = do
                a <- digit w A i
                let col j carry
                      | j == ny = store w C (i+j) carry >> row (i+1)
                      | otherwise = do
                          b <- digit w B j
                          z <- digit w C (i+j)
                          let s = a*b+z+carry
                          store w C (i+j) s
                          col (j+1) (shiftR s 32)
                col 0 0
  setSize w D 0
  if nx == 0 || ny == 0 then setSize w C 0 else clear 0 >> row 0

-- The caller has checked A >= B > 0. Preserve both operands.
-- Produce one base-2^32 quotient digit per iteration.
divide :: Work s -> VM s ()
divide w = divideCore w A B D

-- Private numeric operands use B and D in either order. The caller
-- materializes the remainder and never needs the old dividend again.
divideInPlace :: Work s -> Bank -> Bank -> VM s ()
divideInPlace w x y = divideCore w x y x

divideCore :: Work s -> Bank -> Bank -> Bank -> VM s ()
divideCore w src den dst = do
  n <- size w src
  m <- size w den
  top <- digit w den (m-1)
  if m == 1 then do
    let walk 0 r = store w dst 0 r >> trim w dst 1 >> trim w C n
        walk i r = do
          a <- digit w src (i-1)
          let (q,t) = (shiftL r 32 + a) `quotRem` top
          store w C (i-1) q
          walk (i-1) t
    walk n 0
  else do
    second <- digit w den (m-2)
    -- Normalize only the leading digits for the estimate. This avoids
    -- growing either bank even when the dividend fills the workspace.
    let s = countLeadingZeros top - 32
        leading x y = shiftL x s .|. shiftR y (32-s)
        divisor = leading top second
        copy i | i == n = pure ()
               | otherwise = digit w src i >>= store w dst i >> copy (i+1)
        sub j q i carry
          | i == m = pure carry
          | otherwise = do
              b <- digit w den i
              a <- digit w dst (j+i)
              let z = b*q + carry
                  lo = z .&. 0xffffffff
              store w dst (j+i) (a-lo)
              sub j q (i+1) (shiftR z 32 + if a < lo then 1 else 0)
        addBack j i carry
          | i == m = pure carry
          | otherwise = do
              b <- digit w den i
              a <- digit w dst (j+i)
              let z = a+b+carry
              store w dst (j+i) z
              addBack j (i+1) (shiftR z 32)
        correct j q 0 = store w C j q
        correct j q debt = do
          carry <- addBack j 0 0
          correct j (q-1) (debt-carry)
        walk j | j < 0 = trim w C (n-m+1) >> trim w dst m
               | otherwise = do
                   -- Higher digits have already been consumed. The first
                   -- window has a virtual zero digit beyond the dividend.
                   hi <- at w dst n (j+m)
                   mid <- digit w dst (j+m-1)
                   lo <- digit w dst (j+m-2)
                   let prefix = leading (shiftL hi 32 .|. mid) lo
                       q = min 0xffffffff (prefix `quot` divisor)
                   -- The normalized estimate is exact or at most two
                   -- too large. Add den back until the high borrow clears.
                   borrow <- sub j q 0 0
                   correct j q (borrow-hi)
                   walk (j-1)
    when (src /= dst) (copy 0)
    walk (n-m)

-- Boundary conversion borrows A between loading and dispatch, or after
-- dispatch. A factor up to 10^9 adds at most one base-2^32 digit.
-- Return the next safe decimal chunk size. When A is full the parser
-- must detect overflow immediately, before asking for another character.
appendDecimal :: Work s -> Word64 -> Word64 -> VM s Word64
appendDecimal w@(Work capacity _ _) factor d = do
  n <- size w A
  let go i carry
        | i == n = when (carry /= 0) $ do
            reserve w A (n+1)
            store w A n carry
            setSize w A (n+1)
        | otherwise = do
            x <- digit w A i
            let z = x*factor+carry
            store w A i z
            go (i+1) (shiftR z 32)
  go 0 d
  used <- size w A
  pure (if used == capacity then 10 else 1000000000)

-- Each loaded base-2^32 digit contributes at most ten decimal places.
decimalBound :: Work s -> VM s Int
decimalBound w = (10*) <$> size w A

-- The remainder fits in 30 bits, so the next numerator fits in Word64.
popDecimal :: Work s -> VM s (Word64,Bool)
popDecimal w = do
  n <- size w A
  let go 0 r = do
        trim w A n
        left <- size w A
        pure (r,left == 0)
      go i r = do
        x <- digit w A (i-1)
        let (q,t) = (shiftL r 32 + x) `quotRem` 1000000000
        store w A (i-1) q
        go (i-1) t
  go n 0

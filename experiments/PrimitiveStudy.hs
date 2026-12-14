module PrimitiveStudy (main) where

import qualified CellStudy
import Control.Monad (forM_)
import Core.Library (allPrims, primName, primTerm, Prim(..))
import Core.Term (Term(..), (>>>), go, one)
import Core.Value
import qualified Main as Profile

main :: IO ()
main = do
  CellStudy.main
  -- Each step performs 1,024 calls to one primitive. Keep the operand
  -- bounded, with a stable session seed.
  forM_ allPrims $ \op -> do
    let operands = case op of
          PMonus -> Pair (Pair Zero Id) one
          PLt -> Pair one Id
          _ -> Pair Id one
        operation = operands >>> primTerm op >>> (if op == PDivmod then Fst else Id)
        loop = Pair (Snd >>> Snd) one >>> Repeat (go operation) >>> Fst >>> Pair Zero Id
    Profile.study (primName op) loop zeroV (N 1024)

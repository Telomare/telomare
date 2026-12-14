module ResultBatchStudy (main) where

import Control.Monad (forM_)
import Core.Library (primName, primTerm, Prim(..))
import Core.Term (Term(..), (>>>), go, one)
import Core.Value
import Data.Bits (bit)
import qualified Main as Profile

-- Run 256 operations on a wide state. Use immediate fuel to isolate
-- arithmetic from the separate wide driver optimization.
main :: IO ()
main = do
  putStrLn "program,session_cells,instructions,dispatch_pairs,dispatch_limbs,session_collections,session_swept,digits_ns,digits_bytes,flat_ns,flat_bytes,session_ns,session_bytes"
  forM_ [2,3,4,8,16] $ \n ->
    forM_ [PAdd,PMonus,PMul,PDivmod] $ \op -> do
      let operation = Pair Id one >>> primTerm op >>> (if op == PDivmod then Fst else Id)
          loop = Snd >>> Pair Fst (Pair Snd Fst >>> Repeat (go operation) >>> Fst)
          initial = N (bit (64*n-20) + 12345)
      Profile.study (primName op ++ show n) loop initial (N 256)

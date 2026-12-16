module GCDPrepared (main) where

import Control.Monad (forM_)
import Core.Value
import qualified Main as Profile

-- One representative pair per width, selected by median Euclidean step count.
main :: IO ()
main = do
  putStrLn "program,session_cells,instructions,dispatch_pairs,dispatch_limbs,session_collections,session_swept,digits_ns,digits_bytes,flat_ns,flat_bytes,session_ns,session_bytes"
  cases <- lines <$> getContents
  forM_ cases $ \line -> case words line of
    [name,a,b] -> Profile.sourceCase name "examples/gcd.surface" zeroV (pairV (N (read a)) (N (read b)))
    _ -> fail "expected a width and two operands"

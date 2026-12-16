module DivisionStudy (main) where

import Control.Monad (forM_)
import Core.Library (divmodT)
import Core.Term (Term(..), (>>>))
import Core.Value
import qualified Main as Profile
import Numeric.Natural (Natural)
import System.IO

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  putStrLn "program,session_cells,instructions,dispatch_pairs,dispatch_limbs,session_collections,session_swept,digits_ns,digits_bytes,flat_ns,flat_bytes,session_ns,session_bytes"
  let p :: Int -> Natural
      p = (2^)
      input a b = pairV (N a) (N b)
      gcdCase name a b = Profile.sourceCase name "examples/gcd.surface" zeroV (input a b)
      fib = 0 : 1 : zipWith (+) fib (tail fib)
  gcdCase "gcd" 55 34
  gcdCase "gcdWide" (p 128-1) (p 64+1)
  gcdCase "gcdMixed" (p 192-1234567) (p 127+76543)
  gcdCase "gcdFib" (fib !! 191) (fib !! 190)
  forM_ [("single",p 256-1,37), ("two",p 256-13,p 64-59),
         ("equal",p 256-1,p 256-1), ("near",p 256-1,p 255+1),
         ("exact",p 128-1,p 64+1), ("sparse",p 512+7,p 256+1),
         ("dense",p 1024-1,p 511+12345)] $ \(name,a,b) ->
    Profile.study name (Pair Zero (Snd >>> Snd >>> divmodT)) zeroV (input a b)

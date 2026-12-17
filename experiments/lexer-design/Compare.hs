module Compare (main) where

import Control.Monad (forM_, unless)
import Numeric.Natural (Natural)
import System.Environment (getArgs)
import System.FilePath ((</>))
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)

import Core.Eval (evalWith)
import Core.Value
import qualified Main as Oracle
import Study (buckets, checkIndex, groups, measure, trees)
import Surface.Compile (Compiled(..), compileFile)
import Surface.Interp (interp)

-- Compare the global size check with structural validation on each field.
checkBundle :: IO ()
checkBundle = do
  c <- compileFile "experiments/lexer-design/Bundle.surface" >>= either fail pure
  let run = evalWith True (cStep c)
      scalar (N n) = n <= 1114111 && (n < 55296 || n > 57343)
      scalar _ = False
      validText = all scalar . fromListV
      validFile f = f /= zeroV && validText (fstV f) && validText (sndV f)
      valid v = fstV v == N 1 && all validFile (fromListV (sndV v))
      name = listV [N 65,N 46,N 98]
      item = pairV name name
      wrap x = pairV (N 1) (listV [item,x,item])
      insert x = listV [N 97,x,N 98]
      fields x = [x, pairV x (listV [item]), pairV (N 1) x, wrap x,
                  wrap (pairV x name), wrap (pairV name x),
                  wrap (pairV (insert x) name), wrap (pairV name (insert x))]
      -- Test large scalar boundaries in element position only. A numeral
      -- used as a list is that many zero characters.
      edges = [55295,55296,57343,57344,1114111,1114112]
      inputs = concatMap fields (concatMap trees [0..7]) ++
               [wrap (pairV (insert (N n)) name) | n <- edges] ++
               [wrap (pairV name (insert (N n))) | n <- edges] ++
               [wrap item,wrap (pairV zeroV zeroV)]
  forM_ inputs $ \input -> do
    let b = Oracle.boundary input
        expected = pairV zeroV (if valid input then pairV zeroV (sndV input) else pairV (N 1) zeroV)
    unless (run b == expected && interp (cIR c) b == Right expected) $
      fail ("bundle disagreement on " ++ show input)
  putStrLn ("Checked " ++ show (length inputs) ++ " bundle requests")

width :: Natural -> Natural
width r = r `div` 5

tree :: [Natural] -> String
tree runs = "data Index = Part (List Nat) | Split Nat Index Index\nclasses =\n  " ++ build runs ++ "\n"
  where
    build xs | length xs <= 32 = "(Part " ++ show xs ++ ")"
             | otherwise = let (l,r) = splitAt (length xs `div` 2) xs
                           in "(Split " ++ show (sum (map width l)) ++ " " ++ build l ++ "\n  " ++ build r ++ ")"

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  [root] <- getArgs
  checkBundle
  let run name generate = do
        let dir = root </> name
            path = dir </> "Points.surface"
        checkIndex dir generate
        c <- compileFile path >>= either fail pure
        measure True path c
  run "single" (buckets . groups 32 width)
  run "two" (buckets . groups 12 fst . groups 24 width)
  run "demand" (buckets . groups 32 width)
  run "tree" tree

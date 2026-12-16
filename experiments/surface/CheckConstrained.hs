-- runghc -isrc experiments/surface/CheckConstrained.hs "$(cabal list-bin exe:newlang)"
module Main where

import Control.Monad (forM_, replicateM, unless)
import Core.Value (Val, listV, natV, pairV, parseVal, showVal)
import Data.List (isInfixOf)
import qualified Data.Set as S
import Numeric.Natural (Natural)
import System.Environment (getArgs)
import System.Exit (ExitCode(..))
import System.Process (readProcessWithExitCode)

-- Independent reference for Study.surface. Set.map orders the results and
-- removes duplicates. The unordered branch exposes only two numeric sums.
expected :: [Natural] -> Val
expected xs = foldr1 pairV [nums (S.toAscList input),lists,ordered,totals,natV 1]
  where
    input = S.fromList xs
    previous 0 = 0
    previous n = n-1
    number b = if b then 1 else 0
    nums = listV . map natV
    ps = S.toAscList (S.map previous input)
    bs = map number (S.toAscList (S.map even input))
    lists = pairV (nums (map previous xs)) (nums (map (number . even) xs))
    ordered = pairV (nums ps) (nums bs)
    totals = pairV (natV (sum ps)) (natV (sum bs))

main :: IO ()
main = do
  argv <- getArgs
  compiler <- case argv of
    [] -> pure "result/bin/newlang" -- private build in check.sh
    [path] -> pure path
    _ -> fail "expected an optional newlang executable"
  let file n = "experiments/surface/constrained/" ++ n ++ ".surface"
      run backend n cases = do
        (code,out,err) <- readProcessWithExitCode compiler ["run",file n,"--backend",backend]
                            (unlines (map fst cases))
        unless (code == ExitSuccess) (fail err)
        unless (length (lines out) == length cases) (fail (n ++ ": wrong output count"))
        forM_ (zip cases (lines out)) $ \((input,want),row) ->
          unless (parseVal row == Right want)
            (fail (unwords [n,backend,input,"expected",showVal want,"got",row]))
        putStrLn (unwords [n,backend,show (length cases),"passed"])
      samples = concat [replicateM k [0..3] | k <- [0..4]]
      traces a b = pairV (listV (map natV a)) (listV (map natV b))
  forM_ ["arena","interpreter"] $ \backend -> do
    run backend "Study" [(show xs,expected xs) | xs <- samples]
    run backend "Counterexamples" [("0",traces [0] [0,0,0]),("1",traces [1,2,3] [3,2,1])]
  forM_ [("BadFunctor","abstract#"),("BadOrder","checking law wrong"),
         ("BadFold","does not supply CommutativeMonoid"),
         ("BadObservation","unknown or private name elements"),
         ("BadResult","cannot unify Bool with Nat"),("BadReuse","cannot unify Bool with Nat")] $
    \(n,why) -> do
      (code,_,err) <- readProcessWithExitCode compiler ["check",file n] ""
      unless (code == ExitFailure 1 && why `isInfixOf` err)
        (fail (n ++ " expected rejection mentioning " ++ why ++ ", got " ++ show (code,err)))
      putStrLn (n ++ " rejected")

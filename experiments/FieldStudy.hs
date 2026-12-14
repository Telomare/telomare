module FieldStudy where

import Arena
import CollectionBound
import Control.Monad (forM_,unless)
import Core.Cost
import Core.Report hiding (layout,fields)
import Core.Term
import Core.Value
import Data.List (intercalate)
import FieldGC
import qualified Main as B
import StaticGC
import StaticStudy (Trial(..),trialWith,graphFor,checkPrefixes)
import System.IO

-- State (remaining,accumulator). Include a stop on an empty suffix.
transfer :: Term
transfer = Pair Fst (Pair Snd Zero) >>> Repeat
  (cond Fst (stop Id) (go (Pair (Fst >>> Snd) (Pair (Fst >>> Fst) Snd))))

swapFields :: Term
swapFields = Pair Fst (Pair Snd one) >>> Repeat (go swap)

report :: String -> String -> Int -> Term -> Val -> IO ()
report name model limit t x = do
  let graph = graphFor t
      run = trialWith (fields (Just x))
  Trial u a _ g units b est r <- run OnFull 512 limit graph x
  Trial _ a' l k _ _ _ r' <- run EveryAllocation 512 limit graph x
  let old = estimate 512 4 u (fromIntegral limit) graph
      blind = fields Nothing 512 4 u (fromIntegral limit) graph
  unless (a == a' && k == a && r == Right () && r' == r &&
          a <= attempts blind && l <= survivors blind) (fail (show (name,r,r',blind)))
  putStrLn (intercalate "," ([name,model] ++ map show
    [u,attempts old,attempts blind,attempts est,a,survivors old,survivors blind,
     survivors est,l,passes b,g,total b,units]))

-- Keep the two schedules independent and exercise both directions of
-- the terminal branch. Include a fresh head that must never be free.
stress :: Term -> IO ()
stress reverseStep = do
  let big = 2^(100::Int)
      inputs = [listV (replicate 12 (N 1)),listV (replicate 8 (N big)),
                listV (cyclePrefix 18),listV (replicate 10 (N 0)),N 0]
      cyclePrefix n = take n (cycle [N 0,N 2,pairV oneV oneV])
      oneV = N 1
      finish = stop Snd
      fresh = Pair Fst (Pair Snd Zero) >>> Repeat
        (cond Fst finish (go (Pair (Fst >>> Snd) (Pair (Pair one Fst) Snd))))
      flipped = Pair Fst (Pair Snd Zero) >>> Repeat
        (cond (Fst >>> bool) (go (Pair (Fst >>> Snd) (Pair (Fst >>> Fst) Snd))) finish)
      jobs x = (reverseStep,B.boundary x) :
        [(t,pairV (N n) x) | t <- [transfer,fresh,flipped],n <- [0,1,9,32,128,129]]
      capacities = [32,48,96,256]
      limits = [12,99,10000]
  forM_ inputs $ \x -> forM_ (jobs x) $ \(t,v) ->
    forM_ capacities $ \c -> forM_ limits $ \k -> do
      let run m = trialWith (fields (Just v)) m c k (graphFor t) v
      Trial _ a _ g _ _ _ r <- run EveryAllocation
      Trial _ a' _ _ _ _ _ r' <- run OnFull
      unless (a == a' && r == r' && g >= a && g <= a+1) (fail (show (v,c,k,r,r')))
  hPutStrLn stderr (show (sum (map (length . jobs) inputs)*length capacities*length limits)
                    ++ " paired transfer checks passed")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  let extra = [transfer,swapFields,Repeat (go (Pair Fst Snd)),Repeat (stop Snd)]
  checkPrefixes (fields . Just) extra
  checkPrefixes (const (fields Nothing)) extra
  putStrLn "program,model,occupied,old_attempts,graph_attempts,input_attempts,actual_attempts,old_live,graph_live,input_live,peak_live,pass_bound,passes,work_bound,work"
  forM_ [8,32,64,128,129] $ \n -> do
    let x = pairV (N n) (listV (replicate (fromIntegral n) oneV))
        oneV = N 1
    report ("move" ++ show n) "core" 10000 transfer x
  report "swap" "core" 10000 swapFields (pairV (N 1024) (N 5))
  forM_ (drop 2 B.cases) $ \(name,source,input,_) -> do
    t <- source
    if name == "reverse" then stress t else pure ()
    let size = case name of
          "reverse" -> 64
          "sum" -> 32
          "gcd" -> 8
          _ -> 7
        x = B.boundary (input size)
    report name "step" 2000000 t x
    forM_ [Reference,Digits] $ \m ->
      report name (modelName m) 2000000 (predictionTerm (predictorFor m Standard t)) x

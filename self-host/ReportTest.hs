module Main (main) where

import Control.Monad (forM_, unless)
import Data.Either (isLeft)
import System.Environment (getArgs)
import Core.Cost (Model(Digits), Cost(..), measureFresh)
import Core.Eval (evalWith, inheritedSpace)
import Core.Opt (simplify)
import Core.Report
import Core.Text (dagSize, printTerm)
import Core.Value
import CoreReply
import StepChecks
import Surface.Compile (Compiled, cStep, cIR)
import Surface.Interp (interp)
import Surface.Syntax (noPos)

-- Iter 0 and Comp 0 5 have the same hash. Revisit both after inserting
-- other nodes, and check the exact indices and first-occurrence order.
checkIndex :: IO ()
checkIndex = do
  client <- loadClient "self-host/ReportIndex.surface"
    [ "import Core", "import ReportIndex"
    , "add (ids,t) node = case recordNode node t of (i,u) -> (i:ids,u)"
    , "step _ ="
    , "  let nodes = [Id,Zero,Fst,Snd,Pair 2 3,Iter 0,Comp 0 5,Iter 1,Iter 0,Comp 0 5,Zero,Pair 2 3]"
    , "  in case foldl add ([],reportTable) nodes of"
    , "    (ids,t) -> case finishReport (6,t) of"
    , "      Program root rows -> (0,(reverse ids,root,map row rows))" ]
  let row k args = record noPos k (listV (map N args))
      rows = [row 0 [],row 1 [],row 2 [],row 3 [],row 5 [2,3],row 6 [0],row 4 [0,5],row 6 [1]]
      ids = listV (map N [0,1,2,3,4,5,6,7,5,6,1,4])
  result <- runBoth client "report index" zeroV
  unless (result == pairV ids (pairV (N 6) (listV rows))) (fail "report index changed row numbers")

-- Compile each source through both newlang entry points. The step the
-- bootstrap emits can differ from what the seed emits for the same source.
type Runner = Compiled -> Val -> Either String Val

compiler :: Runner -> FilePath -> IO (String -> IO Val)
compiler execute path = do
  loaded <- loadStep path
  let run = execute loaded
  pure $ \src -> case run (boundary (N 3) (request src)) of
    Right (P (N 0) output) -> pure output
    Right _ -> fail ("bad compiler state for " ++ src)
    Left err -> fail (path ++ " failed on " ++ src ++ "\n" ++ err)

main :: IO ()
main = do
  args <- getArgs
  -- Only the execution of the two bootstrap entry points changes. Both
  -- modes run the emitted Core predictors against the measured steps.
  execute <- case args of
    [] -> pure (\c -> Right . evalWith True (cStep c))
    ["--ir"] -> pure (interp . cIR)
    _ -> fail "usage: report-test [--ir]"
  checkIndex
  stepFor <- compiler execute "self-host/CoreMain.surface"
  reportFor <- compiler execute "self-host/ReportMain.surface"
  examples <- exampleSources
  let swapSource = "step (_, (s, i)) = (i, s)"
      values = [N 0,N 3,pairV (N 2) (N 1),listV [N 1,N 0,N 4]]
      -- Projecting from the result extends the loop's canonical chain.
      projected = unlines
        [ "step (_, (s,i)) = (i,snd (f (forest i) s))"
        , "f xs a = case xs of [] -> (a,a); x:ys -> f ys (extendTree a x)" ]
      twice = unlines
        [ "step (_, (s,i)) = (s,fst (snd (f (forest i) s)))"
        , "f xs a = case xs of [] -> (a,(a,a)); x:ys -> f ys x" ]
      fields = "step (_, (s,i)) = case forest (extendTree s i) of [] -> (i,s); x:xs -> (x,PackFix xs)"
      dropped = "step (_, (s,i)) = case forest (trimTree s i) of [] -> (i,s); x:xs -> (x,PackFix xs)"
      programs = reversePrograms ++ mapCallbacks ++ foldCallbacks ++ staticCallbacks ++ guardedMatches ++
                 shadowedProjections ++ projectedTails ++ guardedTails ++
                 ["step (_, (s,i)) = (nonempty (forest s),null (forest i))"] ++
                 [flippedFold 12, dropped, projected, fields, twice, swapSource, "step x = x", "step (_, (s,i)) = (emptyTree,s)",
                  "step (_, (s,i)) = (fewerChildren s i, fewerChildren i s)",
                  "step (_, (s,i)) = if fewerChildren s i then (i,s) else (s,i)" ] ++ map snd examples
  forM_ programs $ \src -> do
    stepReply <- stepFor src
    reply <- reportFor src
    let badReply stage err = fail (stage ++ " for " ++ src ++ "\n" ++ err)
    step <- either (badReply "step") pure (decodeStep stepReply)
    actual <- either (badReply "report") pure (decodeDigits reply)
    unless (isLeft (decodeStep reply) && isLeft (decodeDigits stepReply))
      (fail "confused step and report headers")
    let expected = reportTerm Digits Standard step
        count = length (fromListV reply) - 2
    unless (actual == expected && count == dagSize expected)
      (fail ("unexpected report for " ++ src ++ show (count,dagSize actual,dagSize expected)))
    unless (simplify actual == predictionTerm (predictor Digits Standard step))
      (fail ("simplified report differs for " ++ src))
    loaded <- either fail pure (parsePredictor
      ("-- newlang-cost 1 digits standard\n" ++ printTerm "cost" actual))
    let predict = evalWith True (predictionTerm loaded)
    forM_ [boundary s i | s <- values, i <- values] $ \input -> do
      result <- either fail pure (decodeReport Standard (predict input))
      let Cost work fresh = snd (measureFresh Digits step input)
      unless (lookupBound "time" result >= Just work &&
              lookupBound "space" result >= Just (inheritedSpace input + fresh))
        (fail (show (src,input,result)))
    unless (src /= swapSource || predict (boundary (N 2) (N 3)) == pairV (N 5) (N 12))
      (fail "swap report changed")
  forM_ ["step x = y","step x = ()","step x = let y = y in x",
         "step x = let bad = forest x in x","step x = (\\() -> x) x"] $ \src -> do
    stepReply <- stepFor src
    reply <- reportFor src
    unless (reply == stepReply) (fail ("diagnostic changed for " ++ src))
  putStrLn ("Matched " ++ show (length programs) ++ " reports on " ++ show (length values ^ (2 :: Int)) ++ " boundaries each")

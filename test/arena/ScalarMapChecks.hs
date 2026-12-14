module ScalarMapChecks (checks) where

import qualified Backend.Arena as A
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Session as S
import BoundaryChecks (prepareTerm,sourceFor)
import Control.Monad (forM_,unless,when)
import Core.Text (parseTerm,printTerm)
import Data.IORef
import Surface.Compile (compileFile,cStep)

-- The public API selects the optimization. The internal plain session
-- executes the same tape without it. A matched map always enters a loop
-- on the plain path, so activeFuel distinguishes successful fast paths.
checks :: IO ()
checks = forM_ ["add","less","square","chain","composed","five","mixed","shared","reuse"] $ \name -> do
  term <- cStep <$> (compileFile ("test/cases/ok_map_" ++ name ++ ".nl") >>= either fail pure)
  saved <- either fail pure (parseTerm (printTerm "step" term))
  let tape = prepareTerm term
      normal = A.defaultLimits { A.cells = 4096, A.parseSlots = 1024 }
      run program limits records = do
        let seed = sourceFor "[5,6]"
            bounds = B.Limits (A.cells limits) (A.bankWords limits) (A.inputBytes limits)
                       (A.parseSlots limits) (A.outputBytes limits)
        fast <- seed >>= A.openSeeded limits program >>= either (fail . show) pure
        src <- seed
        plain <- S.initialize S.Deferred M.OnFull bounds (A.instructions limits) tape (Just src)
                   >>= either (fail . show) pure
        forM_ records $ \(input,hit) -> do
          let capture advance depth = do
                source <- sourceFor input
                buf <- newIORef []
                result <- advance source (\c -> modifyIORef' buf (c:)) (pure ())
                output <- readIORef buf
                pure (either (Left . show) (Right . depth) result,output)
          (actual,out) <- capture (A.advance fast) (A.activeFuel . A.report)
          (expected,ref) <- capture (S.advance plain) (B.activeFuel . S.report)
          unless (out == ref && (case (actual,expected) of
              (Right d,Right depth) -> (d == 0) == hit && depth > 0
              (Left e,Left err) -> not hit && e == err
              _ -> False)) $
            fail (show (name,input,limits,hit,actual,expected))
      program = A.prepare term
      values = if name == "five" then [0,1,2,1,0,2,1,0] else [0,1,7,8,9,3,0]
      input n = show (take n (cycle (values :: [Int])))
      small = input 7
      eligible = name `notElem` ["shared","reuse"]
  run (A.prepare saved) normal [(small,eligible)]
  run program normal [(input n,eligible) | n <- [1..64]]
  when eligible $ do
    -- A late failing operation must leave the input intact for fallback,
    -- even when a comparison would hide the overflow in the final output.
    run program normal [("0",True),("12",True),(small,True),("[1,2,(3,4)]",False),
                        ("[1,2,18446744073709551616]",False),
                        ("[1,2,9223372036854775807]",name == "less"),
                        ("[2147483648]",name `elem` ["add","less"]),(small,True)]
    run program normal{A.instructions=100} [("18446744073709551616",False)]
    run program normal{A.instructions=1} [(small,False)]
    run program normal{A.cells=64} [(small,False)]
    run program normal{A.outputBytes=1} [(small,False),("0",True)]
    run program A.defaultLimits [(input 1024,True)]
  when (name == "five") $ run program normal [("[1,2,4]",False),("[1,2,0]",True)]

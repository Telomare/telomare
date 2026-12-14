module RecursiveChecks (checks) where

import qualified Backend.Arena as A
import BoundaryChecks (sourceFor)
import Control.Monad (forM_,unless)
import Core.Value (Val(N))
import Data.IORef
import qualified Data.Map as Map
import Surface.Compile
import Surface.Parser (parseModule)
import Surface.Prelude (preludeSource)

-- Compare a surface session to the same core term without metadata.
-- The recursion loop always enters on the tape, including base cases.
compareRuns :: Compiled -> A.Limits -> String -> [(String,Bool)] -> IO ()
compareRuns c limits seed inputs = do
  let open p = sourceFor seed >>= A.openSeeded limits p >>= either (fail . show) pure
      run h raw = do
        source <- sourceFor raw
        buf <- newIORef []
        result <- A.advance h source (\ch -> modifyIORef' buf (ch:)) (pure ())
        out <- readIORef buf
        pure (fmap (A.activeFuel . A.report) result,out)
  fast <- open (A.prepareCompiled c)
  tape <- open (A.prepare (cStep c))
  forM_ inputs $ \(raw,hit) -> do
    (actual,out) <- run fast raw
    (reference,expected) <- run tape raw
    unless (out == expected && case (actual,reference) of
        (Right d,Right depth) -> depth > 0 && (d == 0) == hit
        (Left e,Left err) -> e == err && not hit
        _ -> False)
      (fail (show (raw,limits,seed,hit,actual,reference,out,expected)))

limits :: A.Limits
limits = A.defaultLimits { A.cells = 256, A.parseSlots = 64, A.bankWords = 1 }

boundary :: Compiled -> Int -> Int -> IO ()
boundary c n cells = do
  (_,forecast) <- either (fail . show) pure (A.prepareForecast (cStep c))
  let cost = fromIntegral (A.dispatchInstructions (forecast (N 0) (N (fromIntegral n))))
  forM_ [(cells,cost,True),(cells-1,cost,False),(cells,cost-1,False)] $ \(k,f,hit) ->
    compareRuns c limits{A.cells=k,A.instructions=f} "0" [(show n,hit),("0",False),(show n,hit)]

compileBody :: String -> IO Compiled
compileBody body = either fail pure $ do
  prelude <- parseModule "<prelude>" preludeSource
  m <- parseModule "test.nl" (unlines ["work n decreasing n","work n = " ++ body,
                                      "step (_, (s, i)) = (s, work i)"])
  compileLoaded (Loaded prelude (Map.singleton "test" m) "test")

checks :: IO ()
checks = do
  fib <- compileFile "test/cases/ok_fib.nl" >>= either fail pure
  spread <- compileFile "test/cases/ok_split.nl" >>= either fail pure
  compareRuns fib limits "0" ([(show n,n>=2) | n <- [0..18::Int]] ++
    [("(1,0)",False),("22",False),("20",True)])
  compareRuns fib limits "3" [("10",False)]
  compareRuns fib limits{A.outputBytes=1} "0" [("10",False),("5",True)]
  compareRuns spread limits "0" [(show n,n>=2) | n <- [0..65::Int] ++ [1027,4096]]
  -- A public record update must invalidate the previous plan.
  compareRuns fib{cStep=cStep spread} limits "0" [("9",False)]
  boundary fib 20 41
  boundary spread 4096 27
  reverseFib <- compileBody "if n < 2 then n else work (n - 2) + work (n - 1)"
  boundary reverseFib 20 23
  twins <- compileBody "if n < 2 then n else work (n - 1) + work (n - 1)"
  boundary twins 15 31
  constant <- compileBody "if n < 3 then 4 else 2 + work (n - 1) + work (n - 3)"
  boundary constant 24 47
  offset <- compileBody "if n < 17 then n else work (n - 1) + work (n - 17)"
  compareRuns offset limits "0" [("60",True),("63",False),("45",True)]
  thirds <- compileBody "if n < 3 then n else work (n - n / 3) + work (n / 3)"
  boundary thirds 34101 53
  productStep <- compileBody "if n < 2 then n else work (n - 1) * work (n - 2)"
  compareRuns productStep limits "0" [("8",False)]

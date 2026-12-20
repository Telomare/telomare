-- Compare the work list with the seed's recursive analysis on the
-- execution plans of steps emitted by the bootstrap compiler.
module Main (main) where

import Control.Monad (forM, forM_, unless)
import Data.List (intercalate, nub)
import qualified Data.Set as S

import Core.Demand (Plan(..), inferGroup)
import Core.Library (Code(..), Prim(..), compile)
import Core.Value
import CoreReply (decodeStep)
import StepCases (valid)
import StepChecks (boundary, loadClient, loadStep, request)
import Surface.Compile (cIR)
import Surface.Interp (interp)

bodies :: Code -> [Code]
bodies (KRepeat body) = body : bodies body
bodies (KSeq cs) = concatMap bodies cs
bodies (KPair a b) = bodies a ++ bodies b
bodies _ = []

binary :: String -> String -> String -> String
binary name a b = "(" ++ name ++ " " ++ a ++ " " ++ b ++ ")"

flow :: Code -> String
flow KZero = "Clear"
flow KFst = "TakeFirst"
flow KSnd = "TakeSecond"
flow (KPrim PAdd) = "addFlow"
flow (KPrim PMonus) = "monusFlow"
flow (KPrim PLt) = "lessFlow"
flow (KSeq []) = "Pass"
flow (KSeq cs) = foldr1 (binary "Sequence") (map flow cs)
flow (KPair a b) = binary "Split" (flow a) (flow b)
flow (KRepeat h) = "(Repeat " ++ flow h ++ ")"
flow (KPrim p) = error ("unsupported primitive " ++ show p)

expected :: Code -> Val
expected body = case inferGroup True body of
  Nothing -> zeroV
  Just (Plan n pins) -> listV [if S.member i pins then N 1 else N 0 | i <- [1..n]]

main :: IO ()
main = do
  step <- loadStep "self-host/CoreMain.surface"
  examples <- mapM readFile ["examples/surface/SumList.surface","examples/surface/Uncons.surface",
                            "examples/surface/ResetCounter.surface"]
  loops <- fmap (nub . concat) $ forM (examples ++ valid) $ \src -> do
    let input = boundary zeroV (request src)
    t <- either fail pure (interp (cIR step) input >>= decodeStep . sndV)
    pure (bodies (compile True t))
  client <- loadClient "self-host/ReportOrigins.surface"
    [ "import ReportDemand", "import ReportOrigins"
    , "answer Nothing = [9]"
    , "answer (Just NoGroup) = []"
    , "answer (Just (Group pins)) = map (\\b -> if b then 1 else 0) pins"
    , "terms = [" ++ intercalate "," (map flow loops) ++ "]"
    , "step (_,(_,i)) = (0,map (\\t -> answer (inferGroup (forest i) t)) terms)" ]
  forM_ [0,4096] $ \fuel -> do
    r <- either fail pure (interp (cIR client) (boundary zeroV (N fuel)))
    let actual = fromListV (sndV r)
        want (KPair KZero _) = zeroV
        want body = if fuel == 0 then listV [N 9] else expected body
    unless (length actual == length loops) (fail "wrong number of plans")
    forM_ (zip loops actual) $ \(p,v) ->
      unless (want p == v) (fail (show (fuel,p,showVal (want p),showVal v)))
  putStrLn ("Checked " ++ show (length loops) ++ " distinct loop bodies")

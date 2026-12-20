module Main (main) where

import Control.Monad (forM_, unless, when)
import qualified Data.Map as M
import Data.List (intercalate)
import Numeric.Natural (Natural)
import System.Environment (getArgs)
import System.IO (BufferMode(..), hSetBuffering, stdout)

import Core.Eval (eval, evalWith)
import Core.Value
import CoreReply (decodeStep)
import StepChecks (boundary, loadClient, loadStep, request, runBoth)
import Surface.Compile (Compiled, cIR, cStep, compileLoaded, fromSources)
import Surface.Interp (interp)
import Surface.Parser (parseTyped)

source :: String -> String
source expr = "step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = " ++ expr

seed :: String -> Either String Compiled
seed src = do
  m <- parseTyped "Input.surface" src
  (loaded,_) <- fromSources (M.singleton "Input" m) "Input"
  compileLoaded loaded

-- Different heads make suffixes observable even when they have the same length.
inputs :: [(Natural,[Val])]
inputs = [(n,take k stream) | n <- [0..5], k <- [0..9],
          stream <- [repeat zeroV,cycle [N 3,pairV (N 3) (N 1),N 1,zeroV]]]

type Oracle = Natural -> [Val] -> [Val]

offsetExpr :: String
offsetExpr = "if length xs >= n + 1 then keep n (tail xs) else xs"

cases :: [(String, String, Natural, Maybe Oracle)]
cases =
  [ good "baseline" (guarded "n < length xs") keep
  , good "offset" offsetExpr keep
  , good "optional" "if length xs >= n + 1 then keep n (tailOrEmpty xs) else xs" keep
  , good "commuted" (guarded "1 + n <= length xs") keep
  , good "negated" (guarded "not (length xs <= n)") keep
  , good "swapped" "if length xs < n + 1 then xs else keep n (tail xs)" keep
  , good "double" "if length xs >= n + 2 then keep n (tail (tail xs)) else xs" (run 2 0)
  , good "double rewrite" "if length xs > n + 1 then keep n (tail (tail xs)) else xs" (run 2 0)
  , good "nested" "if nonempty xs then (if length (tail xs) > n then keep n (tail (tail xs)) else xs) else xs" (run 2 0)
  , good "changing" "if length xs >= n + 1 then keep (n+1) (tail xs) else xs" (run 1 1)
  , good "pattern" "case xs of [] -> xs; _:ys -> keep n ys" (const (const []))
  , good "coverage" "if length xs >= n + 1 then (case xs of _:ys -> keep n ys) else xs" keep
  , good "total" "if length (tailOrEmpty xs) >= 1 then keep n (tail (tail xs)) else xs" (const (run 2 0 0))
  , good "exit" "if nonempty xs then tail xs else xs" (const (drop 1))
  , bad "weak" (guarded "length xs >= n") 42
  , bad "second pop" "if length xs >= n + 1 then keep n (tail (tail xs)) else xs" 42
  , bad "unsafe guard" (guarded "length (tail xs) > n") 42
  , bad "uncovered" "case xs of _:ys -> keep n ys" 42
  , bad "unsafe exit" "if nonempty xs then keep n (tail xs) else tail xs" 42
  , bad "stalled" "if nonempty xs then keep n xs else xs" 24
  , bad "empty loop" "if length xs >= n then keep n (tailOrEmpty xs) else xs" 24
  , bad "wrong type" (guarded "xs > n") 51
  , bad "partial call" "keep n" 51
  , good "known first" "if n > 0 then (if length xs >= n then keep n (tail xs) else xs) else xs" positive
  , good "known later" "if length xs >= n then (if n > 0 then keep n (tail xs) else xs) else xs" positive
  , bad "weak later" "if length xs >= n then (if n > 0 then keep n (tail (tail xs)) else xs) else xs" 42
  , bad "sibling leak" "if length xs >= n then (if n > 0 then xs else tail xs) else xs" 42
  , bad "different rank" "if n < length xs then keep (n+1) xs else xs" 24
  ]
  where
    guarded test = "if " ++ test ++ " then keep n (tail xs) else xs"
    good name expr oracle = (name,expr,0,Just oracle)
    bad name expr code = (name,expr,code,Nothing)
    keep = run 1 0
    positive 0 xs = xs
    positive n xs = run 1 0 (n-1) xs
    run :: Int -> Natural -> Oracle
    run stride inc n xs
      | length xs >= fromIntegral n + stride = run stride inc (n+inc) (drop stride xs)
      | otherwise = xs

status :: Val -> Natural
status reply = case fromListV reply of
  N 0 : _ -> 0
  [N st,r] | st == 2 || st == 3, N k : _ <- drop 2 (fromListV r) -> k
  _ -> error ("unexpected reply " ++ showVal reply)

-- Inject bad loop plans below the front end. A constant amount of fuel
-- can work for small samples. A pop followed by a push can fool a check
-- at zero. Neither is a uniform bound.
checkPlans :: FilePath -> IO ()
checkPlans dir = do
  client <- loadClient (dir ++ "/Proof.surface")
    [ "import Proof"
    , "check fuel = case verify (Loop fuel (PackFix (Stop rank))) of"
    , "  Left Short -> 0"
    , "  Right _ -> 1"
    , "  _ -> 2"
    , "step _ = (0,map check [rank,Path ZeroSlot 0 99,Path Focus 1 1,Path Counter 0 1,Path Focus 0 1,Path Focus 1 2])" ]
  out <- runBoth client "fuel" zeroV
  unless (out == listV (map N [0,0,0,0,1,1])) (fail ("fuel checks " ++ showVal out))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  (dir:args) <- getArgs
  checkPlans dir
  proof <- loadStep (dir ++ "/ProofMain.surface")
  bootstrap <- loadStep "self-host/CoreMain.surface"
  let compile c = sndV . either error id . interp (cIR c) . boundary zeroV . request
      compiled = sndV . evalWith True (cStep proof) . boundary zeroV . request
      current = compile bootstrap
      experiment = compile proof
      canonical = decodeStep (experiment (source offsetExpr))
  putStrLn "case | bootstrap | experiment | seed"
  forM_ cases $ \(label,expr,want,oracle) -> do
    let src = source expr
        actual = experiment src
        baseline = current src
        reference = seed src
    putStrLn (intercalate " | " [label,show (status baseline),show (status actual),either (const "no") (const "yes") reference])
    unless (status actual == want) (fail (src ++ "\n" ++ take 120 (showVal actual)))
    unless ((status baseline == 0) == (want == 0)) (fail (src ++ " bootstrap verdict"))
    when ("--core" `elem` args) $
      unless (compiled src == actual) (fail (label ++ " differs through compiler Core"))
    when (label == "weak") $
      unless (take 2 (fromListV (fstV (sndV actual))) == [N 2,N 44]) (fail (showVal actual))
    when (label `elem` ["known first","known later","different rank"]) $
      either (putStrLn . last . lines) (const (pure ())) reference
    forM_ oracle $ \answer -> do
      term <- either fail pure (decodeStep actual)
      production <- either fail pure (decodeStep baseline)
      when (label `elem` ["optional","commuted","swapped","coverage"]) $
        unless (canonical == Right term) (fail (label ++ " changed Core after erasure"))
      when (label `notElem` ["known first","known later"]) $
        either fail (const (pure ())) reference
      forM_ inputs $ \(n,xs) -> do
        let input = boundary (N n) (listV xs)
            output = pairV zeroV (listV (answer n xs))
        forM_ [term,production] $ \program ->
          unless (eval program input == output) (fail (label ++ " disagrees with oracle on " ++ show input))
        forM_ reference $ \c -> unless (interp (cIR c) input == Right output) (fail (label ++ " disagrees with seed"))
  -- Sweep both sides of the safety boundary independently. Too few
  -- cells must be rejected even if dropping on zero would give a result.
  forM_ [1..4] $ \pops -> forM_ [0..4] $ \offset -> do
    let suffix = iterate (\x -> "(tail " ++ x ++ ")") "xs" !! pops
        src = source ("if length xs >= n + " ++ show offset ++ " then keep n " ++ suffix ++ " else xs")
        actual = experiment src
        baseline = current src
        want = if pops <= offset then 0 else 42
    unless (all ((== want) . status) [actual,baseline]) (fail (src ++ " wrong threshold verdict"))
    when (want == 0) $ do
      terms <- traverse (either fail pure . decodeStep) [actual,baseline]
      forM_ inputs $ \(n,xs) -> do
        let input = boundary (N n) (listV xs)
            shrink ys | length ys >= fromIntegral n + offset = shrink (drop pops ys)
                      | otherwise = ys
        forM_ terms $ \term ->
          unless (eval term input == pairV zeroV (listV (shrink xs))) (fail (src ++ " wrong suffix"))
    when ("--core" `elem` args) $
      unless (compiled src == actual) (fail (src ++ " differs through compiler Core"))
  putStrLn ("passed " ++ show (length cases) ++ " examples, 20 threshold probes and 6 fuel probes")

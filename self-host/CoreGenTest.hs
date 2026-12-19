module Main (main) where

import Control.Monad (foldM_, forM_, unless, when)
import Data.Either (isLeft)
import qualified Data.Map as M
import System.Environment (getArgs)

import qualified Backend.Arena as Arena
import Core.Eval (eval, evalWith)
import Core.Library (addT, ltT)
import Core.Term
import Core.Text (dagSize, parseTerm, printTerm)
import Core.Value
import CoreReply (decodeStep)
import StepCases (valid, invalid, unsupported)
import StepChecks
import Surface.Compile (Compiled, cIR, cStep, compileLoaded, fromSources)
import Surface.Interp (interp)
import Surface.Parser (parseTyped)
import Surface.Syntax (Pos(..), noPos)

swapSource, rightDeep, leftDeep, additions :: String
swapSource = "step (_, (s, i)) = (i, s)"
rightDeep = "step x = " ++ concat (replicate 128 "(x,") ++ "x" ++ replicate 128 ')'
leftDeep = "step x = " ++ replicate 128 '(' ++ "x" ++ concat (replicate 128 ",x)")
additions = "step (_, (s,i)) = (s," ++ concat (replicate 16 "extendTree s (") ++ "i" ++ replicate 16 ')' ++ ")"

-- Include trees whose node count differs from the length of the spine.
inputs :: [Val]
inputs = [boundary s i | s <- values, i <- values]
  where values = [zeroV, N 2, pairV (N 7) (N 1), pairV (N 1) (N 3), listV [N 3,N 1,N 4]]

checkProgram :: Compiled -> [(String,String)] -> String -> IO ()
checkProgram compiler examples src = do
  let example name = lookup name examples == Just src
      reset = example "reset"
  reply <- runBoth compiler src (request src)
  emitted <- either fail pure (decodeStep reply)
  when (src == directGuard) $ forM_ [mappedGuard,reversedGuard] $ \guarded -> do
    equivalent <- runBoth compiler guarded (request guarded) >>= either fail pure . decodeStep
    unless (equivalent == emitted) (fail ("changed the empty-list guard in " ++ guarded))
  -- The guard lets the bootstrap remove the empty parameter completely.
  when (src == lastChildFold) $ do
    guarded <- runBoth compiler emptyFold (request emptyFold) >>= either fail pure . decodeStep
    unless (guarded == emitted) (fail "guarded empty parameter changed foldl")
  let rows = drop 2 (fromListV reply)
  unless (length rows == dagSize emitted) (fail (src ++ " emitted duplicate or unused rows"))
  let file = printTerm "step" emitted
  unless (parseTerm file == Right emitted) (fail ("bad Core round trip for " ++ src))
  seed <- either fail pure $ do
    m <- parseTyped "Input.surface" src
    (loaded,_) <- fromSources (M.singleton "Input" m) "Input"
    compileLoaded loaded
  let exact = stagedArithmetic : guardedLambda : shadowedProjections ++ projectedTails ++ guardedTails
  when (src `elem` exact && emitted /= cStep seed)
    (fail (src ++ " differs from the equivalent seed Core\n" ++ file))
  -- The seed reconstructs whole input pairs. Direct projections agree
  -- on the step boundary but need not have the same syntax or cost.
  forM_ inputs $ \input -> do
    expected <- either fail pure (interp (cIR seed) input)
    when (src `elem` [directGuard,mappedGuard,reversedGuard]) $ do
      let state = fstV (sndV input)
          xs = sndV (sndV input)
      unless (expected == pairV state (if xs == zeroV then state else xs))
        (fail "wrong branch for the mapped list")
    when (src == guardedFold) $ do
      let state = fstV (sndV input)
          xs = sndV (sndV input)
      unless (expected == pairV state (fstV xs)) (fail "lost the guarded list in foldl")
    unless (eval emitted input == expected && evalWith True emitted input == expected &&
            evalWith True (cStep seed) input == expected)
      (fail (src ++ " disagrees on " ++ showVal input ++ " with " ++ file))
  when (src == identityMap || src == reverseInput) $ do
    forM_ [[],[5],[3,1,4],[1..128]] $ \xs -> do
      let children = listV (map N xs)
          expected = if src == reverseInput then listV (map N (reverse xs)) else children
      unless (eval emitted (boundary (N 7) children) == pairV (N 7) expected)
        (fail ("incorrect element order or length in " ++ src))
  when (example "sum") $ do
    unless (emitted == cStep seed) (fail ("unexpected list sum " ++ file))
    forM_ [[],[5],[3,1,4],replicate 128 1] $ \xs -> do
      let result = eval emitted (boundary (N 7) (listV (map N xs)))
      unless (result == pairV (N 7) (N (sum xs))) (fail "incorrect list traversal")
  when (example "lastPair" || example "history") $ do
    let advance s (xs,next,previous) = do
          let result = eval emitted (boundary s (listV (map N xs)))
              out = if example "history" then pairV s (N previous) else N previous
          unless (result == pairV (N next) out) (fail ("incorrect pair from traversal in " ++ src))
          pure (fstV result)
    foldM_ advance zeroV [([],0,0),([5],5,0),([3,1,4],4,1),([],4,4)]
  when (example "uncons") $ do
    let i = Snd >>> Snd
        expected = cond i (Pair (Snd >>> Fst) Zero) (Pair (i >>> Fst) (i >>> Snd))
    unless (emitted == expected && emitted == cStep seed) (fail ("unexpected uncons " ++ file))
  when (src == swapSource) $ do
    unless (emitted == Pair (Comp Snd Snd) (Comp Snd Fst) && emitted == cStep seed)
      (fail ("unexpected swap " ++ file))
    let advance s i = eval emitted (boundary s i)
        first = advance zeroV (N 2)
        second = advance (fstV first) (N 3)
    unless (first == pairV (N 2) zeroV && second == pairV (N 3) (N 2))
      (fail "swap lost its saved state")
  when (src == "step x = x" && emitted /= Id) (fail "expected an empty path to emit id")
  when (example "counter" || example "helper" || reset || example "local") $ do
    let previous = if example "local" then cond positive Zero (Snd >>> Fst) else Snd >>> Fst
        total = Pair previous (Snd >>> Snd) >>> addT
        positive = Pair Zero (Comp Snd Snd) >>> ltT
        both = Pair total total
        expected = if reset then cond positive (Pair Zero Zero) both else both
        -- The seed saves total at runtime. The bootstrap substitutes it
        -- at both uses, sharing the code in the emitted table.
        seedTerm = if example "local" then Pair total Id >>> Pair Fst Fst else expected
    unless (emitted == expected && cStep seed == seedTerm) (fail ("unexpected counter " ++ file))
    let advance s (x,n) = do
          let result = eval emitted (boundary s x)
          unless (result == pairV (N n) (N n)) (fail "counter lost its saved state")
          pure (fstV result)
        afterZero = if reset || example "local" then 0 else 5
    foldM_ advance zeroV [(N 2,2),(N 3,5),(zeroV,afterZero),(N 4,afterZero+4),(pairV (N 7) (N 2),afterZero+7)]

checkReader :: IO ()
checkReader = do
  let header i = record (Pos "" 1 1) 7 (listV [N i])
      row k args = record noPos k (listV (map N args))
      table i rows = listV (zeroV : header i : rows)
      ident = row 0 []
      loop = row 6 [0]
  unless (decodeStep (table 1 [ident,loop]) == Right (Iter Id) &&
          decodeStep (table 0 [ident,loop]) == Right Id) (fail "ignored explicit root")
  forM_ [ zeroV, listV [N 2,header 0,ident], listV [zeroV,ident], table 0 []
        , table 1 [ident], table 0 [row 7 []], table 0 [row 0 [0]]
        , table 0 [row 5 [0]], table 0 [loop], table 0 [row 4 [1,1],ident]
        , table 0 [ident,row 6 []], table 0 [ident,row 5 [0,1]]
        , table 0 [ident,record noPos 6 (listV [pairV (N 1) zeroV])]
        ] $ \bad -> unless (isLeft (decodeStep bad)) (fail ("accepted " ++ showVal bad))

checkBudget :: IO ()
checkBudget = do
  client <- loadClient "self-host/Lower.surface"
    [ "import Lower", "import TypeCheck", "import Syntax", "import Resolve", "import Tokens"
    , "step (_,(_,i)) ="
    , "  let p = Pos 1 1"
    , "      x = PackFix (Local p (Binding p []))"
    , "      body = PackFix (RPair x x)"
    , "      def = Definition p \"step\" 1 (PackFix (PVar p \"x\")) body"
    , "      result = case checkModule [0,0,0,0,0] [def] of"
    , "        Left _ -> 1"
    , "        Right (_,checked) -> case lower (forest i) checked of"
    , "          Left OutOfFuel -> 4"
    , "          Left InvalidPrimitive -> 2"
    , "          Right _ -> 0"
    , "  in (0,(result,0))" ]
  forM_ [0..4] $ \n -> verify client ("budget " ++ show n) (N n) (if n < 3 then 4 else 0) zeroV

probeArena :: Term -> [(String,String)] -> IO ()
probeArena compiler examples = do
  (program,forecast) <- either (fail . show) pure (Arena.prepareForecast compiler)
  session <- Arena.open Arena.defaultLimits program >>= either (fail . show) pure
  let samples = examples ++ [("swap",swapSource),("16 additions",additions),
                 ("right",rightDeep),("left",leftDeep)]
  forM_ samples $ \(label,src) -> do
    let input = request src
        count = Arena.dispatchInstructions (forecast zeroV input)
    result <- Arena.advanceVal session input
    case result of
      Left err -> putStrLn (label ++ " hit " ++ show err ++ " at forecast " ++ show count)
      Right (output,step) -> do
        unless (Arena.statePairs step == 0 &&
                pairV zeroV output == evalWith True compiler (boundary zeroV input))
          (fail (label ++ " disagrees in the arena"))
        putStrLn (label ++ " matched at " ++ show count ++ " forecast instructions")

main :: IO ()
main = do
  checkReader
  checkBudget
  compiler <- loadStep "self-host/CoreMain.surface"
  examples <- exampleSources
  let cases = map snd examples ++ guardedMatches ++ valid ++ shadowedProjections ++ projectedTails ++ guardedTails ++
              [leftDeep, additions, "step x = ((x,()),(x,()))", "step (_, (s,i)) = ((s,i),(s,i))"]
      check = verify compiler
  forM_ cases (checkProgram compiler examples)
  forM_ invalid $ \(src,_,p,k,payload) -> check src (request src) 2 (listV [record p k payload])
  check "invalid request" zeroV 1 zeroV
  check "unbound" (request "step x = y") 2 (listV [record (Pos "" 1 10) 14 (text "y")])
  check "unsupported" (request "step x = 1") 3 (listV [record (Pos "" 1 10) 0 (listV [N 2,N 1])])
  forM_ unsupported $ \(src,p,k,payload) -> check src (request src) 3 (listV [record p k payload])
  let expanded = "dup x = (x,x); step x = " ++ concat (replicate 12 "dup (") ++ "x" ++ replicate 12 ')'
  check "specialized tree bound" (request expanded) 4 zeroV
  let shared = "step x = let v0 = x" ++ concat
        ["; v" ++ show (i+1) ++ " = (v" ++ show i ++ ",v" ++ show i ++ ")" | i <- [0..11 :: Int]]
        ++ " in v12"
  check "local value expansion bound" (request shared) 4 zeroV
  putStrLn ("Executed " ++ show (length cases) ++ " generated steps on " ++ show (length inputs)
            ++ " boundaries each. Compiler Core tree size " ++ show (termSize (cStep compiler)))
  args <- getArgs
  when ("--arena" `elem` args) (probeArena (cStep compiler) examples)

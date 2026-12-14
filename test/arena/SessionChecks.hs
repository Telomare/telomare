module SessionChecks (loadStep, call, accept, inputT, stateT, regression, rollbackWith, stress) where

import Backend.Arena.Machine
import MachineChecks (build)
import Backend.Arena.Boundary
import BoundaryChecks (sourceFor)
import Control.Exception (IOException,try)
import Control.Monad (forM_,unless,when)
import Core.Eval
import Core.Library
import Core.Term
import Core.Text
import Core.Value
import Data.IORef
import Data.List (isSuffixOf)
import Backend.Arena.Session
import Surface.Compile
import System.Exit
import System.IO
import System.IO.Error (ioeGetErrorString)

loadStep :: FilePath -> IO Term
loadStep path
  | ".nl" `isSuffixOf` path = compileFile path >>= either die (pure . cStep)
  | otherwise = readFile path >>= either die pure . parseTerm

session :: Mode -> Limits -> Term -> IO Session
session mode limits t = open mode limits 1000000 (flatten (build (compile True t))) >>= either (die . show) pure

call :: Session -> String -> IO (Either Failure Step,String)
call h s = do
  source <- sourceFor s
  out <- newIORef []
  finishes <- newIORef (0 :: Int)
  result <- advance h source (\c -> modifyIORef' out (c:)) (modifyIORef' finishes (+1))
  str <- reverse <$> readIORef out
  count <- readIORef finishes
  case result of
    Left err -> unless (null str && count == 0) (fail (show (s,err,str,count)))
    Right info -> unless (count == 1 && length str == emitted (report info))
                    (fail (show (s,info,str,count)))
  pure (result,str)

accept :: Session -> String -> String -> IO Step
accept h s want = do
  (r,text) <- call h s
  case r of
    Right info | text == want -> pure info
    _ -> fail (show (s,want,text,r))

reject :: Session -> String -> Failure -> IO ()
reject h s e = do
  (r,text) <- call h s
  case r of
    Left err | err == e && null text -> pure ()
    _ -> fail (show (s,e,text,r))

stateT,inputT :: Term
stateT = Snd >>> Fst
inputT = Snd >>> Snd

compareSteps :: Mode -> Term -> [Val] -> IO ()
compareSteps mode t inputs = do
  host <- session mode (Limits 512 8 2048 128 4096) t
  let runStep = evalWith True t
      walk _ [] = pure ()
      walk s (i:is) = do
        let x = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)
            y = runStep x
        _ <- accept host (showVal i) (showVal (sndV y))
        walk (fstV y) is
  walk zeroV inputs

regression :: IO ()
regression = do
  counter <- loadStep "examples/counter.nl"
  rev <- loadStep "test/cases/ok_local_rev.nl"
  tree <- loadStep "examples/tree.nl"
  let mixed = [zeroV,N 1,N 9,N (2^(128::Int)),listV [N 3,N 0,N 1],pairV (N 2) (N 5)]
      tasks = [(counter,map N [1..100]),(rev,concat (replicate 10 (map (\x -> listV [x,N 1]) mixed))),
               (tree,map N [6,2,3,4,1,8,5,0]),(Pair inputT Fst,concat (replicate 10 mixed)),
               (Pair inputT inputT,mixed),(Pair Zero inputT,mixed),(Id,mixed),
               (Pair Zero Zero,mixed)]
  forM_ [EveryAllocation,OnFull] $ \m -> forM_ tasks (uncurry (compareSteps m))
  -- A private fuel replacement must never escape through an alias retained
  -- as session state. The following step emits the previous input fuel.
  let keep = Pair (inputT >>> Fst) (Pair stateT (inputT >>> Repeat (Pair Id Snd)))
      fuels = [pairV (N (2^k+17)) (N 9) | k <- [65,127,193,255::Int]]
  compareSteps OnFull keep (concat (replicate 3 fuels))
  reusedParser
  hPutStrLn stderr (show (2*sum (map (length . snd) tasks)) ++ " sequential comparisons passed")

-- Leave old addresses and delimiters in every slot, then restart at zero
-- after both normal completion and interrupted or refused parses.
reusedParser :: IO ()
reusedParser = do
  let limits = Limits 128 2 256 4 256
      echo = Pair stateT inputT
      tape = flatten (build (compile True echo))
      power b = 2 ^ (b :: Int) :: Integer
      wide = show (power 127)
  seed <- sourceFor ("[1,2," ++ wide ++ "]")
  h <- initialize Deferred OnFull limits 100 tape (Just seed) >>= either (fail . show) pure
  let checkPeak input want peak = do
        info <- accept h input want
        unless (parserPeak (report info) == peak) (fail ("parser peak " ++ input))
  checkPeak "[1,2,3]" "[1, 2, 3]" 4
  reject h ("[" ++ wide ++ ",2,3,4]") ParseStackFull
  reject h ("[" ++ wide ++ ",[") InvalidSyntax
  partial <- sourceFor ("[" ++ wide ++ ",[1,")
  let interrupt = partial >>= maybe (ioError (userError "partial")) (pure . Just)
  interrupted <- try (advance h interrupt (const (fail "unexpected output")) (fail "unexpected finish"))
  case interrupted of
    Left err | ioeGetErrorString err == "partial" -> pure ()
    _ -> fail (show interrupted)
  forM_ [0,1,9,10,99,100] $ \n -> checkPeak (show (n::Int)) (show n) 1
  forM_ [32,63,64,127] $ \b -> forM_ [-1,0,1] $ \offset -> do
    let s = show (power b + offset)
    checkPeak ("000" ++ s) s 1
    checkPeak ("[" ++ s ++ ",1]") ("[" ++ s ++ ", 1]") 3
  reject h (show (power 128)) ScratchExhausted
  checkPeak "0" "0" 1
  empty <- session OnFull limits{parseSlots=0} echo
  reject empty "0" ParseStackFull

rollbackWith :: Policy -> IO ()
rollbackWith policy = do
  let limits = Limits 32 2 16 6 10
      echo = Pair inputT (cond inputT stateT inputT)
  h <- openWith policy EveryAllocation limits 1000000 (flatten (build (compile True echo))) >>= either (die . show) pure
  let old = "[1, 2]"
  _ <- accept h old old
  reject h "[3," InvalidSyntax
  reject h (replicate 20 '1') InputLimit
  reject h "[1,2,3,4,5,6]" ParseStackFull
  reject h "12345678901" OutputLimit
  _ <- accept h "0" old
  callbackFailures policy h old
  let expansion = Pair (Pair one Zero) inputT >>> addT
  let expandStep = Pair inputT (cond inputT stateT expansion)
  g <- openWith policy EveryAllocation limits 1000000 (flatten (build (compile True expandStep))) >>= either (die . show) pure
  _ <- accept g "1" (showVal (pairV zeroV (pairV (N 1) zeroV)))
  reject g "1000" Exhausted
  _ <- accept g "0" "1"
  let spin = Pair inputT (Pair inputT stateT >>> Repeat (go Id))
      bounded k t = openWith policy OnFull limits k (flatten (build (compile True t))) >>= either (die . show) pure
  timed <- bounded 50 spin
  _ <- accept timed "3" "0"
  reject timed "999999999999" InstructionLimit
  _ <- accept timed "1" "3"
  exact <- bounded 1 Id
  _ <- accept exact "1" "2"
  none <- bounded 0 Id
  reject none "1" InstructionLimit
  hPutStrLn stderr (show policy ++ " rollback checks passed")

-- Interrupt after parsing a pair, after two accepted characters, or at
-- acknowledgement. The sink's visible prefix survives a state rollback.
data Fault = ReadFault | WriteFault | FinishFault deriving (Eq,Show)

callbackFailures :: Policy -> Session -> String -> IO ()
callbackFailures policy h old = forM_ cases $ \(fault,expected,acks) -> do
  _ <- accept h old old
  source <- sourceFor "[8,9]"
  bytes <- newIORef []
  finishes <- newIORef (0 :: Int)
  attempts <- newIORef (0 :: Int)
  let message = show (policy,fault)
      broken = do
        modifyIORef' attempts (+1)
        ioError (userError message)
      readOne = do
        next <- source
        if fault == ReadFault && next == Nothing then broken else pure next
      writeOne c = do
        seen <- readIORef bytes
        if fault == WriteFault && length seen == 2 then broken
          else writeIORef bytes (c:seen)
      finish = do
        modifyIORef' finishes (+1)
        when (fault == FinishFault) broken
  result <- try (advance h readOne writeOne finish) :: IO (Either IOException (Either Failure Step))
  case result of
    Left err | ioeGetErrorString err == message -> pure ()
    _ -> fail (show (message,result))
  trace <- (,,) <$> (reverse <$> readIORef bytes) <*> readIORef finishes <*> readIORef attempts
  unless (trace == (expected,acks,1)) (fail (show (message,trace)))
  -- Reading the old value also commits a reset. Check that the session
  -- remains usable before installing the next test's state.
  _ <- accept h "0" old
  _ <- accept h "0" "0"
  pure ()
  where
    cases = [(ReadFault,"",0),(WriteFault,"[8",0),(FinishFault,"[8, 9]",1)]

stress :: Policy -> Mode -> (String -> Int -> Step -> IO ()) -> IO ()
stress policy mode line = do
  let start limits t = openWith policy mode limits 1000000 (flatten (build (compile True t)))
                       >>= either (fail . show) pure
  let size = Fst >>> Fst
      dup = cond inputT (Pair Zero (Pair one size)) (Pair (Pair stateT stateT) size)
  h <- start (Limits 2048 4 8 4 100) dup
  forM_ [1..256::Int] $ \i -> do
    s <- accept h "1" (show (2^(i-1)-1::Integer))
    let sizeLimbs = if i < 64 then 0 else (i+63) `div` 64
    unless (statePairs s == min 1 (i-1) && retainedCells s == i-1+sizeLimbs)
      (fail (show (policy,i,s)))
    when (i `elem` [1,64,128,256]) (line "doubling" i s)
  reject h "1" ScratchExhausted
  reset <- accept h "0" (showVal (pairV (N 1) (N (2^(256::Int)-1))))
  unless (retainedCells reset == 0) (fail "reset retained data")
  line "reset" 257 reset
  -- Here all 127 shared pairs are fresh in a single step.
  let fanout = Pair inputT one >>> Repeat (go (Pair Id Id))
  fresh <- start (Limits 512 4 8 4 100) (Pair fanout size)
  initial <- accept fresh "127" "0"
  unless (statePairs initial == 127) (fail "shared traversal")
  line "fresh" 1 initial
  _ <- accept fresh "0" (show (2^(128::Int)-1::Integer))
  let item = "[1, 2, 3, 4, 5]"
  r <- start (Limits 16 2 32 8 32) (Pair inputT inputT)
  forM_ [1..10000::Int] $ \i -> do
    s <- accept r item item
    unless (retainedCells s == 5) (fail "unexpected retained set")
    when (i == 10000) (line "replace" i s)

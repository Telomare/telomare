module BoundaryChecks (prepareTerm, sourceFor, stream, tests, stress) where

import Backend.Arena.Machine
import MachineChecks (build)
import Backend.Arena.Boundary
import Control.Monad (forM_, when)
import Control.Monad.Trans.Except (runExceptT, throwE)
import Core.Eval
import Core.Library
import Core.Term
import Core.Value
import Data.IORef
import System.IO

prepareTerm :: Term -> Flat
prepareTerm = flatten . build . compile True

sourceFor :: String -> IO (IO (Maybe Char))
sourceFor str = do
  ref <- newIORef str
  pure $ do
    xs <- readIORef ref
    case xs of
      [] -> pure Nothing
      c:cs -> writeIORef ref cs >> pure (Just c)

stream :: Mode -> Limits -> Flat -> IO (Maybe Char) -> (Char -> IO ()) -> IO (Either Failure Report)
stream mode limits flat source sink = runExceptT $ do
  let n = cells limits
      w = bankWords limits
      d = parseSlots limits
  when (inputBytes limits < 0 || outputBytes limits < 0 || d < 0 || d > maxBound `div` 8)
    (throwE InvalidCapacity)
  a <- vm (startBoundary mode n w flat)
  parser <- newParser limits
  (x,bytes,high) <- parseWith parser a source
  (v,stats,depth) <- vm (dispatchWithin Nothing flat a x)
  (total,seen) <- writeValue a limits v sink
  pure (Report bytes high total seen stats depth)

capture :: Limits -> Flat -> String -> IO (Either Failure Report,String)
capture limits flat input = do
  source <- sourceFor input
  buf <- newIORef []
  result <- stream EveryAllocation limits flat source (\c -> modifyIORef' buf (c:))
  str <- reverse <$> readIORef buf
  pure (result,str)

limits0 :: Limits
limits0 = Limits 128 16 2048 256 8192

reject :: Failure -> Limits -> Flat -> String -> IO ()
reject expected limits flat input = do
  (result,out) <- capture limits flat input
  case result of
    Left err | err == expected && null out -> pure ()
    _ -> fail (show (expected,result,take 30 out))

tests :: IO ()
tests = do
  let small = map N [0..3] ++ [P (N i) (N j) | i <- [1..3], j <- [0..2]]
      wide = 2^(512::Int)-1
      vals = N wide : [pairV a (pairV b c) | a <- small,b <- small,c <- small]
      samples = ["()","[]","[0, 0,]","(3,)","(0,0,3)"," ( 1 , 2, 0, ) ",
                 "\"\"","\"héλ🙂\"","\"a\\n\\\"b\"","[(),(2, 3),[4], \"xy\"]",
                 "(0," ++ show wide ++ ")","000123\n"] ++ map showVal vals
      terms = [Id,Snd,Pair Id Id,Pair (Pair Id one) (Pair Zero Id),Repeat (stop Id)]
  forM_ terms $ \t -> do
    let flat = prepareTerm t
    forM_ samples $ \input -> do
      x <- either fail pure (parseVal input)
      let expected = showVal (evalWith True t x)
          budget = length expected
      (result,out) <- capture limits0{outputBytes=budget} flat input
      case result of
        Right r | out == expected && emitted r == budget -> pure ()
        _ -> fail (show (input,t,expected,out,result))
      reject OutputLimit limits0{outputBytes=budget-1} flat input
  let ident = prepareTerm Id
  forM_ ["","(","[1","1]","(1,]","[1, ,3]","[1 2]","[1]0","\"unfinished","-1","1,2","[1,,]"] $
    reject InvalidSyntax limits0 ident
  -- Replacing an unshared numeral can reuse its cells. Crossing a limb
  -- boundary still requires space for the larger final representation.
  forM_ [(1,"(0,0,9223372036854775808)","9223372036854775810"),
         (2,"(0,18446744073709551615)","18446744073709551616")] $ \(n,s,want) -> do
    (res,out) <- capture limits0{cells=n} ident s
    case res of
      Right r | out == want && highWater (arenaStats r) == n -> pure ()
      _ -> fail (show (res,out))
  reject InputTooLarge limits0{cells=1} ident "(0,18446744073709551615)"
  reject ParseStackFull limits0{parseSlots=2} ident "[1,2]"
  reject InputTooLarge limits0{cells=1} ident "[1,2]"
  reject ScratchExhausted limits0{bankWords=1} ident "18446744073709551616"
  reject InputLimit limits0{inputBytes=5} ident "\"🙂\""
  (ok,_) <- capture limits0{inputBytes=6} ident "\"🙂\""
  case ok of
    Right r | consumed r == 6 -> pure ()
    _ -> fail "UTF-8 accounting"
  -- Arithmetic can use C+D together, producing a result wider than A.
  reject ScratchExhausted limits0{bankWords=1} (prepareTerm (Pair Id (Pair Id Id >>> mulT)))
    "18446744073709551615"
  hPutStrLn stderr (show (length terms * length samples) ++ " round trips and one-byte-short rejections passed")

-- Run the large cases without retaining source or output in the harness.
exercise :: (String -> Either Failure Report -> IO ()) -> String -> Limits -> Flat
         -> IO (Maybe Char) -> Either Failure Int -> IO ()
exercise observe label limits flat source expected = do
  counter <- newIORef (0::Int)
  result <- stream OnFull limits flat source (\_ -> modifyIORef' counter (+1))
  total <- readIORef counter
  case (result,expected) of
    (Left err,Left e) | err == e && total == 0 -> observe label result
    (Right r,Right n) | total == n && emitted r == n -> observe label result
    _ -> fail (show (label,expected,result,total))

stress :: (String -> Either Failure Report -> IO ()) -> IO ()
stress observe = do
  let ident = prepareTerm Id
      n = 20000
      limits = Limits (n+4) 2 (5*n+10) (2*n+4) (5*n+10)
  deep <- sourceFor (replicate n '(' ++ "1" ++ concat (replicate n ",1)"))
  exercise observe "deep" limits ident deep (Right (1+5*n))
  zeros <- sourceFor ("[" ++ concat (replicate n "0,") ++ "]")
  exercise observe "compressed" limits{cells=0} ident zeros (Right (length (show n)))
  let copies = prepareTerm (Repeat (go (Pair Id Id)))
      budget = 4*2^(16::Int)-2
  small <- sourceFor "(16,1)"
  exercise observe "shared" limits{outputBytes=budget} copies small (Right budget)
  huge <- sourceFor "(60,1)"
  exercise observe "shared-over" limits{outputBytes=1000000} copies huge (Left OutputLimit)
  huge2 <- sourceFor "(1000,1)"
  exercise observe "shared-1000" limits{outputBytes=maxBound} copies huge2 (Left OutputLimit)

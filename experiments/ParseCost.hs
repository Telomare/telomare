module ParseCost (main) where

import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Workspace as W
import BoundaryChecks (prepareTerm)
import Control.Monad (forM_, unless, void, replicateM_)
import Control.Monad.ST (stToIO)
import Core.Term (Term(Id))
import Data.IORef
import Data.List (intercalate)
import Main (bench,checked,reader)

-- Replay the parser's exact overflow digit and subsequent decimal chunks.
chunks :: String -> (Integer,[(Integer,Integer)])
chunks = start 0
  where
    start v [] = (v,[])
    start v (c:cs)
      | next < 2^(63::Int) = start next cs
      | otherwise = (v,(10,d):rest cs)
      where d = read [c]
            next = v*10+d
    rest [] = []
    rest cs = let (a,b) = splitAt 9 cs in (10^length a,read a):rest b

main :: IO ()
main = do
  let limits = B.Limits 65536 256 65536 256 65536
  heap <- checked $ B.vm (M.startBoundary M.OnFull 65536 256 (prepareTerm Id)) >>= B.st . M.limitSweeps
  parser <- checked (B.newParser limits)
  let reset = stToIO (M.reclaim heap [] >> M.beginStep heap)
      record label n bytes action = do
        times <- action
        putStrLn (intercalate "," ([label,show n,show bytes] ++ times))
  forM_ [(60,32),(256,32),(1024,1),(1024,8),(1024,32),(4096,8)] $ \(bits,count) -> do
    let token = show ((2::Integer)^(bits::Int)-7919)
        raw = "[" ++ intercalate "," (replicate count token) ++ "]"
        parse = reader raw >>= checked . B.parseWith parser heap
        tag = show bits
    reset
    (v,n,_) <- parse
    buf <- newIORef []
    _ <- checked (B.writeValue heap limits v (\c -> modifyIORef' buf (c:)))
    text <- reverse <$> readIORef buf
    let canonical = if count == 1 then "(" ++ token ++ ",0)" else raw
    unless (filter (/=' ') text == canonical && n == length raw) (fail tag)
    record ("parse" ++ tag) count n (bench (min 128 (32768 `div` (count*(1+(bits+63) `div` 64)))) reset (void parse))
    whenWide heap count token tag
  where
    whenWide heap count token tag = case chunks token of
      (_,[]) -> pure ()
      (prefix,nums) -> do
        let args = [(fromInteger f,fromInteger d) | (f,d) <- nums]
            convert = do
              M.loadBank heap W.A (fromInteger prefix)
              forM_ args $ \(factor,d) -> void (W.appendDecimal (M.work heap) factor d)
        v <- checked (B.vm (convert >> M.saveBank heap M.Loading W.A))
        buf <- newIORef []
        _ <- checked (B.writeValue heap (B.Limits 65536 256 65536 256 65536) v (\c -> modifyIORef' buf (c:)))
        text <- reverse <$> readIORef buf
        unless (text == token) (fail tag)
        times <- bench 32 (pure ()) (checked (B.vm (replicateM_ count convert)))
        putStrLn (intercalate "," (["convert" ++ tag,show count,show (count*length token)] ++ times))

module DecimalStudy (main) where

import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Machine as M
import BoundaryChecks (prepareTerm)
import Control.Monad (forM_, unless, void)
import Control.Monad.ST (stToIO)
import Core.Term (Term(Id))
import Data.IORef
import Data.List (intercalate)
import Main (bench,checked,reader)

main :: IO ()
main = do
  putStrLn "case,digits_and_punctuation,parse_ns,parse_bytes,write_ns,write_bytes"
  let p :: Int -> Integer
      p = (2^)
      wide = show (p 128-1)
  forM_ [("small","1234567"),("tag",show (p 63)),("gcdResult",show (p 64+1)),
         ("gcdInput","(" ++ wide ++ ", " ++ show (p 64+1) ++ ")"),
         ("wide",wide),("zeros","1" ++ replicate 90 '0'),
         ("1024",show (p 1024-1)),("4096",show (p 4096-1)),
         ("list","[" ++ intercalate ", " (replicate 16 wide) ++ "]")] $ \(name,raw) -> do
    let limits = B.Limits 65536 256 65536 256 65536
    heap <- checked $ B.vm (M.startBoundary M.OnFull 65536 256 (prepareTerm Id)) >>= B.st . M.limitSweeps
    parser <- checked (B.newParser limits)
    let parse = reader raw >>= checked . B.parseWith parser heap
    (v,n,_) <- parse
    let reset = stToIO (M.reclaim heap [v] >> M.beginStep heap)
        output sink = checked (B.writeValue heap limits v sink)
    ref <- newIORef []
    (len,_) <- output (\c -> modifyIORef' ref (c:))
    text <- reverse <$> readIORef ref
    unless (raw == text && len == n && n == length raw) (fail name)
    parsing <- bench 128 reset (void parse)
    reset
    -- Pair traversal marks must be cleared between independent writes.
    let write = do
          void (output (const (pure ())))
          whenPair heap v
    writing <- bench 128 reset write
    putStrLn (intercalate "," ([name,show n] ++ parsing ++ writing))
  where
    whenPair heap v | M.ordinary v = stToIO (M.clearMarks heap)
                    | otherwise = pure ()

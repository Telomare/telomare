import Control.Monad (forM_)
import Surface.Compile (checkFile)
import Surface.Typed (typedPrelude)
import System.Environment (getArgs)
import System.IO (hPutStrLn, stderr)

main :: IO ()
main = do
  hPutStrLn stderr "FILE Prelude"
  either fail (const (pure ())) (typedPrelude "Client")
  files <- getArgs
  forM_ files $ \file -> do
    hPutStrLn stderr ("FILE " ++ file)
    checkFile file >>= either fail (const (pure ()))

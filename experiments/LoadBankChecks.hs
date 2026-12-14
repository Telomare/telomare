-- Isolate the effect of a failed bank load. No program can inspect scratch,
-- but a caller must know whether the previous contents are still usable.
module LoadBankChecks (main) where

import Backend.Arena.Workspace
import Control.Monad (unless)
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Except (runExceptT)
import Data.Word

main :: IO ()
main = do
  w <- stToIO (new 2)
  let one x = load w A 1 (\v -> pure (v,0)) x
      next :: Word64 -> VM s (Word64, Word64)
      next p = pure (p+100,p-1)
      run f = stToIO (runExceptT f)
  initial <- run (one 7)
  failed <- run (load w A 2 next 2)
  after <- run (tiny w A)
  retry <- run (one 9 >> tiny w A)
  unless (initial == Right () && failed == Left ScratchExhausted && retry == Right (Just 9))
    (fail (show (initial,failed,retry)))
  print (failed,after,retry)

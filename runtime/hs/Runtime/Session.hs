-- | Portable sessions execute verified first-order code. A failed output
-- decoder leaves the previous state available for the next call.
module Runtime.Session (Session, open, advance) where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar)
import Runtime.Value
import Runtime.Image (Image, evaluate)

data Session = Session (Val -> Val) (MVar Val)

open :: Image -> IO Session
open program = Session (evaluate program) <$> newMVar zeroV

advance :: Session -> Val -> (Val -> Either e a) -> IO (Either e a)
advance (Session run cell) input decode = modifyMVar cell $ \state ->
  let reply = run (boundary state input)
  in case decode (sndV reply) of
    Left err -> pure (state,Left err)
    Right output -> let !next = fstV reply in pure (next,Right output)

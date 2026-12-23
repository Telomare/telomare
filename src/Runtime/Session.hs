-- | Portable sessions execute verified first-order code. A failed output
-- decoder leaves the previous state available for the next call.
module Runtime.Session (Session, open, advance) where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar)
import Runtime.Value
import Surface.Compile (Compiled)
import Surface.Image (prepare)

data Session = Session (Val -> Val) (MVar Val)

open :: Compiled -> IO Session
open program = Session (prepare program) <$> newMVar zeroV

advance :: Session -> Val -> (Val -> Either e a) -> IO (Either e a)
advance (Session run cell) input decode = modifyMVar cell $ \state ->
  let reply = run (boundary state input)
  in case decode (sndV reply) of
    Left err -> pure (state,Left err)
    Right output -> let !next = fstV reply in pure (next,Right output)

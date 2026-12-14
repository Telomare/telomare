module LoadBankStudy (main) where

import Backend.Arena.Boundary
import Backend.Arena.Machine
import Backend.Arena.Workspace (Bank(..))
import Control.Monad (forM_, unless)
import Core.Term (Term(Id))
import Data.Bits (bit)
import Data.IORef
import Data.List (intercalate)
import qualified Main as Profile
import BoundaryChecks (prepareTerm)

-- Time an existing arena chain. Check its full decimal value after timing.
main :: IO ()
main = do
  putStrLn "limbs,bank_words,ns,bytes"
  forM_ [1,2,3,4,8,16,32,64,128] $ \n -> do
    let raw = show ((bit (64*n) :: Integer) - bit (32*n) + 23)
    forM_ [n,n+1,256] $ \width -> do
      let limits = Limits 4096 width 8192 16 8192
      src <- Profile.reader raw
      (heap,x) <- Profile.checked $ do
        h <- vm (startBoundary OnFull 4096 width (prepareTerm Id))
        (v,_,_) <- parse h limits src
        pure (h,v)
      times <- Profile.bench 4096 (pure ()) (Profile.checked (vm (loadBank heap A x)))
      out <- newIORef []
      Profile.checked $ do
        y <- vm (saveBank heap Loading A)
        _ <- writeValue heap limits y (\c -> modifyIORef' out (c:))
        pure ()
      value <- reverse <$> readIORef out
      unless (raw == value) (fail (show (n,width,value)))
      putStrLn (intercalate "," (show n:show width:times))

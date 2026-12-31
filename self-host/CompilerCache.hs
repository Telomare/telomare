{-# LANGUAGE OverloadedStrings #-}
-- | Keep the replies of a compiler between requests.
module CompilerCache (cached) where

import Control.Monad (when)
import Data.Binary (get, put)
import Data.Binary.Get (getWord8, runGetOrFail)
import Data.Binary.Put (putWord8, runPut)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as L

import Runtime.Value
import Store.Artifact

-- Values in the store are trees. A byte encodes a small numeral or
-- introduces a pair or a large numeral. No host-side type knowledge.
packTree :: Val -> B.ByteString
packTree = L.toStrict . runPut . tree
  where
    tree (N n) | n < 254 = putWord8 (fromIntegral n)
               | otherwise = putWord8 254 >> put n
    tree (P x y) = putWord8 255 >> tree x >> tree y

unpackTree :: B.ByteString -> Maybe Val
unpackTree bytes = case runGetOrFail tree (L.fromStrict bytes) of
  Right (rest,_,v) | L.null rest -> Just v
  _ -> Nothing
  where
    tree = getWord8 >>= \tag -> case tag of
      255 -> pairV <$> tree <*> tree
      254 -> N <$> get
      _ -> pure (N (fromIntegral tag))

-- | Also tell whether the reply came from the store. Only successful ones
-- go there. The request covers the emission mode, the entry, all siblings
-- and library files. The linker supplies native symbol names later.
cached :: Digest -> FilePath -> Val -> IO Val -> IO (Val,Bool)
cached compiler dir input compute = do
  let key = artifactKey ("bundle/3/" <> packTree input) [compiler]
  stored <- loadSharedArtifact dir key
  case stored >>= unpackTree of
    Just reply -> pure (reply,True)
    Nothing -> do
      reply <- compute
      when (not (isZero reply) && isZero (fstV reply)) (storeSharedArtifact dir key (packTree reply))
      pure (reply,False)

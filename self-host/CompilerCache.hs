{-# LANGUAGE OverloadedStrings #-}
-- Reuse replies of any compiler. The embedded one can also reuse complete
-- applications within a request.
module CompilerCache (CacheStats(..), emptyStats, Session(..), prepare, cached) where

import Control.Monad (when)
import Control.Monad.State.Strict (StateT, gets, liftIO, modify', runStateT)
import qualified Data.Map.Strict as M
import Data.Binary (encode, get, put)
import Data.Binary.Get (getWord8, runGetOrFail)
import Data.Binary.Put (putWord8, runPut)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as L

import BundledCompiler (compilerImage, compilerKey, compilerUnits, UnitKind(..))
import CompilerChoice (Choice(..))
import CompilerHost (Compiler, compilerReply)
import Runtime.Image (prepareWith)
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

data Results = Results
  { pending :: M.Map Digest (UnitKind,Val)
  , hits :: M.Map UnitKind Int
  }

type Cache = StateT Results IO

-- An instance fixes the static part of the unit. Its arguments include
-- every dynamic capture of the supplied function.
memo :: FilePath -> UnitKind -> Int -> [Val] -> Cache Val -> Cache Val
memo dir kind j args compute = do
  let key = artifactKey ("call/1/" <> L.toStrict (encode j) <> packTree (listV args)) [compilerKey]
  local <- gets (M.lookup key . pending)
  stored <- case local of
    Just (_,value) -> pure (Just value)
    Nothing -> liftIO (fmap (>>= unpackTree) (loadArtifact dir key))
  case stored of
    Just value -> do
      modify' (\r -> r {hits = M.insertWith (+) kind 1 (hits r)})
      pure value
    Nothing -> do
      value <- compute
      modify' (\r -> r {pending = M.insert key (kind,value) (pending r)})
      pure value

data CacheStats = CacheStats
  { cacheHit :: Bool, modulesVerified :: Int, verificationsReused :: Int
  , modulesInferred :: Int, modulesReused :: Int
  , specializationsBuilt :: Int, specializationsReused :: Int
  , proofsChecked :: Int, proofsReused :: Int
  , bodiesLowered :: Int, bodiesReused :: Int
  , routinesEmitted :: Int, routinesReused :: Int }

summarize :: Results -> CacheStats
summarize results =
  let counts = M.fromListWith (+) [(k,1) | (k,_) <- M.elems (pending results)]
      misses kind = M.findWithDefault 0 kind counts
      reused kind = M.findWithDefault 0 kind (hits results)
  in CacheStats
        { cacheHit = False
        , modulesVerified = misses Verification, verificationsReused = reused Verification
        , modulesInferred = misses Inference, modulesReused = reused Inference
        , specializationsBuilt = misses Specialization, specializationsReused = reused Specialization
        , proofsChecked = misses Proof, proofsReused = reused Proof
        , bodiesLowered = misses Lowering, bodiesReused = reused Lowering
        , routinesEmitted = misses Routine, routinesReused = reused Routine
        }

emptyStats :: CacheStats
emptyStats = summarize (Results M.empty M.empty)

data Session = Session
  { runSession :: Compiler
  , publishResults :: IO ()
  , runStats :: CacheStats
  }

-- Publish intermediate results only after the enclosing request succeeds.
prepare :: Choice -> Digest -> FilePath -> Val -> IO Session
prepare choice key dir input
  | key /= compilerKey = pure (Session (\state -> answer choice state input) (pure ()) emptyStats)
  | otherwise = do
      (apply,results) <- runStateT (prepareWith compilerUnits (memo dir) compilerImage input)
                                   (Results M.empty M.empty)
      let publish (unit,(_,value)) = storeArtifact dir unit (packTree value)
      pure (Session (compilerReply . apply) (mapM_ publish (M.toList (pending results))) (summarize results))

-- The wire request covers the emission mode, entry, all siblings and
-- library files. Native symbol names are supplied later by the linker.
cached :: Choice -> Digest -> FilePath -> Val -> IO (Val,Maybe Session)
cached choice compiler dir input = do
  let key = artifactKey ("bundle/3/" <> packTree input) [compiler]
  stored <- loadSharedArtifact dir key
  case stored >>= unpackTree of
    Just reply -> pure (reply,Nothing)
    Nothing -> do
      run <- prepare choice compiler dir input
      reply <- runSession run zeroV
      when (not (isZero reply) && isZero (fstV reply)) $ do
        publishResults run
        storeSharedArtifact dir key (packTree reply)
      pure (reply,Just run)

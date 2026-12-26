{-# LANGUAGE OverloadedStrings #-}
-- Memoize complete applications of the bundled compiler.
module CompilerCache (CacheStats(..), emptyStats, compilerKey, Session(..), prepare, cached) where

import Control.Monad (when)
import Control.Monad.State.Strict (StateT, gets, liftIO, modify', runStateT)
import qualified Data.Map.Strict as M
import Data.Binary (encode, get, put)
import Data.Binary.Get (getWord8, runGetOrFail)
import Data.Binary.Put (putWord8, runPut)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as L
import qualified Data.IntMap.Strict as IM

import BundledCompiler (compilerImage, compilerFunctions)
import CompilerHost (Compiler, compilerReply)
import Runtime.Image (prepareWith)
import Runtime.Value
import Store.Artifact

compilerKey :: Digest
compilerKey = artifactKey compilerImage []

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

-- The name only selects work worth caching. Correctness depends on the
-- image, specialized instance and exact arguments, including captures.
data Work = Group | Specialization | Proof | Lowering | Routine deriving (Eq,Ord)

tasks :: IM.IntMap Work
tasks = case [name | (name,_) <- selected, name `notElem` map snd compilerFunctions] of
  [] -> IM.fromList [(i,kind) | (i,name) <- compilerFunctions, Just kind <- [lookup name selected]]
  missing -> error ("the compiler no longer defines " ++ unwords missing)
  where
    selected = [ ("@CheckModules.inferWith",Group)
               , ("@ClosedPromise.assemble",Specialization)
               , ("@Verify.verifyPasses",Proof)
               , ("@Machine.translate",Lowering)
               , ("@X86.assembleRoutine",Routine) ]

data Results = Results
  { pending :: M.Map Digest (Work,Val)
  , hits :: M.Map Work Int
  }

type Cache = StateT Results IO

memo :: FilePath -> Int -> [Val] -> Cache Val -> Cache Val
memo dir j args compute = case IM.lookup j tasks of
  Nothing -> compute
  Just kind -> do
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
  { cacheHit :: Bool, dependenciesChecked :: Int, dependenciesReused :: Int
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
        , dependenciesChecked = misses Group, dependenciesReused = reused Group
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
prepare :: FilePath -> Val -> IO Session
prepare dir input = do
  -- Groups are top-level calls whose bodies can contain other tasks.
  let nested = IM.keysSet (IM.filter (/= Group) tasks)
  (apply,results) <- runStateT (prepareWith nested (memo dir) compilerImage input)
                               (Results M.empty M.empty)
  let publish (key,(_,value)) = storeArtifact dir key (packTree value)
  pure (Session (compilerReply . apply) (mapM_ publish (M.toList (pending results))) (summarize results))

-- The wire request covers the emission mode, entry, all siblings and
-- library files. Native symbol names are supplied later by the linker.
cached :: FilePath -> Val -> IO (Val,Maybe Session)
cached dir input = do
  let key = artifactKey ("bundle/3/" <> packTree input) [compilerKey]
  stored <- loadSharedArtifact dir key
  case stored >>= unpackTree of
    Just reply -> pure (reply,Nothing)
    Nothing -> do
      run <- prepare dir input
      reply <- runSession run zeroV
      when (not (isZero reply) && isZero (fstV reply)) $ do
        publishResults run
        storeSharedArtifact dir key (packTree reply)
      pure (reply,Just run)

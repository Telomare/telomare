{-# LANGUAGE OverloadedStrings #-}
-- Public portable compiler API. Only the bootstrap component sees the seed.
module Telomare
  ( Compiled, compileFile, compileSources, inspectFile, optimizationFile, terminalFile, cBindings, typesFile, schemaFile, schemaSources
  , Definition(..), graphFile, Settings(..), defaults, CacheStats(..), checkFile, testFile, compilerFor
  ) where

import Control.Monad.Except (liftEither, runExceptT, throwError)
import Control.Monad (unless, when)
import Data.Maybe (isNothing)
import Control.Monad.IO.Class (liftIO)
import Data.Binary (decodeOrFail)
import qualified Data.Map.Strict as M
import qualified Data.ByteString.Lazy as L
import qualified Data.ByteString.Char8 as B
import System.Directory (doesFileExist)
import System.FilePath (takeBaseName, takeDirectory, takeExtension)

import Data.List.NonEmpty (NonEmpty)
import Backend.X86.ELF (ElfInput)
import Bindgen.Schema (Schema(..))
import NativeReply (decodeNative)
import CompilerCache (CacheStats(..), emptyStats, Session(..), prepare, cached)
import CompilerChoice (Choice(..), choose)
import CompilerHost (Compiler, Selection)
import FrontReply (decodeProgram)
import GraphReply (Definition(..), decodeGraph)
import QueryReply (decodeTypes, decodeSchema)
import Runtime.Image (Image, executable, resolve, snapshot)
import Runtime.Value
import SourceBundle
import Store.Artifact
import Surface.IR (ppProgram)

type Compiled = Image
type Files = [(String,String)]

-- Which compiler to run, and where to keep results between requests.
data Settings = Settings { compiler :: Maybe Selection, store :: Maybe FilePath }

defaults :: Settings
defaults = Settings Nothing Nothing

checkedReply :: Val -> Either String Val
checkedReply reply
  | isZero reply = Left "empty compiler reply"
  | not (isZero (fstV reply)) = Left (diagnostic reply)
  | otherwise = Right reply

sessionStats :: Maybe Session -> CacheStats
sessionStats = maybe (emptyStats {cacheHit = True}) runStats

message :: Int -> String -> Files -> Val
message mode name files = requestFiles (N (fromIntegral mode)) name files libraryFiles

-- Report the reuse of a successful request, if there is a store.
compilerFor :: Settings -> (CacheStats -> IO ()) -> Compiler
compilerFor settings report input = do
  (reply,stats) <- ask settings input
  case (store settings,checkedReply reply) of
    (Just _,Right _) -> report stats
    _ -> pure ()
  pure reply

ask :: Settings -> Val -> IO (Val,CacheStats)
ask settings input = do
  choice <- choose (compiler settings)
  case store settings of
    Nothing -> (,emptyStats) <$> answer choice zeroV input
    Just dir -> do
      key <- identity choice
      fmap sessionStats <$> cached choice key dir input

query :: Settings -> Int -> String -> Files -> IO (Either String Val,CacheStats)
query settings mode name files = do
  (reply,stats) <- ask settings (message mode name files)
  pure (checkedReply reply,stats)

request :: Settings -> Int -> FilePath -> (Files -> Val -> Either String a)
        -> IO (Either String (a,CacheStats))
request settings mode path decode = withSources path $ \name files -> do
  (reply,stats) <- query settings mode name files
  pure ((,stats) <$> (reply >>= decode files))

withSources :: FilePath -> (String -> Files -> IO (Either String a)) -> IO (Either String a)
withSources path use = do
  exists <- doesFileExist path
  if not exists || takeExtension path /= ".tel"
    then pure (Left ("expected an existing .tel file, got " ++ path))
    else do
      files <- readSources (takeDirectory path)
      use (takeBaseName path) files

-- | Check a file and return its warnings.
checkFile :: Settings -> FilePath -> IO (Either String ([String],CacheStats))
checkFile settings file = request settings 13 file $ \_ -> traverse warning . fromListV . sndV
  where
    warning v | (119,n) <- row v =
      let pos = show . spineLen . fstV
      in Right (file ++ ":" ++ pos v ++ ":" ++ pos (sndV v) ++ ": warning: " ++
                decodeText n ++ " shadows an existing name")
    warning _ = Left "invalid check reply"

portable :: Val -> Either String Image
portable = fmap (resolve . executable) . decodeProgram

compileFile :: FilePath -> IO (Either String Compiled)
compileFile path = fmap (fmap fst) (request defaults 9 path (const portable))

compileSources :: String -> Files -> IO (Either String Compiled)
compileSources name files = do
  (reply,_) <- query defaults 9 name files
  pure (reply >>= portable)

inspectFile :: FilePath -> IO (Either String String)
inspectFile path = fmap (fmap fst) $ request defaults 9 path $ \_ ->
  fmap (ppProgram . executable) . decodeProgram

optimizationFile :: FilePath -> IO (Either String String)
optimizationFile path = fmap (fmap fst) $ request defaults 18 path $ \_ reply ->
  unlines <$> traverse explain (fromListV (sndV reply))
  where
    explain v = case (fst (row v), map spineLen (fromListV (snd (row v)))) of
      (123,[n]) -> Right ("Outlined helpers  " ++ show n)
      (125,[target]) -> Right ("Fused #" ++ show (spineLen (fstV v)) ++
        " into #" ++ show (spineLen (fstV (sndV v))) ++ " as loop #" ++ show target)
      (125,target:others) -> Right ("Fused folds #" ++ show (spineLen (fstV v)) ++
        concatMap (\i -> ", #" ++ show i) (spineLen (fstV (sndV v)):others) ++
        " as loop #" ++ show target)
      (127,[target]) -> Right ("Fused #" ++ show (spineLen (fstV v)) ++
        " into first projection as loop #" ++ show target)
      (128,[target]) -> Right ("Selected fields of #" ++ show (spineLen (fstV v)) ++
        " as routine #" ++ show target)
      (129,slots@(_:_)) -> Right ("Narrowed arguments of #" ++ show (spineLen (fstV v)) ++
        " at positions " ++ show slots)
      (126,[]) -> Right ("Kept map #" ++ show (spineLen (fstV v)) ++
        " before consumer #" ++ show (spineLen (fstV (sndV v))) ++
        " for parallel batches (branching recursion)")
      (122,n:rule) -> describe v "entry" n rule
      (124,caller:n:rule) -> describe v ("in #" ++ show caller) n rule
      _ -> Left "invalid optimization report"
    describe v location n rule = do
        let i = spineLen (fstV v)
            before = spineLen (fstV (sndV v))
            calls = " " ++ location ++ " calls " ++ show before ++ " -> " ++ show n
        detail <- case rule of
          [1,k,1,1] -> Right ("node count times " ++ show k ++
            if n > 0 then " (remaining size unknown)" else "")
          [1,c,l,r] -> Right ("tree fold with coefficients " ++ show (c,l,r))
          [2,seed,stride] -> Right ("spine accumulator with seed " ++ show seed ++
            " and stride " ++ show stride)
          [3,index] -> Right ("preserves spine of argument " ++ show (index+1))
          [4,i,j] -> Right ("adds spine lengths of arguments " ++ show (i+1) ++ " and " ++ show (j+1))
          [0] -> Right "no supported fold or spine preservation rule"
          _ -> Left "invalid optimization rule"
        Right ("#" ++ show i ++ calls ++ "  " ++ detail)

graphFile :: FilePath -> IO (Either String [Definition])
graphFile path = fmap (fmap fst) (request defaults 16 path (const decodeGraph))

typesFile :: FilePath -> IO (Either String [String])
typesFile path = fmap (fmap fst) $ request defaults 11 path $ \files ->
  decodeTypes libraryFiles files

schemaFile :: FilePath -> IO (Either String Schema)
schemaFile path = fmap (fmap fst) (request defaults 12 path (const (decodeSchema (takeBaseName path))))

schemaSources :: String -> Files -> IO (Either String Schema)
schemaSources name files = do
  (reply,_) <- query defaults 12 name files
  pure (reply >>= decodeSchema name)

-- A plan hit and an image hit are independent. A missing image, including
-- one discarded after a checksum failure, goes back through the compiler.
testFile :: Settings -> FilePath -> IO (Either String ([(String,Compiled)],CacheStats,Int))
testFile settings file | Nothing <- store settings =
  fmap (\(tests,stats) -> (tests,stats,length tests)) <$> request settings 10 file (const testPrograms)
testFile settings file = withSources file $ \owner files -> runExceptT $ do
  let dir = maybe "" id (store settings)
      input = message 17 owner files
  choice <- liftIO (choose (compiler settings))
  key <- liftIO (identity choice)
  -- The same closure serves the plan and every missing image. Its checked
  -- world lives only for this invocation, even if the plan is persisted.
  (reply,session) <- liftIO (cached choice key dir input)
  plan <- liftEither (checkedReply reply >>= testPlan key)
  let keys = M.fromList plan
      unique = M.fromList [(key,n) | (n,key) <- plan]
  stored <- liftIO (M.traverseWithKey (\image _ -> loadImage dir image) unique)
  let known = M.mapMaybe id stored
      missing = M.difference unique known
      selected = [n | (n,key) <- plan, M.lookup key missing == Just n]
  (programs,active) <- if null selected then pure ([],session) else do
    run <- liftIO (maybe (prepare choice key dir input) pure session)
    body <- liftIO (runSession run (selectedTests selected))
    compiled <- liftEither (checkedReply body >>= testPrograms)
    when (isNothing session) (liftIO (publishResults run))
    pure (compiled,Just run)
  unless (map fst programs == selected) (throwError "unexpected test selection")
  let fresh = M.fromList [(keys M.! n,image) | (n,image) <- programs]
      images = M.union known fresh
  liftIO $ mapM_ (\(key,image) -> storeArtifact dir key (snapshot image)) (M.toList fresh)
  pure ([(n,images M.! key) | (n,key) <- plan],sessionStats active,length selected)

loadImage :: FilePath -> Digest -> IO (Maybe Image)
loadImage dir key = do
  bytes <- loadArtifact dir key
  pure $ bytes >>= \bs -> case decodeOrFail (L.fromStrict bs) of
    Right (rest,_,image) | L.null rest -> Just image
    _ -> Nothing

testPlan :: Digest -> Val -> Either String [(String,Digest)]
testPlan compilerKey reply = do
  let (headers,body) = span ((==110) . fst . row) (fromListV (sndV reply))
      names = map (decodeText . snd . row) headers
  graph <- decodeGraph (pairV zeroV (listV body))
  let keys = M.fromList [(definitionName d,artifactKey ("test/image/1/" <> B.pack (definitionId d))
                                            [compilerKey]) | d <- graph]
      resolveTest n = maybe (Left "missing test definition") (Right . (n,)) (M.lookup n keys)
  if null names || length names /= M.size (M.fromList [(n,()) | n <- names])
    then Left "invalid test plan"
    else traverse resolveTest names

testPrograms :: Val -> Either String [(String,Compiled)]
testPrograms = tests . fromListV . sndV
  where
    tests (header:rest) | (110,name) <- row header = do
      let (body,more) = break ((==110) . fst . row) rest
      image <- portable (pairV zeroV (listV body))
      others <- if null more then pure [] else tests more
      pure ((decodeText name,image):others)
    tests _ = Left "invalid test reply"

-- Decode both views of the same checked source snapshot.
withSchema :: Int -> FilePath -> (Schema -> [Val] -> Either String a) -> IO (Either String a)
withSchema mode path decode = fmap (fmap fst) $ request defaults mode path $ \_ reply -> do
  let (ds,rest) = break ((==121) . fst . row) (fromListV (sndV reply))
  schema <- decodeSchema (takeBaseName path) (pairV zeroV (listV ds))
  case rest of
    [] | not (scHasStep schema) -> decode schema []
    _:body@(_:_) | scHasStep schema -> decode schema body
    _ -> Left "inconsistent schema and program reply"

terminalFile :: FilePath -> IO (Either String (Schema,Compiled))
terminalFile path = withSchema 14 path $ \schema body ->
  (schema,) <$> portable (pairV zeroV (listV body))

cBindings :: FilePath -> String -> IO (Either String (Schema,Maybe (NonEmpty ElfInput)))
cBindings path prefix = withSchema 15 path $ \schema body ->
  if null body then pure (schema,Nothing)
  else (schema,) . Just <$> decodeNative prefix (pairV zeroV (listV body))

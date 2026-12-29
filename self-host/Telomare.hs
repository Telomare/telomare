{-# LANGUAGE OverloadedStrings #-}
-- Public portable compiler API. Only the bootstrap component sees the seed.
module Telomare
  ( Compiled, compileFile, inspectFile, optimizationFile, terminalFile, cBindings, typesFile, schemaFile, schemaSources
  , Definition(..), graphFile, checkFile, checkFileWithStats, testFile, CacheStats(..), testFileWithStats, bundled, cachedCompiler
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
import System.Environment (lookupEnv)
import System.FilePath (takeBaseName, takeDirectory, takeExtension)

import Data.List.NonEmpty (NonEmpty)
import Backend.X86.ELF (ElfInput)
import Bindgen.Schema (Schema(..))
import NativeReply (decodeNative)
import BundledCompiler (compilerImage)
import CompilerCache (CacheStats(..), emptyStats, Session(..), compilerKey, prepare, cached)
import CompilerHost (Compiler, Selection(..), fromStep, load)
import FrontReply (decodeProgram)
import GraphReply (Definition(..), decodeGraph)
import QueryReply (decodeTypes, decodeSchema)
import Runtime.Image (Image, runImage, executable, resolve, snapshot)
import Runtime.Value
import SourceBundle
import Store.Artifact
import Surface.IR (ppProgram)

type Compiled = Image
type Files = [(String,String)]

-- Interpreting the embedded image is slow. TELOMARE_COMPILER substitutes
-- a trusted native build of the same compiler for every uncached request.
bundled :: Compiler
bundled input = lookupEnv "TELOMARE_COMPILER" >>= \selected -> case selected of
  Just path | not (null path) -> load (Selection path Nothing) >>= ($ input)
  _ -> embedded input

embedded :: Compiler
embedded = fromStep (runImage compilerImage)

checkedReply :: Val -> Either String Val
checkedReply reply
  | isZero reply || not (isZero (fstV reply)) = Left (diagnostic reply)
  | otherwise = Right reply

sessionStats :: Maybe Session -> CacheStats
sessionStats = maybe (emptyStats {cacheHit = True}) runStats

query :: Maybe FilePath -> Int -> String -> Files -> IO (Either String Val,CacheStats)
query Nothing mode name files = do
  reply <- bundled (requestFiles (N (fromIntegral mode)) name files libraryFiles)
  pure (checkedReply reply,emptyStats)
query (Just dir) mode name files = do
  (reply,run) <- cachedQuery dir mode name files
  pure (reply,sessionStats run)

openSession :: FilePath -> Int -> String -> Files -> IO Session
openSession dir mode name files =
  prepare dir (requestFiles (N (fromIntegral mode)) name files libraryFiles)

cachedQuery :: FilePath -> Int -> String -> Files -> IO (Either String Val,Maybe Session)
cachedQuery dir mode name files = do
  (reply,run) <- cached dir (requestFiles (N (fromIntegral mode)) name files libraryFiles)
  pure (checkedReply reply,run)

cachedCompiler :: FilePath -> (CacheStats -> IO ()) -> Compiler
cachedCompiler dir report input = do
  (reply,run) <- cached dir input
  case checkedReply reply of
    Right _ -> report (sessionStats run)
    Left _ -> pure ()
  pure reply

request :: Maybe FilePath -> Int -> FilePath -> (Files -> Val -> Either String a)
        -> IO (Either String (a,CacheStats))
request store mode path decode = withSources path $ \name files -> do
  (reply,stats) <- query store mode name files
  pure ((,stats) <$> (reply >>= decode files))

withSources :: FilePath -> (String -> Files -> IO (Either String a)) -> IO (Either String a)
withSources path use = do
  exists <- doesFileExist path
  if not exists || takeExtension path /= ".tel"
    then pure (Left ("expected an existing .tel file, got " ++ path))
    else do
      files <- readSources (takeDirectory path)
      use (takeBaseName path) files

checkFile :: Maybe FilePath -> FilePath -> IO (Either String ([String],Bool))
checkFile dir file = fmap (fmap (\(warnings,stats) -> (warnings,cacheHit stats))) (checkFileWithStats dir file)

checkFileWithStats :: Maybe FilePath -> FilePath -> IO (Either String ([String],CacheStats))
checkFileWithStats dir file = request dir 13 file $ \_ -> traverse warning . fromListV . sndV
  where
    warning v | (119,n) <- row v =
      let pos = show . spineLen . fstV
      in Right (file ++ ":" ++ pos v ++ ":" ++ pos (sndV v) ++ ": warning: " ++
                decodeText n ++ " shadows an existing name")
    warning _ = Left "invalid check reply"

portable :: Val -> Either String Image
portable = fmap (resolve . executable) . decodeProgram

compileFile :: FilePath -> IO (Either String Compiled)
compileFile path = fmap (fmap fst) (request Nothing 9 path (const portable))

inspectFile :: FilePath -> IO (Either String String)
inspectFile path = fmap (fmap fst) $ request Nothing 9 path $ \_ ->
  fmap (ppProgram . executable) . decodeProgram

optimizationFile :: FilePath -> IO (Either String String)
optimizationFile path = fmap (fmap fst) $ request Nothing 18 path $ \_ reply ->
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
graphFile path = fmap (fmap fst) (request Nothing 16 path (const decodeGraph))

typesFile :: FilePath -> IO (Either String [String])
typesFile path = fmap (fmap fst) $ request Nothing 11 path $ \files ->
  decodeTypes libraryFiles files

schemaFile :: FilePath -> IO (Either String Schema)
schemaFile path = fmap (fmap fst) (request Nothing 12 path (const (decodeSchema (takeBaseName path))))

schemaSources :: String -> Files -> IO (Either String Schema)
schemaSources name files = do
  (reply,_) <- query Nothing 12 name files
  pure (reply >>= decodeSchema name)

testFile :: Maybe FilePath -> FilePath -> IO (Either String ([(String,Compiled)],Bool))
testFile dir file = fmap (fmap (\(tests,stats,_) -> (tests,cacheHit stats))) (testFileWithStats dir file)

-- A plan hit and an image hit are independent. A missing image, including
-- one discarded after a checksum failure, goes back through the compiler.
testFileWithStats :: Maybe FilePath -> FilePath -> IO (Either String ([(String,Compiled)],CacheStats,Int))
testFileWithStats Nothing file = fmap (fmap report) (request Nothing 10 file (const testPrograms))
  where report (tests,stats) = (tests,stats,length tests)
testFileWithStats (Just dir) file = withSources file $ \owner files -> runExceptT $ do
  -- The same closure serves the plan and every missing image. Its checked
  -- world lives only for this invocation, even if the plan is persisted.
  (reply,session) <- liftIO (cachedQuery dir 17 owner files)
  plan <- liftEither (reply >>= testPlan)
  let keys = M.fromList plan
      unique = M.fromList [(key,n) | (n,key) <- plan]
  cached <- liftIO (M.traverseWithKey (\key _ -> loadImage dir key) unique)
  let known = M.mapMaybe id cached
      missing = M.difference unique known
      selected = [n | (n,key) <- plan, M.lookup key missing == Just n]
  (programs,active) <- if null selected then pure ([],session) else do
    run <- liftIO (maybe (openSession dir 17 owner files) pure session)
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

testPlan :: Val -> Either String [(String,Digest)]
testPlan reply = do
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
withSchema mode path decode = fmap (fmap fst) $ request Nothing mode path $ \_ reply -> do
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

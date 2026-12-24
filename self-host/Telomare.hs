{-# LANGUAGE OverloadedStrings #-}
-- Public portable compiler API. Only the bootstrap component sees the seed.
module Telomare
  ( Compiled, compileFile, inspectFile, terminalFile, cBindings, typesFile, schemaFile, schemaSources
  , checkFile, testFile, bundled
  ) where

import Data.Binary (encode)
import qualified Data.ByteString.Lazy as L
import qualified Data.ByteString.Char8 as B
import System.Directory (doesFileExist)
import System.FilePath (takeBaseName, takeDirectory, takeExtension)

import Data.List.NonEmpty (NonEmpty)
import Backend.X86.ELF (ElfInput)
import Bindgen.Schema (Schema(..))
import NativeReply (decodeNative)
import BundledCompiler (compilerImage)
import CompilerHost (Compiler, fromStep)
import FrontReply (decodeProgram)
import QueryReply (decodeTypes, decodeSchema)
import Runtime.Image (Image, runImage, executable, resolve)
import Runtime.Value
import SourceBundle
import Store.Artifact
import Surface.IR (ppProgram)

type Compiled = Image
type Files = [(String,String)]

bundled :: Compiler
bundled = fromStep (runImage compilerImage)

-- The entry and all sibling names participate, including potential
-- shadows of library imports. Never reuse a reply across compiler images.
query :: Maybe FilePath -> Int -> String -> Files -> IO (Either String Val,Bool)
query store mode name files = do
  let key = artifactKey ("bundle/1/" <> L.toStrict (encode (mode,name,files,libraryFiles)))
                        [artifactKey compilerImage []]
  cached <- case store of
    Nothing -> pure Nothing
    Just dir -> loadArtifact dir key
  case cached >>= either (const Nothing) Just . parseVal . B.unpack of
    Just reply -> pure (Right reply,True)
    Nothing -> do
      reply <- bundled (requestFiles (N (fromIntegral mode)) name files libraryFiles)
      if isZero reply || not (isZero (fstV reply))
        then pure (Left (diagnostic reply),False)
        else do
          mapM_ (\dir -> storeArtifact dir key (B.pack (showVal reply))) store
          pure (Right reply,False)

request :: Maybe FilePath -> Int -> FilePath -> (Files -> Val -> Either String a)
        -> IO (Either String (a,Bool))
request store mode path decode = do
  exists <- doesFileExist path
  if not exists || takeExtension path /= ".tel"
    then pure (Left ("expected an existing .tel file, got " ++ path))
    else do
      files <- readSources (takeDirectory path)
      (reply,hit) <- query store mode (takeBaseName path) files
      pure ((,hit) <$> (reply >>= decode files))

checkFile :: Maybe FilePath -> FilePath -> IO (Either String ([String],Bool))
checkFile dir file = request dir 13 file $ \_ -> traverse warning . fromListV . sndV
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
testFile dir file = request dir 10 file $ \_ reply -> tests (fromListV (sndV reply))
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

{-# LANGUAGE DeriveLift, OverloadedStrings #-}
-- | Atomic records for a trusted local compiler cache.
module Store.Artifact (Digest, artifactKey, storeArtifact, loadArtifact,
                       storeSharedArtifact, loadSharedArtifact) where

import Control.Exception (bracketOnError)
import Control.Monad (guard)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.Char (intToDigit)
import Language.Haskell.TH.Syntax (Lift)
import System.Directory (createDirectoryIfMissing, removeFile, renameFile)
import System.FilePath ((</>), takeDirectory)
import System.IO (openBinaryTempFile, hClose)
import System.IO.Error (catchIOError, isDoesNotExistError)
import Store.SHA256 (sha256)

newtype Digest = Digest B.ByteString deriving (Eq,Ord,Lift)

instance Show Digest where
  show (Digest bs) = concatMap hex (B.unpack bs)
    where hex w = let (a,b) = fromIntegral w `divMod` 16 in [intToDigit a,intToDigit b]

path :: FilePath -> String -> Digest -> FilePath
path dir kind key = dir </> kind </> take 2 hex </> drop 2 hex
  where hex = show key

missing :: a -> IO a -> IO a
missing fallback action = catchIOError action $ \err ->
  if isDoesNotExistError err then pure fallback else ioError err

readMaybeFile :: FilePath -> IO (Maybe B.ByteString)
readMaybeFile file = missing Nothing (Just <$> B.readFile file)

-- Publish complete records by renaming in the destination directory.
publish :: FilePath -> B.ByteString -> IO ()
publish file bytes = do
  let dir = takeDirectory file
  createDirectoryIfMissing True dir
  bracketOnError (openBinaryTempFile dir "pending")
    (\(tmp,h) -> hClose h >> removeFile tmp)
    (\(tmp,h) -> B.hPut h bytes >> hClose h >> renameFile tmp file)

-- The caller must version the derivation and include every dependency.
-- A count separates the variable-length tag from the fixed-width IDs.
artifactKey :: B.ByteString -> [Digest] -> Digest
artifactKey tag deps = Digest (sha256 ("newlang/key/1\0" <> count <> tag <> B.concat [b | Digest b <- deps]))
  where count = C.pack (show (length deps) ++ ":")

checksum :: Digest -> B.ByteString -> B.ByteString
checksum (Digest key) payload = sha256 ("newlang/result/1\0" <> key <> payload)

storeArtifact :: FilePath -> Digest -> B.ByteString -> IO ()
storeArtifact dir key = storeRecord (path dir "artifacts" key) key

loadArtifact :: FilePath -> Digest -> IO (Maybe B.ByteString)
loadArtifact dir key = loadRecord (path dir "artifacts" key) key

-- Several source bundles can produce the same large reply. Publish its
-- bytes before the request index. On a miss also repair a damaged object.
storeSharedArtifact :: FilePath -> Digest -> B.ByteString -> IO ()
storeSharedArtifact dir key payload = do
  let digest = sha256 payload
      file = path dir "objects" (Digest digest)
  previous <- readMaybeFile file
  if previous == Just payload then pure () else publish file payload
  storeArtifact dir key digest

loadSharedArtifact :: FilePath -> Digest -> IO (Maybe B.ByteString)
loadSharedArtifact dir key = do
  ref <- loadArtifact dir key
  case ref of
    Just digest | B.length digest == 32 -> do
      bytes <- readMaybeFile (path dir "objects" (Digest digest))
      pure $ do
        payload <- bytes
        guard (sha256 payload == digest)
        pure payload
    _ -> pure Nothing

storeRecord :: FilePath -> Digest -> B.ByteString -> IO ()
storeRecord file key payload = publish file (checksum key payload <> payload)

loadRecord :: FilePath -> Digest -> IO (Maybe B.ByteString)
loadRecord file key = do
  record <- readMaybeFile file
  pure $ do
    (check,payload) <- B.splitAt 32 <$> record
    guard (check == checksum key payload)
    pure payload

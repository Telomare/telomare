{-# LANGUAGE OverloadedStrings #-}
-- | A local, content-addressed Core store. Only digests become path
-- components. A derivation key is separate from the content it produces.
module Core.Content
  ( Digest, parseDigest, termId, storeTerm, loadTerm
  , artifactKey, storeArtifact, loadArtifact
  , storeLink, linkTargets, loadLink
  ) where

import Control.Exception (bracketOnError)
import Control.Monad (forM_, guard, unless)
import Control.Monad.State.Strict
import Control.Monad.Trans.Maybe
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.Char (digitToInt, intToDigit)
import Data.List (sort)
import Data.Maybe (mapMaybe)
import qualified Data.IntMap as IM
import qualified Data.Map.Strict as M
import System.Directory (createDirectoryIfMissing, listDirectory, removeFile, renameFile)
import System.FilePath ((</>), takeDirectory)
import System.IO (openBinaryTempFile, hClose)
import System.IO.Error (catchIOError, isDoesNotExistError)

import Core.Dag
import Core.SHA256 (sha256)
import Core.Term

newtype Digest = Digest B.ByteString deriving (Eq,Ord)

instance Show Digest where
  show (Digest bs) = concatMap hex (B.unpack bs)
    where hex w = let (a,b) = fromIntegral w `divMod` 16 in [intToDigit a,intToDigit b]

parseDigest :: String -> Maybe Digest
parseDigest s = do
  guard (length s == 64 && all (`elem` ("0123456789abcdef" :: String)) s)
  pure (Digest (B.pack (pairs s)))
  where
    pairs (a:b:rest) = fromIntegral (16*digitToInt a + digitToInt b) : pairs rest
    pairs _ = []

-- The DAG's transient node numbers never enter the encoding. Tags and
-- ordered 32-byte child IDs are independent of printer abbreviations.
prefix :: B.ByteString
prefix = "newlang/core/1\0"

objects :: Term -> (Digest,IM.IntMap (Digest,B.ByteString))
objects term = (fst (table IM.! root),table)
  where
    (root,dag) = runState (intern (canonShared term)) emptyDag
    table = fmap encode (dNodes dag)
    child i = let (Digest bytes,_) = table IM.! i in bytes
    encode node =
      let bytes = prefix <> case node of
            NId -> "i"
            NZero -> "z"
            NFst -> "f"
            NSnd -> "s"
            NComp l r -> "c" <> child l <> child r
            NPair l r -> "p" <> child l <> child r
            NIter h -> "r" <> child h
      in (Digest (sha256 bytes),bytes)

termId :: Term -> Digest
termId = fst . objects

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

storeTerm :: FilePath -> Term -> IO Digest
storeTerm dir term = do
  let (root,nodes) = objects term
  forM_ nodes $ \(key,bytes) -> do
    let file = path dir "objects" key
    existing <- readMaybeFile file
    unless (existing == Just bytes) (publish file bytes)
  pure root

-- Verify every reachable node before exposing the term. Memoizing the
-- decoded children preserves sharing, including for large predictors.
loadTerm :: FilePath -> Digest -> IO (Maybe Term)
loadTerm dir key = evalStateT (runMaybeT (visit key)) M.empty
  where
    visit :: Digest -> MaybeT (StateT (M.Map Digest Term) IO) Term
    visit k@(Digest expected) = do
      known <- gets (M.lookup k)
      case known of
        Just t -> pure t
        Nothing -> do
          raw <- MaybeT (liftIO (readMaybeFile (path dir "objects" k)))
          guard (sha256 raw == expected)
          node <- MaybeT (pure (B.stripPrefix prefix raw))
          let args = B.drop 1 node
              two op = op <$> visit (Digest (B.take 32 args)) <*> visit (Digest (B.drop 32 args))
          t <- case B.splitAt 1 node of
            ("i","") -> pure Id
            ("z","") -> pure Zero
            ("f","") -> pure Fst
            ("s","") -> pure Snd
            ("r",x) | B.length x == 32 -> Iter <$> visit (Digest x)
            ("c",x) | B.length x == 64 -> two Comp
            ("p",x) | B.length x == 64 -> two Pair
            _ -> MaybeT (pure Nothing)
          modify' (M.insert k t)
          pure t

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

storeRecord :: FilePath -> Digest -> B.ByteString -> IO ()
storeRecord file key payload = publish file (checksum key payload <> payload)

loadRecord :: FilePath -> Digest -> IO (Maybe B.ByteString)
loadRecord file key = do
  record <- readMaybeFile file
  pure $ do
    (check,payload) <- B.splitAt 32 <$> record
    guard (check == checksum key payload)
    pure payload

-- One atomic record per directed link avoids a shared, mutable adjacency
-- list. Directory entries are hints. Validate the endpoints and tag before
-- trusting the payload, even when a record has been moved between lists.
linkDir :: FilePath -> B.ByteString -> Digest -> FilePath
linkDir dir tag source = path dir "links" (artifactKey tag [source])

storeLink :: FilePath -> B.ByteString -> Digest -> Digest -> B.ByteString -> IO ()
storeLink dir tag source target =
  storeRecord (linkDir dir tag source </> show target) (artifactKey tag [source,target])

linkTargets :: FilePath -> B.ByteString -> Digest -> IO [Digest]
linkTargets dir tag source =
  sort . mapMaybe parseDigest <$> missing [] (listDirectory (linkDir dir tag source))

loadLink :: FilePath -> B.ByteString -> Digest -> Digest -> IO (Maybe B.ByteString)
loadLink dir tag source target =
  loadRecord (linkDir dir tag source </> show target) (artifactKey tag [source,target])

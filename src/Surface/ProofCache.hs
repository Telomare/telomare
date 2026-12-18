{-# LANGUAGE RankNTypes #-}
-- | Separate successful front-end artifacts from symbolic proofs. Local
-- lemmas and caller assumptions never escape their proof program.
module Surface.ProofCache
  ( Goal(..), Checker, checkProgram, enabled, memo, fingerprint, verify, cached, runChecks ) where

import Control.Monad (unless)
import Control.Monad.Except (ExceptT, liftEither, runExceptT)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Writer.Strict (WriterT, runWriterT, tell)
import Data.Binary (Binary, decodeOrFail, encode)
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as L
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Text.Read (readMaybe)

import Core.Content
import Core.SHA256 (sha256)
import Surface.IR
import Surface.Lower (checkMeasureDependencies, checkTermination)
import Surface.Prove (prove, totalLength)
import Surface.Semantic (mapProgram)
import Surface.Syntax (noPos)

data Goal = Promise String | Entry String
data Checker m = Checker
  { enabled :: Bool
  , checkProgram :: Goal -> Program -> m IS.IntSet
  , memo :: forall k a. (Binary k, Binary a) => String -> String -> k -> m a -> m a
  }
type Checks = WriterT [String] (ExceptT String IO)

runChecks :: Checks a -> IO (Either String (a,[String]))
runChecks = runExceptT . runWriterT

-- Positions are diagnostic except for the prelude privilege in rule 6.
-- Keep every specialization, even calls and assumptions erased before
-- lowering. Instance IDs must agree because the result uses those IDs.
-- Bump the version for changes to the prover, IR or linearity evidence.
proofKey :: Program -> Digest
proofKey prog = artifactKey (B.pack "surface-proof/7/" <> fingerprint input) []
  where
    input = (IM.map totalLength (progInsts prog),
             mapProgram (const noPos) (const "") (const "") prog)

verify :: Checker (Either String)
verify = Checker False proveProgram (\_ _ _ action -> action)

proveProgram :: Goal -> Program -> Either String IS.IntSet
proveProgram goal prog = do
  checkMeasureDependencies prog
  let (failures,linear) = prove prog
      suffix = case goal of
        Promise _ -> ""
        Entry _ -> "(spec 9.4: an obligation the compiler cannot prove is an error)"
  unless (null failures) (Left (unlines (map show failures) ++ suffix))
  checkTermination linear prog
  pure linear

cached :: Maybe FilePath -> Checker Checks
cached Nothing = Checker False (\goal -> liftEither . proveProgram goal) (\_ _ _ action -> action)
cached (Just dir) = Checker True (checkStored dir) (reuse dir)

fingerprint :: Binary a => a -> B.ByteString
fingerprint = sha256 . L.toStrict . encode

-- Keys include the complete phase input. Bump the phase version whenever
-- the phase semantics or either binary representation changes.
reuse :: (Binary k, Binary a) => FilePath -> String -> String -> k -> Checks a -> Checks a
reuse dir label version input action = do
  let key = artifactKey (B.pack version <> L.toStrict (encode input)) []
  record <- liftIO (loadArtifact dir key)
  case decodeOrFail . L.fromStrict <$> record of
    Just (Right (rest,_,output)) | L.null rest -> do
      tell [label ++ " [cached]"]
      pure output
    _ -> do
      output <- action
      liftIO (storeArtifact dir key (L.toStrict (encode output)))
      tell [label ++ " [miss]"]
      pure output

checkStored :: FilePath -> Goal -> Program -> Checks IS.IntSet
checkStored dir goal prog = do
  let key = proofKey prog
      label = case goal of
        Promise name -> name
        Entry name -> name
      note result = tell ["proof " ++ label ++ " [" ++ result ++ "]"]
  record <- liftIO (loadArtifact dir key)
  case record >>= readMaybe . B.unpack of
    Just ids | let linear = IS.fromList ids
             , IS.toAscList linear == ids
             , linear `IS.isSubsetOf` IM.keysSet (progInsts prog) -> do
        liftEither (checkMeasureDependencies prog)
        liftEither (checkTermination linear prog)
        note "cached"
        pure linear
    _ -> do
      linear <- liftEither (proveProgram goal prog)
      liftIO (storeArtifact dir key (B.pack (show (IS.toAscList linear))))
      note "miss"
      pure linear

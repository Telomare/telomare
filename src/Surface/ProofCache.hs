{-# LANGUAGE RankNTypes #-}
-- | Separate successful front-end artifacts from symbolic proofs. Local
-- lemmas and caller assumptions never escape their proof program.
module Surface.ProofCache
  ( Goal(..), Checker, checkProgram, checkPromise, enabled, memo, fingerprint, verify, cached, runChecks
  , VerifiedProgram, verifiedIR ) where

import Control.Monad (unless, when)
import Control.Monad.Except (ExceptT, MonadError, liftEither, runExceptT, throwError)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Writer.Strict (WriterT, runWriterT, tell)
import Data.Binary (Binary, decodeOrFail, encode)
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as L
import qualified Data.IntMap as IM

import Store.Artifact
import Store.SHA256 (sha256)
import Surface.IR
import Surface.Termination (checkMeasureDependencies, checkTermination)
import Surface.Prove (prove, totalLength)
import Surface.Semantic (mapProgram)
import Surface.Syntax (noPos)

data Goal = Promise String | Entry String

-- Only a checked entry can be used to build an executable image.
newtype VerifiedProgram = VerifiedProgram Program

verifiedIR :: VerifiedProgram -> Program
verifiedIR (VerifiedProgram prog) = prog

data Checker m = Checker
  { enabled :: Bool
  , checkEvidence :: Goal -> Program -> m ()
  , memo :: forall k a. (Binary k, Binary a) => String -> String -> k -> m a -> m a
  }

-- A synthetic signature host proves a promise but cannot authorize a step.
checkPromise :: Checker m -> String -> Program -> m ()
checkPromise checker label = checkEvidence checker (Promise label)

checkProgram :: MonadError String m => Checker m -> String -> Program -> m VerifiedProgram
checkProgram checker label prog = do
  -- The public IR also represents proof hosts. Erasing a universal binder
  -- from one of these could leave an unbound variable in the executable.
  when (symbolic (progMain prog) || any hasInput (progInsts prog)) $
    throwError "cannot execute an interface proof"
  VerifiedProgram prog <$ checkEvidence checker (Entry label) prog
  where
    hasInput inst = symbolic (instBody inst) || any symbolic (instMeasure inst)
    symbolic (Block ss _) = any stmt ss
    stmt SUniversal{} = True
    stmt (SLet _ (RIf _ a b)) = symbolic a || symbolic b
    stmt (SOblig _ b) = symbolic b
    stmt (SAssume b) = symbolic b
    stmt _ = False

type Checks = WriterT [String] (ExceptT String IO)

runChecks :: Checks a -> IO (Either String (a,[String]))
runChecks = runExceptT . runWriterT

-- Positions are diagnostic except for the prelude privilege in rule 6.
proofKey :: Program -> Digest
proofKey prog = artifactKey (B.pack "surface-proof/32/" <> fingerprint input) []
  where
    input = (IM.map totalLength (progInsts prog),
             mapProgram (const noPos) (const "") (const "") prog)

verify :: Checker (Either String)
verify = Checker False proveProgram (\_ _ _ action -> action)

proveProgram :: Goal -> Program -> Either String ()
proveProgram goal prog = do
  checkMeasureDependencies prog
  let failures = prove prog
      suffix = case goal of
        Promise _ -> ""
        Entry _ -> "(spec 9.4: an obligation the compiler cannot prove is an error)"
  unless (null failures) (Left (unlines (map show failures) ++ suffix))
  checkTermination prog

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

checkStored :: FilePath -> Goal -> Program -> Checks ()
checkStored dir goal prog = do
  let key = proofKey prog
      label = case goal of
        Promise name -> name
        Entry name -> name
      note result = tell ["proof " ++ label ++ " [" ++ result ++ "]"]
  record <- liftIO (loadArtifact dir key)
  if record == Just (B.pack "verified")
    then do
      liftEither (checkMeasureDependencies prog)
      liftEither (checkTermination prog)
      note "cached"
    else do
      liftEither (proveProgram goal prog)
      liftIO (storeArtifact dir key (B.pack "verified"))
      note "miss"

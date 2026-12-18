-- | The compiler driver: source files in, core terms out.
module Surface.Compile
  ( Loaded (..), loadProgram, loadTyped, fromSources, checkFile, compileTests
  , Compiled, cStep, cPredictor, cWarnings, cIR, cErased, cRecursion, cFunctions, cBody, cStatePredicate
  , compileFile, compileLoaded, compileAlternatives, compilePlans
  , checkFileWith, compileFileWith, compileTestsWith, compilePlansWith, checkStateInvariant
  ) where

import Control.Monad.Except (MonadError, catchError, liftEither)
import Control.Monad.IO.Class (liftIO)
import Data.List (nubBy)
import Data.Function (on)
import qualified Data.Map as M
import Numeric.Natural (Natural)
import System.Directory (doesFileExist)
import System.FilePath (takeBaseName, takeDirectory, takeExtension, (</>), (<.>))

import Core.Cost (Model(Reference))
import Core.Report
import Core.Term
import Surface.Elab
import Surface.IR
import Surface.Lower
import qualified Surface.Traversal as T
import qualified Surface.Recursion as P
import Surface.Parser
import Surface.Prelude (bundledSources)
import qualified Surface.ProofCache as Proof
import Surface.Prove (proveInvariant)
import Surface.Syntax
import Surface.Typed (Interface, checkTestsUsing, checkForCompilation)

data Loaded = CheckedSources
  { ldPrelude :: Module
  , ldModules :: M.Map String Module
  , ldMain :: String
  , ldSources :: M.Map String TypedModule
  , ldStatePredicate :: String -> Either String String
  }

-- | A source file and all of its imports use the same language.
-- Local siblings take precedence over bundled library modules. A missing
-- entry point is always an error, even if its basename is a library.
loadSources :: FilePath -> IO (Either String (M.Map String TypedModule))
loadSources path = go M.empty [(takeBaseName path,path)]
  where
    go mods [] = pure (Right mods)
    go mods ((name,file):rest)
      | M.member name mods = go mods rest
      | otherwise = do
          ok <- doesFileExist file
          source <- if ok then Just . (file,) <$> readFile file
                    else pure $ if M.null mods then Nothing else
                           ("<lib/" ++ name ++ ".surface>",) <$> lookup name bundledSources
          case source of
            Nothing -> pure (Left ("cannot find " ++ file))
            Just (origin,src) -> case parseTyped origin src of
              Left err -> pure (Left err)
              Right m -> do
                -- Direct checks of the shipped library need its primitives too.
                -- A sibling never opts in by choosing the same name.
                let shipped = M.null mods && lookup name bundledSources == Just src
                go (M.insert name (m {bundled = not ok || shipped}) mods)
                  (rest ++ [(i,takeDirectory path </> i <.> "surface") | (_,i) <- modImports (typedBody m)])

loadTyped :: FilePath -> IO (Either String (Loaded,Interface))
loadTyped path = do
  sources <- surfaceSources path
  pure (sources >>= flip fromSources (takeBaseName path))

fromSources :: M.Map String TypedModule -> String -> Either String (Loaded,Interface)
fromSources sources mainName = do
  (loaded,api,_) <- prepare Proof.verify sources mainName
  pure (loaded,api)

prepare :: MonadError String m => Proof.Checker m -> M.Map String TypedModule -> String
        -> m (Loaded,Interface,[(TypedModule,[String])])
prepare checker sources mainName = do
  (prelude,(modules,api),proposals,predicate) <- checkForCompilation checker sources mainName
  pure (CheckedSources prelude modules mainName sources predicate,api,proposals)

loadProgram :: FilePath -> IO (Either String Loaded)
loadProgram path = fmap (fmap fst) (loadTyped path)

-- Check libraries as well as programs. A temporary empty step lets the
-- prover check closed bindings without manufacturing an executable entry.
checkFile :: FilePath -> IO (Either String [String])
checkFile path = fmap (fmap fst) (checkFileWith Nothing path)

checkFileWith :: Maybe FilePath -> FilePath -> IO (Either String ([String],[String]))
checkFileWith store path = fmap (fmap (\(c,notes) -> (cWarnings c,notes))) (compileSource store ensure path)
  where
    ensure m | any ((== "step") . defName) (modDefs m) = m
             | otherwise = m {modDefs = dummy : modDefs m}
    dummy = Def "step" noPos [Clause noPos [PWild] (EPair (ENat 0) (ENat 0))] Nothing Nothing

-- | A checked source and its derived artifacts. Export ordinary functions
-- so record updates cannot replace a step underneath its metadata.
data Compiled = Compiled
  { output :: LoweredProgram
  , prediction :: Predictor
  , warnings :: [String]
  , statePredicate :: String -> Either String ErasedProgram
  }

cStep :: Compiled -> Term
cStep = loweredStep . output

cPredictor :: Compiled -> Predictor
cPredictor = prediction

cWarnings :: Compiled -> [String]
cWarnings = warnings

-- | Inspection views. Neither can be passed directly to lowering.
cIR, cErased :: Compiled -> Program
cIR = originalIR . loweredSource . output
cErased = erasedIR . loweredSource . output

cRecursion :: Compiled -> Maybe P.Plan
cRecursion = loweredRecursion . output

cFunctions :: Compiled -> [(String,Term)]
cFunctions = loweredFunctions . output

cBody :: Compiled -> T.Body
cBody = loweredBody . output

cStatePredicate :: Compiled -> String -> Either String Program
cStatePredicate compiled name = erasedIR <$> statePredicate compiled name

compileLoaded :: Loaded -> Either String Compiled
compileLoaded = compileUsing Proof.verify "step"

compileUsing :: MonadError String m => Proof.Checker m -> String -> Loaded -> m Compiled
compileUsing checker label l = do
  ir <- specialize checker (Proof.Entry label) Nothing (ldPrelude l) (ldModules l) (ldMain l)
  let predicate name = do
        key <- ldStatePredicate l name
        prog <- elaboratePredicate key (ldPrelude l) (ldModules l) (ldMain l)
        eraseVerified <$> Proof.checkProgram Proof.verify name prog
  compileIR checker label predicate ir

compileTests :: FilePath -> IO (Either String [(String,Term)])
compileTests path = fmap (fmap fst) (compileTestsWith Nothing path)

compileTestsWith :: Maybe FilePath -> FilePath -> IO (Either String ([(String,Term)],[String]))
compileTestsWith store path = Proof.runChecks $ do
  sources <- liftIO (surfaceSources path) >>= liftEither
  let owner = takeBaseName path
      checker = Proof.cached store
  (prelude,(modules,tests)) <- checkTestsUsing checker sources owner
  let oneTest (name,key) = do
        ir <- specialize checker (Proof.Entry name) (Just key) prelude modules owner
        c <- compileIR checker name (const (Left "a closed test has no stream state")) ir
        pure (name,cStep c)
  mapM oneTest tests

compileIR :: MonadError String m => Proof.Checker m -> String -> (String -> Either String ErasedProgram)
          -> (Program,[String]) -> m Compiled
compileIR checker name predicate (prog,warns) = do
  checked <- Proof.checkProgram checker name prog
  lowered <- liftEither (planFuel (eraseVerified checked) >>= lower)
  pure Compiled
    { output = lowered
    , prediction = predictor Reference Standard (loweredStep lowered)
    , warnings = warns ++ loweredWarnings lowered
    , statePredicate = predicate
    }

compileFile :: FilePath -> IO (Either String Compiled)
compileFile path = fmap (fmap fst) (compileFileWith Nothing path)

-- Check the predicate independently on arbitrary raw states. The
-- induction itself is specific to this step and these two limits.
checkStateInvariant :: String -> Natural -> Natural -> Compiled -> Either String ()
checkStateInvariant name s i original = do
  predicate <- statePredicate original name
  proveInvariant s i (erasedIR predicate) (cErased original)

surfaceSources :: FilePath -> IO (Either String (M.Map String TypedModule))
surfaceSources path | takeExtension path /= ".surface" = pure (Left "expected a .surface source file")
surfaceSources path = loadSources path

compileFileWith :: Maybe FilePath -> FilePath -> IO (Either String (Compiled,[String]))
compileFileWith store = compileSource store id

compileSource :: Maybe FilePath -> (Module -> Module) -> FilePath -> IO (Either String (Compiled,[String]))
compileSource store adjust path = Proof.runChecks $ do
  sources <- liftIO (surfaceSources path) >>= liftEither
  let checker = Proof.cached store
      name = takeBaseName path
  (loaded,_,_) <- prepare checker sources name
  compileUsing checker "step" loaded {ldModules = M.adjust adjust name (ldModules loaded)}

-- | Keep complete compilations together. A candidate cannot rescue a
-- rejected source, and failure to recheck it leaves the original usable.
compileAlternatives :: FilePath -> IO (Either String (Compiled,Maybe Compiled,[String]))
compileAlternatives path = fmap firstChoice <$> compilePlans 1 path
  where
    firstChoice (original,[],notes) = (original,Nothing,notes)
    firstChoice (original,(other,changes):_,notes) = (original,Just other,changes ++ notes)

-- | Bound attempts, including failed rechecks and duplicates. Preserve
-- the first derivation of each distinct core term and always retain the
-- source as a separate fallback.
compilePlans :: Int -> FilePath -> IO (Either String (Compiled,[(Compiled,[String])],[String]))
compilePlans = compilePlansWith Nothing

compilePlansWith :: Maybe FilePath -> Int -> FilePath -> IO (Either String (Compiled,[(Compiled,[String])],[String]))
compilePlansWith store limit path
  | limit < 1 = pure (Left "expected a positive rewrite search limit")
  | takeExtension path /= ".surface" = pure (Left "proof optimization requires a .surface source file")
  | otherwise = do
      result <- Proof.runChecks $ do
        sources <- liftIO (loadSources path) >>= liftEither
        let name = takeBaseName path
            checker = Proof.cached store
        (loaded,_,proposals) <- prepare checker sources name
        original <- compileUsing checker "step" loaded
        let attempt (i,(proposal,changes)) = do
              let recheck = do
                    (candidate,_,_) <- prepare checker (M.insert name proposal sources) name
                    compileUsing checker ("proposal " ++ show i) candidate
              checked <- (Right <$> recheck) `catchError` (pure . Left)
              pure (checked,changes)
            (batch,rest) = splitAt limit proposals
        tried <- mapM attempt (zip [1::Int ..] batch)
        let distinct = nubBy ((==) `on` (cStep . fst))
              [(c,changes) | (Right c,changes) <- tried, cStep c /= cStep original]
            notes = ["no applicable law" | null batch] ++
                    ["rewrite search limit reached" | not (null rest)] ++
                    ["skipped rewrite after failed recheck: " ++ reason | (Left reason,_) <- tried] ++
                    ["rewrites produced identical core" | not (null batch), null distinct,
                      any (either (const False) (const True) . fst) tried]
        pure (original,distinct,notes)
      pure (fmap (\((c,plans,notes),proofs) -> (c,plans,proofs ++ notes)) result)

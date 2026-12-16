-- | The compiler driver: source files in, core terms out.
module Surface.Compile
  ( Loaded (..), loadProgram, loadTyped, fromSources, checkFile
  , Compiled (..), compileFile, compileLoaded
  ) where

import qualified Data.Map as M
import System.Directory (doesFileExist)
import System.FilePath (takeBaseName, takeDirectory, takeExtension, (</>), (<.>))

import Core.Cost (Model(Reference))
import Core.Report
import Core.Term
import Surface.Elab
import Surface.IR
import Surface.Lower
import qualified Surface.Recursion as P
import Surface.Parser
import Surface.Prelude (bundledSources)
import Surface.Prove
import Surface.Syntax
import Surface.Typed (Interface, checkModules, typedPrelude)

data Loaded = Loaded
  { ldPrelude :: Module
  , ldModules :: M.Map String Module
  , ldMain :: String
  }
  | CheckedSources
  { ldPrelude :: Module
  , ldModules :: M.Map String Module
  , ldMain :: String
  , ldSources :: M.Map String TypedModule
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
              Right m -> go (M.insert name m mods)
                (rest ++ [(i,takeDirectory path </> i <.> "surface") | (_,i) <- modImports (typedBody m)])

loadTyped :: FilePath -> IO (Either String (Loaded,Interface))
loadTyped path | takeExtension path /= ".surface" = pure (Left "expected a .surface source file")
loadTyped path = do
  sources <- loadSources path
  pure (sources >>= flip fromSources (takeBaseName path))

fromSources :: M.Map String TypedModule -> String -> Either String (Loaded,Interface)
fromSources sources mainName = do
  (modules,api) <- checkModules sources mainName
  prelude <- typedPrelude mainName
  pure (CheckedSources prelude modules mainName sources,api)

loadProgram :: FilePath -> IO (Either String Loaded)
loadProgram path = fmap (fmap fst) (loadTyped path)

-- Check libraries as well as programs. A temporary empty step lets the
-- prover check closed bindings without manufacturing an executable entry.
checkFile :: FilePath -> IO (Either String [String])
checkFile path = do
  result <- loadProgram path
  pure $ do
    loaded <- result
    let key = ldMain loaded
        ensure m | any ((== "step") . defName) (modDefs m) = m
                 | otherwise = m {modDefs = dummy : modDefs m}
        dummy = Def "step" noPos [Clause noPos [PWild] (EPair (ENat 0) (ENat 0))] Nothing Nothing
    cWarnings <$> compileLoaded loaded {ldModules = M.adjust ensure key (ldModules loaded)}

-- | The two artifacts of compilation (spec 1.1), and what was learned on
-- the way.
data Compiled = Compiled
  { cStep :: Term             -- ^ the program (8.1)
  , cPredictor :: Predictor             -- ^ its cost program (item 14)
  , cWarnings :: [String]
  , cIR :: Program            -- ^ with proof obligations
  , cErased :: Program        -- ^ without
  , cRecursion :: Maybe P.Link -- ^ Optional metadata tied to this step.
  }

compileLoaded :: Loaded -> Either String Compiled
compileLoaded l = do
  (prog, warns) <- elaborate (ldPrelude l) (ldModules l) (ldMain l)
  let erased = eraseProgram prog
      (failures, linear) = prove prog
  -- Proofs can rely on calls that disappear during dead code elimination.
  checkMeasureDependencies prog
  case failures of
    [] -> Right ()
    fs -> Left (unlines (map show fs) ++ "(spec 9.4: an obligation the compiler cannot prove is an error)")
  checkTermination linear prog
  (step, warns', plan) <- lower linear erased
  pure (Compiled step (predictor Reference Standard step) (warns ++ warns') prog erased (P.Link step <$> plan))

compileFile :: FilePath -> IO (Either String Compiled)
compileFile path = do
  l <- loadProgram path
  pure (l >>= compileLoaded)

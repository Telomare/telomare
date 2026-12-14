-- | The compiler driver: source files in, core terms out.
module Surface.Compile
  ( Loaded (..), loadProgram
  , Compiled (..), cCost, compileFile, compileLoaded
  ) where

import qualified Data.Map as M
import System.Directory (doesFileExist)
import System.FilePath (takeBaseName, takeDirectory, (</>), (<.>))

import Core.Report
import Core.Term
import Surface.Elab
import Surface.IR
import Surface.Lower
import qualified Surface.Recursion as P
import Surface.Parser
import Surface.Prelude
import Surface.Prove
import Surface.Syntax

data Loaded = Loaded
  { ldPrelude :: Module
  , ldModules :: M.Map String Module
  , ldMain :: String
  }

-- | Parse a file and everything it imports. A module @Foo@ is the file
-- @Foo.nl@ next to the main file.
loadProgram :: FilePath -> IO (Either String Loaded)
loadProgram path = case parseModule "<prelude>" preludeSource of
  Left e -> pure (Left ("prelude: " ++ e))
  Right prelude -> do
    let mainName = takeBaseName path
        dir = takeDirectory path
        go mods [] = pure (Right mods)
        go mods ((name, file) : rest)
          | name `M.member` mods = go mods rest
          | otherwise = do
              ok <- doesFileExist file
              if not ok then pure (Left ("cannot find " ++ file)) else do
                src <- readFile file
                case parseModule file src of
                  Left e -> pure (Left e)
                  Right m -> go (M.insert name m mods)
                               (rest ++ [ (i, dir </> i <.> "nl") | (_, i) <- modImports m ])
    r <- go M.empty [(mainName, path)]
    pure (fmap (\mods -> Loaded prelude mods mainName) r)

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

cCost :: Compiled -> Term
cCost = predictionTerm . cPredictor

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
  (step, warns', plan) <- lowerWithPlan linear erased
  pure (Compiled step (predictor Standard step) (warns ++ warns') prog erased (P.Link step <$> plan))

compileFile :: FilePath -> IO (Either String Compiled)
compileFile path = do
  l <- loadProgram path
  pure (l >>= compileLoaded)

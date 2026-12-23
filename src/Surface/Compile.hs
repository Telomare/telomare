-- | The seed verifies a first-order program before erasing proof code.
module Surface.Compile
  ( Loaded(..), loadProgram, loadTyped, fromSources, checkFile, compileTests
  , Compiled, cWarnings, cIR, cErased, compileFile, compileLoaded
  , checkFileWith, compileFileWith, compileTestsWith
  ) where

import Control.Monad.Except (MonadError, liftEither)
import Control.Monad.IO.Class (liftIO)
import qualified Data.Map as M
import System.Directory (doesFileExist)
import System.FilePath (takeBaseName, takeDirectory, takeExtension, (</>), (<.>))

import Surface.Elab
import Surface.Image (Compiled, fromVerified, cIR, cErased, cWarnings)
import Surface.IR
import Surface.Parser
import Surface.Prelude (bundledSources)
import qualified Surface.ProofCache as Proof
import Surface.Syntax
import Surface.Typed (Interface, checkTestsUsing, checkForCompilation)

data Loaded = CheckedSources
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
                           ("<lib/" ++ name ++ ".tel>",) <$> lookup name bundledSources
          case source of
            Nothing -> pure (Left ("cannot find " ++ file))
            Just (origin,src) -> case parseTyped origin src of
              Left err -> pure (Left err)
              Right m -> do
                -- Direct checks of the shipped library need its primitives too.
                -- A sibling never opts in by choosing the same name.
                let shipped = M.null mods && lookup name bundledSources == Just src
                go (M.insert name (m {bundled = not ok || shipped}) mods)
                  (rest ++ [(i,takeDirectory path </> i <.> "tel") | (_,i) <- modImports (typedBody m)])

loadTyped :: FilePath -> IO (Either String (Loaded,Interface))
loadTyped path = do
  sources <- surfaceSources path
  pure (sources >>= flip fromSources (takeBaseName path))

fromSources :: M.Map String TypedModule -> String -> Either String (Loaded,Interface)
fromSources sources mainName = do
  (loaded,api) <- prepare Proof.verify sources mainName
  pure (loaded,api)

prepare :: MonadError String m => Proof.Checker m -> M.Map String TypedModule -> String
        -> m (Loaded,Interface)
prepare checker sources mainName = do
  (prelude,(modules,api)) <- checkForCompilation checker sources mainName
  pure (CheckedSources prelude modules mainName sources,api)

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

compileLoaded :: Loaded -> Either String Compiled
compileLoaded = compileUsing Proof.verify

compileUsing :: MonadError String m => Proof.Checker m -> Loaded -> m Compiled
compileUsing checker l = do
  ir <- specialize checker (Proof.Entry "step") Nothing (ldPrelude l) (ldModules l) (ldMain l)
  compileIR checker "step" ir

compileTests :: FilePath -> IO (Either String [(String,Compiled)])
compileTests path = fmap (fmap fst) (compileTestsWith Nothing path)

compileTestsWith :: Maybe FilePath -> FilePath -> IO (Either String ([(String,Compiled)],[String]))
compileTestsWith store path = Proof.runChecks $ do
  sources <- liftIO (surfaceSources path) >>= liftEither
  let owner = takeBaseName path
      checker = Proof.cached store
  (prelude,(modules,tests)) <- checkTestsUsing checker sources owner
  let oneTest (name,key) = do
        ir <- specialize checker (Proof.Entry name) (Just key) prelude modules owner
        c <- compileIR checker name ir
        pure (name,c)
  mapM oneTest tests

compileIR :: MonadError String m => Proof.Checker m -> String -> (Program,[String]) -> m Compiled
compileIR checker name (prog,warns) = do
  checked <- Proof.checkProgram checker name prog
  pure (fromVerified checked warns)

compileFile :: FilePath -> IO (Either String Compiled)
compileFile path = fmap (fmap fst) (compileFileWith Nothing path)

surfaceSources :: FilePath -> IO (Either String (M.Map String TypedModule))
surfaceSources path | takeExtension path /= ".tel" = pure (Left "expected a .tel source file")
surfaceSources path = loadSources path

compileFileWith :: Maybe FilePath -> FilePath -> IO (Either String (Compiled,[String]))
compileFileWith store = compileSource store id

compileSource :: Maybe FilePath -> (Module -> Module) -> FilePath -> IO (Either String (Compiled,[String]))
compileSource store adjust path = Proof.runChecks $ do
  sources <- liftIO (surfaceSources path) >>= liftEither
  let checker = Proof.cached store
      name = takeBaseName path
  (loaded,_) <- prepare checker sources name
  compileUsing checker loaded {ldModules = M.adjust adjust name (ldModules loaded)}

module Surface.Sources (loadSources) where

import qualified Data.Map as M
import System.Directory (doesFileExist)
import System.FilePath (takeBaseName, takeDirectory, (</>), (<.>))
import Surface.Parser
import Surface.Prelude (bundledSources)
import Surface.Syntax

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

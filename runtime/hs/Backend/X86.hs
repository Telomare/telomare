-- | Packaging and linking for the self-hosted native emitter.
module Backend.X86 (defaultSymbolPrefix, withTempDir, findCCompiler, linkObject, linkObjects) where

import Backend.X86.Runtime (arenaObject, hostObject)
import Backend.X86.Toolchain (findCCompiler, withTempDir)
import Control.Monad (zipWithM_)
import qualified Data.ByteString as BS
import Data.Char (isAlphaNum, isDigit, toLower)
import System.Directory (createDirectoryIfMissing)
import System.Exit (ExitCode(..))
import System.FilePath (takeDirectory, (</>))
import System.Process (readProcessWithExitCode)

defaultSymbolPrefix :: String -> String
defaultSymbolPrefix s =
  let clean = map (\c -> if isAlphaNum c then toLower c else '_') s
  in case clean of
       "" -> "nl_mod"
       c:_ | isDigit c -> "nl_" ++ clean
           | otherwise -> clean

linkObject :: FilePath -> BS.ByteString -> IO (Either String ())
linkObject out object = linkObjects [] out [object,arenaObject,hostObject]

linkObjects :: [String] -> FilePath -> [BS.ByteString] -> IO (Either String ())
linkObjects flags out objects = findCCompiler >>= \found -> case found of
  Left err -> pure (Left err)
  Right cc -> withTempDir $ \dir -> do
    let files = [dir </> show i ++ ".o" | i <- [1..length objects]]
    zipWithM_ BS.writeFile files objects
    createDirectoryIfMissing True (takeDirectory out)
    (code, _, err) <- readProcessWithExitCode cc (["-pthread"] ++ files ++ flags ++ ["-o",out]) ""
    pure $ case code of
      ExitSuccess -> Right ()
      ExitFailure n -> Left ("linking executable failed (exit " ++ show n ++ "):\n" ++ err)

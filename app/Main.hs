module Main (main) where

import Control.Monad (forM_)
import qualified Data.ByteString as BS
import Data.List.NonEmpty (NonEmpty(..))
import System.Directory (copyFile, createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (die, exitWith)
import System.FilePath (takeBaseName, takeDirectory, takeExtension, (</>), (<.>))
import System.IO (hPutStrLn, stderr)
import System.Process (rawSystem)

import qualified Backend.X86 as X86
import Backend.X86.ELF (ElfInput(..), buildElfModule)
import Bindgen.C (defaultPrefix, generateC)
import Bindgen.Haskell (defaultModuleName, generateHaskell)
import Bindgen.Schema (Schema(..))
import Telomare (Definition(..), graphFile, bundled, cachedCompiler, checkFileWithStats, typesFile, inspectFile, optimizationFile, schemaFile, cBindings)
import qualified CompilerHost as Host
import Options
import StoreHost (testCommand, reportCache)
import TerminalHost (terminalHost)

usage :: String
usage = unlines
  [ "Telomare compiler"
  , "  telomare run FILE.tel                    interactive terminal application"
  , "  telomare stream FILE.tel [options]       native stream, one tree per line"
  , "    --state VALUE --jobs N --parallel-stats --cells N --stack N"
  , "    --bank-words N --input-bytes N --parse-slots N --output-bytes N --instructions N"
  , "  telomare build FILE.tel [-o DIR]         native NAME.step and NAME.cost"
  , "  telomare compile FILE.tel [-o PATH] [--emit exe|obj|native-time|native-cost|native-span]"
  , "    --name NAME                            exported prefix for obj"
  , "  telomare check FILE.tel [--store DIR]    check source and optionally reuse verified bundles"
  , "    check, build, compile and stream accept --store DIR with the bundled compiler."
  , "    check, build, compile and stream accept --compiler PATH [--compiler-cells N]"
  , "    to select a trusted compiler executable."
  , "  telomare types FILE.tel                  print the public interface"
  , "  telomare graph FILE.tel                  print definition IDs and dependencies"
  , "  telomare optimizations FILE.tel          inspect native fold and sharing decisions"
  , "  telomare ir FILE.tel                     inspect verified first-order code"
  , "  telomare test FILE.tel [--store DIR] [--no-cache]"
  , "  telomare bindgen FILE.tel --lang haskell|c [-o DIR] [--name NAME]"
  ]

orDie :: Either String a -> IO a
orDie = either die pure

select :: String -> Program -> IO Host.Compiler
select label input = case programStore input of
  Just dir -> pure (cachedCompiler dir (reportCache (hPutStrLn stderr) label))
  Nothing -> maybe (pure bundled) Host.load (compiler input)

object :: NonEmpty ElfInput -> BS.ByteString
object (entry :| bodies) = buildElfModule entry bodies

link :: FilePath -> NonEmpty ElfInput -> IO ()
link path fs = X86.linkObject path (object fs) >>= orDie

writeObject :: FilePath -> NonEmpty ElfInput -> IO ()
writeObject path fs = do
  createDirectoryIfMissing True (takeDirectory path)
  BS.writeFile path (object fs)

main :: IO ()
main = getArgs >>= \args -> case args of
  [] -> putStr usage
  ["--help"] -> putStr usage
  "test" : rest -> testCommand rest
  "build" : rest -> do
    (input,output) <- orDie (buildOptions rest)
    selected <- select "build" input
    let file = programFile input
        dir = maybe (takeDirectory file) id output
        base = dir </> takeBaseName file
    (step,cost) <- Host.build selected file
    -- Finish both links before replacing a previous build.
    X86.withTempDir $ \tmp -> do
      link (tmp </> "step") step
      link (tmp </> "cost") cost
      createDirectoryIfMissing True dir
      mapM_ (\name -> copyFile (tmp </> name) (base <.> name) >> putStrLn (base <.> name)) ["step","cost"]
  "compile" : rest -> do
    (input,emit,outOpt,nameOpt) <- orDie (compileOptions rest)
    selected <- select "compile" input
    let file = programFile input
        base = takeDirectory file </> takeBaseName file
        prefix = maybe (X86.defaultSymbolPrefix (takeBaseName file)) id nameOpt
        (generate,symbol,path) = case emit of
          EmitNativeTime -> (Host.time,"nl_main",base <.> "native-time")
          EmitNativeCost -> (Host.forecast,"nl_main",base <.> "native-cost")
          EmitNativeSpan -> (Host.profile,"nl_main",base <.> "native-span")
          EmitExe -> (Host.native,"nl_main",base)
          EmitObj -> (Host.native,prefix,base <.> "o")
        out = maybe path id outOpt
    fs <- generate selected file symbol
    if emit == EmitObj then writeObject out fs else link out fs
    putStrLn (out ++ ": " ++ show (sum (fmap (BS.length . elfText) fs)) ++ " bytes x86-64 ("
              ++ show (length fs) ++ " self-hosted functions)")
  "bindgen" : rest -> do
    (file,lang,output,nameOpt) <- orDie (bindgenOptions rest)
    let dir = maybe (takeDirectory file) id output
    createDirectoryIfMissing True dir
    case lang of
      BindHaskell -> do
        sc <- schemaFile file >>= orDie
        let name = maybe (defaultModuleName (scName sc)) id nameOpt
            path = dir </> name <.> "hs"
        writeFile path (generateHaskell name sc)
        putStrLn path
      BindC -> do
        let prefix = maybe (defaultPrefix (takeBaseName file)) id nameOpt
            header = prefix <.> "h"
            src = prefix <.> "c"
        (sc,code) <- cBindings file prefix >>= orDie
        let (h,c) = generateC prefix header sc
        forM_ code $ \fs -> do
          let obj = dir </> prefix <.> "native.o"
          writeObject obj fs
          putStrLn obj
        writeFile (dir </> header) h
        writeFile (dir </> src) c
        mapM_ (putStrLn . (dir </>)) [header,src]
  ["run",file] | takeExtension file == ".tel" -> terminalHost file
  "run" : _ -> die "usage: telomare run FILE.tel (interactive terminal apps only)\nFor raw values and execution limits use telomare stream FILE [options]."
  "stream" : rest -> do
    (input,opts) <- orDie (streamOptions rest)
    selected <- select "stream" input
    fs <- Host.native selected (programFile input) "nl_main"
    X86.withTempDir $ \tmp -> do
      let path = tmp </> "step"
      link path fs
      rawSystem path opts >>= exitWith
  "check" : rest -> do
    Program file selected store <- orDie (checkOptions rest)
    case selected of
      Just choice -> Host.load choice >>= \c -> Host.check c file
      Nothing -> do
        (warnings,stats) <- checkFileWithStats store file >>= orDie
        mapM_ (hPutStrLn stderr) warnings
        mapM_ (\_ -> reportCache (hPutStrLn stderr) "check" stats) store
    putStrLn "ok"
  ["types",file] -> typesFile file >>= orDie >>= mapM_ putStrLn
  ["graph",file] -> do
    defs <- graphFile file >>= orDie
    forM_ defs $ \(Definition name digest refs) -> do
      putStrLn (name ++ " #" ++ digest)
      forM_ refs $ \(n,d) -> putStrLn ("  -> " ++ n ++ " #" ++ d)
  ["optimizations",file] -> optimizationFile file >>= orDie >>= putStr
  ["ir",file] -> inspectFile file >>= orDie >>= putStr
  _ -> die usage

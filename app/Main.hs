module Main (main) where

import Control.Monad (forM_, unless, when)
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
import Telomare (Definition(..), Settings(..), checkFile, compilerFor, graphFile, typesFile, inspectFile, optimizationFile, schemaFile, cBindings)
import CompilerChoice (buildNative, choose, installPath, missingNative)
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
  , "  telomare check FILE.tel                  check source"
  , "  telomare types FILE.tel                  print the public interface"
  , "  telomare graph FILE.tel                  print definition IDs and dependencies"
  , "  telomare optimizations FILE.tel          inspect native fold and sharing decisions"
  , "  telomare ir FILE.tel                     inspect verified first-order code"
  , "  telomare test FILE.tel [--no-cache]"
  , "  telomare bindgen FILE.tel --lang haskell|c [-o DIR] [--name NAME]"
  , "  telomare bootstrap [-o PATH]             build the native compiler once per user"
  , ""
  , "  check, build, compile, stream and test accept --store DIR to reuse results and"
  , "  --compiler PATH|embedded [--compiler-cells N] to choose a trusted compiler."
  , "  build, compile, stream and optimizations accept --max-size BYTES to limit the code"
  , "  of the step. The compiler makes calls of repeated code until it fits, or fails."
  ]

orDie :: Either String a -> IO a
orDie = either die pure

select :: String -> Program -> Host.Compiler
select label input = compilerFor (settings input) (reportCache (hPutStrLn stderr) label)

-- The embedded compiler gives the same answers, only slowly.
hint :: IO ()
hint = do
  slow <- missingNative <$> choose Nothing
  when slow $ hPutStrLn stderr
    "telomare: interpreting the compiler. Run `telomare bootstrap` once to make it about 50 times faster."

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
  "bootstrap" : rest -> do
    (choice,output) <- orDie (bootstrapOptions rest)
    path <- maybe installPath pure output
    selected <- choose (compiler choice)
    buildNative selected path
    putStrLn path
  _ -> unless ("--compiler" `elem` args) hint >> command args

command :: [String] -> IO ()
command args = case args of
  "test" : rest -> testCommand rest
  "build" : rest -> do
    (input,output) <- orDie (buildOptions rest)
    let selected = select "build" input
        file = programFile input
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
    let selected = select "compile" input
        file = programFile input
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
    fs <- Host.native (select "stream" input) (programFile input) "nl_main"
    X86.withTempDir $ \tmp -> do
      let path = tmp </> "step"
      link path fs
      rawSystem path opts >>= exitWith
  "check" : rest -> do
    Program file choice <- orDie (checkOptions rest)
    (warnings,hit) <- checkFile choice file >>= orDie
    mapM_ (hPutStrLn stderr) warnings
    mapM_ (\_ -> reportCache (hPutStrLn stderr) "check" hit) (store choice)
    putStrLn "ok"
  ["types",file] -> typesFile file >>= orDie >>= mapM_ putStrLn
  ["graph",file] -> do
    defs <- graphFile file >>= orDie
    forM_ defs $ \(Definition name digest refs) -> do
      putStrLn (name ++ " #" ++ digest)
      forM_ refs $ \(n,d) -> putStrLn ("  -> " ++ n ++ " #" ++ d)
  "optimizations" : rest -> do
    Program file choice <- orDie (reportOptions rest)
    optimizationFile choice file >>= orDie >>= putStr
  ["ir",file] -> inspectFile file >>= orDie >>= putStr
  _ -> die usage

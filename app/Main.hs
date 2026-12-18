module Main (main) where

import Control.Monad (forM_, when)
import Data.List (isPrefixOf, isSuffixOf)
import Data.List.NonEmpty (NonEmpty(..))
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (die, exitFailure)
import System.FilePath (takeBaseName, takeDirectory, (</>), (<.>))
import System.IO
import ArenaHost (arenaHost)
import qualified Backend.Arena as A
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.X86 as X86
import Bindgen.C (defaultPrefix, generateC)
import Bindgen.Haskell (defaultModuleName, generateHaskell)
import Bindgen.Schema (Schema(..), extractSchema)
import Options (BindLang(..), BuildScope(..), EmitKind(..), Policy(..), Stream(..), bindgenOptions, buildOptions, checkOptions, compileOptions, streamOptions)
import ProofHost (buildStep, interpreterHost)
import StoreHost (storeCommand, showCommand, testCommand)
import TerminalHost (terminalHost)

import Core.Library (compile)
import Core.Report
import Core.Eval
import Core.Term
import Core.Text
import Core.Value
import Surface.Compile
import Surface.Plans
import Surface.IR

usage :: String
usage = unlines
  [ "newlang: compiler for a total language with a point-free core"
  , ""
  , "  Source files use .surface"
  , "  newlang run FILE.surface         start an interactive terminal application"
  , "  newlang types FILE.surface       print the public interface"
  , "  newlang build FILE [-o DIR] [--schema S] [--model M] [--proof-opt]   compile to FILE.core and FILE.cost.core"
  , "      --domain FILE      certify one plan for all declared states and inputs"
  , "      --max-state-nodes S --max-input-nodes I"
  , "                         prove state closure and fixed per-step bounds for a stream"
  , "      --state-invariant NAME   also prove a Fix List -> Bool predicate on saved states"
  , "      --all-inputs       prove ceilings a+bD+cL+dLD (prefix space with H0+)"
  , "                         L = annotated boundary size, D = digits(L)"
  , "      --contracts        infer, reuse and show traversal contracts with --all-inputs"
  , "    Build and stream interpreter options"
  , "      --store DIR        reuse predictors, contracts and checked rewrites in a trusted store"
  , "      --proof-opt        search checked mapping rewrites (.surface)"
  , "      --rewrite-limit N  cap source attempts and total alternatives (default 7)"
  , "      --max-time N       model time ceiling (build requires a certification scope)"
  , "      --max-space N      model space ceiling (build requires a certification scope)"
  , "      --max-allocation N allocation ceiling, implies --schema allocation"
  , "  newlang compile FILE [-o PATH] [--emit exe|obj|asm] [--name N]  compile to x86-64 native code"
  , "  newlang bindgen FILE.surface --lang haskell|c [-o DIR] [--name N]  generate host bindings"
  , "  newlang check FILE [--store DIR]  check source and optionally reuse proofs"
  , "  newlang hash FILE [--store DIR]  store canonical Core and print its SHA-256 ID"
  , "  newlang show ID [--store DIR]    print a stored Core term"
  , "  newlang test FILE.surface [--store DIR] [--no-cache]"
  , "                                   run closed Bool tests (testName or test_name)"
  , "                                   default store is .newlang/store"
  , "  newlang arena-cost FILE STATE INPUT    forecast one arena step (experimental)"
  , "  newlang stream FILE [options]    process raw values (.surface or .core)"
  , "                                   one input value per line on stdin,"
  , "                                   one output per line on stdout"
  , "      --backend NAME     arena (default) or interpreter"
  , "      --state VALUE      initial state (default 0)"
  , "    Interpreter options (require --backend interpreter)"
  , "      --prediction-timeout-ms N  decline incomplete prediction after N milliseconds"
  , "      --cost             print model bounds before each step"
  , "      --schema S         standard (default) or allocation for build and stream"
  , "      --measure          print the step's exact cost under the model"
  , "      --model M          reference (default) or digits for build and stream"
  , "      --budget N         reject steps whose time bound exceeds N (15.5)"
  , "    Arena options"
  , "      --jobs N           workers for state-preserving unchecked steps (default 1)"
  , "      --cells N          value arena capacity (65536)"
  , "      --bank-words N     64-bit words per scratch bank (256)"
  , "      --input-bytes N    UTF-8 bytes per record (1048576)"
  , "      --parse-slots N    pending values and delimiters (65536)"
  , "      --output-bytes N   ASCII bytes per output (1048576)"
  , "      --instructions N   flat instructions per step (2000000)"
  , "    Checked arena options (experimental, --checked)"
  , "      --max-work N         dispatch work units per record (required)"
  , "      --max-space N        logical payload bytes per record (required)"
  , "      --array-bytes N      combined session array cap (required)"
  , "      --prediction-fuel N  simulation units per record (2000000)"
  , "      --prediction-cells N scratch cells (defaults to --cells)"
  , "      --prediction-words N scratch bank width (defaults to --bank-words)"
  , "      --show-demand        report successful steps on stderr"
  , "  newlang eval FILE.core VALUE     apply a core term to a value"
  , "  newlang ir FILE                  show the first-order intermediate form"
  , ""
  , "Values: 12, (a, b), [a, b, c], \"text\"."
  ]

main :: IO ()
main = do
  args <- getArgs
  case args of
    "hash" : rest -> storeCommand loadStep rest
    "show" : rest -> showCommand rest
    "test" : rest -> testCommand rest
    "build" : rest -> do
      (file, output, policy, domain) <- orDie (buildOptions rest)
      let extraction = case domain of
            AllInputs True limits -> ByCost (costModel policy) limits
            FiniteDomain _ -> ByCost (costModel policy) []
            InductiveStream{} -> ByCost (costModel policy) []
            _ -> BySize
      plan <- loadChoices policy extraction file >>= buildStep policy domain
      let (step,p) = stepPrediction plan
          dir = maybe (takeDirectory file) id output
          base = dir </> takeBaseName file
          program = renderTerm "step" step
          cost = renderPredictor p
      createDirectoryIfMissing True dir
      writeFile (base <.> "core") (renderedText program)
      writeFile (base <.> "cost.core") (renderedText cost)
      putStrLn (base <.> "core" ++ ": " ++ show (renderedSize program) ++ " term nodes")
      putStrLn (base <.> "cost.core" ++ ": " ++ show (renderedSize cost) ++ " term nodes, "
                ++ show (renderedDistinct cost) ++ " distinct")
    "compile" : rest -> do
      (file, emit, outOpt, nameOpt) <- orDie (compileOptions rest)
      step <- loadStep file
      let base = takeDirectory file </> takeBaseName file
      case emit of
        EmitExe -> do
          when (nameOpt /= Nothing) (die "--name is only supported with --emit obj or --emit asm")
          art <- either (die . show) pure (X86.compileTerm "nl_main" step)
          let outPath = maybe base id outOpt
          X86.linkExecutable outPath art >>= orDie
          let st = X86.artStats art
          putStrLn (outPath ++ ": " ++ show (X86.stCodeBytes st) ++ " bytes x86-64 ("
                    ++ show (X86.stRegSlots st) ++ "/" ++ show (X86.stSlots st)
                    ++ " slots in registers, " ++ show (X86.stSites st) ++ " safepoints)")
        EmitObj -> do
          let pfx = maybe (X86.defaultSymbolPrefix (takeBaseName file)) id nameOpt
              outPath = maybe (base <.> "o") id outOpt
          art <- either (die . show) pure (X86.compileTerm pfx step)
          X86.writeObject outPath art
          let st = X86.artStats art
          putStrLn (outPath ++ ": " ++ show (X86.stCodeBytes st) ++ " bytes x86-64 ("
                    ++ show (X86.stRegSlots st) ++ "/" ++ show (X86.stSlots st)
                    ++ " slots in registers, " ++ show (X86.stSites st) ++ " safepoints)")
        EmitAsm -> do
          let pfx = maybe (X86.defaultSymbolPrefix (takeBaseName file)) id nameOpt
          art <- either (die . show) pure (X86.compileTerm pfx step)
          let text = X86.formatArtifact art
          case outOpt of
            Nothing -> putStr text
            Just outPath -> do
              createDirectoryIfMissing True (takeDirectory outPath)
              writeFile outPath text
              putStrLn outPath
    "bindgen" : rest -> do
      (file, lang, output, nameOpt) <- orDie (bindgenOptions rest)
      loaded <- loadProgram file >>= orDie
      sc <- orDie (extractSchema loaded)
      let dir = maybe (takeDirectory file) id output
      createDirectoryIfMissing True dir
      case lang of
        BindHaskell -> do
          let modName = maybe (defaultModuleName (scName sc)) id nameOpt
              outPath = dir </> modName <.> "hs"
          writeFile outPath (generateHaskell modName sc)
          putStrLn outPath
        BindC -> do
          mFlat <- if scHasStep sc
            then do
              c <- orDie (compileLoaded loaded)
              mapM_ (hPutStrLn stderr) (cWarnings c)
              let graph = G.lower (compile True (cStep c))
              plan <- either (die . show) pure (M.prepare graph)
              pure (Just (M.flatten plan))
            else pure Nothing
          let pfx = maybe (defaultPrefix (scName sc)) id nameOpt
              hdrName = pfx <.> "h"
              hdrPath = dir </> hdrName
              srcPath = dir </> pfx <.> "c"
              (hdr, src) = generateC pfx hdrName sc mFlat
          writeFile hdrPath hdr
          writeFile srcPath src
          putStrLn hdrPath
          putStrLn srcPath
    ["run",file] | sourceFile file -> terminalHost file
    "run" : _ -> die "usage: newlang run FILE.surface (interactive terminal apps only)\nFor raw values and backend options use newlang stream FILE [options]."
    "stream" : rest -> do
      (file, opts) <- orDie (streamOptions rest)
      case opts of
        Arena limits seed checked jobs -> do
          program <- if sourceFile file then Right <$> loadSurface file else Left <$> loadStep file
          arenaHost limits seed checked jobs program
        Interpreter policy costs measured budget seed timeout -> do
          let search = rewriteSearch policy
          plans <- case search of
            Nothing | sourceFile file -> (:| []) . cStep <$> loadSurfaceWith (analysisStore policy) file
                    | otherwise -> (:| []) <$> loadStep file
            Just _ -> fmap planStep . snd <$> loadChoices policy (ByCost (costModel policy) []) file
          interpreterHost policy plans costs measured budget seed timeout
    ["--help"] -> putStr usage
    ["arena-cost",file,state,input] -> do
      term <- loadStep file
      s <- orDie (parseVal state)
      i <- orDie (parseVal input)
      (_,estimate) <- either (die . show) pure (A.prepareForecast term)
      let f = estimate s i
      f `seq` putStrLn ("forecast " ++ A.forecastModel)
      mapM_ (\(label,value) -> putStrLn (label ++ " " ++ show value))
        [ ("dispatch-work",A.dispatchWork f), ("dispatch-cells",A.dispatchCells f)
        , ("dispatch-instructions",A.dispatchInstructions f)
        , ("entry-cells",A.entryCells f), ("fresh-cells",A.freshCells f)
        , ("capacity-cells",A.capacityCells f), ("bank-words",A.scratchWords f)
        , ("output-bytes",A.resultBytes f) ]
    "arena-cost" : _ -> die "usage: newlang arena-cost FILE STATE INPUT"
    "check" : rest -> do
      (file,store) <- orDie (checkOptions rest)
      (warnings,notes) <- checkFileWith store file >>= orDie
      mapM_ traceStore notes
      mapM_ (hPutStrLn stderr) warnings
      putStrLn "ok"
    _ | any ("--" `isPrefixOf`) args -> die "options are supported only for stream, build, check, compile, bindgen, hash, show and test"
    ["types", file] -> do
      (_,api) <- loadTyped file >>= orDie
      mapM_ putStrLn api
    ["eval", file, v] -> do
      src <- readFile file
      apply <- case parsePredictor src of
        Right p -> pure (preparePredictor p)
        Left _ -> evalWith True <$> orDie (parseTermAt file src)
      x <- orDie (parseVal v)
      putStrLn (showVal (apply x))
    ["ir", file] -> do
      c <- compileFile file >>= orDie
      putStr (ppProgram (cErased c))
    _ -> putStr usage

orDie :: Either String a -> IO a
orDie (Left e) = hPutStrLn stderr e >> exitFailure
orDie (Right a) = pure a

loadSurface :: FilePath -> IO Compiled
loadSurface = loadSurfaceWith Nothing

traceStore :: String -> IO ()
traceStore = hPutStrLn stderr . ("store: " ++)

loadSurfaceWith :: Maybe FilePath -> FilePath -> IO Compiled
loadSurfaceWith store file = do
  (c,notes) <- compileFileWith store file >>= orDie
  mapM_ traceStore notes
  mapM_ (hPutStrLn stderr) (cWarnings c)
  pure c

traceChoice :: String -> IO ()
traceChoice = hPutStrLn stderr . ("proof-opt: " ++)

loadChoices :: Policy -> Extraction -> FilePath -> IO (Compiled,NonEmpty StepPlan)
loadChoices policy extraction file = case rewriteSearch policy of
  Nothing -> do
    original <- loadSurfaceWith (analysisStore policy) file
    pure (original,stepPlan original :| [])
  Just limit -> do
    (original,others,notes) <- searchPlansWith extraction (analysisStore policy) limit file >>= orDie
    mapM_ (hPutStrLn stderr) (cWarnings original)
    forM_ (zip [1::Int ..] others) $ \(n,(_,changes)) ->
      mapM_ (traceChoice . (("plan " ++ show n ++ " ") ++)) changes
    mapM_ traceChoice notes
    pure (original,stepPlan original :| map fst others)

sourceFile :: FilePath -> Bool
sourceFile file = ".surface" `isSuffixOf` file

loadStep :: FilePath -> IO Term
loadStep file
  | sourceFile file = cStep <$> loadSurface file
  | otherwise = readFile file >>= orDie . parseTermAt file

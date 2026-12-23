module Main (main) where

import Control.Monad (forM_)
import qualified Data.ByteString as BS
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
import Backend.X86.ELF (ElfInput(..), buildElfModule)
import Bindgen.C (defaultPrefix, generateC)
import Bindgen.Haskell (defaultModuleName, generateHaskell)
import Bindgen.Schema (Schema(..), extractSchema)
import BundledCompiler (bundled)
import qualified CompilerHost as Host
import Options (Program(..), BindLang(..), BuildScope(..), EmitKind(..), NativeBackend(..), Policy(..), Stream(..), bindgenOptions, buildOptions, checkOptions, compileOptions, streamOptions)
import ProofHost (buildStep, interpreterHost)
import StoreHost (storeCommand, showCommand, testCommand)
import TerminalHost (terminalHost)

import Core.Cost (Model(Digits))
import Core.Report
import Core.Eval
import Core.Term
import Core.Text
import Core.Value
import Surface.Compile
import Surface.Plans
import Surface.IR (ppProgram)

usage :: String
usage = unlines
  [ "Telomare compiler"
  , ""
  , "  Source files use .tel"
  , "  telomare run FILE.tel             start an interactive terminal application"
  , "    Compiler selection for check, build, compile and stream"
  , "      --compiler PATH        use a trusted executable or saved Core for .tel input"
  , "      --compiler-cells N     external compiler arena capacity (default 3000000)"
  , "  telomare types FILE.tel           print the public interface"
  , "  telomare build FILE [-o DIR] [--schema S] [--model M] [--proof-opt]   compile to FILE.core and FILE.cost.core"
  , "      --domain FILE      certify one plan for all declared states and inputs"
  , "      --max-state-nodes S --max-input-nodes I"
  , "                         prove state closure and fixed per-step bounds for a stream"
  , "      --state-invariant NAME   also prove a Fix List -> Bool predicate on saved states"
  , "      --all-inputs       prove ceilings a+bD+cL+dLD (prefix space with H0+)"
  , "                         L = annotated boundary size, D = digits(L)"
  , "      --contracts        infer, reuse and show traversal contracts with --all-inputs"
  , "    Build and stream interpreter options"
  , "      --store DIR        reuse predictors, contracts and checked rewrites in a trusted store"
  , "      --proof-opt        search checked mapping rewrites (.tel)"
  , "      --rewrite-limit N  cap source attempts and total alternatives (default 7)"
  , "      --max-time N       model time ceiling (build requires a certification scope)"
  , "      --max-space N      model space ceiling (build requires a certification scope)"
  , "      --max-allocation N allocation ceiling, implies --schema allocation"
  , "  telomare compile FILE [-o PATH] [--emit exe|obj|asm|core|bend|native-time|native-cost|native-span] [--name N] [--seed]"
  , "                         bend: the step as a module over proofs/bend/Spec.bend"
  , "                         .tel exe, obj and native forecasts use bundled BuildMain"
  , "                         --seed selects the original native backend for exe and obj"
  , "                         native-time predicts exact instruction meter debits"
  , "                         native-span reports work, span, forks, depth and cells"
  , "                         native-cost links a forecast for the self-hosted step"
  , "                         asm lists the Core backend. Other commands default to the seed"
  , "  telomare bindgen FILE.tel --lang haskell|c [-o DIR] [--name N]  generate host bindings"
  , "  telomare check FILE [--store DIR]  check source and optionally reuse proofs"
  , "  telomare hash FILE [--store DIR]  store canonical Core and print its SHA-256 ID"
  , "  telomare show ID [--store DIR]    print a stored Core term"
  , "  telomare test FILE.tel [--store DIR] [--no-cache]"
  , "                                   run closed Bool tests (testName or test_name)"
  , "                                   default store is .telomare/store"
  , "  telomare arena-cost FILE STATE INPUT    forecast one arena step (experimental)"
  , "  telomare stream FILE [options]    process raw values (.tel or .core)"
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
  , "  telomare eval FILE.core VALUE     apply a core term to a value"
  , "  telomare ir FILE                  show the first-order intermediate form"
  , ""
  , "Values: 12, (a, b), [a, b, c], \"text\"."
  ]

main :: IO ()
main = do
  args <- getArgs
  case args of
    "hash" : rest -> storeCommand (loadStep . seedProgram) rest
    "show" : rest -> showCommand rest
    "test" : rest -> testCommand rest
    "build" : rest -> do
      (input, output, policy, domain) <- orDie (buildOptions rest)
      (step,cost) <- buildProgram input policy domain
      let file = programFile input
          dir = maybe (takeDirectory file) id output
          base = dir </> takeBaseName file
          program = renderTerm "step" step
      createDirectoryIfMissing True dir
      writeFile (base <.> "core") (renderedText program)
      writeFile (base <.> "cost.core") (renderedText cost)
      putStrLn (base <.> "core" ++ ": " ++ show (renderedSize program) ++ " term nodes")
      putStrLn (base <.> "cost.core" ++ ": " ++ show (renderedSize cost) ++ " term nodes, "
                ++ show (renderedDistinct cost) ++ " distinct")
    "compile" : rest -> do
      (input, emit, outOpt, nameOpt) <- orDie (compileOptions rest)
      let file = programFile input
          base = takeDirectory file </> takeBaseName file
          emitText text = case outOpt of
            Nothing -> putStr text
            Just outPath -> do
              createDirectoryIfMissing True (takeDirectory outPath)
              writeFile outPath text
              putStrLn outPath
          reportNative outPath art = do
            let st = X86.artStats art
                bodies = length (X86.artBodies art) - 1
                suffix = case bodies of
                  0 -> ""
                  1 -> ", 1 out-of-line loop body"
                  n -> ", " ++ show n ++ " out-of-line loop bodies"
            putStrLn (outPath ++ ": " ++ show (X86.stCodeBytes st) ++ " bytes x86-64 ("
                      ++ show (X86.stRegSlots st) ++ "/" ++ show (X86.stSlots st)
                      ++ " slots in registers, " ++ show (X86.stSites st) ++ " safepoints" ++ suffix ++ ")")
          prefix = maybe (X86.defaultSymbolPrefix (takeBaseName file)) id nameOpt
          native backend pfx outPath link = case backend of
            SeedNative -> do
              step <- loadStep input
              art <- either (die . show) pure (X86.compileTerm pfx step)
              if link then X86.linkExecutable outPath art >>= orDie
                      else X86.writeObject outPath art
              reportNative outPath art
            SelfHosted -> do
              let generate = case emit of
                    EmitNativeTime -> Host.time
                    EmitNativeCost -> Host.forecast
                    EmitNativeSpan -> Host.profile
                    _ -> Host.native
              selected <- maybe (pure bundled) Host.load (compiler input)
              fs@(entry :| bodies) <- generate selected file pfx
              let object = buildElfModule entry bodies
                  bytes = sum (fmap (BS.length . elfText) fs)
              if link then X86.linkObject outPath object >>= orDie
                      else do
                        createDirectoryIfMissing True (takeDirectory outPath)
                        BS.writeFile outPath object
              putStrLn (outPath ++ ": " ++ show bytes ++ " bytes x86-64 ("
                        ++ show (length fs) ++ " self-hosted functions)")
      case emit of
        EmitCore -> loadStep input >>= emitText . printTerm "step"
        -- For proofs/bend/artifact, next to proofs/bend/Spec.bend.
        EmitBend -> loadStep input >>= emitText . printBend "step" "../Spec.bend"
        EmitNativeSpan -> native SelfHosted "nl_main" (maybe (base <.> "native-span") id outOpt) True
        EmitNativeTime -> native SelfHosted "nl_main" (maybe (base <.> "native-time") id outOpt) True
        EmitNativeCost -> native SelfHosted "nl_main" (maybe (base <.> "native-cost") id outOpt) True
        EmitExe backend -> native backend "nl_main" (maybe base id outOpt) True
        EmitObj backend -> native backend prefix (maybe (base <.> "o") id outOpt) False
        EmitAsm -> do
          step <- loadStep input
          art <- either (die . show) pure (X86.compileTerm prefix step)
          emitText (X86.formatArtifact art)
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
              let graph = G.lowerTerm (cStep c)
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
    "run" : _ -> die "usage: telomare run FILE.tel (interactive terminal apps only)\nFor raw values and backend options use telomare stream FILE [options]."
    "stream" : rest -> do
      (input, opts) <- orDie (streamOptions rest)
      case opts of
        Arena limits seed checked jobs -> do
          program <- loadProgramStep Nothing input
          arenaHost limits seed checked jobs program
        Interpreter policy costs measured budget seed timeout -> do
          let search = rewriteSearch policy
          plans <- case search of
            Nothing -> (:| []) . either id cStep <$> loadProgramStep (analysisStore policy) input
            Just _ -> fmap planStep . snd <$> loadChoices policy (ByCost (costModel policy) []) (programFile input)
          interpreterHost policy plans costs measured budget seed timeout
    ["--help"] -> putStr usage
    ["arena-cost",file,state,input] -> do
      term <- loadStep (seedProgram file)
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
    "arena-cost" : _ -> die "usage: telomare arena-cost FILE STATE INPUT"
    "check" : rest -> do
      (Program file selected,store) <- orDie (checkOptions rest)
      case selected of
        Just choice -> Host.load choice >>= \c -> Host.check c file
        Nothing -> do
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
sourceFile file = ".tel" `isSuffixOf` file

seedProgram :: FilePath -> Program
seedProgram file = Program file Nothing

loadStep :: Program -> IO Term
loadStep = fmap (either id cStep) . loadProgramStep Nothing

-- The arena can use extra lowering information for seed source.
-- A self-hosted step has the same execution path as a saved Core file.
loadProgramStep :: Maybe FilePath -> Program -> IO (Either Term Compiled)
loadProgramStep store (Program file Nothing)
  | sourceFile file = Right <$> loadSurfaceWith store file
  | otherwise = Left <$> (readFile file >>= orDie . parseTermAt file)
loadProgramStep _ (Program file (Just choice)) = Left . fst <$> compileBundle choice file

compileBundle :: Host.Selection -> FilePath -> IO (Term,Term)
compileBundle choice file = Host.load choice >>= \c -> Host.build c file

buildProgram :: Program -> Policy -> BuildScope -> IO (Term,Rendered)
buildProgram (Program file selected) policy domain = case selected of
  Nothing -> do
    let extraction = case domain of
          AllInputs True limits -> ByCost (costModel policy) limits
          FiniteDomain _ -> ByCost (costModel policy) []
          InductiveStream{} -> ByCost (costModel policy) []
          _ -> BySize
    (original,plans) <- loadChoices policy extraction file
    price (Just original,plans)
  Just choice -> do
    (step,clock) <- compileBundle choice file
    -- Certification and the trusted store must derive their reports
    -- from the exact step they receive, regardless of the supplied clock.
    case (domain,costModel policy,reportSchema policy,analysisStore policy) of
      (Smallest,Digits,Standard,Nothing) -> pure (step,Host.digitsFile clock)
      _ -> price (Nothing,StepPlan step [] :| [])
  where
    price plans = do
      (step,p) <- stepPrediction <$> buildStep policy domain plans
      pure (step,renderPredictor p)

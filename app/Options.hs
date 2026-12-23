module Options (Program(..), Stream(..), Policy(..), BuildScope(..), Checked(..), BindLang(..), EmitKind(..), NativeBackend(..), streamOptions, buildOptions, bindgenOptions, compileOptions, storeOptions, checkOptions) where

import qualified Backend.Arena as A
import qualified Backend.Arena.Checked as C
import CompilerHost (Selection(..), maxCells)
import Numeric.Natural (Natural)
import Core.Cost (Model(..))
import Core.Report (Schema(..), Field(..), parseModel, parseSchema)
import Core.Selection (Ceilings)
import Core.Recurrence (Formula(..))
import Core.Value (Val, parseVal, zeroV)
import Data.List (isPrefixOf,stripPrefix)
import Data.Maybe (fromMaybe)
import System.FilePath (takeExtension)
import Text.Read (readMaybe)

data Policy = Policy
  { costModel :: Model
  , reportSchema :: Schema
  , rewriteSearch :: Maybe Int
  , resourceCaps :: Ceilings
  , analysisStore :: Maybe FilePath
  }

data BuildScope = Smallest | FiniteDomain FilePath | AllInputs Bool [(Field,Formula)]
                | InductiveStream Natural Natural (Maybe String)

data Stream
  = Interpreter Policy Bool Bool (Maybe Integer) Val (Maybe Int)
  | Arena A.Limits (Maybe String) (Maybe Checked) Int

data Checked = Checked C.Scratch Natural C.Budget Bool

data BindLang = BindHaskell | BindC deriving (Eq, Show)

data NativeBackend = SeedNative | SelfHosted deriving (Eq, Show)
data EmitKind = EmitExe NativeBackend | EmitObj NativeBackend | EmitAsm | EmitCore | EmitBend | EmitNativeTime | EmitNativeCost | EmitNativeSpan
  deriving (Eq, Show)

type Options = [(String,String)]

-- Accept one filename on either side of the options. Parse all flags
-- before loading the program, including options specific to a backend.
options :: [String] -> [String] -> [String] -> Either String (FilePath,Options)
options switches params = go Nothing []
  where
    go Nothing _ [] = Left "missing program file"
    go (Just file) opts [] = Right (file,opts)
    go file opts (arg:rest)
      | Just _ <- lookup arg opts = Left ("duplicate option " ++ arg)
      | arg `elem` switches = go file ((arg,""):opts) rest
      | arg `elem` params = case rest of
          v:xs | not ("--" `isPrefixOf` v) && v /= "-o" -> go file ((arg,v):opts) xs
          _ -> Left ("missing value for " ++ arg)
      | "-" `isPrefixOf` arg = Left ("unknown option " ++ arg)
      | Just _ <- file = Left ("unexpected argument " ++ arg)
      | otherwise = go (Just arg) opts rest

-- Select a compiler only for commands that can consume the bundle
-- protocol. A saved Core program remains a separate kind of input.
data Program = Program { programFile :: FilePath, compiler :: Maybe Selection }

programOptions :: [String] -> [String] -> [String] -> Either String (Program,Options)
programOptions switches params args = do
  let capacity = "--compiler-cells"
  (file,opts) <- options switches ("--compiler":capacity:params) args
  selected <- case lookup "--compiler" opts of
    Nothing | Just _ <- lookup capacity opts -> Left "--compiler-cells requires --compiler"
            | otherwise -> pure Nothing
    Just "" -> Left "empty compiler path"
    Just path
      | takeExtension file /= ".tel" -> Left "--compiler requires a .tel input"
      | key:_ <- filter (\k -> lookup k opts /= Nothing) ["--proof-opt","--contracts","--state-invariant"]
        -> Left (key ++ " requires the seed compiler")
      | otherwise -> do
          cells <- optionalLimit opts capacity 1 maxCells
          pure (Just (Selection path cells))
  pure (Program file selected,opts)

checkOptions :: [String] -> Either String (Program,Maybe FilePath)
checkOptions args = do
  (file,opts) <- programOptions [] ["--store"] args
  case lookup "--store" opts of
    Just "" -> Left "empty store directory"
    Just _ | Just _ <- compiler file -> Left "check --store requires the seed compiler"
    dir -> pure (file,dir)

storeOptions :: Bool -> [String] -> Either String (String,FilePath,Bool)
storeOptions testing args = do
  (file,opts) <- options ["--no-cache" | testing] ["--store"] args
  let dir = fromMaybe ".telomare/store" (lookup "--store" opts)
  if null dir then Left "empty store directory"
    else pure (file,dir,lookup "--no-cache" opts == Nothing)

policyParams :: [String]
policyParams = ["--model","--schema","--rewrite-limit","--max-time","--max-space","--max-allocation","--store"]

ceilings :: Options -> [(Field,String)]
ceilings opts = [(f,k) | (f,k) <- [(Time,"--max-time"),(Space,"--max-space"),(Allocation,"--max-allocation")],
                         lookup k opts /= Nothing]

policy :: Options -> Either String Policy
policy opts = do
  let has key = lookup key opts /= Nothing
  caps <- if has "--all-inputs" then pure []
          else mapM (\(field,key) -> (field,) <$> allowance opts key) (ceilings opts)
  m <- maybe (Right Reference) parseModel (lookup "--model" opts)
  let defaultSchema = if has "--max-allocation" then WithAllocation else Standard
  s <- maybe (Right defaultSchema) parseSchema (lookup "--schema" opts)
  if has "--max-allocation" && s /= WithAllocation
    then Left "--max-allocation requires --schema allocation"
    else pure ()
  search <- if has "--proof-opt"
    then Just <$> limit opts "--rewrite-limit" 1 maxBound 7
    else if has "--rewrite-limit" then Left "--rewrite-limit requires --proof-opt" else pure Nothing
  case lookup "--store" opts of
    Just "" -> Left "empty store directory"
    dir -> pure (Policy m s search caps dir)

-- The symbolic space expression always includes the full inherited
-- reserve. A fixed total space ceiling cannot hold for all boundaries.
universalLimit :: Field -> String -> Either String Formula
universalLimit Space "H0" = pure (Formula 0 0 0 0)
universalLimit Space s
  | Just extra <- stripPrefix "H0+" s = formula extra
  | otherwise = Left "space for all inputs must include inherited storage H0 (e.g. H0+1+2D)"
universalLimit _ s = formula s

formula :: String -> Either String Formula
formula s = go (0 :: Int) (Formula 0 0 0 0) s
  where
    invalid = Left ("expected terms of a+bD+cL+dLD in order with nonnegative integers, got " ++ show s)
    go prev (Formula a b c d) rest =
      let (part,more) = break (== '+') rest
          (ds,suffix) = span (`elem` ['0'..'9']) part
          n = if null ds then 1 else read ds
          next i f | i <= prev = invalid
                   | null more = Right f
                   | otherwise = go i f (drop 1 more)
      in case suffix of
        "" | not (null ds) -> next 1 (Formula n b c d)
        "D" -> next 2 (Formula a n c d)
        "L" -> next 3 (Formula a b n d)
        "LD" -> next 4 (Formula a b c n)
        _ -> invalid

buildOptions :: [String] -> Either String (Program,Maybe FilePath,Policy,BuildScope)
buildOptions args = do
  (file,opts) <- programOptions ["--proof-opt","--all-inputs","--contracts"]
    (["-o","--domain","--max-state-nodes","--max-input-nodes","--state-invariant"] ++ policyParams) args
  let contracts = lookup "--contracts" opts /= Nothing
      nodeLimits = (lookup "--max-state-nodes" opts,lookup "--max-input-nodes" opts)
      invariant = lookup "--state-invariant" opts
  if invariant /= Nothing && nodeLimits == (Nothing,Nothing)
    then Left "--state-invariant requires both --max-state-nodes and --max-input-nodes" else pure ()
  if contracts && lookup "--all-inputs" opts == Nothing
    then Left "--contracts requires --all-inputs" else pure ()
  p <- policy opts
  scope <- case (lookup "--domain" opts,lookup "--all-inputs" opts) of
    (Nothing,Nothing) -> case nodeLimits of
      (Just _,Just _) -> InductiveStream <$> allowance opts "--max-state-nodes" <*> allowance opts "--max-input-nodes"
                                        <*> pure invariant
      (Nothing,Nothing)
        | null (resourceCaps p) -> pure Smallest
        | otherwise -> Left "build ceilings require --domain FILE, --all-inputs or both --max-state-nodes and --max-input-nodes"
      _ -> Left "stream certification requires both --max-state-nodes and --max-input-nodes"
    _ | nodeLimits /= (Nothing,Nothing) -> Left "stream node limits are mutually exclusive with --domain and --all-inputs"
    (Just _,Just _) -> Left "--domain and --all-inputs are mutually exclusive"
    (Just path,_) -> pure (FiniteDomain path)
    (_,Just _) -> AllInputs contracts <$> mapM (\(f,k) -> (f,) <$> universalLimit f (fromMaybe "" (lookup k opts))) (ceilings opts)
  pure (file,lookup "-o" opts,p,scope)

bindgenOptions :: [String] -> Either String (FilePath, BindLang, Maybe FilePath, Maybe String)
bindgenOptions args = do
  (file, opts) <- options [] ["--lang", "-o", "--name"] args
  lang <- case lookup "--lang" opts of
    Just "haskell" -> Right BindHaskell
    Just "c" -> Right BindC
    Just other -> Left ("unknown binding language " ++ other ++ " (expected haskell or c)")
    Nothing -> Left "bindgen requires --lang haskell|c"
  pure (file, lang, lookup "-o" opts, lookup "--name" opts)

compileOptions :: [String] -> Either String (Program, EmitKind, Maybe FilePath, Maybe String)
compileOptions args = do
  (file, opts) <- programOptions ["--seed"] ["--emit", "-o", "--name"] args
  let seed = lookup "--seed" opts /= Nothing
      surface = takeExtension (programFile file) == ".tel"
      backend = if surface && not seed then SelfHosted else SeedNative
      forecast name kind
        | not surface = Left ("--emit " ++ name ++ " requires a .tel input")
        | seed = Left ("--emit " ++ name ++ " requires the self-hosted backend")
        | otherwise = Right kind
  case compiler file of
    Just _ | seed -> Left "--seed and --compiler cannot be combined"
    _ -> pure ()
  emit <- case lookup "--emit" opts of
    Nothing    -> Right (EmitExe backend)
    Just "exe" -> Right (EmitExe backend)
    Just "obj" -> Right (EmitObj backend)
    Just "asm" -> Right EmitAsm
    Just "core" -> Right EmitCore
    Just "bend" -> Right EmitBend
    Just "native-time" -> forecast "native-time" EmitNativeTime
    Just "native-span" -> forecast "native-span" EmitNativeSpan
    Just "native-cost" -> forecast "native-cost" EmitNativeCost
    Just other -> Left ("unknown --emit target " ++ other ++ " (expected exe, obj, asm, core, bend, native-time, native-cost, or native-span)")
  let name = lookup "--name" opts
  if name /= Nothing && emit `notElem` [EmitObj backend,EmitAsm]
    then Left "--name is only supported with --emit obj or --emit asm"
    else pure (file, emit, lookup "-o" opts, name)

-- Validate before narrowing. Reserve room for each array's element width.
limit :: Options -> String -> Int -> Int -> Int -> Either String Int
limit opts name low high def = fromMaybe def <$> optionalLimit opts name low high

optionalLimit :: Options -> String -> Int -> Int -> Either String (Maybe Int)
optionalLimit opts name low high = case lookup name opts of
  Nothing -> Right Nothing
  Just raw -> case readMaybe raw of
    Just n | n >= toInteger low && n <= toInteger high -> Right (Just (fromInteger n))
    _ -> Left (name ++ " requires an integer from " ++ show low ++ " to " ++ show high)

-- Work and byte allowances are not machine indices.
allowance :: Options -> String -> Either String Natural
allowance opts name = case lookup name opts of
  Nothing -> Left ("--checked requires " ++ name)
  Just raw -> case readMaybe raw :: Maybe Integer of
    Just n | n >= 0 -> Right (fromInteger n)
    _ -> Left (name ++ " requires a nonnegative integer")

streamOptions :: [String] -> Either String (Program,Stream)
streamOptions args = do
  let switches = ["--cost","--measure","--proof-opt"]
      checks = ["--max-work","--array-bytes","--prediction-fuel",
                "--prediction-cells","--prediction-words"]
      pricing = ["--budget","--prediction-timeout-ms"] ++ policyParams
      resources = ["--jobs","--cells","--bank-words","--input-bytes","--parse-slots","--output-bytes","--instructions"]
  (file,opts) <- programOptions ("--checked":"--show-demand":switches)
    (["--backend","--state"] ++ pricing ++ resources ++ checks) args
  let has name = any ((== name) . fst) opts
      reject names backend = case filter has names of
        [] -> Right ()
        name:_ -> Left (name ++ " requires --backend " ++ backend)
      seed = lookup "--state" opts
  stream <- case fromMaybe "arena" (lookup "--backend" opts) of
    "interpreter" -> do
      reject (resources ++ ["--checked","--show-demand"] ++ checks) "arena"
      p <- policy opts
      state <- maybe (Right zeroV) parseVal seed
      cutoff <- if has "--prediction-timeout-ms"
        then Just . (*1000) <$> limit opts "--prediction-timeout-ms" 0 (maxBound `div` 1000) 0
        else pure Nothing
      budget <- traverse (\v -> case readMaybe v of
        Just n | n >= 0 -> Right n
        _ -> Left "expected a nonnegative integer time budget") (lookup "--budget" opts)
      pure (Interpreter p (has "--cost") (has "--measure") budget state cutoff)
    "arena" -> do
      reject (switches ++ filter (/= "--max-space") pricing) "interpreter"
      let d = A.defaultLimits
          get name lo hi field = limit opts name lo hi (field d)
      limits <- A.Limits <$> get "--cells" 0 (maxBound `div` 8) A.cells
                         <*> get "--bank-words" 1 (maxBound `div` 32) A.bankWords
                         <*> get "--input-bytes" 0 maxBound A.inputBytes
                         <*> get "--parse-slots" 0 (maxBound `div` 8) A.parseSlots
                         <*> get "--output-bytes" 0 maxBound A.outputBytes
                         <*> get "--instructions" 0 maxBound A.instructions
      checked <- if has "--checked" then do
          work <- allowance opts "--max-work"
          space <- allowance opts "--max-space"
          bytes <- allowance opts "--array-bytes"
          fuel <- limit opts "--prediction-fuel" 0 maxBound 2000000
          cells <- limit opts "--prediction-cells" 0 (maxBound `div` 8) (A.cells limits)
          wordsPerBank <- limit opts "--prediction-words" 1 (maxBound `div` 32) (A.bankWords limits)
          pure (Just (Checked (C.Scratch cells wordsPerBank) bytes (C.Budget work space fuel)
                              (has "--show-demand")))
        else case filter has ("--show-demand":"--max-space":checks) of
          [] -> Right Nothing
          name:_ -> Left (name ++ " requires --checked")
      jobs <- limit opts "--jobs" 1 maxBound 1
      pure (Arena limits seed checked jobs)
    name -> Left ("unknown backend " ++ name)
  pure (file,stream)

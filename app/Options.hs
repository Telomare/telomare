module Options (Program(..), BindLang(..), EmitKind(..), streamOptions, buildOptions,
                bindgenOptions, bootstrapOptions, compileOptions, testOptions, checkOptions, reportOptions) where

import CompilerHost (Selection(..), maxCells)
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe)
import System.FilePath (takeExtension)
import Telomare (Settings(..))
import Text.Read (readMaybe)

data BindLang = BindHaskell | BindC deriving (Eq, Show)
data EmitKind = EmitExe | EmitObj | EmitNativeTime | EmitNativeCost | EmitNativeSpan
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

data Program = Program { programFile :: FilePath, settings :: Settings }

programOptions :: [String] -> [String] -> [String] -> Either String (Program,Options)
programOptions switches params args = do
  (file,opts) <- options switches ("--store":compilerParams ++ params) args
  if takeExtension file /= ".tel" then Left "expected a .tel source file" else pure ()
  selected <- selection opts
  if lookup "--store" opts == Just "" then Left "empty store directory" else pure ()
  size <- optionalLimit opts "--max-size" 1 maxBound
  pure (Program file (Settings selected (lookup "--store" opts) size),opts)

compilerParams :: [String]
compilerParams = ["--compiler","--compiler-cells"]

selection :: Options -> Either String (Maybe Selection)
selection opts = do
  cells <- optionalLimit opts "--compiler-cells" 1 maxCells
  case (lookup "--compiler" opts,cells) of
    (Just "",_) -> Left "empty compiler path"
    (Just "embedded",Nothing) -> pure (Just Embedded)
    (Just path,_) | path /= "embedded" -> pure (Just (Native path cells))
    (Nothing,Nothing) -> pure Nothing
    _ -> Left "--compiler-cells requires --compiler with a native executable"

-- Only steps have a size.
stepOptions :: [String] -> [String] -> [String] -> Either String (Program,Options)
stepOptions switches params = programOptions switches ("--max-size":params)

reportOptions :: [String] -> Either String Program
reportOptions = fmap fst . stepOptions [] []

checkOptions :: [String] -> Either String Program
checkOptions = fmap fst . programOptions [] []

testOptions :: [String] -> Either String Program
testOptions args = do
  (Program file (Settings selected dir _),opts) <- programOptions ["--no-cache"] [] args
  let cache = fromMaybe ".telomare/store" dir
  pure (Program file (Settings selected (if lookup "--no-cache" opts == Nothing then Just cache else Nothing) Nothing))

-- Build the native compiler here, or in the user's cache by default.
bootstrapOptions :: [String] -> Either String (Settings,Maybe FilePath)
bootstrapOptions args = do
  (_,opts) <- options [] ("-o":compilerParams) ("BuildMain":args)
  selected <- selection opts
  pure (Settings (maybe (Just Embedded) Just selected) Nothing Nothing,lookup "-o" opts)

buildOptions :: [String] -> Either String (Program,Maybe FilePath)
buildOptions args = do
  (input, opts) <- stepOptions [] ["-o"] args
  pure (input,lookup "-o" opts)

-- The same host parses and enforces limits for stream and standalone
-- executables. Keep compiler options out of the application's arguments.
streamOptions :: [String] -> Either String (Program,[String])
streamOptions args = do
  (input,opts) <- stepOptions ["--parallel-stats"]
    ["--state","--jobs","--cells","--stack","--bank-words","--input-bytes","--parse-slots",
     "--output-bytes","--instructions"] args
  let forward (key,value)
        | key == "--parallel-stats" = [key]
        | key `elem` ["--compiler","--compiler-cells","--store","--max-size"] = []
        | otherwise = [key,value]
  pure (input,concatMap forward (reverse opts))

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
  (file, opts) <- stepOptions [] ["--emit", "-o", "--name"] args
  emit <- case lookup "--emit" opts of
    Nothing -> Right EmitExe
    Just "exe" -> Right EmitExe
    Just "obj" -> Right EmitObj
    Just "native-time" -> Right EmitNativeTime
    Just "native-span" -> Right EmitNativeSpan
    Just "native-cost" -> Right EmitNativeCost
    Just other -> Left ("unknown --emit target " ++ other ++ " (expected exe, obj, native-time, native-cost, or native-span)")
  let name = lookup "--name" opts
      out = lookup "-o" opts
  -- A typo here could replace the program with its own executable.
  if fmap takeExtension out == Just ".tel" then Left "refusing to write compiled output to a .tel file" else pure ()
  if name /= Nothing && emit /= EmitObj
    then Left "--name is only supported with --emit obj"
    else pure (file, emit, out, name)

optionalLimit :: Options -> String -> Int -> Int -> Either String (Maybe Int)
optionalLimit opts name low high = case lookup name opts of
  Nothing -> Right Nothing
  Just raw -> case readMaybe raw of
    Just n | n >= toInteger low && n <= toInteger high -> Right (Just (fromInteger n))
    _ -> Left (name ++ " requires an integer from " ++ show low ++ " to " ++ show high)

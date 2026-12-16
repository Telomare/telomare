module Options (Run(..), Checked(..), BindLang(..), EmitKind(..), runOptions, buildOptions, bindgenOptions, compileOptions) where

import qualified Backend.Arena as A
import qualified Backend.Arena.Checked as C
import Numeric.Natural (Natural)
import Core.Cost (Model(..))
import Core.Report (Schema(..), parseModel, parseSchema)
import Core.Value (Val, parseVal, zeroV)
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe)
import Text.Read (readMaybe)

data Run
  = Interpreter Model Schema Bool Bool (Maybe Integer) Val
  | Arena A.Limits (Maybe String) (Maybe Checked) Int

data Checked = Checked C.Scratch Natural C.Budget Bool

data BindLang = BindHaskell | BindC deriving (Eq, Show)

data EmitKind = EmitExe | EmitObj | EmitAsm deriving (Eq, Show)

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

modelOptions :: Options -> Either String (Model,Schema)
modelOptions opts = (,) <$> maybe (Right Reference) parseModel (lookup "--model" opts)
                        <*> maybe (Right Standard) parseSchema (lookup "--schema" opts)

buildOptions :: [String] -> Either String (FilePath,Maybe FilePath,Model,Schema)
buildOptions args = do
  (file,opts) <- options [] ["-o","--model","--schema"] args
  (m,s) <- modelOptions opts
  pure (file,lookup "-o" opts,m,s)

bindgenOptions :: [String] -> Either String (FilePath, BindLang, Maybe FilePath, Maybe String)
bindgenOptions args = do
  (file, opts) <- options [] ["--lang", "-o", "--name"] args
  lang <- case lookup "--lang" opts of
    Just "haskell" -> Right BindHaskell
    Just "c" -> Right BindC
    Just other -> Left ("unknown binding language " ++ other ++ " (expected haskell or c)")
    Nothing -> Left "bindgen requires --lang haskell|c"
  pure (file, lang, lookup "-o" opts, lookup "--name" opts)

compileOptions :: [String] -> Either String (FilePath, EmitKind, Maybe FilePath, Maybe String)
compileOptions args = do
  (file, opts) <- options [] ["--emit", "-o", "--name"] args
  emit <- case lookup "--emit" opts of
    Nothing    -> Right EmitExe
    Just "exe" -> Right EmitExe
    Just "obj" -> Right EmitObj
    Just "asm" -> Right EmitAsm
    Just other -> Left ("unknown --emit target " ++ other ++ " (expected exe, obj, or asm)")
  pure (file, emit, lookup "-o" opts, lookup "--name" opts)

-- Validate before narrowing. Reserve room for each array's element width.
limit :: Options -> String -> Int -> Int -> Int -> Either String Int
limit opts name low high def = case lookup name opts of
  Nothing -> Right def
  Just raw -> case readMaybe raw of
    Just n | n >= toInteger low && n <= toInteger high -> Right (fromInteger n)
    _ -> Left (name ++ " requires an integer from " ++ show low ++ " to " ++ show high)

-- Work and byte allowances are not machine indices.
allowance :: Options -> String -> Either String Natural
allowance opts name = case lookup name opts of
  Nothing -> Left ("--checked requires " ++ name)
  Just raw -> case readMaybe raw :: Maybe Integer of
    Just n | n >= 0 -> Right (fromInteger n)
    _ -> Left (name ++ " requires a nonnegative integer")

runOptions :: [String] -> Either String (FilePath,Run)
runOptions args = do
  let switches = ["--cost","--measure"]
      checks = ["--max-work","--max-space","--array-bytes","--prediction-fuel",
                "--prediction-cells","--prediction-words"]
      pricing = ["--model","--schema","--budget"]
      resources = ["--jobs","--cells","--bank-words","--input-bytes","--parse-slots","--output-bytes","--instructions"]
  (file,opts) <- options ("--checked":"--show-demand":switches)
    (["--backend","--state"] ++ pricing ++ resources ++ checks) args
  let has name = any ((== name) . fst) opts
      reject names backend = case filter has names of
        [] -> Right ()
        name:_ -> Left (name ++ " requires --backend " ++ backend)
      seed = lookup "--state" opts
  run <- case fromMaybe "arena" (lookup "--backend" opts) of
    "interpreter" -> do
      reject (resources ++ ["--checked","--show-demand"] ++ checks) "arena"
      (m,s) <- modelOptions opts
      state <- maybe (Right zeroV) parseVal seed
      budget <- traverse (\v -> case readMaybe v of
        Just n | n >= 0 -> Right n
        _ -> Left "expected a nonnegative integer time budget") (lookup "--budget" opts)
      pure (Interpreter m s (has "--cost") (has "--measure") budget state)
    "arena" -> do
      reject (switches ++ pricing) "interpreter"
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
        else case filter has ("--show-demand":checks) of
          [] -> Right Nothing
          name:_ -> Left (name ++ " requires --checked")
      jobs <- limit opts "--jobs" 1 maxBound 1
      pure (Arena limits seed checked jobs)
    name -> Left ("unknown backend " ++ name)
  pure (file,run)

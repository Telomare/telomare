-- Host framing only. Sibling selection and traversal of the import graph
-- happen in the compiled Telomare step.
module SourceBundle (requestFiles, limitSize, selectedTests, bundle, buildBundle, checkBundle, nativeBundle, forecastBundle, spanBundle, timeBundle, libraryFiles, readSources, diagnostic, row, decodeText) where

import Control.Exception (try)
import Control.Monad (filterM, forM)
import qualified Data.ByteString as B
import Data.Char (chr, ord)
import Data.List (isPrefixOf, sort)
import Data.Maybe (catMaybes)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8')
import System.Directory (doesFileExist, listDirectory)
import System.FilePath ((</>), takeBaseName, takeExtension)
import System.IO (hPutStrLn, stderr)
import System.IO.Error (ioeGetErrorString)
import Runtime.Value
import Runtime.Library (preludeSource, bundledSources)

bundle, buildBundle, checkBundle, nativeBundle, forecastBundle, spanBundle, timeBundle :: String -> [(String,String)] -> [(String,String)] -> Val
bundle = requestFiles (N 2)
buildBundle = requestFiles (N 8)
checkBundle = requestFiles (N 3)
nativeBundle = requestFiles (N 4)
forecastBundle = requestFiles (N 5)
spanBundle = requestFiles (N 6)
timeBundle = requestFiles (N 7)

selectedTests :: [String] -> Val
selectedTests = listV . map text

text :: String -> Val
text = listV . map (N . fromIntegral . ord)

requestFiles :: Val -> String -> [(String,String)] -> [(String,String)] -> Val
requestFiles version name siblings libraries = pairV version (pairV (text name) (listV files))
  where
    files = map (file 0) siblings ++ map (file 1) libraries
    file k (n,src) = pairV (N k) (pairV (text n) (text src))

-- Ask for a step whose code takes at most this many bytes.
limitSize :: Int -> Val -> Val
limitSize bytes input = pairV (listV [fstV input,N (fromIntegral bytes)]) (sndV input)

libraryFiles :: [(String,String)]
libraryFiles = ("Prelude",preludeSource) : filter ((/= "Prelude") . fst) bundledSources

-- Most siblings have nothing to do with the entry, so none of them can
-- stop it. Editors keep hidden files such as the lock .#Main.tel. Sources
-- are UTF-8 in any locale. A file we cannot read counts as missing.
readSources :: FilePath -> IO [(String,String)]
readSources dir = do
  let source file = takeExtension file == ".tel" && not ("." `isPrefixOf` file)
  files <- filterM (doesFileExist . (dir </>)) . sort . filter source =<< listDirectory dir
  fmap catMaybes $ forM files $ \file -> do
    let skip reason = Nothing <$ hPutStrLn stderr ("ignoring " ++ dir </> file ++ ": " ++ reason)
    bytes <- try (B.readFile (dir </> file))
    case decodeUtf8' <$> bytes of
      Left err -> skip (ioeGetErrorString err)
      Right (Left _) -> skip "invalid UTF-8"
      Right (Right text') -> pure (Just (takeBaseName file,T.unpack text'))

row :: Val -> (Int,Val)
row v = (fromIntegral (spineLen (fstV body)),sndV body)
  where body = sndV (sndV v)

decodeText :: Val -> String
decodeText = map (chr . fromIntegral . spineLen) . fromListV

description :: Int -> String
description k = case k of
  0 -> "unexpected character or token"
  1 -> "unterminated comment"
  2 -> "unterminated string"
  4 -> "expected a declaration block"
  5 -> "expected a name"
  6 -> "expected an argument"
  7 -> "expected ="
  8 -> "expected an expression"
  9 -> "expected a closing delimiter"
  10 -> "expected the end of the block"
  11 -> "expected end of file"
  12 -> "invalid qualified name"
  13 -> "duplicate variable in pattern"
  14 -> "unbound name"
  19 -> "expected runtime data"
  22 -> "expected a function"
  29 -> "expected then"
  30 -> "expected else"
  33 -> "expected of"
  34 -> "expected ->"
  40 -> "expected in"
  43 -> "infinite type"
  44 -> "type inference ran out of work"
  45 -> "specialization ran out of work"
  46 -> "too many specialized functions"
  47 -> "match analysis ran out of work"
  48 -> "generated code is too large"
  49 -> "internal compiler error. This is a bug in the compiler, not in the source"
  50 -> "missing or duplicate file name"
  51 -> "duplicate import"
  52 -> "explicit Prelude import"
  53 -> "cyclic import"
  54 -> "module not found"
  55 -> "conflicting header or signature"
  56 -> "inconsistent clauses"
  57 -> "missing definition"
  60 -> "type mismatch"
  61 -> "static value in data"
  62 -> "conflicting domains"
  63 -> "conflicting bindings"
  64 -> "unknown domain"
  65 -> "kind mismatch or unresolved layer"
  66 -> "invalid recursive field"
  67 -> "invalid interface"
  68 -> "invalid interface law"
  69 -> "invalid implementation"
  70 -> "constructor arity mismatch"
  71 -> "unknown constructor"
  72 -> "incompatible interfaces"
  73 -> "unavailable structure"
  74 -> "invalid structural operation"
  75 -> "incomplete match"
  76 -> "reserved name"
  77 -> "abstract type escapes"
  78 -> "invalid export"
  79 -> "private name escapes"
  81 -> "test must have type Bool"
  82 -> "no tests found"
  83 -> "missing or private wire type"
  84 -> "unsupported wire type"
  85 -> "cannot stay within --max-size. Fewest possible bytes:"
  89 -> "cyclic measure"
  90 -> "cannot bound recursion. Pass a smaller argument or state a decreasing measure"
  91 -> "callback keeps growing during recursive specialization (spec 10.4c)"
  92 -> "match can fail"
  93 -> "expected Positive"
  94 -> "expected NonEmpty"
  95 -> "invalid Unicode scalar"
  96 -> "cannot prove assertion"
  97 -> "cannot prove precondition"
  98 -> "cannot prove postcondition"
  99 -> "cannot prove law"
  _ -> "source error"

diagnostic :: Val -> String
diagnostic result = case fromListV (sndV result) of
  name:v:_ ->
    let (k,payload) = row v
        pos x = show (spineLen (fstV x))
        context = if k >= 43 || k `elem` [13,14,19,22] then decodeText payload else showVal payload
        location = decodeText (snd (row name)) ++ ":" ++ pos v ++ ":" ++ pos (sndV v)
    in unwords (filter (not . null) [location,"(" ++ show k ++ ")",reason k,context])
  [name] -> decodeText (snd (row name)) ++ " " ++ status
  _ -> status
  where
    reason k = if fstV result == N 3 then "unsupported syntax" else description k
    status = case fstV result of
      N 1 -> "invalid source bundle"
      N 4 -> "internal compiler error"
      k -> "status " ++ show k

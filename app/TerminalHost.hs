-- | Interactive host for the terminal wire interface. The program owns
-- the conversation. Only the host reads lines and performs actions.
module TerminalHost (terminalHost) where

import qualified Backend.Arena as A
import Bindgen.Schema
import Control.Monad (unless)
import Core.Value
import Data.Char (chr, isDigit, ord)
import Data.List (find, stripPrefix)
import Data.Maybe (fromMaybe)
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import Numeric.Natural (Natural)
import Surface.Compile
import System.Exit (ExitCode(..), die, exitWith)
import System.IO

data Effect = WriteText | Exit

data Terminal = Terminal
  { start :: Val
  , quit :: Val
  , line :: String -> Maybe Val
  , actions :: [(Natural,Effect)]
  }

-- Resolve tags from the declarations, just as generated bindings do.
-- Text programs get the entire line. Numeric menus have one choice
-- constructor and a separate event for invalid input.
terminal :: Schema -> Either String Terminal
terminal sc = do
  unless (scHasStep sc) (Left "missing step")
  input <- constructors (scInput sc)
  output <- case scOutput sc of
    TList t -> constructors t
    _ -> Left "expected wire Output = List Action"
  let tag name fields cs = case [fromIntegral n | Ctor k n fs <- cs, k == name, fs == fields] of
        [n] -> Right n
        _ -> Left ("missing or invalid " ++ name ++ " constructor")
      event n fields = pairV (N n) (listV fields)
  begin <- tag "Start" [] input
  end <- tag "Quit" [] input
  let stop = event end []
      payload n x = Just (event (fromIntegral n) [x])
  parse <- case [c | c <- input, not (null (ctorFields c))] of
    [Ctor _ n [TText]] | length input == 3 ->
      pure (payload n . listV . map (N . fromIntegral . ord))
    [Ctor _ n [TNat]] | length input == 4 -> do
      bad <- tag "BadInput" [] input
      pure $ \s -> case words s of
        [] -> Nothing
        [w] | w `elem` ["q","Q","quit","exit"] -> Just stop
            | all isDigit w -> payload n (N (read w))
        _ -> Just (event bad [])
    _ -> Left "expected Start | Line Text | Quit or Start | Choice Nat | Quit | BadInput"
  let action name field effect = (,effect) <$> tag name [field] output
  tags <- sequence [action "Print" TText WriteText, action "Prompt" TText WriteText, action "Exit" TNat Exit]
  unless (length output == length tags) (Left "unexpected additional terminal actions")
  pure (Terminal (event begin []) stop parse tags)
  where
    constructors (TData name) | Just td <- find ((== name) . tdName) (scDefs sc) = Right (tdCtors td)
    constructors _ = Left "expected data declarations for terminal input and actions"

terminalHost :: FilePath -> IO ()
terminalHost file = do
  loaded <- loadProgram file >>= either die pure
  let incompatible err = die (file ++ ": incompatible terminal interface (" ++
        fromMaybe err (stripPrefix "bindgen: " err) ++
        ")\nSee examples/hello.surface for a terminal app, or use newlang stream for raw values.")
  api <- either incompatible pure (extractSchema loaded >>= terminal)
  c <- either die pure (compileLoaded loaded)
  mapM_ (hPutStrLn stderr) (cWarnings c)
  session <- A.open A.defaultLimits (A.prepareCompiled c) >>= either (die . show) pure
  hSetEncoding stdin utf8
  hSetNewlineMode stdin universalNewlineMode
  hSetEncoding stdout utf8
  let dispatch input = do
        result <- A.advanceVal session input
        (output,_) <- either (die . ("terminal step failed: " ++) . show) pure result
        mapM_ (perform api) (fromListV output)
        hFlush stdout
      loop = do
        eof <- isEOF
        if eof then dispatch (quit api) else do
          input <- getLine
          mapM_ dispatch (line api input)
          loop
  dispatch (start api)
  loop

perform :: Terminal -> Val -> IO ()
perform api v = case (asNat (fstV v) >>= flip lookup (actions api), fromListV (sndV v)) of
  (Just Exit, [N n]) | n <= 255 -> do
    hFlush stdout
    exitWith (if n == 0 then ExitSuccess else ExitFailure (fromIntegral n))
  (Just Exit, _) -> die "terminal: expected Exit with a status from 0 to 255"
  (Just WriteText, [text]) -> do
    chars <- either die pure (traverse scalar (fromListV text))
    TIO.putStr (T.pack chars)
  _ -> die "terminal: invalid action tag or fields"
  where
    scalar (N n) | n <= 0x10ffff && (n < 0xd800 || n > 0xdfff) = Right (chr (fromIntegral n))
    scalar _ = Left "terminal: invalid Unicode scalar value"

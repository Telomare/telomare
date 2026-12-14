module ArenaHost (arenaHost) where

import qualified Backend.Arena as A
import qualified Backend.Arena.Checked as C
import Options (Checked(..))
import Control.Monad (when)
import Core.Term (Term)
import Data.IORef
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import System.Exit (die, exitFailure)
import System.IO

-- The handle decodes UTF-8. Translate CRLF here because hGetChunk
-- with universalNewlineMode can repeat a trailing CR at EOF. Keep only the
-- unread suffix of the current chunk between requests.
newReader :: IO (IO (Maybe Char))
newReader = do
  pending <- newIORef T.empty
  let fetch txt = if T.null txt then TIO.hGetChunk stdin else pure txt
      emit c rest = writeIORef pending rest >> pure (Just c)
  pure $ do
    txt <- readIORef pending >>= fetch
    case T.uncons txt of
      Nothing -> pure Nothing
      Just ('\r',rest) -> do
        more <- fetch rest
        case T.uncons more of
          Just ('\n',xs) -> emit '\n' xs
          _ -> emit '\r' more
      Just (c,rest) -> emit c rest

-- Consume the argument or the synthetic whitespace prefix incrementally.
pop :: IORef String -> IO (Maybe Char)
pop ref = do
  xs <- readIORef ref
  case xs of
    [] -> pure Nothing
    c:cs -> writeIORef ref cs >> pure (Just c)

-- Both modes use the same reader, record boundaries and acknowledgement.
type Advance = Integer -> IO (Maybe Char) -> (Char -> IO ()) -> IO () -> IO (Maybe String)

initialization :: Show e => Either e a -> IO a
initialization = either (\e -> die ("arena initialization failed (" ++ show e ++ ")")) pure

openHost :: A.Limits -> Maybe String -> Maybe Checked -> Term -> IO Advance
openHost limits seed Nothing step = do
  let program = A.prepare step
  initial <- case seed of
    Nothing -> A.open limits program
    Just raw -> newIORef raw >>= A.openSeeded limits program . pop
  session <- initialization initial
  pure $ \line source sink finish -> do
    result <- A.advance session source sink finish
    case result of
      Right _ -> pure Nothing
      Left err -> failure line err
openHost limits seed (Just (Checked scratch bytes budget verbose)) step = do
  program <- initialization (C.prepare step)
  initial <- case seed of
    Nothing -> C.open program limits scratch bytes
    Just raw -> newIORef raw >>= C.openSeeded program limits scratch bytes . pop
  session <- initialization initial
  pure $ \line source sink finish -> do
    result <- C.advance session budget source sink finish
    case result of
      C.InvalidBudget -> die "invalid prediction budget"
      C.StagingFailed A.InvalidSyntax -> failure line A.InvalidSyntax
      C.StagingFailed err -> pure (Just ("staging failed " ++ show err))
      C.Incomplete reason -> pure (Just ("prediction incomplete " ++ show reason))
      C.Declined d reasons -> pure (Just ("declined " ++ show reasons ++ " " ++ demand d))
      C.Admitted d (Left err) -> pure (Just ("execution failed " ++ show err ++ " " ++ demand d))
      C.Admitted d (Right _) -> do
        when verbose (hPutStrLn stderr ("arena line " ++ show line ++ " " ++ demand d))
        pure Nothing

failure :: Integer -> A.Failure -> IO (Maybe String)
failure line A.InvalidSyntax = die ("arena refused line " ++ show line ++ " (InvalidSyntax)")
failure _ err = pure (Just (show err))

demand :: C.Demand -> String
demand d = unwords [C.requirementsModel,"work=" ++ show (C.work d),"space=" ++ show (C.space d),
                    "instructions=" ++ show (C.instructions d),"fresh-cells=" ++ show (C.fresh d),
                    "capacity-cells=" ++ show (C.capacity d),"bank-words=" ++ show (C.width d)]

arenaHost :: A.Limits -> Maybe String -> Maybe Checked -> Term -> IO ()
arenaHost limits seed checked step = do
  advance <- openHost limits seed checked step
  hSetEncoding stdin utf8
  hSetNewlineMode stdin noNewlineTranslation
  hSetEncoding stdout utf8
  hSetNewlineMode stdout noNewlineTranslation
  readChar <- newReader
  -- Count blank prefixes without storing the line. Spaces and tabs have
  -- equal UTF-8 width. At the limit any nonblank triggers InputLimit.
  let scan !line !failed !blanks = do
        next <- readChar
        case next of
          Nothing -> when failed exitFailure
          Just '\n' -> scan (line+1) failed 0
          Just c | c == ' ' || c == '\t' ->
                     scan line failed (if blanks < A.inputBytes limits then blanks+1 else blanks)
                 | otherwise -> do
                     refused <- record readChar advance line (replicate blanks ' ' ++ [c])
                     scan (line+1) (failed || refused) 0
  scan 1 False 0

-- The parser can refuse before or after consuming the record delimiter.
-- A drain after a late refusal must never consume the next line.
record :: IO (Maybe Char) -> Advance -> Integer -> String -> IO Bool
record readChar advance line start = do
  prefix <- newIORef start
  ended <- newIORef False
  let source = pop prefix >>= maybe readRest (pure . Just)
      readRest = do
        done <- readIORef ended
        if done then pure Nothing else do
          next <- readChar
          case next of
            Nothing -> stop
            Just '\n' -> stop
            _ -> pure next
      stop = writeIORef ended True >> pure Nothing
      drain = readRest >>= maybe (pure ()) (const drain)
      finish = putChar '\n' >> hFlush stdout
  result <- advance line source putChar finish
  case result of
    Nothing -> pure False
    Just reason -> do
      hPutStrLn stderr ("arena refused line " ++ show line ++ " (" ++ reason ++ ")")
      drain
      pure True

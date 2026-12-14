module ArenaHost (arenaHost) where

import qualified Backend.Arena as A
import qualified Backend.Arena.Checked as C
import Options (Checked(..))
import Control.Monad (when, replicateM)
import Control.Concurrent (getNumCapabilities, setNumCapabilities)
import GHC.Conc (getNumProcessors)
import ParallelHost (runOrdered)
import Core.Term (Term)
import Surface.Compile (Compiled, cStep)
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

openSession :: A.Limits -> Maybe String -> A.Program -> IO A.Session
openSession limits seed program = do
  initial <- case seed of
    Nothing -> A.open limits program
    Just raw -> newIORef raw >>= A.openSeeded limits program . pop
  initialization initial

unchecked :: A.Session -> Advance
unchecked session line source sink finish = do
  result <- A.advance session source sink finish
  case result of
    Right _ -> pure Nothing
    Left err -> failure line err

openChecked :: A.Limits -> Maybe String -> Checked -> Term -> IO Advance
openChecked limits seed (Checked scratch bytes budget verbose) step = do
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

arenaHost :: A.Limits -> Maybe String -> Maybe Checked -> Int -> Either Term Compiled -> IO ()
arenaHost limits seed checked jobs step = do
  hSetEncoding stdin utf8
  hSetNewlineMode stdin noNewlineTranslation
  hSetEncoding stdout utf8
  hSetNewlineMode stdout noNewlineTranslation
  readChar <- newReader
  failed <- newIORef False
  let refuse line reason = do
        hPutStrLn stderr ("arena refused line " ++ show line ++ " (" ++ reason ++ ")")
        writeIORef failed True
      finish = putChar '\n' >> hFlush stdout
      serial advance = scan limits readChar $ \line source -> do
        result <- advance line source putChar finish
        mapM_ (refuse line) result
      parallel sessions = runOrdered sessions
        (\submit -> scan limits readChar $ \line source ->
          buffer (A.inputBytes limits) source >>= submit line)
        (\line result -> case result of
          Left err -> failure line err >>= mapM_ (refuse line)
          Right txt -> TIO.hPutStr stdout txt >> finish)
  case checked of
    Just opts -> openChecked limits seed opts (either id cStep step) >>= serial
    Nothing -> do
      let program = either A.prepare A.prepareCompiled step
      count <- if jobs > 1 && A.preservesState program
               then min jobs <$> getNumProcessors else pure 1
      if count <= 1 then openSession limits seed program >>= serial . unchecked
      else do
        current <- getNumCapabilities
        when (current /= count) (setNumCapabilities count)
        replicateM count (openSession limits seed program) >>= parallel
  readIORef failed >>= flip when exitFailure

-- Keep one extra character to let the parser decide between InputLimit
-- and an earlier error. Each character occupies at least one UTF-8 byte.
buffer :: Int -> IO (Maybe Char) -> IO T.Text
buffer limit source = go limit []
  where
    go !n acc = do
      next <- source
      case next of
        Nothing -> done acc
        Just c | n == 0 -> done (c:acc)
               | otherwise -> go (n-1) (c:acc)
    done acc = let !txt = T.pack (reverse acc) in pure txt

-- Count blank prefixes without storing the line. Spaces and tabs have
-- equal UTF-8 width. At the limit any nonblank triggers InputLimit.
scan :: A.Limits -> IO (Maybe Char) -> (Integer -> IO (Maybe Char) -> IO ()) -> IO ()
scan limits readChar accept = go 1 0
  where
    go !line !blanks = do
      next <- readChar
      case next of
        Nothing -> pure ()
        Just '\n' -> go (line+1) 0
        Just c | c == ' ' || c == '\t' ->
                   go line (if blanks < A.inputBytes limits then blanks+1 else blanks)
               | otherwise -> do
                   record line (replicate blanks ' ' ++ [c])
                   go (line+1) 0
    -- A late refusal must never drain the following line.
    record line start = do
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
      accept line source
      drain

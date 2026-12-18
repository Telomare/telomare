-- | Text format for core terms.
--
-- > -- comment
-- > name = term          (abbreviations, 3.5; defined before use)
-- > step = term          (the last definition is the term the file denotes)
-- >
-- > term ::= id | zero | fst | snd | <t, t> | iter(t) | t ; t | (t) | name
--
-- The printer names repeated subterms so that files stay proportional to
-- the term's size as a DAG.
module Core.Text
  ( Rendered(..), renderTerm, printTerm, parseTerm, parseTermAt, dagSize
  ) where

import Control.Monad (forM)
import Control.Monad.State.Strict
import Data.Char (isAlphaNum, isAlpha, isSpace)
import qualified Data.IntMap as IM
import qualified Data.Map.Strict as M

import Core.Dag
import Core.Library
import Core.Term

-- | Number of distinct subterms.
dagSize :: Term -> Int
dagSize = IM.size . dNodes . graphDag . canonical

-- | Print a term as a file whose last definition is @name@.
printTerm :: String -> Term -> String
printTerm name = renderedText . renderTerm name

-- | Statistics describe the canonical term in the file. Both counts
-- come from tables needed to choose abbreviations, excluding unused
-- preloaded primitives.
data Rendered = Rendered
  { renderedText :: String
  , renderedSize :: Integer
  , renderedDistinct :: Int
  }

renderTerm :: String -> Term -> Rendered
renderTerm name t = Rendered text (weight IM.! root) (IM.size counts)
  where
    text = unlines (defs ++ [name ++ " = " ++ body root ""])
    ((root, primIds), dag) = flip runState emptyDag $ do
      ps <- forM allPrims $ \p -> do
        i <- intern (canon (primTerm p))
        pure (i, primName p)
      r <- internCanonical t
      pure (r, ps)
    nodes = dNodes dag
    -- Count uses in the unfolded term even when the traversal skips duplicates.
    counts = occurrences root dag
    uses i = IM.findWithDefault 0 i counts
    weight = weights dag
    primNames = IM.fromList [ (i, n) | (i, n) <- primIds, uses i > 0, i /= root ]
    names = IM.union primNames $ IM.fromList
      [ (i, "t" ++ show i)
      | (i, _) <- IM.toList nodes, i /= root
      , uses i >= 2, weight IM.! i >= 6 ]
    defs = [ n ++ " = " ++ body i "" | (i, n) <- IM.toList names ]
    -- A single definition can contain hundreds of thousands of unique
    -- nodes. Append to the output tail once, even for deeply nested pairs.
    ref i = maybe (body i) showString (IM.lookup i names)
    body i = case nodes IM.! i of
      NComp a b -> atomL a . showString " ; " . ref b
      n -> atom n
    atomL a = case IM.lookup a names of
      Just n -> showString n
      Nothing -> case nodes IM.! a of
        NComp _ _ -> showChar '(' . body a . showChar ')'
        n -> atom n
    atom n = case n of
      NId -> showString "id"
      NZero -> showString "zero"
      NFst -> showString "fst"
      NSnd -> showString "snd"
      NPair a b -> showChar '<' . ref a . showString ", " . ref b . showChar '>'
      NIter h -> showString "iter(" . ref h . showChar ')'
      NComp _ _ -> error "atom"

-- Parsing -------------------------------------------------------------------

data Tok = TId String | TSym Char

-- Keep a position even at EOF, for missing terms and closing delimiters.
data Tokens = Token !Int !Int Tok Tokens | End !Int !Int

syntaxError :: FilePath -> Int -> Int -> String -> Either String a
syntaxError file l c msg = Left (file ++ ":" ++ show l ++ ":" ++ show c ++ ": " ++ msg)

lexer :: FilePath -> String -> Either String Tokens
lexer file = go 1 1
  where
    go !l !c s = case s of
      [] -> Right (End l c)
      '\n' : r -> go (l + 1) 1 r
      '-' : '-' : r ->
        let (comment, rest) = break (== '\n') r
        in go l (c + 2 + length comment) rest
      ch : r
        | isSpace ch -> go l (c + 1) r
        | ch `elem` "<>,;()=" -> Token l c (TSym ch) <$> go l (c + 1) r
        | isAlpha ch || ch == '_' ->
            let (w, rest) = span (\x -> isAlphaNum x || x `elem` "_'") s
            in Token l c (TId w) <$> go l (c + length w) rest
        | otherwise -> syntaxError file l c ("unexpected character " ++ show ch)

-- | Parse a core file; returns the last definition.
parseTerm :: String -> Either String Term
parseTerm = parseTermAt "core"

-- | Use the source path in diagnostics.
parseTermAt :: FilePath -> String -> Either String Term
parseTermAt path src = do
  toks <- lexer path src
  (defs, rest) <- runStateT (file M.empty Nothing) toks
  case (defs, rest) of
    (Just t, End _ _) -> Right (canonShared t)
    (Nothing, End _ _) -> at rest "no definitions"
    _ -> unexpected rest
  where
    at (Token l c _ _) = syntaxError path l c
    at (End l c) = syntaxError path l c
    describe (Token _ _ (TId w) _) = w
    describe (Token _ _ (TSym c) _) = show c
    describe (End _ _) = "end of file"
    unexpected toks = at toks ("unexpected " ++ describe toks)
    file env lastT = do
      toks <- get
      case toks of
        Token _ _ (TId n) (Token _ _ (TSym '=') r) -> do
          put r
          t <- term env
          file (M.insert n t env) (Just t)
        _ -> pure lastT
    term env = do
      a <- atom env
      toks <- get
      case toks of
        Token _ _ (TSym ';') r -> put r >> Comp a <$> term env
        _ -> pure a
    expect c = do
      toks <- get
      case toks of
        Token _ _ (TSym c') r | c == c' -> put r
        _ -> lift (at toks ("expected " ++ show c ++ ", found " ++ describe toks))
    atom env = do
      toks <- get
      case toks of
        Token _ _ (TSym '(') r -> do put r; t <- term env; expect ')'; pure t
        Token _ _ (TSym '<') r -> do
          put r; a <- term env; expect ','; b <- term env; expect '>'
          pure (Pair a b)
        Token _ _ (TId "iter") (Token _ _ (TSym '(') r) -> do
          put r; a <- term env; expect ')'
          pure (Iter a)
        Token _ _ (TId w) r -> do
          put r
          case w of
            "id" -> pure Id
            "zero" -> pure Zero
            "fst" -> pure Fst
            "snd" -> pure Snd
            _ -> case M.lookup w env of
              Just t -> pure t
              Nothing -> case [ p | p <- allPrims, primName p == w ] of
                p : _ -> pure (primTerm p)
                [] -> lift (at toks ("undefined name " ++ w))
        _ -> lift (unexpected toks)

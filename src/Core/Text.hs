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
  ( printTerm, parseTerm, dagSize
  ) where

import Control.Monad (forM)
import Control.Monad.State.Strict
import Data.Char (isAlphaNum, isAlpha, isSpace)
import qualified Data.IntMap as IM
import qualified Data.Map.Strict as M

import Core.Library
import Core.Term

data Node = NId | NZero | NFst | NSnd | NComp !Int !Int | NPair !Int !Int | NIter !Int
  deriving (Eq, Ord)

data Dag = Dag { dIds :: !(M.Map Node Int), dNodes :: !(IM.IntMap Node), dUses :: !(IM.IntMap Int) }

intern :: Term -> State Dag Int
intern t = case t of
  Id -> node NId
  Zero -> node NZero
  Fst -> node NFst
  Snd -> node NSnd
  Comp a b -> two NComp a b
  Pair a b -> two NPair a b
  Iter h -> intern h >>= node . NIter
  where
    two c a b = do
      i <- intern a
      j <- intern b
      node (c i j)
    node n = do
      d <- get
      case M.lookup n (dIds d) of
        Just i -> do
          put d { dUses = IM.insertWith (+) i 1 (dUses d) }
          pure i
        Nothing -> do
          let i = M.size (dIds d)
          put d { dIds = M.insert n i (dIds d), dNodes = IM.insert i n (dNodes d)
                , dUses = IM.insert i 1 (dUses d) }
          pure i

-- | Number of distinct subterms.
dagSize :: Term -> Int
dagSize t = M.size (dIds (execState (intern (canon t)) (Dag M.empty IM.empty IM.empty)))

-- | Print a term as a file whose last definition is @name@.
printTerm :: String -> Term -> String
printTerm name t0 = unlines (defs ++ [name ++ " = " ++ body root])
  where
    t = canon t0
    ((root, primIds), dag) = flip runState (Dag M.empty IM.empty IM.empty) $ do
      ps <- forM allPrims $ \p -> do
        i <- intern (canon (primTerm p))
        pure (i, primName p)
      modify (\d -> d { dUses = IM.map (const 0) (dUses d) })
      r <- intern t
      pure (r, ps)
    nodes = dNodes dag
    -- uses as a child of some printed parent (a shared node's own children
    -- are interned once per occurrence, so counts are occurrence counts)
    uses i = IM.findWithDefault 0 i (dUses dag)
    weight :: IM.IntMap Int
    weight = IM.map w nodes
      where w n = case n of
              NComp a b -> 1 + weight IM.! a + weight IM.! b
              NPair a b -> 1 + weight IM.! a + weight IM.! b
              NIter h -> 1 + weight IM.! h
              _ -> 1 :: Int
    primNames = IM.fromList [ (i, n) | (i, n) <- primIds, uses i > 0, i /= root ]
    names = IM.union primNames $ IM.fromList
      [ (i, "t" ++ show i)
      | (i, _) <- IM.toList nodes, i /= root
      , uses i >= 2, min 60 (weight IM.! i) >= (6 :: Int) ]
    defs = [ n ++ " = " ++ body i | (i, n) <- IM.toList names ]
    ref i = maybe (body i) id (IM.lookup i names)
    body i = case nodes IM.! i of
      NComp a b -> atomL a ++ " ; " ++ ref b
      n -> atom n
    atomL a = case IM.lookup a names of
      Just n -> n
      Nothing -> case nodes IM.! a of
        NComp _ _ -> "(" ++ body a ++ ")"
        n -> atom n
    atom n = case n of
      NId -> "id"; NZero -> "zero"; NFst -> "fst"; NSnd -> "snd"
      NPair a b -> "<" ++ ref a ++ ", " ++ ref b ++ ">"
      NIter h -> "iter(" ++ ref h ++ ")"
      NComp _ _ -> error "atom"

-- Parsing -------------------------------------------------------------------

data Tok = TId String | TSym Char
  deriving (Eq, Show)

lexer :: String -> Either String [Tok]
lexer s = case s of
  [] -> Right []
  '-' : '-' : r -> lexer (dropWhile (/= '\n') r)
  c : r
    | isSpace c -> lexer r
    | c `elem` "<>,;()=" -> (TSym c :) <$> lexer r
    | isAlpha c || c == '_' ->
        let (w, r') = span (\x -> isAlphaNum x || x `elem` "_'") s
        in (TId w :) <$> lexer r'
    | otherwise -> Left ("core: unexpected character " ++ show c)


-- | Parse a core file; returns the last definition.
parseTerm :: String -> Either String Term
parseTerm src = do
  toks <- lexer src
  (defs, rest) <- runStateT (file M.empty Nothing) toks
  case (defs, rest) of
    (Just t, []) -> Right (canon t)
    (Nothing, []) -> Left "core: no definitions"
    (_, tk : _) -> Left ("core: unexpected " ++ show tk)
  where
    file env lastT = do
      toks <- get
      case toks of
        TId n : TSym '=' : r -> do
          put r
          t <- term env
          file (M.insert n t env) (Just t)
        _ -> pure lastT
    term env = do
      a <- atom env
      toks <- get
      case toks of
        TSym ';' : r -> put r >> Comp a <$> term env
        _ -> pure a
    expect c = do
      toks <- get
      case toks of
        TSym c' : r | c == c' -> put r
        _ -> lift (Left ("core: expected " ++ show c ++ " at " ++ show (take 3 toks)))
    atom env = do
      toks <- get
      case toks of
        TSym '(' : r -> do put r; t <- term env; expect ')'; pure t
        TSym '<' : r -> do
          put r; a <- term env; expect ','; b <- term env; expect '>'
          pure (Pair a b)
        TId "repeat" : TSym '(' : r -> do
          put r; h <- term env; expect ')'
          pure (Repeat h)
        -- Two arguments denote the legacy iterator.
        TId "iter" : TSym '(' : r -> do
          put r; a <- term env
          rest <- get
          case rest of
            TSym ',' : more -> do
              put more; b <- term env; expect ')'
              pure (iter a b)
            _ -> expect ')' >> pure (Iter a)
        TId w : r -> do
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
                [] -> lift (Left ("core: undefined name " ++ w))
        _ -> lift (Left ("core: unexpected " ++ show (take 3 toks)))

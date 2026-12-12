-- | Parser for the surface language.
module Surface.Parser (parseModule) where

import Control.Monad (when)
import Data.Char (ord)

import Surface.Lexer
import Surface.Syntax

newtype P a = P { runP :: [Token] -> Either String (a, [Token]) }

instance Functor P where
  fmap f (P g) = P (\ts -> case g ts of
    Left e -> Left e
    Right (a, r) -> Right (f a, r))

instance Applicative P where
  pure a = P (\ts -> Right (a, ts))
  P f <*> P g = P (\ts -> case f ts of
    Left e -> Left e
    Right (h, r) -> case g r of
      Left e -> Left e
      Right (a, r') -> Right (h a, r'))

instance Monad P where
  P g >>= f = P (\ts -> case g ts of
    Left e -> Left e
    Right (a, r) -> runP (f a) r)

peek :: P Tok
peek = P (\ts -> Right (tok (head ts), ts))

peek2 :: P Tok
peek2 = P (\ts -> Right (case ts of
  _ : t : _ -> tok t
  _ -> TEOF, ts))

here :: P Pos
here = P (\ts -> Right (tokPos (head ts), ts))

advance :: P ()
advance = P (\ts -> Right ((), case ts of
  [t] -> [t]
  _ : r -> r
  [] -> []))

failP :: String -> P a
failP msg = P (\ts -> Left (show (tokPos (head ts)) ++ ": " ++ msg ++ ", found " ++ showTok (tok (head ts))))

showTok :: Tok -> String
showTok t = case t of
  TVar s -> s; TCon s -> s; TNat n -> show n; TStr s -> show s
  TOp s -> "'" ++ s ++ "'"; TKw s -> "'" ++ s ++ "'"; TSym c -> ['\'', c, '\'']
  TVOpen -> "start of block"; TVClose -> "end of block"; TEOF -> "end of file"

expect :: Tok -> P ()
expect t = do
  t' <- peek
  if t == t' then advance else failP ("expected " ++ showTok t)

accept :: Tok -> P Bool
accept t = do
  t' <- peek
  if t == t' then advance >> pure True else pure False

-- | Items of a layout block.
block :: P a -> P [a]
block item = do
  expect TVOpen
  let loop acc = do
        t <- peek
        case t of
          TVClose -> advance >> pure (reverse acc)
          TSym ';' -> advance >> loop acc
          _ -> do
            x <- item
            t' <- peek
            case t' of
              TSym ';' -> advance >> loop (x : acc)
              TVClose -> advance >> pure (reverse (x : acc))
              _ -> failP "expected end of item"
  loop []

parseModule :: String -> String -> Either String Module
parseModule file src = do
  toks <- lexSource file src
  (items, _) <- runP (block topItem <* expect TEOF) toks
  let imports = [ i | TopImport i <- items ]
      datas = [ d | TopData d <- items ]
  defs <- groupDefs [ d | TopDecl d <- items ]
  pure (Module imports datas defs)

data Top = TopImport (Pos, String) | TopData DataDecl | TopDecl Decl

data Decl
  = DClause String Clause
  | DHeader String Header
  | DSig String Pos [Expr]

topItem :: P Top
topItem = do
  t <- peek
  p <- here
  case t of
    TKw "import" -> do
      advance
      n <- peek
      case n of
        TCon m -> advance >> pure (TopImport (p, m))
        _ -> failP "expected module name"
    TKw "data" -> do
      advance
      n <- conName
      expect (TOp "=")
      let con = do
            c <- conName
            fields <- many' aexprStart aexpr
            pure (c, fields)
          cons = do
            c <- con
            more <- accept (TOp "|")
            if more then (c :) <$> cons else pure [c]
      TopData . DataDecl p n <$> cons
    _ -> TopDecl <$> decl

conName :: P String
conName = do
  t <- peek
  case t of
    TCon c -> advance >> pure c
    _ -> failP "expected a capitalized name"

many' :: (Tok -> Bool) -> P a -> P [a]
many' start p = do
  t <- peek
  if start t then (:) <$> p <*> many' start p else pure []

decl :: P Decl
decl = do
  p <- here
  t <- peek
  name <- case t of
    TVar n -> advance >> pure n
    TCon n -> advance >> pure n
    TSym '(' -> do
      advance
      o <- peek
      case o of
        TOp s -> advance >> expect (TSym ')') >> pure s
        _ -> failP "expected an operator"
    _ -> failP "expected a definition"
  t1 <- peek
  case t1 of
    TOp "::" -> do
      advance
      let sig = do
            e <- appExpr
            more <- accept (TOp "->")
            if more then (e :) <$> sig else pure [e]
      DSig name p <$> sig
    _ -> do
      pats <- many' apatStart apat
      t2 <- peek
      case t2 of
        TOp "=" -> do
          advance
          DClause name . Clause p pats <$> expr
        TKw k | k `elem` ["requires", "ensures", "decreasing"] -> do
          let clauses h = do
                k' <- peek
                case k' of
                  TKw "requires" -> advance >> expr >>= \e -> clauses h { hdRequires = Just e }
                  TKw "ensures" -> advance >> expr >>= \e -> clauses h { hdEnsures = Just e }
                  TKw "decreasing" -> advance >> expr >>= \e -> clauses h { hdDecreasing = Just e }
                  _ -> pure h
          DHeader name <$> clauses (Header p pats Nothing Nothing Nothing)
        _ -> failP "expected '=' or a contract clause"

groupDefs :: [Decl] -> Either String [Def]
groupDefs ds = do
  let names = dedup [ n | d <- ds, let n = declName d ]
  mapM build names
  where
    declName d = case d of
      DClause n _ -> n
      DHeader n _ -> n
      DSig n _ _ -> n
    dedup = go' []
      where go' seen (x : xs) | x `elem` seen = go' seen xs
                              | otherwise = x : go' (x : seen) xs
            go' _ [] = []
    build n = do
      let mine = [ d | d <- ds, declName d == n ]
          clauses = [ c | DClause _ c <- mine ]
          headers = [ h | DHeader _ h <- mine ]
          sigs = [ (p, s) | DSig _ p s <- mine ]
      p <- case clauses of
        c : _ -> Right (clPos c)
        [] -> Left (n ++ ": contract without a definition")
      let ar = length (clPats (head clauses))
      when (any ((/= ar) . length . clPats) clauses) $
        Left (show p ++ ": clauses of " ++ n ++ " have different numbers of arguments")
      when (length headers > 1 || length sigs > 1) $
        Left (show p ++ ": more than one contract for " ++ n)
      case headers of
        h : _ | length (hdParams h) /= ar ->
          Left (show (hdPos h) ++ ": contract of " ++ n ++ " has the wrong number of arguments")
        _ -> Right ()
      case sigs of
        (sp, s) : _ | length s /= ar + 1 ->
          Left (show sp ++ ": signature of " ++ n ++ " does not match its " ++ show ar ++ " arguments")
        _ -> Right ()
      pure (Def n p clauses (case headers of h : _ -> Just h; [] -> Nothing)
                           (case sigs of (_, s) : _ -> Just s; [] -> Nothing))

-- Patterns ------------------------------------------------------------------

apatStart :: Tok -> Bool
apatStart t = case t of
  TVar _ -> True
  TCon _ -> True
  TNat _ -> True
  TStr _ -> True
  TSym '(' -> True
  TSym '[' -> True
  _ -> False

apat :: P Pat
apat = do
  p <- here
  t <- peek
  case t of
    TVar "_" -> advance >> pure PWild
    TVar v -> advance >> pure (PVar p v)
    TCon c -> advance >> pure (PCon p c [])
    TNat n -> advance >> pure (PNat n)
    TStr s -> advance >> pure (foldr (PPair . PNat . fromIntegral . ord) (PNat 0) s)
    TSym '(' -> do
      advance
      close <- accept (TSym ')')
      if close then pure (PNat 0) else do
        ps <- commaSep pat
        expect (TSym ')')
        pure (foldr1 PPair ps)
    TSym '[' -> do
      advance
      close <- accept (TSym ']')
      if close then pure (PNat 0) else do
        ps <- commaSep pat
        expect (TSym ']')
        pure (foldr PPair (PNat 0) ps)
    _ -> failP "expected a pattern"

commaSep :: P a -> P [a]
commaSep p = do
  x <- p
  more <- accept (TSym ',')
  if more then (x :) <$> commaSep p else pure [x]

pat :: P Pat
pat = do
  p <- here
  t <- peek
  lhs <- case t of
    TCon c -> advance >> PCon p c <$> many' apatStart apat
    _ -> apat
  cons <- accept (TOp ":")
  if cons then PPair lhs <$> pat else pure lhs

-- Expressions ---------------------------------------------------------------

expr :: P Expr
expr = do
  e <- opExpr 0
  p <- here
  ann <- accept (TOp "::")
  if ann then EAnn p e <$> opExpr 1 else pure e

-- Binary operators by precedence level: (operators, right associative?).
levels :: [([String], Bool)]
levels =
  [ (["||"], True)
  , (["&&"], True)
  , (["==", "/=", "<", "<=", ">", ">="], False)
  , ([":"], True)
  , (["+", "-"], False)
  , (["*", "/", "%"], False)
  ]

opExpr :: Int -> P Expr
opExpr lvl
  | lvl >= length levels = operand
  | otherwise = do
      let (ops, rassoc) = levels !! lvl
          isMul = lvl == length levels - 1
          nextOp = do
            t <- peek
            p <- here
            case t of
              TOp o | o `elem` ops -> advance >> pure (Just (p, o))
              TVar w | isMul, w `elem` ["mod", "div"] -> advance >> pure (Just (p, w))
              TSym '`' | isMul -> do
                advance
                n <- peek
                name <- case n of
                  TVar v -> advance >> pure v
                  TCon v -> advance >> pure v
                  _ -> failP "expected a name"
                expect (TSym '`')
                pure (Just (p, name))
              _ -> pure Nothing
          loop lhs = do
            o <- nextOp
            case o of
              Nothing -> pure lhs
              Just (p, name)
                | rassoc -> mkOp p name lhs <$> opExpr lvl
                | otherwise -> do
                    rhs <- opExpr (lvl + 1)
                    loop (mkOp p name lhs rhs)
      lhs <- opExpr (lvl + 1)
      loop lhs

mkOp :: Pos -> String -> Expr -> Expr -> Expr
mkOp p o a b = case o of
  ":"  -> EPair a b
  "&&" -> EIf p a b (ENat 0)
  "||" -> EIf p a (ENat 1) b
  _    -> EApp (EApp (EVar p o) a) b

operand :: P Expr
operand = do
  t <- peek
  p <- here
  case t of
    TOp "\\" -> do
      advance
      ps <- many' apatStart apat
      expect (TOp "->")
      ELam p ps <$> expr
    TKw "let" -> do
      advance
      ds <- block decl
      expect (TKw "in")
      body <- expr
      case groupDefs ds of
        Left e -> P (const (Left e))
        Right defs -> pure (ELet p defs body)
    TKw "if" -> do
      advance
      c <- expr
      expect (TKw "then")
      a <- expr
      expect (TKw "else")
      EIf p c a <$> expr
    TKw "case" -> do
      advance
      s <- expr
      expect (TKw "of")
      alts <- block $ do
        pt <- pat
        expect (TOp "->")
        e <- expr
        pure (pt, e)
      pure (ECase p s alts)
    _ -> appExpr

aexprStart :: Tok -> Bool
aexprStart t = case t of
  TVar w -> w `notElem` ["mod", "div"]
  TCon _ -> True
  TNat _ -> True
  TStr _ -> True
  TSym '(' -> True
  TSym '[' -> True
  _ -> False

appExpr :: P Expr
appExpr = do
  t <- peek
  f <- case t of
    TVar w | w `elem` ["mod", "div"] -> do p <- here; advance; pure (EVar p w)
    _ -> aexpr
  args <- many' aexprStart aexpr
  -- a trailing lambda, let, if or case may be the last argument
  t' <- peek
  let app = foldl EApp f args
  if not (null args) && t' `elem` [TOp "\\", TKw "let", TKw "if", TKw "case"]
    then EApp app <$> operand
    else pure app

aexpr :: P Expr
aexpr = do
  p <- here
  t <- peek
  case t of
    TVar v -> advance >> pure (EVar p v)
    TCon c -> advance >> pure (EVar p c)
    TNat n -> advance >> pure (ENat n)
    TStr s -> advance >> pure (foldr (EPair . ENat . fromIntegral . ord) (ENat 0) s)
    TSym '(' -> do
      advance
      t1 <- peek
      t2 <- peek2
      case (t1, t2) of
        (TSym ')', _) -> advance >> pure (ENat 0)
        (TOp o, TSym ')') -> advance >> advance >> pure (EVar p o)
        _ -> do
          es <- commaSep expr
          expect (TSym ')')
          pure (foldr1 EPair es)
    TSym '[' -> do
      advance
      close <- accept (TSym ']')
      if close then pure (ENat 0) else do
        es <- commaSep expr
        expect (TSym ']')
        pure (foldr EPair (ENat 0) es)
    _ -> failP "expected an expression"

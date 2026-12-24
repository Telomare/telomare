{-# LANGUAGE DeriveAnyClass #-}
-- | Parser for the surface language.
module Surface.Parser (parseModule, parseTyped, TypedModule(..),
                       InterfaceDecl(..), Implementation(..), Equation(..), Relation(..)) where

import Data.Binary (Binary)
import GHC.Generics (Generic)
import Control.Monad (when)
import Data.Char (ord)
import Data.List (nubBy)

import Surface.Lexer
import Surface.Syntax

newtype P a = P { runP :: Bool -> [Token] -> Either String (a, [Token]) }

instance Functor P where
  fmap f (P g) = P (\mode ts -> case g mode ts of
    Left e -> Left e
    Right (a, r) -> Right (f a, r))

instance Applicative P where
  pure a = P (\_ ts -> Right (a, ts))
  P f <*> P g = P (\mode ts -> case f mode ts of
    Left e -> Left e
    Right (h, r) -> case g mode r of
      Left e -> Left e
      Right (a, r') -> Right (h a, r'))

instance Monad P where
  P g >>= f = P (\mode ts -> case g mode ts of
    Left e -> Left e
    Right (a, r) -> runP (f a) mode r)

typed :: P Bool
typed = P (\mode ts -> Right (mode,ts))

peek :: P Tok
peek = P (\_ ts -> Right (tok (head ts), ts))

peek2 :: P Tok
peek2 = P (\_ ts -> Right (case ts of
  _ : t : _ -> tok t
  _ -> TEOF, ts))

here :: P Pos
here = P (\_ ts -> Right (tokPos (head ts), ts))

advance :: P ()
advance = P (\_ ts -> Right ((), case ts of
  [t] -> [t]
  _ : r -> r
  [] -> []))

failP :: String -> P a
failP msg = P (\_ ts -> Left (show (tokPos (head ts)) ++ ": " ++ msg ++ ", found " ++ showTok (tok (head ts))))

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
parseModule file src = typedBody <$> parse False file src

-- Keep type parameters and the export list until the typed pass has
-- checked the module. Only its erased body reaches the old elaborator.
data TypedModule = TypedModule
  { typedBody :: Module
  , parameters :: [(String,[String])]
  , wireAliases :: [(Pos,String,Expr)]
  , exports :: Maybe [(Pos,String)]
  , interfaces :: [InterfaceDecl]
  , implementations :: [Implementation]
  , equations :: [Equation]
  , layerRequests :: [(Pos,String)]
  , bundled :: Bool
  } deriving Show

data Relation a = Equal a a | Distinct a a
  deriving (Eq, Show, Functor, Foldable, Traversable, Generic, Binary)
data Equation = Equation Pos String [String] [Relation Expr] (Relation Expr) deriving Show
data InterfaceDecl = InterfaceDecl Pos String String [String] [(Pos,String,[Expr])] [Equation]
  deriving Show
data Implementation = Implementation Pos String [(String,Expr)] String Expr [(String,Clause)]
  deriving Show

parseTyped :: String -> String -> Either String TypedModule
parseTyped = parse True

parse :: Bool -> String -> String -> Either String TypedModule
parse mode file src = do
  toks <- lexSource file src
  (items, _) <- runP (block topItem <* expect TEOF) mode toks
  let imports = [ i | TopImport i <- items ]
      datas = [ d | TopData _ d <- items ]
      params = [ (ddName d,vs) | TopData vs d <- items ]
  shown <- case [ (p,xs) | TopExport p xs <- items ] of
    [] -> Right Nothing
    [(_,xs)] -> Right (Just xs)
    _ : (p,_) : _ -> Left (show p ++ ": duplicate export list")
  let ds = concatMap declarations items
      builders = [(n,p) | DConstruction n p _ _ <- ds]
  impls <- mapM (construction ds) builders
  defs <- groupDefs mode [d | d <- ds, declName d `notElem` map fst builders]
  let aliases = [(p,n,e) | TopWire p n e <- items]
  mapM_ (\(p,n,_) -> when (n `elem` map ddName datas || length [() | (_,k,_) <- aliases,k == n] > 1)
          (Left (show p ++ ": duplicate wire declaration " ++ n))) aliases
  pure (TypedModule (Module imports datas defs) params aliases shown
        [i | TopInterface i <- items] ([i | TopImplementation i <- items] ++ impls)
        [e | TopEquation e <- items] [(p,n) | TopLayer p n <- items] False)

-- A law is a private Boolean definition with an identity postcondition.
-- Give closed propositions a dummy argument so they use the same proof
-- path as universally quantified ones.
declarations :: Top -> [Decl]
declarations (TopDecl d) = [d]
declarations (TopLaw n (Clause p args body)) =
  [DHeader key (Header p ps Nothing (Just post) Nothing),DClause key (Clause p ps body)]
  where
    key = "@law." ++ n
    ps = if null args then [PWild] else args
    post = ELam p [PVar p "@result"] (EVar p "@result")
declarations _ = []

data Top = TopImport (Pos, String) | TopData [String] DataDecl | TopDecl Decl
         | TopLayer Pos String
         | TopWire Pos String Expr | TopLaw String Clause | TopExport Pos [(Pos,String)]
         | TopInterface InterfaceDecl | TopImplementation Implementation | TopEquation Equation

identifier :: P String
identifier = do
  t <- peek
  case t of
    TVar n | n /= "_" -> unqualified n
    _ -> failP "expected a lower-case name"

-- Member paths refer to declarations generated by the type owner.
-- A source binding, including a local pattern, cannot create a member.
unqualified :: String -> P String
unqualified n
  | '.' `elem` n = failP "cannot bind a qualified name"
  | otherwise = advance >> pure n

lawItem :: P Top
lawItem = do
  expect (TVar "law")
  p <- here
  n <- identifier
  xs <- many' (\t -> case t of TVar _ -> True; _ -> False) identifier
  guarded <- accept (TKw "requires")
  conditions <- if guarded then commaSep (expr >>= relation) else pure []
  expect (TOp "=")
  lhs <- expr
  op <- peek
  if guarded || op `elem` [TOp "===",TOp "!=="]
    then TopEquation . Equation p n xs conditions <$> relation lhs
    else pure (TopLaw n (Clause p (map (PVar p) xs) lhs))
  where
    relation lhs = do
      op <- peek
      case op of
        TOp "===" -> advance >> Equal lhs <$> expr
        TOp "!==" -> advance >> Distinct lhs <$> expr
        _ -> failP "expected === or !== in equational law"

interfaceItem :: P (Either Equation (Pos,String,[Expr]))
interfaceItem = do
  t <- peek
  case t of
    TVar "law" -> do
      item <- lawItem
      case item of
        TopEquation e -> pure (Left e)
        _ -> failP "expected an interface equation with ==="
    TVar _ -> do
      d <- decl
      case d of
        DSig n p ts -> pure (Right (p,n,ts))
        _ -> failP "expected a method signature"
    _ -> failP "expected a method or law"

methodBody :: P (String,Clause)
methodBody = do
  d <- decl
  case d of
    DClause n c -> pure (n,c)
    _ -> failP "expected a method definition"

exportName :: P (Pos,String)
exportName = do
  p <- here
  t <- peek
  case t of
    TVar kind | kind `elem` ["structure","constructor"] -> do
      advance
      name <- peek
      case name of
        TCon n -> advance >> pure (p,kind ++ " " ++ n)
        _ -> failP "expected a capitalized name"
    TVar v -> advance >> pure (p,v)
    TCon v -> advance >> pure (p,v)
    _ -> failP "expected an exported name"

data Decl
  = DClause String Clause
  | DHeader String Header
  | DSig String Pos [Expr]
  | DConstruction String Pos [Pat] [(String,Clause)]

declInfo :: Decl -> (String, Pos)
declInfo (DClause n c) = (n, clPos c)
declInfo (DHeader n h) = (n, hdPos h)
declInfo (DSig n p _) = (n, p)
declInfo (DConstruction n p _ _) = (n, p)

declName :: Decl -> String
declName = fst . declInfo

-- The enclosing signature supplies the method context and the result
-- interface. A literal is the whole body of one named definition.
construction :: [Decl] -> (String, Pos) -> Either String Implementation
construction ds (n,start) = case filter ((== n) . declName) ds of
  [DSig _ _ ts,DConstruction _ p ps fields]
    | EApp (EVar _ iface) carrier : rev <- reverse ts,
      length rev == length ps, not (null ps),
      let names = [x | PVar _ x <- ps], length names == length ps ->
        Right (Implementation p n (zip names (reverse rev)) iface carrier fields)
    | otherwise -> Left (show p ++ ": expected named implementation arguments and an interface result")
  _ -> Left (show start ++ ": " ++ n ++ ": implementation construction needs a signature followed by one definition")

topItem :: P Top
topItem = do
  t <- peek
  p <- here
  mode <- typed
  case t of
    TVar "derive" | mode -> do
      advance
      expect (TCon "Layer")
      TopLayer p <$> conName
    TVar "wire" | mode -> do
      advance
      n <- conName
      when (notElem n ["Input","Output"]) (failP "expected Input or Output")
      expect (TOp "=")
      TopWire p n <$> domainApp
    TVar "law" | mode -> lawItem
    TVar "interface" | mode -> do
      advance
      n <- conName
      a <- identifier
      extends <- accept (TVar "extends")
      let parent = do
            name <- conName
            v <- identifier
            when (v /= a) (failP ("expected the same carrier " ++ a ++ " for " ++ name))
            pure name
      parents <- if extends then commaSep parent else pure []
      body <- accept (TKw "where")
      when (not body && not extends) (failP "expected where or extends")
      items <- if body then block interfaceItem else pure []
      pure (TopInterface (InterfaceDecl p n a parents [m | Right m <- items] [e | Left e <- items]))
    TVar "implementation" | mode -> do
      advance
      n <- identifier
      expect (TOp "::")
      i <- conName
      a <- domainApp
      expect (TKw "where")
      TopImplementation . Implementation p n [] i a <$> block methodBody
    TVar "export" | mode -> do
      advance
      expect (TSym '(')
      empty <- accept (TSym ')')
      if empty then pure (TopExport p []) else
        TopExport p <$> commaSep exportName <* expect (TSym ')')
    TKw "import" -> do
      advance
      n <- peek
      case n of
        TCon m -> unqualified m >> pure (TopImport (p, m))
        _ -> failP "expected module name"
    TKw "data" -> do
      advance
      n <- conName
      let params = do
            t' <- peek
            case t' of
              TVar v | mode -> unqualified v >> ((v :) <$> params)
              _ -> pure []
      vs <- params
      expect (TOp "=")
      let con = do
            c <- conName
            fields <- many' aexprStart aexpr
            pure (c, fields)
          cons = do
            c <- con
            more <- accept (TOp "|")
            if more then (c :) <$> cons else pure [c]
      TopData vs . DataDecl p n <$> cons
    _ -> TopDecl <$> declaration mode

conName :: P String
conName = do
  t <- peek
  case t of
    TCon c -> unqualified c
    _ -> failP "expected a capitalized name"

many' :: (Tok -> Bool) -> P a -> P [a]
many' start p = do
  t <- peek
  if start t then (:) <$> p <*> many' start p else pure []

-- Types share the variable, application and pair nodes. An arrow
-- inside a domain is distinct from an expression-level operator.
domain :: P Expr
domain = do
  t <- domainApp
  arrow <- accept (TOp "->")
  if arrow then EApp (EApp (EVar noPos "@arrow") t) <$> domain else pure t

domainApp :: P Expr
domainApp = foldl EApp <$> atom <*> many' start atom
  where
    start (TVar _) = True
    start (TCon _) = True
    start (TSym '(') = True
    start _ = False
    atom = do
      t <- peek
      case t of
        TSym '(' -> do
          advance
          empty <- accept (TSym ')')
          if empty then pure (EVar noPos "Unit")
            else foldr1 EPair <$> commaSep domain <* expect (TSym ')')
        _ | start t -> aexpr
        _ -> failP "expected a domain"

decl :: P Decl
decl = declaration False

declaration :: Bool -> P Decl
declaration top = do
  p <- here
  t <- peek
  name <- case t of
    TVar n -> unqualified n
    TCon n -> unqualified n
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
      mode <- typed
      let sig = do
            e <- if mode then domainApp else appExpr
            more <- accept (TOp "->")
            if more then (e :) <$> sig else pure [e]
      DSig name p <$> sig
    _ -> do
      pats <- many' apatStart apat
      t2 <- peek
      case t2 of
        TOp "=" -> do
          advance
          next <- peek
          after <- peek2
          if top && next == TVar "implementation" && after == TVOpen
            then advance >> DConstruction name p pats <$> block methodBody
            else DClause name . Clause p pats <$> expr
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

groupDefs :: Bool -> [Decl] -> Either String [Def]
groupDefs mode ds = mapM build (nubBy (\a b -> fst a == fst b) (map declInfo ds))
  where
    build (n,start) = do
      let mine = [ d | d <- ds, declName d == n ]
          clauses = [ c | DClause _ c <- mine ]
          headers = [ h | DHeader _ h <- mine ]
          sigs = [ (p, s) | DSig _ p s <- mine ]
      p <- case clauses of
        c : _ -> Right (clPos c)
        [] -> Left (show start ++ ": " ++ n ++ ": contract without a definition")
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
        (sp, s) : _ | not mode && length s /= ar + 1 ->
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
  mode <- typed
  p <- here
  t <- peek
  case t of
    TVar "_" -> advance >> pure PWild
    TVar v -> PVar p <$> unqualified v
    TCon c -> advance >> pure (PCon p c [])
    TNat n -> advance >> pure (PNat n)
    TStr s -> do
      advance
      let cons c rest = if mode then PCon p "Cons" [c,rest] else PPair c rest
      pure (foldr (cons . PNat . fromIntegral . ord) (if mode then PCon p "Nil" [] else PNat 0) s)
    TSym '(' -> do
      advance
      close <- accept (TSym ')')
      if close then pure (if mode then PCon p "Unit" [] else PNat 0) else do
        ps <- commaSep pat
        expect (TSym ')')
        pure (foldr1 PPair ps)
    TSym '[' -> do
      advance
      close <- accept (TSym ']')
      ps <- if close then pure [] else commaSep pat <* expect (TSym ']')
      pure (if mode then foldr (\x xs -> PCon p "Cons" [x,xs]) (PCon p "Nil" []) ps
                    else foldr PPair (PNat 0) ps)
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
  mode <- typed
  if cons then (if mode then \r -> PCon p "Cons" [lhs,r] else PPair lhs) <$> pat else pure lhs

-- Expressions ---------------------------------------------------------------

expr :: P Expr
expr = do
  e <- opExpr 0
  p <- here
  ann <- accept (TOp "::")
  mode <- typed
  if ann then EAnn p e <$> (if mode then domainApp else opExpr 1) else pure e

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
      mode <- typed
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
                | rassoc -> mkOp mode p name lhs <$> opExpr lvl
                | otherwise -> do
                    rhs <- opExpr (lvl + 1)
                    loop (mkOp mode p name lhs rhs)
      lhs <- opExpr (lvl + 1)
      loop lhs

mkOp :: Bool -> Pos -> String -> Expr -> Expr -> Expr
mkOp mode p o a b = case o of
  ":"  | mode -> EApp (EApp (EVar p "Cons") a) b
       | otherwise -> EPair a b
  "&&" -> EIf p a b (if mode then EVar p "False" else ENat 0)
  "||" -> EIf p a (if mode then EVar p "True" else ENat 1) b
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
      mode <- typed
      case groupDefs mode ds of
        Left e -> P (\_ _ -> Left e)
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
  mode <- typed
  p <- here
  t <- peek
  case t of
    TVar v -> advance >> pure (EVar p v)
    TCon c -> advance >> pure (EVar p c)
    TNat n -> advance >> pure (if mode then EApp (EVar p "@literal") (ENat n) else ENat n)
    TStr s -> do
      advance
      let cons x xs = if mode then EApp (EApp (EVar p "Cons") x) xs else EPair x xs
      pure (foldr (cons . ENat . fromIntegral . ord) (if mode then EVar p "Nil" else ENat 0) s)
    TSym '(' -> do
      advance
      t1 <- peek
      t2 <- peek2
      case (t1, t2) of
        (TSym ')', _) -> advance >> pure (if mode then EVar p "Unit" else ENat 0)
        (TOp o, TSym ')') -> advance >> advance >> pure (EVar p o)
        _ -> do
          es <- commaSep expr
          expect (TSym ')')
          pure (foldr1 EPair es)
    TSym '[' -> do
      advance
      close <- accept (TSym ']')
      es <- if close then pure [] else commaSep expr <* expect (TSym ']')
      pure (if mode then foldr (\x xs -> EApp (EApp (EVar p "Cons") x) xs) (EVar p "Nil") es
                    else foldr EPair (ENat 0) es)
    _ -> failP "expected an expression"

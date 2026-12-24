-- | Lexer and layout.
module Surface.Lexer (Tok (..), Token (..), lexSource) where

import Data.Char
import Numeric.Natural (Natural)

import Surface.Syntax

data Tok
  = TVar String | TCon String | TNat Natural | TStr String
  | TOp String            -- ^ operators, including = | -> :: : \\
  | TKw String            -- ^ keywords
  | TSym Char             -- ^ ( ) [ ] , ; { } `
  | TVOpen | TVClose      -- ^ layout braces
  | TEOF
  deriving (Eq, Show)

data Token = Token { tokPos :: Pos, tok :: Tok }
  deriving Show

keywords :: [String]
keywords = ["let", "in", "if", "then", "else", "case", "of", "data", "import",
            "requires", "ensures", "decreasing", "where"]

lexSource :: String -> String -> Either String [Token]
lexSource file src = layout <$> raw 1 1 src
  where
    pos = Pos file
    raw :: Int -> Int -> String -> Either String [Token]
    raw l c s = case s of
      [] -> Right [Token (pos l c) TEOF]
      '\n' : r -> raw (l + 1) 1 r
      '-' : '-' : r | all (== '-') (takeWhile isSymC r) ->
        let (text, rest) = break (== '\n') r
        in raw l (c + 2 + length text) rest
      '{' : '-' : r -> comment (pos l c) l (c + 2) r
      ch : r
        | isSpace ch -> raw l (c + 1) r
        | isDigit ch ->
            let (ds, r') = span isDigit s
            in (Token (pos l c) (TNat (read ds)) :) <$> raw l (c + length ds) r'
        | isLower ch || ch == '_' ->
            let (w, r') = span isIdC s
                t | w `elem` keywords = TKw w
                  | otherwise = TVar w
            in (Token (pos l c) t :) <$> raw l (c + length w) r'
        | isUpper ch ->
            let (w, kind, r') = path s
            in (Token (pos l c) (kind w) :) <$> raw l (c + length w) r'
        | ch == '"' -> str l (c + 1) r (pos l c) []
        | ch == '\\' -> (Token (pos l c) (TOp "\\") :) <$> raw l (c + 1) r
        | ch `elem` "()[],;{}`" -> (Token (pos l c) (TSym ch) :) <$> raw l (c + 1) r
        | isSymC ch ->
            let (w, r') = span isSymC s
            in (Token (pos l c) (TOp w) :) <$> raw l (c + length w) r'
        | otherwise -> Left (show (pos l c) ++ ": unexpected character " ++ show ch)
    -- Only a capitalized component can have members. The final
    -- component determines whether a reference can be a constructor.
    path s = case span isIdC s of
      (w,'.':rest@(x:_)) | isUpper x ->
        let (suffix,kind,more) = path rest in (w ++ "." ++ suffix,kind,more)
      (w,'.':rest@(x:_)) | isLower x ->
        let (leaf,more) = span isIdC rest in (w ++ "." ++ leaf,TVar,more)
      (w,rest) -> (w,TCon,rest)
    isIdC x = isAlphaNum x || x == '_' || x == '\''
    isSymC x = x `elem` "+-*/%<>=&|:!.#$^~?@"
    comment start l c s = case s of
      '-' : '}' : r -> raw l (c + 2) r
      '\n' : r -> comment start (l + 1) 1 r
      _ : r -> comment start l (c + 1) r
      [] -> Left (show start ++ ": unterminated comment")
    str l c s p acc = case s of
      '"' : r -> (Token p (TStr (reverse acc)) :) <$> raw l (c + 1) r
      '\\' : 'n' : r -> str l (c + 2) r p ('\n' : acc)
      '\\' : 't' : r -> str l (c + 2) r p ('\t' : acc)
      '\\' : 'r' : r -> str l (c + 2) r p ('\r' : acc)
      '\\' : '\n' : r -> str (l + 1) 1 r p ('\n' : acc)
      '\\' : x : r -> str l (c + 2) r p (x : acc)
      x : r | x /= '\n' -> str l (c + 1) r p (x : acc)
      _ -> Left (show p ++ ": unterminated string")

-- Layout contexts.
data Ctx = Implicit Bool Int   -- ^ opened by let?, column
         | Bracket

-- | A simplified offside rule. Blocks open after @of@, @where@, @let@,
-- @= implementation@ and at the top of the file. A line starting at the block's column begins a new item,
-- a line starting to its left closes the block. @in@, closing brackets and
-- commas also close the blocks opened inside them.
layout :: [Token] -> [Token]
layout toks = case toks of
  t : _ -> Token (tokPos t) TVOpen : go [Implicit False (posCol (tokPos t))] 0 toks
  [] -> []
  where
    go :: [Ctx] -> Int -> [Token] -> [Token]
    go ctx lastLine ts = case ts of
      [] -> []
      t : rest
        | tok t == TEOF -> [ Token p TVClose | Implicit _ _ <- ctx ] ++ [t]
        -- On a line starting with 'in', dedent intervening case arms
        -- but leave the nearest let for closeLet to consume exactly once.
        | posLine p > lastLine, Implicit fromLet n : ctx' <- ctx, posCol p < n
        , not (fromLet && tok t == TKw "in") ->
            Token p TVClose : go ctx' lastLine ts
        | posLine p > lastLine, lastLine > 0, Implicit _ n : _ <- ctx, posCol p == n
        , tok t /= TKw "in" ->
            Token p (TSym ';') : emit ctx t rest
        | otherwise -> emit ctx t rest
        where p = tokPos t
    emit ctx t rest =
      let p = tokPos t
          ln = posLine p
          close = Token p TVClose
      in case tok t of
        -- Only the expression form opens a block here. The declaration
        -- implementation name :: ... where still opens it at "where".
        TOp "=" | [Implicit False outer] <- ctx,
                  intro : nx : more <- rest, tok intro == TVar "implementation",
                  posCol (tokPos nx) > outer,
                  posLine (tokPos nx) > posLine (tokPos intro), tok nx /= TEOF ->
          t : intro : Token (tokPos nx) TVOpen
            : go (Implicit False (posCol (tokPos nx)) : ctx) (posLine (tokPos nx)) (nx:more)
        TKw "in" ->
          let (closed, ctx') = closeLet ctx
          in replicate closed close ++ t : go ctx' ln rest
        TSym c | c `elem` "([" -> t : go (Bracket : ctx) ln rest
               | c `elem` ")]" ->
                   let (n, ctx') = closeTo ctx
                   in replicate n close ++ t : go (drop 1 ctx') ln rest
               | c == ',', any isBracket ctx ->
                   let (n, ctx') = closeTo ctx
                   in replicate n close ++ t : go ctx' ln rest
        TKw k | k `elem` ["of", "let", "where"] -> case rest of
          nx : _ | tok nx /= TEOF ->
            t : Token (tokPos nx) TVOpen
              : go (Implicit (k == "let") (posCol (tokPos nx)) : ctx) (posLine (tokPos nx)) rest
          _ -> t : go ctx ln rest
        _ -> t : go ctx ln rest
    isBracket Bracket = True
    isBracket _ = False
    closeTo ctx = let (a, b) = break isBracket ctx in (length a, b)
    closeLet ctx = case ctx of
      Implicit True _ : r -> (1, r)
      Implicit False _ : r | any isLet r -> let (n, r') = closeLet r in (n + 1, r')
      _ -> (0, ctx)
    isLet (Implicit True _) = True
    isLet _ = False

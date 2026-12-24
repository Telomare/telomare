-- Presentation and target-independent decoding of compiler query rows.
module QueryReply (decodeSchema, decodeTypes) where

import Bindgen.Schema
import Control.Monad (unless)
import Data.Char (chr, isSpace)
import Data.List (isSuffixOf, nub)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Runtime.Value
import SourceBundle (row)

type Row = (Int,Int,Int,[Int])
type Reader a = [Int] -> Either String (a,[Int])

records :: Val -> [Row]
records = map record . fromListV . sndV
  where
    number = fromIntegral . spineLen
    record x = let (k,v) = row x in (number (fstV x),number (fstV (sndV x)),k,map number (fromListV v))

name :: Reader String
name (n:xs) | n >= 0, (chars,rest) <- splitAt n xs, length chars == n,
              all (\c -> c >= 0 && c <= 0x10ffff) chars = Right (map chr chars,rest)
name _ = Left "invalid query name"

whole :: Reader a -> [Int] -> Either String a
whole parse xs = do
  (a,rest) <- parse xs
  unless (null rest) (Left "trailing query data")
  pure a

two :: (a -> a -> a) -> Reader a -> Reader a
two f parse xs = do
  (a,ys) <- parse xs
  (b,zs) <- parse ys
  pure (f a b,zs)

wire :: Reader Type
wire (k:xs) | k >= 0 && k < 5 = Right ([TNat,TBool,TChar,TText,TAny] !! k,xs)
wire (5:xs) = do (t,rest) <- wire xs; pure (TList t,rest)
wire (6:xs) = two TPair wire xs
wire (7:xs) = name xs >>= \(n,rest) -> pure (TData n,rest)
wire _ = Left "invalid wire type"

decodeSchema :: String -> Val -> Either String Schema
decodeSchema owner reply = case records reply of
  (step,_,115,a):(_,_,116,b):rest -> do
    ds <- definitions rest
    Schema owner (orderDefs (M.fromList ds)) <$> whole wire a <*> whole wire b <*> pure (step == 1)
  _ -> Left "invalid schema header"
  where
    definitions [] = pure []
    definitions ((_,_,117,ns):rows) = do
      n <- whole name (length ns:ns)
      let (cs,more) = span (\(_,_,tag,_) -> tag == 118) rows
      unless (not (null cs)) (Left "empty schema definition")
      ctors <- traverse constructor (zip [0..] cs)
      let def = TypeDef n (all (null . ctorFields) ctors) S.empty ctors
      ((n,def):) <$> definitions more
    definitions _ = Left "invalid schema definition"
    constructor (i,(_,_,_,payload)) = do
      (n,args) <- name payload
      Ctor n i <$> fields args
    fields [] = pure []
    fields xs = do (t,ys) <- wire xs; (t:) <$> fields ys

data Ty = Named String | Variable Int | Apply Ty Ty

ty :: Reader Ty
ty (0:xs) = name xs >>= \(n,rest) -> pure (Named (short n),rest)
  where
    short "@layer" = "Layer"
    short n | ":Layer" `isSuffixOf` n = short (take (length n-6) n) ++ ".Layer"
            | otherwise = reverse (takeWhile (/='.') (reverse n))
ty (1:i:xs) = pure (Variable i,xs)
ty (2:xs) = two Apply ty xs
ty (k:i:xs) | k >= 3 && k <= 5 = pure (Named ("?" ++ show i),xs)
ty _ = Left "invalid type reply"

letter :: Char -> Int -> String
letter start i | i < 5 = [toEnum (fromEnum start + i)]
               | otherwise = start:show i

pretty :: [Int] -> Ty -> String
pretty kinds root = render (0::Int) root
  where
    slots (Variable i) = [i]
    slots (Apply f x) = slots f ++ slots x
    slots _ = []
    higher = [i | (i,1) <- zip [0..] kinds]
    vars = nub (slots root)
    names = M.fromList (assign 'a' (filter (`notElem` higher) vars) ++
                        assign 'f' (filter (`elem` higher) vars))
    assign c ids = zip ids (map (letter c) [0..])
    parens True s = "(" ++ s ++ ")"
    parens False s = s
    render _ (Named n) = n
    render _ (Variable i) = names M.! i
    render _ (Apply (Apply (Named ",") a) b) = "(" ++ render 0 a ++ ", " ++ render 0 b ++ ")"
    render p (Apply (Apply (Named "->") a) b) =
      parens (p>0) (render 1 a ++ " -> " ++ render 0 b)
    render p (Apply f x) = parens (p>1) (render 1 f ++ " " ++ render 2 x)

decodeTypes :: [(String,String)] -> [(String,String)] -> Val -> Either String [String]
decodeTypes library files = traverse display . records
  where
    names [] = pure []
    names xs = do (n,rest) <- name xs; (n:) <$> names rest
    display (deferred,_,111,payload) = do
      (n,body) <- name payload
      case body of
        count:xs -> do
          t <- whole ty (drop count xs)
          pure (n ++ " : " ++ pretty (take count xs) t ++ if deferred == 1 then " [checked at use]" else "")
        _ -> Left "missing scheme"
    display (_,_,122,xs) = whole name (length xs:xs)
    display (_,_,tag,xs) | tag == 112 || tag == 120 = unwords . ("type":) <$> names xs
    display (l,origin,tag,owner) | tag == 113 || tag == 114 =
      case lookup (map chr owner) (if origin == 1 then library else files) >>= \src -> lookup l (zip [1..] (lines src)) of
        Just s -> pure (dropWhile isSpace s)
        Nothing -> Left "invalid declaration location"
    display _ = Left "unknown interface record"

-- | Values (spec item 2): finite binary trees, with zero-spines stored as
-- integers (2.5). The representation is canonical: 'P' never holds a
-- zero-spine.
module Runtime.Value
  ( Val (..)
  , zeroV, natV, pairV, fstV, sndV, isZero
  , boundary, nodeCount, spineLen, digits
  , listV, fromListV, asNat
  , showVal, parseVal
  ) where

import Data.Char (isDigit, isSpace, ord)
import Numeric.Natural (Natural)

data Val
  = N !Natural          -- ^ zero-spine of the given length; @N 0@ is 0
  | P !Val !Val         -- ^ any other pair
  deriving (Eq, Ord, Show)

zeroV :: Val
zeroV = N 0

natV :: Natural -> Val
natV = N

pairV :: Val -> Val -> Val
pairV (N 0) (N n) = N (n + 1)
pairV a b         = P a b

fstV, sndV :: Val -> Val
fstV (P a _) = a
fstV (N _)   = N 0
sndV (P _ b) = b
sndV (N 0)   = N 0
sndV (N n)   = N (n - 1)

isZero :: Val -> Bool
isZero (N 0) = True
isZero _     = False

-- | Node count (8.2): |0| = 0, |(a, b)| = 1 + |a| + |b|.
nodeCount :: Val -> Natural
nodeCount (N n)   = n
nodeCount (P a b) = 1 + nodeCount a + nodeCount b

-- | Length of the right spine.
spineLen :: Val -> Natural
spineLen = goL 0
  where goL !acc (N n)   = acc + n
        goL !acc (P _ b) = goL (acc + 1) b

-- | Number of binary digits; digits 0 = 0.
digits :: Natural -> Natural
digits 0 = 0
digits n = 1 + digits (n `div` 2)

listV :: [Val] -> Val
listV = foldr pairV zeroV

fromListV :: Val -> [Val]
fromListV (N 0)   = []
fromListV (N n)   = N 0 : fromListV (N (n - 1))
fromListV (P a b) = a : fromListV b

asNat :: Val -> Maybe Natural
asNat (N n) = Just n
asNat _     = Nothing

-- | Host notation for values: numerals, @(a, b)@ (right-nested for more
-- components), @[a, b, c]@ lists, and @"text"@ as a list of code points.
showVal :: Val -> String
showVal v = case v of
  N n -> show n
  P _ _ -> case asList v of
    Just xs | length xs >= 2 -> "[" ++ commas (map showVal xs) ++ "]"
    _ -> "(" ++ commas (map showVal (tupleParts v)) ++ ")"
  where
    commas = foldr1 (\a b -> a ++ ", " ++ b)
    tupleParts (P a b@(P _ _)) = a : tupleParts b
    tupleParts (P a b)         = [a, b]
    tupleParts x               = [x]
    asList (N 0)   = Just []
    asList (P a b) = (a :) <$> asList b
    asList (N _)   = Nothing

parseVal :: String -> Either String Val
parseVal s = case value (dropWhile isSpace s) of
  Right (v, rest) | all isSpace rest -> Right v
                  | otherwise -> Left ("unexpected input: " ++ take 20 rest)
  Left e -> Left e
  where
    ws = dropWhile isSpace
    value str = case str of
      c : _ | isDigit c ->
        let (ds, rest) = span isDigit str in Right (N (read ds), rest)
      '(' : rest -> do
        (vs, rest') <- items ')' (ws rest)
        if null vs then Right (N 0, rest') else Right (foldr1 pairV vs, rest')
      '[' : rest -> do
        (vs, rest') <- items ']' (ws rest)
        Right (listV vs, rest')
      '"' : rest -> str' rest []
      _ -> Left ("cannot parse value at: " ++ take 20 str)
    str' rest acc = case rest of
      '"' : r -> Right (listV (reverse acc), r)
      '\\' : 'n' : r -> str' r (N 10 : acc)
      '\\' : c : r -> str' r (N (fromIntegral (ord c)) : acc)
      c : r -> str' r (N (fromIntegral (ord c)) : acc)
      [] -> Left "unterminated string"
    items close str
      | take 1 str == [close] = Right ([], drop 1 str)
      | otherwise = do
          -- Consume each element before advancing. Deferring number
          -- conversion keeps every digit of large compiler replies live.
          (!v, rest) <- value str
          case ws rest of
            ',' : rest' -> do
              (vs, rest'') <- items close (ws rest')
              Right (v : vs, rest'')
            c : rest' | c == close -> Right ([v], rest')
            other -> Left ("expected ',' or '" ++ [close] ++ "' at: " ++ take 20 other)

-- The host supplies exact logical sizes, including shared subtrees.
boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

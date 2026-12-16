-- Run from the repository root with runghc experiments/surface/CheckEquality.hs
import Control.Monad (forM_, unless)
import Data.Char (ord)
import Data.List (intercalate)
import System.Process (readProcess)

data Tree = Leaf | Node Tree Int Tree deriving (Eq, Show)

grow :: [Tree] -> [Tree]
grow ts = Leaf : [Node l x r | l <- ts, x <- [0..2], r <- ts]

parity :: Tree -> Tree
parity Leaf = Leaf
parity (Node l x r) = Node (parity l) (x `mod` 2) (parity r)

-- Old §9.3 layout. Leaf is (0,[]) and Node has tag 1.
encode :: Tree -> String
encode Leaf = "1"
encode (Node l x r) = "(1,[" ++ encode l ++ "," ++ show x ++ "," ++ encode r ++ "])"

-- Both the fold and the direct comparison must agree with the reference.
-- The CLI prints (0,0) as the numeral 1.
expected :: (Tree, Tree) -> String
expected (x,y) = "[" ++ answers (x == y) ++ ", " ++ answers (parity x == parity y) ++ "]"
  where
    answers False = "1"
    answers True = "(1, 1)"

derived :: (Tree,Tree) -> String
derived (x,y) = case (x == y,parity x == parity y) of
  (True,True) -> "[1, 1]"
  (False,True) -> "[0, 1]"
  _ -> "2" -- [0,0]

render :: Tree -> String
render Leaf = "Leaf()"
render (Node l _ r) = "Node(" ++ render l ++ ", _, " ++ render r ++ ")"

positive :: Tree -> Bool
positive Leaf = True
positive (Node l x r) = positive l && x > 0 && positive r

summaries :: Tree -> String
summaries t = case total t of
  0 -> "2" -- The list [0,0] encodes the numeral 2.
  n -> "[" ++ show n ++ ", " ++ show n ++ "]"
  where
    total Leaf = 0
    total (Node l x r) = total l + x + total r

check :: Show a => String -> String -> [a] -> (a -> String) -> (a -> String) -> IO ()
check backend program cases input output = do
  rows <- lines <$> readProcess "result/bin/newlang"
    ["run", "experiments/surface/" ++ program ++ ".surface", "--backend", backend]
    (unlines (map input cases))
  unless (length rows == length cases) $
    fail (backend ++ " returned " ++ show (length rows) ++ " rows for " ++ show (length cases) ++ " cases")
  forM_ (zip cases rows) $ \(c,row) ->
    unless (row == output c) $
      fail (backend ++ " on " ++ show c ++ " expected " ++ output c ++ ", got " ++ row)
  putStrLn (backend ++ " passed " ++ show (length cases) ++ " cases of " ++ program)

main :: IO ()
main = do
  let trees = grow (grow [Leaf])
      pairs = [(x,y) | x <- trees, y <- trees]
      pair (x,y) = "(" ++ encode x ++ "," ++ encode y ++ ")"
      codes t = "[" ++ intercalate ", " (map (show . ord) (render t)) ++ "]"
  forM_ ["arena", "interpreter"] $ \backend -> do
    check backend "Equality" pairs pair expected
    check backend "Descent" pairs pair derived
    check backend "RenderTree" trees encode codes
    check backend "AllTree" trees encode (\t -> if positive t then "1" else "0")
    check backend "Summary" trees encode summaries

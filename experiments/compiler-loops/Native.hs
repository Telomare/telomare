-- Compile each reachable plan exactly once with the existing x86 backend.
module Main where

import qualified Backend.Arena.Graph as G
import Backend.X86
import Control.Monad (unless)
import Control.Monad.State.Strict
import Core.Library (compilePlan, planId)
import Core.Text (parseTerm)
import qualified Data.ByteString as B
import qualified Data.IntSet as S
import System.Environment
import System.FilePath

-- Replace the placeholder parameter with its target after pruning.
calls :: G.Graph -> State [Int] G.Graph
calls (G.Block ops result) = do
  let visit (r, G.Choose c l h) = (r,) <$> (G.Choose c <$> calls l <*> calls h)
      visit (r, G.Loop n s _ b) = do
        i <- state (\(x:xs) -> (x,xs))
        pure (r, G.Loop n s i b)
      visit other = pure other
  G.Block <$> mapM visit ops <*> pure result

main :: IO ()
main = do
  [path,out] <- getArgs
  term <- readFile path >>= either fail pure . parseTerm
  let root = compilePlan True term
      name i = "body" ++ show i
      build seen [] = pure (S.toList seen)
      build seen (p:ps)
        | S.member i seen = build seen ps
        | otherwise = do
            let (g,refs) = G.shared p
                (graph,rest) = runState (calls g) (map planId refs)
            unless (null rest) (fail "unused call targets")
            art <- either (fail . show) pure (compileTerm (name i) graph)
            B.writeFile (out </> name i <.> "o") (artElfBytes art)
            build (S.insert i seen) (refs ++ ps)
        where i = planId p
  ids <- build S.empty [root]
  writeFile (out </> "table.h") $ unlines $
    ["extern const nl_native_program " ++ name i ++ "_native_prog;" | i <- ids] ++
    ["static const nl_native_program *const programs[] = {"] ++
    ["  [" ++ show i ++ "] = &" ++ name i ++ "_native_prog," | i <- ids] ++
    ["};", "#define ROOT " ++ show (planId root)]

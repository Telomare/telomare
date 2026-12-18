-- Compare the two compilers without a proof store. See run.sh.
module Search (main) where

import Control.Monad (forM, forM_, unless, when)
import Data.List (isInfixOf)
import System.Environment (getArgs)
import System.FilePath ((</>))
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)
import System.Timeout (timeout)

import Core.Content (termId)
import Core.Eval (evalWith)
import Core.Value
import qualified Main as Lexer
import ProverProbe (probe)
import Surface.Compile (Compiled, cIR, cStep, compileFile)
import Surface.Interp (interp)
import Surface.Parser (parseModule)
import Surface.Prelude (kernelSource)
import Surface.Prove (prove)

-- Compare actual outcomes, including linear fuel evidence and executable
-- identity. The ordinary test suite independently checks expected outcomes.
report :: FilePath -> IO String
report file = do
  result <- compileFile file
  pure (file ++ " " ++ either id (\c -> show (termId (cStep c),prove (cIR c))) result)

accept :: FilePath -> IO Compiled
accept path = compileFile path >>= either fail pure

reject :: FilePath -> String -> IO ()
reject path message = do
  result <- compileFile path
  case result of
    Left err | message `isInfixOf` err -> pure ()
             | otherwise -> fail err
    Right _ -> fail ("unexpected success on " ++ path)

-- A length-zero unknown is necessarily the empty tree. Matching on it
-- during coverage checking can supply the missing shape to Nat.
coverage :: IO ()
coverage = do
  pre <- either fail pure (parseModule "<prelude>" kernelSource)
  forM_ ["step (_, (s, i)) = if i == s then (s, ((i - s) :: Nat)) else (s, 0)",
         unlines ["f [] = 0","f (x:xs) = if x == xs then ((x - xs) :: Nat) else f xs",
                  "step (_, (s, i)) = (s, f i)"]] $ \src -> do
    m <- either fail pure (parseModule "<coverage>" src)
    _ <- either fail pure (probe pre "Coverage" m)
    pure ()

checkOutput :: Compiled -> Val -> Val -> IO ()
checkOutput c input result = do
  let boundary = Lexer.boundary input
      expected = pairV (fstV (sndV boundary)) result
  unless (interp (cIR c) boundary == Right expected && evalWith True (cStep c) boundary == expected)
    (fail ("unexpected result on " ++ show input))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  (work:mode:files) <- getArgs
  let trial = mode == "trial"
      seed = work </> "seed/Main.surface"
      flags = ["experiments/lexer-design/Order.surface","experiments/proof-search/Local.surface"]
      original dir = work </> dir </> "OriginalChild.surface"
      checkPara c = forM_ [0,1,2,9,42] $ \n -> checkOutput c (N n) (N (2*n+2))
  coverage
  forM_ ["experiments/lexer-design/Caller.surface","experiments/proof-search/Dead.surface"] $ \path ->
    reject path "the value must satisfy its annotation"
  accept (original "paired") >>= checkPara
  if trial then do
    accept (original "inline") >>= checkPara
    forM_ flags $ \path -> do
      c <- accept path
      forM_ [0..12] $ \n -> checkOutput c (listV (replicate n (N 1))) (N (fromIntegral (4 * (n `div` 4))))
      checkOutput c (listV (replicate 8 zeroV)) zeroV
    accept seed >>= Lexer.checkLexer
  else do
    r <- timeout 3000000 (accept (original "inline") >>= checkPara)
    putStrLn ("Stock inline callback " ++ maybe "exceeded three seconds" (const "passed") r)
    forM_ (seed:flags) $ \path -> reject path "too many cases"
  results <- forM files report
  when (null results) (fail "no fixtures")
  writeFile (work </> mode) (unlines results)
  putStrLn (mode ++ " checked " ++ show (length files) ++ " fixtures")

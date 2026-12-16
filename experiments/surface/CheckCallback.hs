-- runghc -isrc -iexperiments/surface -Wall -Werror -Wno-x-partial experiments/surface/CheckCallback.hs
module Main where

import CallbackLaw
import Control.Monad (unless)
import Control.Monad.State.Strict (StateT, evalStateT, get, gets, modify, lift)
import Data.List (isInfixOf, nub)
import Surface.Linear
import Surface.Parser (parseModule)
import Surface.Syntax

-- A client knows the public contract and its own choice of rank. Each
-- callback result is a fresh unknown, independent of the driver's code.
data Rank = Identity | First | Second
type Proof = StateT (Int,[Lin]) (Either String)
type Env = [(String,Lin)]

reject :: String -> Proof a
reject = lift . Left

fresh :: Proof Lin
fresh = do
  (i,_) <- get
  modify (\(_,facts) -> (i+1,facts))
  pure (lvar i)

assume :: Lin -> Proof ()
assume row = modify (\(i,facts) -> (i,row:facts))

prove :: Lin -> String -> Proof ()
prove row msg = do
  facts <- gets snd
  unless (unsat (lsub (lconst (-1)) row : facts)) (reject msg)

-- Check one ordered clause with natural-valued fields, a public rank
-- projection and a possibly empty set of path facts.
clause :: Contract -> Rank -> Lin -> Maybe String -> Env -> [Lin] -> Expr -> Either String ()
clause law rank parent callback env path body = do
  let names = maybe [] (:[]) callback ++ map fst env
  unless (nub names == names && "mod" `notElem` names) (Left "shadowed client binding")
  evalStateT (branches body) (2,path)
  where
    branches (EIf _ (EApp (EApp (EVar _ "<") x) y) t f) = do
      a <- number x
      b <- number y
      initial <- get
      lift (evalStateT (assume (b `lsub` a `lsub` lconst 1) >> branches t) initial)
      assume (a `lsub` b)
      branches f
    branches e = number e >> pure ()

    argument Identity e = number e
    argument projection (EPair x y) = do
      a <- number x
      b <- number y
      pure (case projection of
        First -> a
        Second -> b)
    argument _ _ = reject "expected a pair"

    number (ENat n) = pure (lconst (toInteger n))
    number (EVar _ v) = maybe (reject ("unknown input " ++ v)) pure (lookup v env)
    number (EApp (EVar pos f) arg) | Just f == callback = do
      child <- argument rank arg
      facts <- gets snd
      unless (permits law facts parent child) $
        reject (show pos ++ " cannot establish rank y + " ++ show (gap law) ++ " <= rank x")
      fresh
    number (EApp (EApp (EVar _ op) x) y) = do
      a <- number x
      b <- number y
      case op of
        "+" -> pure (ladd a b)
        "-" -> do
          prove (lsub a b) "subtraction might saturate"
          pure (lsub a b)
        "mod" -> do
          prove (lsub b (lconst 1)) "mod needs a positive divisor"
          r <- fresh
          assume (b `lsub` r `lsub` lconst 1)
          pure r
        "/" | Just k <- isConst b, k > 0 -> do
          q <- fresh
          let remPart = lsub a (lscale k q)
          assume remPart
          assume (lsub (lconst (k-1)) remPart)
          pure q
        _ -> reject ("unsupported arithmetic " ++ op)
    number _ = reject "unsupported client expression"

-- The two client shapes use X = Nat and X = Nat × Nat respectively.
check :: Contract -> Rank -> Module -> String -> Either String ()
check law rank m name = case filter ((== name) . defName) (modDefs m) of
  [Def _ _ cs Nothing Nothing] -> case (rank,cs) of
    (Identity,[Clause _ [PVar _ k,PVar _ n] e]) ->
      clause law rank a (Just k) [(n,a)] [] e
    (_, [Clause _ [PWild,PPair (PVar _ u) (PNat 0)] base,
         Clause _ [PVar _ k,PPair (PVar _ x) (PVar _ y)] step]) -> do
      parent <- case rank of
        First -> pure a
        Second -> pure b
        Identity -> Left "wrong rank for pair"
      clause law rank parent Nothing [(u,a)] [lsub (lconst 0) b] base
      clause law rank parent (Just k) [(x,a),(y,b)] [lsub b (lconst 1)] step
    _ -> Left "unsupported step clauses"
  _ -> Left "expected one unrestricted step"
  where
    a = lvar 0
    b = lvar 1

-- Read the client's actual choice of rank and step. The old host pattern
-- selects the input. Domain checking here starts at the byMeasure call.
bindClient :: Contract -> Module -> Either String ()
bindClient law m = do
  let definitions name = filter ((== name) . defName) (modDefs m)
  unless (map snd (modImports m) == ["ByMeasure"] &&
          all (null . definitions) ["id","mod","byMeasure"]) (Left "unexpected imports or shadowing")
  case definitions "step" of
    [Def _ _ [Clause _ [pat] (EPair _ (EApp (EApp (EApp (EVar _ "byMeasure")
        (EVar _ rank)) (EVar _ visit)) (EVar _ input)))] Nothing Nothing] -> do
      let locals = names pat
      unless (input `elem` locals && all (`notElem` locals) ["byMeasure",rank,visit])
        (Left "ambiguous client binding")
      projection <- case (rank,definitions rank) of
        ("id",[]) -> pure Identity
        (_, [Def _ _ [Clause _ [PPair PWild (PVar _ v)] (EVar _ w),
                       Clause _ [PWild] (ENat 0)] Nothing Nothing]) | v == w -> pure Second
        (_, [Def _ _ [Clause _ [PPair (PVar _ v) PWild] (EVar _ w),
                       Clause _ [PWild] (ENat 0)] Nothing Nothing]) | v == w -> pure First
        _ -> Left "unsupported rank projection"
      check law projection m visit
    _ -> Left "expected an application of byMeasure"
  where
    names (PVar _ x) = [x]
    names (PPair l r) = names l ++ names r
    names _ = []

load :: FilePath -> IO Module
load file = readFile file >>= either fail pure . parseModule file

accept :: String -> Either String () -> IO ()
accept label = either (fail . ((label ++ ": ") ++)) (const (putStrLn (label ++ " accepted")))

refuse :: String -> String -> Either String a -> IO ()
refuse label why result = case result of
  Left msg | why `isInfixOf` msg -> putStrLn (label ++ " rejected: " ++ msg)
  Left msg -> fail (label ++ " failed unexpectedly: " ++ msg)
  Right _ -> fail (label ++ " should fail")

main :: IO ()
main = do
  driver <- either fail pure $ parseModule "<fuel driver>" $ unlines
    [ "walk rank visit fuel x requires rank x < fuel"
    , "walk rank visit (_ : rest) x = visit (walk rank visit rest) x"
    , "byMeasure rank visit x = walk rank visit (0 : rank x) x" ]
  law <- either fail pure (infer "byMeasure" driver)
  unless (gap law == 1) (fail "wrong public bound")
  putStrLn "Inferred call : {y : X | rank y < rank x} → B"
  euclid <- load "experiments/surface/Measured.surface"
  split <- load "experiments/surface/Split.surface"
  accept "Euclid" (check law Second euclid "euclid")
  refuse "wrong projection" "cannot establish" (check law First euclid "euclid")
  accept "split" (bindClient law split)
  let using contract expr = parseModule "Step.surface" ("step go n = " ++ expr) >>=
        \m -> check contract Identity m "step"
      step = using law
  accept "unused callback" (step "n")
  accept "repeated smaller call" (step "if n < 1 then n else go (n - 1) + go (n - 1)")
  refuse "same input" "cannot establish" (step "go n")
  refuse "second call" "cannot establish" (step "if n < 1 then n else go (n - 1) + go n")
  refuse "unknown result" "cannot establish" (step "if n < 1 then n else go (go (n - 1))")
  refuse "partial operation" "positive divisor" (step "go (1 mod n)")
  let variant low pat rest entry = parseModule "Driver.surface" (unlines
        [ "loop f k n a requires " ++ low ++ " < n"
        , "loop r use " ++ pat ++ " x = use (loop r use " ++ rest ++ ") x"
        , "start g v z = loop g v " ++ entry ++ " z" ]) >>= infer "start"
      two low initial = variant low "(_ : (_ : tail))" "tail" initial
  skip <- either fail pure (two "f a + 1" "(0 : (0 : g z))")
  unless (gap skip == 2) (fail "expected a two-unit decrease")
  refuse "split with two-unit decrease" "cannot establish" (bindClient skip split)
  accept "two-unit step" (using skip "if n < 2 then n else go (n - 2)")
  doubled <- either fail pure (two "f a + f a + 1" "(0 : (0 : g z + g z))")
  unless (law == doubled) (fail "equivalent driver exposed a different contract")
  accept "split with rescaled fuel" (bindClient doubled split)
  accept "Euclid with rescaled fuel" (check doubled Second euclid "euclid")
  rounded <- either fail pure (variant "f a + f a + 2" "(_ : (_ : (_ : t)))" "t"
                                "(0 : (0 : (0 : g z + g z)))")
  unless (rounded == skip) (fail "a three-unit step at two units per rank must round up")
  refuse "insufficient coverage" "pattern may miss" (two "f a" "(0 : g z)")
  refuse "entry without successor" "insufficient entry" (variant "f a" "(_ : t)" "t" "(g z)")
  refuse "different tail" "changed" (variant "f a" "(_ : t)" "x" "(0 : g z)")
  refuse "unchanged fuel" "proper tail" (variant "f a" "t" "t" "(0 : g z)")
  refuse "shadowed input" "shadowed" (variant "f a" "(_ : x)" "x" "(0 : g z)")
  refuse "private capture" "private capture" (variant "f a + hidden" "(_ : t)" "t" "(0 : g z)")

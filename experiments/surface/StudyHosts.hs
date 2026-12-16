-- The proof studies synthesize stores, including free operations supplied
-- by the driver. Build the corresponding host terms at the same IR level.
module StudyHosts
  ( answersHost, guardedHost, casesMap, functorHost, fusionContract
  , fusionHost, inductionHost, mappingHost, persistenceHost, viewsHost
  ) where

import Surface.Syntax
import SyntaxStudy (binding, call, var)

x, y, state, input, zero, one, emptyStep :: Expr
x = var "x"
y = var "y"
state = var "s"
input = var "i"
zero = ENat 0
one = ENat 1
emptyStep = EPair zero zero

cond :: Expr -> Expr -> Expr -> Expr
cond = EIf noPos

host :: [String] -> [Def] -> Expr -> Module
host imports defs body = Module [(noPos,i) | i <- imports] [] (zipWith locate [1..] (defs ++ [entry]))
  where
    locate n d = d {defPos = Pos "<host>" n 1}
    pat = PPair PWild (PPair (PVar noPos "s") (PVar noPos "i"))
    entry = Def "step" noPos [Clause noPos [pat] body] Nothing Nothing

-- Expose only well-formed request tags to the synthetic client.
requests :: [String] -> [Def] -> Expr -> Module
requests imports defs body =
  (host ("Edits":imports) (decode:defs) body) {modData = [request]}
  where
    request = DataDecl (Pos "<request>" 1 1) "Request"
      [("Skip",[]),("Put",[var "Nat"]),("Swap",replicate 2 (var "Nat"))]
    row c args op = Clause noPos [PCon noPos c (map (PVar noPos) args)] (call op (map var args))
    decode = Def "request" noPos
      [row "Skip" [] "keep", row "Put" ["x"] "set", row "Swap" ["x","y"] "replace",
       Clause noPos [PWild] (var "keep")] Nothing Nothing

constructors :: [Def]
constructors = [binding n [] (var c) | (n,c) <- [("keep","Keep"),("set","Set"),("replace","Replace")]]

valid, decode :: Expr -> Expr
valid a = call "Request" [a]
decode a = call "request" [a]

trial :: Expr -> Expr
trial next = cond (cond (valid state) (valid input) zero)
  (EPair next (call "trial" [decode state,decode input])) emptyStep

positive, bump, twice :: Def
positive = binding "positive" ["x"] (call ">" [x,zero])
bump = binding "bump" ["x"] (call "%" [call "+" [x,one],ENat 4])
twice = binding "double" ["x"] (call "%" [call "+" [x,x],ENat 4])

answersHost, guardedHost, casesMap, functorHost, fusionContract,
  fusionHost, mappingHost, persistenceHost, viewsHost :: Module
answersHost = host ["Client"] [] $
  ECase noPos input
    [(PPair (PVar noPos "x") (PVar noPos "y"),
      EPair state (cond (call "Nat" [x]) (cond (call "Nat" [y]) (call "trial" [x,y]) zero) zero)),
     (PWild,emptyStep)]

guardedHost = host ["Client"] [] $
  EPair state (cond (call "Nat" [input]) (call "trial" [input]) zero)

casesMap = host ["Storage"] [binding "inc" ["x"] (call "+" [x,one])] $
  cond (call "Saved" [state])
    (EPair (call "save" [call "mapEdit" [var "inc",call "restore" [state]]]) one) emptyStep

functorHost = requests ["Client"] [positive,flag,bit,identity,compareMaps] $
  cond (valid input) (EPair one (call "trial" [decode input])) emptyStep
  where
    identity = binding "identity" ["x"] x
    flag = binding "flag" ["x"] (cond x one zero)
    bit = binding "bit" ["x"] (call "flag" [call "positive" [x]])
    mapped f a = call "fmap" [var f,a]
    compareMaps = binding "trial" ["x"] (EPair (EPair x (mapped "identity" x))
                     (EPair (mapped "bit" x) (mapped "flag" (mapped "positive" x))))

fusionContract = host ["Edits","Laws"] [safe] $
  EPair zero (call "offer" [var "==",var "safe",var "safe",call "Set" [zero],var "Keep"])
  where
    pre = Header noPos [PVar noPos "x"] (Just (call ">" [x,zero])) Nothing Nothing
    safe = (binding "safe" ["x"] (call "%" [ENat 12,x])) {defHeader = Just pre}

fusionHost = requests ["Laws"] (bump:twice:constructors) $
  cond (valid input) (EPair input (cond (valid state) comparison zero)) emptyStep
  where comparison = call "offer" [var "==",var "bump",var "double",decode state,decode input]

inductionHost :: Bool -> Module
inductionHost ordinary = requests ["Laws"] (bump:twice:positive:compareLaws:aliases) (trial one)
  where
    aliases = if ordinary then constructors else []
    args = [["x"],["bump","double","x"],[">","bump","double","x","y"],
            ["positive","bump","x"],["==","x"],[">","x","y"]]
    sides n names =
      let side suffix = call ("law" ++ show n ++ suffix) (map var names)
      in EPair (side "Left") (side "Right")
    compareLaws = binding "trial" ["x","y"] (foldr EPair zero (zipWith sides [1::Int ..] args))

mappingHost = requests ["Client","Probe"] [] (trial zero)

persistenceHost = requests ["Storage"] [previous] $
  ELet noPos [binding "next" [] (cond (valid input) (decode input) (var "keep"))] $
    EPair (call "save" [var "next"]) (call "equalEdit" [var "==",call "previous" [state],var "next"])
  where previous = binding "previous" ["s"] (cond (call "Saved" [state]) (call "restore" [state]) (var "keep"))

viewsHost = requests ["Client"] [binding "empty" ["x"] zero,binding "original" ["x"] x,bump,observe]
                       (trial zero)
  where
    same a = call "same" [var "==",a,y]
    observe = binding "trial" ["x","y"] $
      EPair (EPair (call "width" [x]) (call "leading" [var "original",x]))
            (EPair (call "title" [var "empty",x])
                   (EPair (same x) (same (call "change" [var "bump",x]))))

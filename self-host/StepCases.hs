module StepCases (valid, invalid, unsupported, unchanged) where

import Numeric.Natural (Natural)
import Core.Value
import StepChecks (text)
import Surface.Syntax (Pos(..))

valid :: [String]
valid =
  [ "step (_, (s, i)) = (i, s)"
  , "step x = x"
  , "step (sizes,_) = sizes"
  , "step (_,dataPair) = dataPair"
  , "step _ = ((),())"
  , "step (step,_) = step"
  , "step (fst,snd) = (snd,fst)"
  , "step ((a,b),s,i) = (a,((),i),b,s)"
  , "step (_, (σ,ι)) = (ι,σ)"
  , "step x = fst x"
  , "step x = snd x"
  , "step x = (fst (snd x), snd (fst x))"
  , "step x = snd ((),fst (x,()))"
  , "step (rawAdd,x) = (x,rawAdd)"
  , "step (_, (s,i)) = ((rawAdd i) s,rawAdd s (rawAdd i s))"
  , "step (_, (s,i)) = (rawAdd (rawAdd s s) i,rawAdd i i)"
  , "step x = ((),rawAdd (fst (snd x)) (snd (snd x)))"
  , "step (_, (s,i)) = fst ((s,i),rawAdd s i)"
  , "step x = fst x; fst x = x"
  , "step x = let y = x in y"
  , "step x = (\\(a,b) -> (b,a)) x"
  , "step x = (\\a (b,c) d -> (d,c,b,a)) () x x"
  , "step x = (\\() _ -> x) () x"
  , "step x = (\\x -> (x,())) (snd x)"
  , "step x = (\\a -> (\\b -> (b,a)) (snd x)) (fst x)"
  , "step x = (let captured = snd x in \\a -> (captured,a)) (fst x)"
  , "step x = let y = (\\v -> (v,z)) (); z = x in y"
  , "step (_, (s,i)) = (\\(a,b) -> (b,a)) (if rawLt s i then (s,i) else (i,s))"
  , "step (_, (s,i)) = case rawList i of [] -> (s,i); x:xs -> (\\y -> (x,y)) (listRaw xs)"
  , "step (_, (s,i)) = (s,f (rawList i) s)\nf xs a = case xs of [] -> a; x:ys -> f ys ((\\v -> rawAdd a v) x)"
  , "step x = let fst = snd x in (fst,fst)"
  , "step x = (let y = x in (let y = () in y,y),x)"
  , "step x = let a = b; b = c; c = snd x in (a,b)"
  , "step x = let " ++ concat ["v" ++ show i ++ " = v" ++ show (i+1) ++ "; " | i <- [1..15 :: Int]]
      ++ "v16 = snd x in (v1,v16)"
  , "step x = let a = let c = b in c; b = x in a"
  , "step x = let a = let b = () in b; b = a in (a,b)"
  , "step x = let a = b; b = x; unused = () in (a,b)"
  , "step x = let a = keep x; b = keep () in (a,b); keep y = let v = y in v"
  , "step (_, (s,i)) = let xs = rawList i in case xs of [] -> (i,s); x:ys -> let tail = listRaw ys in (x,tail)"
  , "step (_, (s,i)) = let h = case rawList i of [] -> s; x:_ -> x in (h,i)"
  , "step (_, (s,i)) = (s,f (rawList i) s)\nf xs a = case xs of [] -> a; x:ys -> f ys (let n = rawAdd a x in n)"
  , "step (ab,ba) = (ba,ab)"
  , "keep x = x\nstep (a,(_,b)) = (keep a, keep b)"
  , "step x = pick x (wrap x); pick (x,_) y = (y,x); wrap y = (y,())"
  , "step (s,i) = f (s,i); f (f,y) = (y,f)"
  , "step x = h x; h a = twice (twice a); twice x = (x,x)"
  , "step (_, (s,i)) = twice (s,i); twice (s,i) = (total s i, total s i); total a b = rawAdd a b"
  , "f a b c = (a,(c,b)); step (a,b) = f a b ()"
  , "pick () (_,x) = x; step x = pick () x"
  , "step (_, (s,i)) = (s,rawList i)"
  , "step (_, (s,i)) = (listRaw (rawList s),listRaw (rawList i))"
  , "step (_, (s,i)) = case rawList i of [] -> (s,rawList s); x:xs -> (x,xs)"
  , "step x = case x of ((_,n),s,i) -> (i,(s,n))"
  , "step x = case ((),x) of ((),y) -> y"
  , "step x = case () of () -> x"
  , "step x = case snd x of _ -> x"
  , "step (_, (s,i)) = case rawList i of xs -> (s,listRaw xs)"
  , "step x = (case x of (_,x) -> x, x)"
  , "step x = (case x of (_,x) -> \\y -> (x,y)) (fst x)"
  , "step (_, (s,i)) = case (if rawLt s i then (s,i) else (i,s)) of (x,y) -> (y,x)"
  , "step (_, (s,i)) = case rawList i of [] -> (s,i); x:xs -> case (x,xs) of (s,ys) -> (s,listRaw ys)"
  , "step (_, (s,i)) = (s,(case f (rawList i) (s,s) of (a,_) -> rawAdd a) i)\nf xs (a,b) = case xs of [] -> (a,b); x:ys -> f ys (b,x)"
  , "step (_, (s,i)) = case rawList i of x:xs -> (x,listRaw xs); [] -> (i,s)"
  , "step (_, (s,i)) = case rawList i of s:i -> (s,listRaw i); _ -> (s,i)"
  , "step (_, (s,i)) = case rawList i of [] -> (i,s); xs -> (s,listRaw xs)"
  , "step (_, (s,i)) = case rawList i of [] -> (i,s); rawList:_ -> (rawList,s)"
  , "step (_, (s,i)) = case rawList i of\n  [] -> (i,s)\n  x:xs -> case xs of\n    [] -> (s,x)\n    y:ys -> (x,rawAdd y (listRaw ys))"
  , "step (_, (s,i)) = case rawList (rawAdd s i) of [] -> (i,s); x:xs -> (x,listRaw xs)"
  , "step (_, (s,i)) = case rawList (if rawLt i s then s else i) of [] -> (i,s); x:xs -> (x,listRaw xs)"
  , "step (_, (s,i)) = first s (rawList i)\nfirst d ys = case ys of [] -> (d,d); x:_ -> (d,x)"
  , "tail xs = case xs of [] -> xs; _:ys -> ys\nstep (_, (s,i)) = (s,tail (rawList i))"
  , "step (_, (s,i)) = (s,f (rawList i) s)\nf xs a = case xs of x:xs -> f xs (rawAdd a x); [] -> a"
  , "step (_, (s,i)) = (s,f s (rawList i))\nf a xs = case xs of [] -> a; x:ys -> f x ys"
  , "step (_, (s,i)) = f (rawList i) (s,i)\nf xs (a,b) = case xs of [] -> (a,b); x:ys -> f ys (b,x)"
  , "step (_, (s,i)) = (i,snd (f (rawList i) s))\nf xs a = case xs of [] -> (a,a); x:ys -> f ys (rawAdd a x)"
  , "step (_, (s,i)) = (s,f (rawList i) s)\nf xs a = case xs of [] -> a; x:ys -> f ys (greatest a x)\ngreatest a b = if rawLt a b then b else a"
  , "step (_, (s,i)) = (s,f (rawList i) s)\nf xs a = case xs of [] -> a; x:ys -> f ys (g (rawList x) a)\ng xs a = case xs of [] -> a; x:ys -> g ys (rawAdd a x)"
  , "step x = if True then (True,False) else (False,True)"
  , "step x = if False then ((),x) else ((),x)"
  , "step (_, (s,i)) = (rawLt s i,rawLt i s)"
  , "step (_, (s,i)) = if rawLt s i then (i,s) else (s,i)"
  , "step x = if rawLt (fst (snd x)) (snd (snd x)) then x else x"
  , "step (_, (s,i)) = (if rawLt s i then s else i, if rawLt i s then i else s)"
  , "step (_, (s,i)) = if if rawLt s i then True else False then (s,i) else (i,s)"
  , "step (_, (s,i)) = if rawLt i s then (s,i) else if rawLt s i then (i,s) else (RawZero,RawZero)"
  , "step (_, (s,i)) = pick (if rawLt s i then (s,i) else (i,s)); pick (a,b) = (b,a)"
  , "step x = snd (fst (if rawLt RawZero (snd (snd x)) then (x,()) else ((fst x,(RawZero,RawZero)),())))"
  , "step (_, (s,i)) = choose (rawLt s i) (s,i) (i,s); choose b x y = if b then x else y"
  , "step (_, (s,i)) = (rawAdd s if rawLt s i then i else s, RawZero)"
  , "step x = if rawLt x then x else x; rawLt _ = False"
  , "step (_, (s,i)) = (total s i,total i s); total a b = rawAdd a b"
  , "step x = " ++ concat (replicate 128 "(x,") ++ "x" ++ replicate 128 ')'
  ] ++ [ "step ((ns,ni),(s,i)) = (" ++ x ++ "," ++ y ++ ")"
       | x <- names, y <- names ]
  where names = ["ns","ni","s","i"]

-- The seed usually blames the clause. Check the more precise positions
-- from the newlang checker independently, including implicit tuple tails.
invalid :: [(String,String,Pos,Natural,Val)]
invalid =
  [ ("other x = x","does not define step",p 1,15,text "other")
  , ("step (((a,b),_),_) = ((),())","Nat with (a, b)",p 10,16,nat)
  , ("step (_,((s,i),j)) = (s,j)","Raw with (a, b)",p 12,16,raw)
  , ("step (_,a,b,c) = ((),())","Raw with (a, b)",p 12,16,raw)
  , ("step ((),_) = ((),())","(Nat, Nat) with Unit",p 7,17,listV [N 3])
  , ("step (((),_),_) = ((),())","Nat with Unit",p 8,17,nat)
  , ("step (_,(_,())) = ((),())","Raw with Unit",p 12,17,raw)
  , ("step ((n,_),_) = n","Nat with (a, b)",p 18,18,nat)
  , ("step (_,(_,i)) = ((i))","Raw with (a, b)",p 20,18,raw)
  , ("step _ =\n  ()","Unit with (a, b)",Pos "" 2 3,18,listV [N 2])
  , ("step _ = fst","cannot unify (a, b) ->",p 10,19,text "fst")
  , ("step _ = step","cannot unify ((Nat, Nat)",p 10,19,text "step")
  , ("step _ = ((),snd)","cannot store",p 14,19,text "snd")
  , ("step _ = (step,())","cannot store",p 11,19,text "step")
  , ("step x = (rawAdd,())","cannot store",p 11,19,text "rawAdd")
  , ("step (_, (s,i)) = (rawAdd s, i)","cannot store",p 20,19,text "rawAdd")
  , ("step (_, (s,i)) = (rawAdd s i i,s)","Raw with a -> b",p 20,22,raw)
  , ("step (rawAdd,x) = rawAdd x","(Nat, Nat) with a -> b",p 19,22,listV [N 3])
  , ("step ((n,_),_) = (rawAdd n n,())","Nat with Raw",p 26,23,nat)
  , ("step (_, (s,i)) = (rawAdd s (),s)","Unit with Raw",p 29,23,listV [N 2])
  , ("step x = (fst (),x)","Unit with (a, b)",p 15,16,listV [N 2])
  , ("step x = (\\() -> x) x","with Unit",p 12,17,listV [N 3])
  , ("step x = (\\(a,b) -> x) ()","Unit with (a, b)",p 14,16,listV [N 2])
  , ("step x = (\\a -> rawList a) x","with Raw",p 25,23,listV [N 3])
  , ("step x = (\\a b -> a) x","cannot unify a ->",p 11,19,text "\\")
  , ("step x = let unused = rawList x in x","with Raw",p 31,23,listV [N 3])
  , ("step x = let y = () in fst y","Unit with (a, b)",p 28,16,listV [N 2])
  , ("step x = let y = () in y","Unit with (a, b)",p 24,18,listV [N 2])
  , ("step x = let z = y; y = () in (x,rawList z)","Unit with Raw",p 42,23,listV [N 2])
  , ("step x = (fst ((), rawAdd),x)","cannot store",p 20,19,text "rawAdd")
  , ("step (_, (s,i)) = rawAdd i s","Raw with (a, b)",p 19,18,raw)
  , ("step a b = (a,b)","cannot unify",p 1,26,listV [N 2])
  , ("step (_, (s,i)) = (s,f (rawList i) s)\nf xs a = case xs of [] -> a; x:ys -> f ys ()","Raw with Unit",Pos "" 2 38,37,listV [N 1,N 2])
  , ("step (_, (s,i)) = case i of [] -> (i,s); x:xs -> (x,s)","Raw with List",p 24,35,raw)
  , ("step x = case x of (_,(_,())) -> x","Raw with Unit",p 26,17,raw)
  , ("step x = case () of (a,b) -> x","Unit with (a, b)",p 23,16,listV [N 2])
  , ("step x = case fst of _ -> x","cannot store",p 15,19,text "fst")
  , ("step x = (case x of y -> y) x","with a -> b",p 26,22,listV [N 3])
  , ("step x = case x of [] -> x","with List",p 15,35,listV [N 3])
  , ("step (_, (s,i)) = case rawList i of [] -> (s,s); x:xs -> (x,xs)","List Raw with Raw",p 19,32,listV [N 1,N 5])
  , ("step (_, (s,i)) = case rawList i of [] -> (s,s); ():_ -> (s,s)","Raw with Unit",p 50,17,raw)
  , ("step x = (x,listRaw x)","with List Raw",p 21,35,listV [N 3])
  , ("step x = (rawList (),x)","Unit with Raw",p 19,23,listV [N 2])
  , ("step x = if () then x else x","Bool with Unit",p 13,31,listV [N 2])
  , ("step x = if RawZero then x else x","Bool with Raw",p 13,31,raw)
  , ("step x = if rawLt then x else x","Bool with Raw ->",p 13,19,text "rawLt")
  , ("step x = if True then x else (fst x,(RawZero,False))","Raw with Bool",p 10,32,listV [N 1,N 4])
  , ("step x = if True then x else (fst x,())","(Raw, Raw) with Unit",p 10,32,listV [N 3,N 2])
  , ("step x = if True then x else rawLt () ()","Unit with Raw",p 36,23,listV [N 2])
  , ("step x = (rawLt RawZero True,x)","Bool with Raw",p 25,23,listV [N 4])
  , ("f x y = x; step x = (f x,())","cannot store",p 22,19,text "f")
  , ("step x = (f (),x); f (x,y) = y","Unit with (a, b)",p 24,16,listV [N 2])
  , ("step x = (f (),x); f y = rawAdd y y","Unit with Raw",p 33,23,listV [N 2])
  , ("f x = x; step x = (f x x,x)","with a -> b",p 20,22,listV [N 3])
  , ("step (s,i) = (f s i,()); f a b = rawAdd a b","(Nat, Nat) with Raw",p 41,23,listV [N 3])
  ]
  where
    p = Pos "" 1
    nat = listV [N 0]
    raw = listV [N 1]

unsupported :: [(String,Pos,Natural,Val)]
unsupported =
  [ ("step x = step x",p 10,24,zeroV)
  , ("step x = (h x,x); h x = h x",p 25,24,zeroV)
  , ("step x = h x; h y = g y; g y = h y",p 32,24,zeroV)
  , ("step x = x; step y = y",p 13,25,pairV (N 1) (pairV (N 1) (text "step")))
  , ("step x = let y = x; y = () in y",p 21,25,pairV (N 1) (pairV (N 14) (text "y")))
  , ("step x = let y = fst in y x",p 18,28,text "fst")
  , ("step x = (\\f -> f x) fst",p 22,28,text "fst")
  , ("step x = (\\a -> fst) x",p 17,28,text "fst")
  , ("step x = (\\(a:_) -> x) (rawList (snd (snd x)))",p 13,36,zeroV)
  , ("step x = let x = x in x",p 10,41,zeroV)
  , ("step x = let a = b; b = a in x",p 10,41,zeroV)
  , ("step x = let a = let c = b in c; b = a in x",p 10,41,zeroV)
  , ("step x = (x,()); foo y = y",p 18,27,text "foo")
  , ("step x = (x,()); foo y = y y",p 18,27,text "foo")
  , ("step x = use fst x; use f a = f a",p 14,28,text "fst")
  , (unchanged,Pos "" 2 38,24,zeroV)
  , ("step (_, (s,i)) = case rawList i of x:xs -> (x,x)",p 19,36,zeroV)
  , ("step (_, (s,i)) = case rawList i of [] -> (s,i)",p 19,36,zeroV)
  , ("step x = case (rawList (snd (snd x)),x) of ([],a) -> a",p 45,36,zeroV)
  , ("step (_, (s,i)) = case rawList i of [] -> (s,i); [] -> (s,s)",p 19,36,zeroV)
  , ("step x = if True then fst else snd",p 23,28,text "fst")
  , ("step (_, (s,i)) = (plus s i,i); plus a = rawAdd a",p 42,28,text "rawAdd")
  ]
  where p = Pos "" 1

unchanged :: String
unchanged = "step (_, (s,i)) = (s,f (rawList i) s)\nf xs a = case xs of [] -> a; x:ys -> f xs (rawAdd a x)"

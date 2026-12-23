module StepCases (valid, invalid, unsupported, unchanged) where

import Numeric.Natural (Natural)
import Runtime.Value
import StepChecks (naturalPrograms, flippedFold, staticCallbacks, foldCallbacks, mapCallbacks, reversePrograms, rightFolds, consPrograms, text)
import Surface.Syntax (Pos(..))

valid :: [String]
valid = naturalPrograms ++ consPrograms ++ rightFolds ++ staticCallbacks ++ foldCallbacks ++ mapCallbacks ++ reversePrograms ++
  -- A guard and a use may see different runtime paths for the same
  -- caller field. Case-bound elements also need independent identities.
  [ "step ((n,m),_) = if m > 0 then (map (\\x -> x / m) [n],m) else ([],m)"
  , "step (_, (s,i)) = let xs = map forest (forest i) in (s,case xs of [] -> s; y:_ -> if nonempty y then head y else s)"
  , "step (_, (s,i)) = (s,case (if fewerChildren s i then forest i else forest s) of [] -> s; xs -> head xs)"
  , "step (_, (s,i)) = (s,pick (filter (fewerChildren s) (forest i)) s)\npick xs y = if nonempty xs then head xs else y"
  , "step (_, (s,i)) = (s,pick (forest i) s)\npick xs y = if nonempty xs then foldl (\\a _ -> head xs) y xs else y"
  , "step (_, (s, i)) = (i, s)"
  , "step (_, (s,i)) = (s,map ((if fewerChildren s i then flip trimTree else extendTree) s) (forest i))"
  , "step x = x"
  , "step (_, (s,i)) = (plus s i,i); plus a = extendTree a"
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
  , "step (extendTree,x) = (x,extendTree)"
  , "step (_, (s,i)) = ((extendTree i) s,extendTree s (extendTree i s))"
  , "step (_, (s,i)) = (trimTree s i,trimTree i s)"
  , "step (flip,foldl) = (foldl,flip)"
  , "step (_, (s,i)) = (flip fewerChildren s i,flip extendTree s i)"
  , "step (_, (s,i)) = let f = flip trimTree s in (f i, f s)"
  , "step (_, (s,i)) = (s,foldl extendTree s (forest i))"
  , "step (_, (s,i)) = let f = foldl (flip trimTree) s in (f (forest i),f (forest s))"
  , "step (_, (s,i)) = (s,foldl (if fewerChildren s i then flip trimTree else extendTree) s (forest i))"
  , flippedFold 0
  , flippedFold 11
  , flippedFold 12
  , flippedFold 13
  , "step (_, (s,i)) = let f = trimTree s in (f i,f s)"
  , "step (_, (s,i)) = let f = op i; op = fewerChildren in (f i,f s)"
  , "step (_, (s,i)) = let op = if fewerChildren s i then extendTree else trimTree in (op s i,op i s)"
  , "step (_, (s,i)) = let f = case forest i of [] -> extendTree s; x:_ -> trimTree x in (f s,f i)"
  , "step (_, (s,i)) = let f = trimTree s in (\\s -> (s,f s)) i"
  , "step (_, (s,i)) = case forest (trimTree s i) of [] -> (i,s); x:xs -> (x,PackFix xs)"
  , "step (_, (s,i)) = (extendTree (extendTree s s) i,extendTree i i)"
  , "step x = ((),extendTree (fst (snd x)) (snd (snd x)))"
  , "step (_, (s,i)) = fst ((s,i),extendTree s i)"
  , "step x = fst x; fst x = x"
  , "step x = let y = x in y"
  , "step x = (\\(a,b) -> (b,a)) x"
  , "step x = (\\a (b,c) d -> (d,c,b,a)) () x x"
  , "step x = (\\() _ -> x) () x"
  , "step x = (\\x -> (x,())) (snd x)"
  , "step x = (\\a -> (\\b -> (b,a)) (snd x)) (fst x)"
  , "step x = (let captured = snd x in \\a -> (captured,a)) (fst x)"
  , "step x = let y = (\\v -> (v,z)) (); z = x in y"
  , "step (_, (s,i)) = (\\(a,b) -> (b,a)) (if fewerChildren s i then (s,i) else (i,s))"
  , "step (_, (s,i)) = case forest i of [] -> (s,i); x:xs -> (\\y -> (x,y)) (PackFix xs)"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; x:ys -> f ys ((\\v -> extendTree a v) x)"
  , "step x = let fst = snd x in (fst,fst)"
  , "step x = (let y = x in (let y = () in y,y),x)"
  , "step x = let a = b; b = c; c = snd x in (a,b)"
  , "step x = let " ++ concat ["v" ++ show i ++ " = v" ++ show (i+1) ++ "; " | i <- [1..15 :: Int]]
      ++ "v16 = snd x in (v1,v16)"
  , "step x = let a = let c = b in c; b = x in a"
  , "step x = let a = let b = () in b; b = a in (a,b)"
  , "step x = let a = b; b = x; unused = () in (a,b)"
  , "step x = let a = keep x; b = keep () in (a,b); keep y = let v = y in v"
  , "step (_, (s,i)) = let xs = forest i in case xs of [] -> (i,s); x:ys -> let tail = PackFix ys in (x,tail)"
  , "step (_, (s,i)) = let h = case forest i of [] -> s; x:_ -> x in (h,i)"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; x:ys -> f ys (let n = extendTree a x in n)"
  , "step (ab,ba) = (ba,ab)"
  , "keep x = x\nstep (a,(_,b)) = (keep a, keep b)"
  , "step x = pick x (wrap x); pick (x,_) y = (y,x); wrap y = (y,())"
  , "step (s,i) = f (s,i); f (f,y) = (y,f)"
  , "step x = h x; h a = twice (twice a); twice x = (x,x)"
  , "step (_, (s,i)) = twice (s,i); twice (s,i) = (total s i, total s i); total a b = extendTree a b"
  , "f a b c = (a,(c,b)); step (a,b) = f a b ()"
  , "pick () (_,x) = x; step x = pick () x"
  , "step (_, (s,i)) = (s,forest i)"
  , "step (_, (s,i)) = (firstOrLeaf (forest i),tailOrEmpty (forest s))"
  , "step (_, (s,i)) = let xs = tailOrEmpty (forest i) in (firstOrLeaf xs,PackFix (tailOrEmpty xs))"
  , "step (_, (s,i)) = (s,firstOrLeaf (forest (if fewerChildren s i then i else s)))"
  , "step (_, (s,i)) = (firstOrLeaf (forest emptyTree),tailOrEmpty (forest emptyTree))"
  , "step (firstOrLeaf,tailOrEmpty) = (tailOrEmpty,firstOrLeaf)"
  , "step (head,tail) = (tail,head)"
  , "step (_, (s,i)) = let xs = forest i in if nonempty xs then (head xs,PackFix (tail xs)) else (s,i)"
  , "step (_, (s,i)) = let xs = forest s in if null xs then (i,s) else (head xs,PackFix (tail xs))"
  , "step (_, (s,i)) = case forest i of [] -> (s,i); ys -> (head ys,PackFix (tail ys))"
  , "step (_, (s,i)) = let xs = forest i in case xs of _:_ -> (head xs,PackFix (tail xs)); _ -> (i,s)"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; ys -> f (tail ys) (extendTree a (head ys))"
  , "step (null,nonempty) = (nonempty,null)"
  , "step (_, (s,i)) = (nonempty (forest s),null (forest i))"
  , "step (_, (s,i)) = let xs = tailOrEmpty (forest i) in (null xs,nonempty xs)"
  , "step (_, (s,i)) = if null (forest i) then (s,i) else (i,s)"
  , "step (_, (s,i)) = if nonempty (forest s) then (i,s) else (s,i)"
  , "step (_, (s,i)) = (s,nonempty i); nonempty x = x"
  , "step (_, (s,i)) = (PackFix (forest s),PackFix (forest i))"
  , "step (_, (s,i)) = case forest i of [] -> (s,forest s); x:xs -> (x,xs)"
  , "step x = case x of ((_,n),s,i) -> (i,(s,n))"
  , "step x = case ((),x) of ((),y) -> y"
  , "step x = case () of () -> x"
  , "step x = case snd x of _ -> x"
  , "step (_, (s,i)) = case forest i of xs -> (s,PackFix xs)"
  , "step x = (case x of (_,x) -> x, x)"
  , "step x = (case x of (_,x) -> \\y -> (x,y)) (fst x)"
  , "step (_, (s,i)) = case (if fewerChildren s i then (s,i) else (i,s)) of (x,y) -> (y,x)"
  , "step (_, (s,i)) = case forest i of [] -> (s,i); x:xs -> case (x,xs) of (s,ys) -> (s,PackFix ys)"
  , "step (_, (s,i)) = (s,(case f (forest i) (s,s) of (a,_) -> extendTree a) i)\nf xs (a,b) = case xs of [] -> (a,b); x:ys -> f ys (b,x)"
  , "step (_, (s,i)) = case forest i of x:xs -> (x,PackFix xs); [] -> (i,s)"
  , "step (_, (s,i)) = case forest i of s:i -> (s,PackFix i); _ -> (s,i)"
  , "step (_, (s,i)) = case forest i of [] -> (i,s); xs -> (s,PackFix xs)"
  , "step (_, (s,i)) = case forest i of [] -> (i,s); forest:_ -> (forest,s)"
  , "step (_, (s,i)) = case forest i of\n  [] -> (i,s)\n  x:xs -> case xs of\n    [] -> (s,x)\n    y:ys -> (x,extendTree y (PackFix ys))"
  , "step (_, (s,i)) = case forest (extendTree s i) of [] -> (i,s); x:xs -> (x,PackFix xs)"
  , "step (_, (s,i)) = case forest (if fewerChildren i s then s else i) of [] -> (i,s); x:xs -> (x,PackFix xs)"
  , "step (_, (s,i)) = first s (forest i)\nfirst d ys = case ys of [] -> (d,d); x:_ -> (d,x)"
  , "tail xs = case xs of [] -> xs; _:ys -> ys\nstep (_, (s,i)) = (s,tail (forest i))"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of x:xs -> f xs (extendTree a x); [] -> a"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; rest -> f (tailOrEmpty rest) (extendTree a (firstOrLeaf rest))"
  , "step (_, (s,i)) = (s,f s (forest i))\nf a xs = case xs of [] -> a; xs -> f (firstOrLeaf xs) (tailOrEmpty xs)"
  , "step (_, (s,i)) = (s,f s (forest i))\nf a xs = case xs of [] -> a; x:ys -> f x ys"
  , "step (_, (s,i)) = f (forest i) (s,i)\nf xs (a,b) = case xs of [] -> (a,b); x:ys -> f ys (b,x)"
  , "step (_, (s,i)) = (i,snd (f (forest i) s))\nf xs a = case xs of [] -> (a,a); x:ys -> f ys (extendTree a x)"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; x:ys -> f ys (greatest a x)\ngreatest a b = if fewerChildren a b then b else a"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; x:ys -> f ys (g (forest x) a)\ng xs a = case xs of [] -> a; x:ys -> g ys (extendTree a x)"
  , "step x = if True then (True,False) else (False,True)"
  , "step x = if False then ((),x) else ((),x)"
  , "step (_, (s,i)) = (fewerChildren s i,fewerChildren i s)"
  , "step (_, (s,i)) = if fewerChildren s i then (i,s) else (s,i)"
  , "step x = if fewerChildren (fst (snd x)) (snd (snd x)) then x else x"
  , "step (_, (s,i)) = (if fewerChildren s i then s else i, if fewerChildren i s then i else s)"
  , "step (_, (s,i)) = if if fewerChildren s i then True else False then (s,i) else (i,s)"
  , "step (_, (s,i)) = if fewerChildren i s then (s,i) else if fewerChildren s i then (i,s) else (emptyTree,emptyTree)"
  , "step (_, (s,i)) = pick (if fewerChildren s i then (s,i) else (i,s)); pick (a,b) = (b,a)"
  , "step x = snd (fst (if fewerChildren emptyTree (snd (snd x)) then (x,()) else ((fst x,(emptyTree,emptyTree)),())))"
  , "step (_, (s,i)) = choose (fewerChildren s i) (s,i) (i,s); choose b x y = if b then x else y"
  , "step (_, (s,i)) = (extendTree s if fewerChildren s i then i else s, emptyTree)"
  , "step x = if fewerChildren x then x else x; fewerChildren _ = False"
  , "step (_, (s,i)) = (total s i,total i s); total a b = extendTree a b"
  , "step x = " ++ concat (replicate 128 "(x,") ++ "x" ++ replicate 128 ')'
  ] ++ [ "step ((ns,ni),(s,i)) = (" ++ x ++ "," ++ y ++ ")"
       | x <- names, y <- names ]
  where names = ["ns","ni","s","i"]

-- The seed usually blames the clause. Check the more precise positions
-- from the Telomare checker independently, including implicit tuple tails.
invalid :: [(String,String,Pos,Natural,Val)]
invalid =
  [ ("other x = x","does not define step",p 1,15,text "other")
  , ("step (((a,b),_),_) = ((),())","Nat with (a, b)",p 10,16,nat)
  , ("step (_,((s,i),j)) = (s,j)","Fix List with (a, b)",p 12,16,tree)
  , ("step (_,a,b,c) = ((),())","Fix List with (a, b)",p 12,16,tree)
  , ("step ((),_) = ((),())","(Nat, Nat) with Unit",p 7,17,listV [N 3])
  , ("step (((),_),_) = ((),())","Nat with Unit",p 8,17,nat)
  , ("step (_,(_,())) = ((),())","Fix List with Unit",p 12,17,tree)
  , ("step _ = (False + 1,())","Bool with Nat",p 11,37,listV [N 0,N 4])
  , ("step ((n,m),_) = (n / True,m)","Bool with Positive",p 23,37,listV [N 0,N 4])
  , ("step ((n,m),_) = (case True of 1 -> n; _ -> 0,m)","Bool with Nat",p 24,37,listV [N 0,N 4])
  , ("step ((n,m),_) = (f n,f m); f 0 = 2; f _ = True","Bool with Nat",p 29,32,listV [N 0,N 4])
  , ("step ((n,m),_) = (f n [m],m); f a [] = a; f n (x:xs) = if x == 0 then f n xs else True","Nat with Bool",p 56,32,listV [N 0,N 4])
  , ("step ((n,m),_) = (f n [m],m); f a [] = a; f n (x:xs) = if x == 0 then f True xs else n","Nat with Bool",p 71,37,listV [N 0,N 4])
  , ("step (_, (s,i)) = (s,f extendTree (forest i)); f op [] = op; f x (_:_) = x","cannot store",p 48,19,text "extendTree/trimTree")
  , ("step (_, (s,i)) = (s == i,())","Fix List with Nat",p 20,37,listV [N 0,N 1])
  , ("step _ = (length True,())","Bool with List",p 18,35,listV [N 4])
  , ("step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if length xs > True then keep n (tail xs) else xs","Bool with Nat",Pos "" 2 28,37,listV [N 0,N 4])
  , ("step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if xs > 1 then keep n (tail xs) else xs","Nat with NonEmpty",Pos "" 2 16,37,listV [N 0,N 5])
  , ("step _ = (elem True [],())","Bool with Nat",p 16,37,listV [N 0,N 4])
  , ("step _ = (equalBy (+) [] [],())","Nat with Bool",p 19,37,listV [N 4,N 0])
  , ("step _ = (equalBy (==) [False] [],())","Bool with Nat",p 19,37,listV [N 0,N 4])
  , ("step = ((),())","(Unit, Unit) with ((Nat, Nat)",p 9,22,listV [N 3])
  , ("step _ = (foldl (+) 1 [True],())","Bool with Nat",p 17,37,listV [N 0,N 4])
  , ("step ((n,_),_) = n","Nat with (a, b)",p 18,18,nat)
  , ("step (_,(_,i)) = ((i))","Fix List with (a, b)",p 20,18,tree)
  , ("step _ =\n  ()","Unit with (a, b)",Pos "" 2 3,18,listV [N 2])
  , ("step _ = fst","cannot unify (a, b) ->",p 10,19,text "fst")
  , ("step _ = step","cannot unify ((Nat, Nat)",p 10,19,text "step")
  , ("step _ = ((),snd)","cannot store",p 14,19,text "snd")
  , ("step _ = (step,())","cannot store",p 11,19,text "step")
  , ("step x = (extendTree,())","cannot store",p 11,19,text "extendTree")
  , ("step (_, (s,i)) = (extendTree s, i)","cannot store",p 20,19,text "extendTree")
  , ("step (_, (s,i)) = (extendTree s i i,s)","Fix List with a -> b",p 20,22,tree)
  , ("step (extendTree,x) = extendTree x","(Nat, Nat) with a -> b",p 23,22,listV [N 3])
  , ("step ((n,_),_) = (extendTree n n,())","Nat with Fix List",p 30,23,nat)
  , ("step (_, (s,i)) = (extendTree s (),s)","Unit with Fix List",p 33,23,listV [N 2])
  , ("step (_, (s,i)) = (s,firstOrLeaf i)","Fix List with List",p 34,35,tree)
  , ("step (_, (s,i)) = (s,head i)","Fix List with NonEmpty",p 27,35,tree)
  , ("step (_, (s,i)) = (s,tailOrEmpty s)","Fix List with List",p 34,35,tree)
  , ("step (_, (s,i)) = (s,nonempty i)","Fix List with List",p 31,35,tree)
  , ("step (_, (s,i)) = (s,null s)","Fix List with List",p 27,35,tree)
  , ("step (_, (s,i)) = (s,nonempty)","cannot store",p 22,19,text "nonempty")
  , ("step (_, (s,i)) = (s,reverse i)","Fix List with List",p 30,35,tree)
  , ("step (_, (s,i)) = (s,reverse)","cannot store",p 22,19,text "reverse")
  , ("step (_, (s,i)) = (s,map reverse (forest i))","Fix List with List",p 26,35,tree)
  , ("step (_, (s,i)) = (s,PackFix (reverse (map (fewerChildren s) (forest i))))","Fix List with Bool",p 31,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,map s (forest i))","Fix List with a -> b",p 26,22,tree)
  , ("step (_, (s,i)) = (s,map (trimTree s) i)","Fix List with List",p 39,35,tree)
  , ("step (_, (s,i)) = (s,map fst (forest i))","Fix List with (a, b)",p 26,16,tree)
  , ("step (_, (s,i)) = (s,map extendTree (forest i))","cannot store",p 26,19,text "extendTree")
  , ("step (_, (s,i)) = (s,PackFix (map (fewerChildren s) (forest i)))","Fix List with Bool",p 31,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,firstOrLeaf (map (fewerChildren i) (forest i)))","Bool with Fix List",p 35,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,foldl trimTree s (map (fewerChildren s) (forest i)))","Bool with Fix List",p 40,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,map (\\x -> trimTree x) (forest i))","cannot store",p 33,19,text "trimTree")
  , ("step (_, (s,i)) = (s,map (\\() -> i) (forest s))","Fix List with Unit",p 28,17,tree)
  , ("step (_, (s,i)) = (s,map (\\x -> trimTree x ()) (forest emptyTree))","Unit with Fix List",p 44,23,listV [N 2])
  , ("step (_, (s,i)) = (s,null (map (\\x -> trimTree x ()) (forest i)))","Unit with Fix List",p 50,23,listV [N 2])
  , ("step (_, (s,i)) = (s,firstOrLeaf)","cannot store",p 22,19,text "firstOrLeaf")
  , ("step (_, (s,i)) = (s,tailOrEmpty)","cannot store",p 22,19,text "tailOrEmpty")
  , ("step (_, (s,i)) = (s,flip () s i)","Unit with a -> b",p 27,22,listV [N 2])
  , ("step (_, (s,i)) = bad trimTree s\nbad f x = (x,f)","cannot store",Pos "" 2 14,19,text "trimTree")
  , ("step (_, (s,i)) = (s,(\\f -> f ()) (trimTree i))","Unit with Fix List",p 31,23,listV [N 2])
  , ("step (_, (s,i)) = (s,Cons False (forest i))","Fix List with Bool",p 22,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,append s [i])","Fix List with List",p 22,37,listV [N 5,N 1])
  , ("step (_, (s,i)) = (s,append [i] s)","Fix List with List",p 22,35,tree)
  , ("step (_, (s,i)) = (s,append [s] [True])","Bool with Fix List",p 22,37,listV [N 4,N 1])
  , ("step (_, (s,i)) = (s,concat [s,i])","Fix List with List",p 22,37,listV [N 5,N 1])
  , ("step (_, (s,i)) = (s,concatMap (extendTree s) [])","Fix List with List",p 33,37,listV [N 5,N 1])
  , ("step (_, (s,i)) = (s,concatMap forest i)","Fix List with List",p 39,35,tree)
  , ("step (_, (s,i)) = (s,filter (extendTree s) [])","Fix List with Bool",p 30,37,listV [N 4,N 1])
  , ("step (_, (s,i)) = (s,any forest (forest i))","List (Fix List) with Bool",p 26,37,listV [N 4,N 5])
  , ("step (_, (s,i)) = (s,all i [])","Fix List with a -> Bool",p 26,22,tree)
  , ("step (_, (s,i)) = (s,span (fewerChildren s) i)","Fix List with List",p 45,35,tree)
  , ("step (_, (s,i)) = (s,not i)","Fix List with Bool",p 26,31,tree)
  , ("step (_, (s,i)) = (s,s || True)","Bool with Fix List",p 22,31,tree)
  , ("step (_, (s,i)) = (s,False && i)","Fix List with Bool",p 28,32,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,True || s)","Bool with Fix List",p 27,32,listV [N 4,N 1])
  , ("step (_, (s,i)) = (s,[s,False])","Bool with Fix List",p 22,37,listV [N 4,N 1])
  , ("step (_, (s,i)) = (s,[[],[s],[True]])","Bool with Fix List",p 22,37,listV [N 4,N 1])
  , ("step (_, (s,i)) = (s,[(s,False),(i,s)])","Fix List with Bool",p 22,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,g [])\ng xs = (emptyTree:xs,False:xs)","Fix List with Bool",Pos "" 2 27,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,map (\\x -> x:x) [])","infinite type",p 34,43,zeroV)
  , ("step (_, (s,i)) = (s,foldl (\\a _ -> [a]) [] (forest i))","infinite type",p 29,43,zeroV)
  , ("step (_, (s,i)) = (s,Cons (s,False) (map (\\x -> (s,x)) (forest i)))","Fix List with Bool",p 22,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,Cons trimTree (forest i))","cannot store",p 27,19,text "trimTree")
  , ("step (_, (s,i)) = (s,Cons i s)","Fix List with List",p 22,35,tree)
  , ("step (_, (s,i)) = (s,s:i)","Fix List with List",p 23,35,tree)
  , ("step (_, (s,i)) = (s,True:forest s)","Fix List with Bool",p 26,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,foldr Cons s (forest i))","Fix List with List",p 28,35,tree)
  , ("step (_, (s,i)) = (s,foldr Cons (forest s) (map (fewerChildren s) (forest i)))","Bool with Fix List",p 28,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,foldr trimTree s i)","Fix List with List",p 39,35,tree)
  , ("step (_, (s,i)) = (s,foldr bad s (forest i))\nbad x a = fewerChildren x a","Bool with Fix List",p 28,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,foldr trimTree s)","cannot store",p 22,19,text "foldr")
  , ("step (_, (s,i)) = (s,foldl fewerChildren s (forest i))","Bool with Fix List",p 28,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,foldl trimTree () (forest i))","Unit with Fix List",p 37,23,listV [N 2])
  , ("step (_, (s,i)) = (s,foldl trimTree s i)","Fix List with List",p 39,35,tree)
  , ("step (_, (s,i)) = (s,foldl bad s (forest i))\nbad a x = fewerChildren a x","Bool with Fix List",p 28,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,foldl bad s (forest i))\nbad () x = x","Fix List with Unit",Pos "" 2 5,17,tree)
  , ("step (_, (s,i)) = (s,foldl (\\a x -> fewerChildren a x) s (forest i))","Bool with Fix List",p 29,37,listV [N 1,N 4])
  , ("step (_, (s,i)) = (s,foldl (\\a x -> extendTree a x) s i)","Fix List with List",p 55,35,tree)
  , ("step (_, (s,i)) = (s,foldl (\\a x -> (x,())) (s,s) (forest i))","Fix List with Unit",p 29,37,listV [N 1,N 2])
  , ("step (_, (s,i)) = let f = trimTree s in (f, i)","cannot store",p 42,19,text "trimTree")
  , ("step (_, (s,i)) = let f = trimTree s in (s, f ())","Unit with Fix List",p 47,23,listV [N 2])
  , ("step (_, (s,i)) = let f = trimTree () in (s,i)","Unit with Fix List",p 36,23,listV [N 2])
  , ("step (_, (s,i)) = let f = if True then extendTree else fewerChildren in (s,i)","Fix List with Bool",p 27,32,listV [N 1,N 4])
  , ("step x = (fst (),x)","Unit with (a, b)",p 15,16,listV [N 2])
  , ("step x = (\\() -> x) x","with Unit",p 12,17,listV [N 3])
  , ("step x = (\\(a,b) -> x) ()","Unit with (a, b)",p 14,16,listV [N 2])
  , ("step x = (\\a -> forest a) x","with Fix List",p 24,23,listV [N 3])
  , ("step x = (\\a b -> a) x","cannot unify a ->",p 11,19,text "\\")
  , ("step x = let unused = forest x in x","with Fix List",p 30,23,listV [N 3])
  , ("step x = let y = () in fst y","Unit with (a, b)",p 28,16,listV [N 2])
  , ("step x = let y = () in y","Unit with (a, b)",p 24,18,listV [N 2])
  , ("step x = let z = y; y = () in (x,forest z)","Unit with Fix List",p 41,23,listV [N 2])
  , ("step x = (fst ((), extendTree),x)","cannot store",p 20,19,text "extendTree")
  , ("step (_, (s,i)) = extendTree i s","Fix List with (a, b)",p 19,18,tree)
  , ("step a b = (a,b)","cannot unify",p 1,26,listV [N 2])
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; x:ys -> f ys ()","Fix List with Unit",Pos "" 2 38,37,listV [N 1,N 2])
  , ("step (_, (s,i)) = case i of [] -> (i,s); x:xs -> (x,s)","Fix List with List",p 24,35,tree)
  , ("step x = case x of (_,(_,())) -> x","Fix List with Unit",p 26,17,tree)
  , ("step x = case () of (a,b) -> x","Unit with (a, b)",p 23,16,listV [N 2])
  , ("step x = case fst of _ -> x","cannot store",p 15,19,text "fst")
  , ("step x = (case x of y -> y) x","with a -> b",p 26,22,listV [N 3])
  , ("step x = case x of [] -> x","with List",p 15,35,listV [N 3])
  , ("step (_, (s,i)) = case forest i of [] -> (s,s); x:xs -> (x,xs)","List (Fix List) with Fix List",p 19,32,listV [N 1,N 5])
  , ("step (_, (s,i)) = case forest i of [] -> (s,s); ():_ -> (s,s)","Fix List with Unit",p 49,17,tree)
  , ("step x = (x,PackFix x)","with f (Fix f)",p 21,35,listV [N 3])
  , ("step x = (forest (),x)","Unit with Fix List",p 18,23,listV [N 2])
  , ("step x = if () then x else x","Bool with Unit",p 13,31,listV [N 2])
  , ("step x = if emptyTree then x else x","Bool with Fix List",p 13,31,tree)
  , ("step x = if fewerChildren then x else x","Bool with Fix List ->",p 13,19,text "fewerChildren")
  , ("step x = if True then x else (fst x,(emptyTree,False))","Fix List with Bool",p 10,32,listV [N 1,N 4])
  , ("step x = if True then x else (fst x,())","(Fix List, Fix List) with Unit",p 10,32,listV [N 3,N 2])
  , ("step x = if True then x else fewerChildren () ()","Unit with Fix List",p 44,23,listV [N 2])
  , ("step x = (fewerChildren emptyTree True,x)","Bool with Fix List",p 35,23,listV [N 4])
  , ("f x y = x; step x = (f x,())","cannot store",p 22,19,text "f")
  , ("step x = (f (),x); f (x,y) = y","Unit with (a, b)",p 24,16,listV [N 2])
  , ("step x = (f (),x); f y = extendTree y y","Unit with Fix List",p 37,23,listV [N 2])
  , ("f x = x; step x = (f x x,x)","with a -> b",p 20,22,listV [N 3])
  , ("step (s,i) = (f s i,()); f a b = extendTree a b","(Nat, Nat) with Fix List",p 45,23,listV [N 3])
  ]
  where
    p = Pos "" 1
    nat = listV [N 0]
    tree = listV [N 1]

unsupported :: [(String,Pos,Natural,Val)]
unsupported = proofFailures ++
  [ ("step x = step x",p 10,24,zeroV)
  , ("step ((n,m),_) = (f n [m],m); f a [] = a; f n (x:xs) = if x == 0 then f n xs else f n (x:xs)",p 83,24,zeroV)
  , ("step ((n,m),_) = (n / m,n % 3)",p 21,44,zeroV)
  , ("step ((n,m),_) = (n,m % 0)",p 23,44,zeroV)
  , ("step ((n,m),_) = (m,flip (%) 0 n)",p 21,44,zeroV)
  , ("step ((n,m),_) = (foldl (/) n [m],m)",p 25,44,zeroV)
  , ("step ((n,m),_) = if m == 0 then (n / m,0) else (n,m)",p 36,44,zeroV)
  , ("step ((n,m),_) = (n / (m * 1),m)",p 21,44,zeroV)
  , ("step (_,(_,i)) = ((),f (forest i))\nf xs = if nonempty xs then f (tail (tail xs)) else xs",Pos "" 2 31,42,zeroV)
  , ("step ((n,m),_) = (f n,f m); f 0 = 2; f 1 = 3",p 40,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in (s,case length xs of 1 -> i; _ -> head xs)",p 74,42,zeroV)
  , ("step _ = (bad,()); bad = bad",p 26,24,zeroV)
  , ("step _ = (bad,()); bad = other; other = bad",p 41,24,zeroV)
  , ("step (_, (s,i)) = (s,head (forest i))",p 22,42,zeroV)
  , ("step (_, (s,i)) = (s,head (tail (s:forest i)))",p 22,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in (s,if length xs >= 1 then head (tail xs) else s)",p 66,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in (s,if length xs /= 1 then head (tail xs) else s)",p 72,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in (s,if length xs <= 2 then head (tail xs) else s)",p 72,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in (s,if length xs == 0 then head (tail xs) else s)",p 72,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in (s,if length xs == 1 then head xs else s)\nlength _ = 1",p 66,42,zeroV)
  , ("step (_, (s,i)) = (s,head [])",p 22,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in if any (fewerChildren i) xs then (s,i) else (s,head xs)",p 102,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in if all (fewerChildren i) xs then (s,head xs) else (s,i)",p 91,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in if null (filter (fewerChildren i) xs) then (s,case xs of [] -> s) else (s,i)",p 101,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in if null (takeWhile (fewerChildren i) xs) then (s,case xs of [] -> s) else (s,i)",p 104,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in if nonempty (dropWhile (fewerChildren i) xs) then (s,head (tail xs)) else (s,i)",p 108,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in if nonempty xs || nonempty ys then (s,head xs) else (s,i)",p 93,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in if null xs && null ys then (s,i) else (s,head ys)",p 96,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in (null xs && fewerChildren (head xs) i,null ys)",p 82,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in (nonempty xs || fewerChildren (head xs) i,null ys)",p 86,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in if nonempty xs && nonempty (tail xs) then (s,head (tail (tail xs))) else (s,i)",p 100,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in if nonempty (tailOrEmpty xs) then (s,head (tail ys)) else (s,i)",p 98,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest s; ys = forest i in if nonempty (tailOrEmpty xs) then (s,head xs) else (s,i)\ntailOrEmpty _ = [emptyTree]",p 92,42,zeroV)
  , ("step (_, (s,i)) = (s,head (tail (append [s] (forest i))))",p 22,42,zeroV)
  , ("step (_, (s,i)) = (s,head (append (forest i) []))",p 22,42,zeroV)
  , ("step (_, (s,i)) = (s,head (filter (fewerChildren s) [i]))",p 22,42,zeroV)
  , ("step (_, (s,i)) = (s,case takeWhile (fewerChildren s) (forest i) of [] -> s)",p 22,36,zeroV)
  , ("step (_, (s,i)) = (s,filter (\\x -> nonempty (head x)) [])",p 46,42,zeroV)
  , ("step (_, (s,i)) = (s,case append [s] (forest i) of [x] -> x)",p 52,36,zeroV)
  , ("step (_, (s,i)) = (s,case concatMap (\\x -> if fewerChildren s x then [x] else []) (forest i) of [] -> s)",p 22,36,zeroV)
  , ("step (_, (s,i)) = (s,case foldl (\\_ x -> [x]) [] (forest i) of [] -> s)",p 22,36,zeroV)
  , ("step (_, (s,i)) = (s,head (tail [s]))",p 22,42,zeroV)
  , ("step (_, (s,i)) = let xs = s:forest i in (s,map (\\_ -> case xs of [x] -> x) (forest i))",p 67,36,zeroV)
  , ("step (_, (s,i)) = let xs = [s,i] in (s,map (\\_ -> case xs of [x] -> x) (forest i))",p 62,36,zeroV)
  , ("step (_, (s,i)) = (s,case [s] of [x,y] -> x)",p 34,36,zeroV)
  , ("step (_, (s,i)) = (s,head (tail (reverse (s:forest i))))",p 22,42,zeroV)
  , ("step (_, (s,i)) = (s,head (tail (tail (reverse (s:i:forest i)))))",p 22,42,zeroV)
  , ("step (_, (s,i)) = (s,head (head (map forest (s:i:forest i))))",p 22,42,zeroV)
  , ("step (_, (s,i)) = let xs = reverse (s:forest i) in (s,map (\\_ -> head (tail xs)) (forest s))",p 66,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null (reverse xs) then (s,head xs) else (s,i)",p 69,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if nonempty (reverse xs) then (s,head xs) else (s,i)\nreverse _ = [emptyTree]",p 73,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,head (reverse (tail xs))) else (s,i)",p 63,42,zeroV)
  , ("step (_, (s,i)) = (s,map (\\x -> (head (forest x))) (forest i))",p 34,42,zeroV)
  , ("step (_, (s,i)) = (s,map head (map forest (forest i)))",p 26,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if nonempty (map s xs) then (s,head xs) else (s,i)\nmap x ys = forest x",p 71,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null (map forest xs) then (s,head xs) else (s,i)",p 72,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if nonempty (map forest xs) then (s,head (tail xs)) else (s,i)",p 76,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (s,tail xs) else (s,xs)",p 59,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if nonempty xs then let xs = forest s in (head xs,i) else (s,i)",p 82,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i; ys = forest s in if nonempty xs then (head ys,s) else (s,i)",p 76,42,zeroV)
  , ("step (_, (s,i)) = case forest i of [] -> (s,i); _:ys -> (s,head ys)",p 60,42,zeroV)
  , ("step (_, (s,i)) = case forest i of _:_ -> (s,i); ys -> (s,head ys)",p 59,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,head xs) else (s,i); nonempty x = True",p 63,42,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if nonempty xs then f (tail xs) a else head xs",Pos "" 2 49,42,zeroV)
  , ("step x = (h x,x); h x = h x",p 25,24,zeroV)
  , ("step x = h x; h y = g y; g y = h y",p 32,24,zeroV)
  , ("step x = x; step y = y",p 13,25,pairV (N 1) (pairV (N 1) (text "step")))
  , ("step ((n,m),_) = (f n [m],m); f 0 [] = 0; f n _ = n",p 43,25,pairV (N 1) (pairV (N 31) (text "f")))
  , ("step x = let y = x; y = () in y",p 21,25,pairV (N 1) (pairV (N 14) (text "y")))
  , ("step x = let y = fst in y x",p 18,28,text "fst")
  , ("step (_, (s,i)) = let f = if True then trimTree s else extendTree in (s,i)",p 27,28,text "trimTree")
  , ("step x = (\\f -> f x) fst",p 22,28,text "fst")
  , ("step x = (\\a -> fst) x",p 17,28,text "fst")
  , ("step x = (\\(a:_) -> x) (forest (snd (snd x)))",p 13,36,zeroV)
  , ("step x = let x = x in x",p 10,41,zeroV)
  , ("step x = let a = b; b = a in x",p 10,41,zeroV)
  , ("step x = let a = let c = b in c; b = a in x",p 10,41,zeroV)
  , ("step x = (x,()); foo y = y",p 18,27,text "foo")
  , ("step x = (x,()); foo y = y y",p 18,27,text "foo")
  , ("step (_, (s,i)) = let xs = forest i in (s,foldl (\\_ _ -> head xs) s (forest s))",p 58,42,zeroV)
  , ("step (_, (s,i)) = (s,foldl bad s (forest i))\nbad a x = foldl bad a (forest x)",Pos "" 2 17,24,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if nonempty xs then (s,foldl (pick xs) s (forest s)) else (s,i)\npick [] _ x = x",Pos "" 2 6,36,zeroV)
  , ("step (_, (s,i)) = (s,foldr bad (forest i) (forest s))\nbad x (y:ys) = ys",Pos "" 2 8,36,zeroV)
  , ("step (_, (s,i)) = (s,foldl bad (forest i) (forest s))\nbad (x:xs) y = xs",Pos "" 2 6,36,zeroV)
  , ("step (_, (s,i)) = (s,foldl bad s (forest i))\nbad x = x",p 28,28,text "bad")
  , ("step (_, (s,i)) = let xs = forest i in use extendTree xs\nuse f (x:_) = (x,f x x)",Pos "" 2 8,36,zeroV)
  , ("step (_, (s,i)) = (s,bad trimTree i)\nbad () x = x",p 26,28,text "trimTree")
  , ("step (_, (s,i)) = (s,apply (\\x -> x) i)\napply f x = f x",p 29,28,text "\\")
  , ("step x = use fst x; use f a = f a",p 14,28,text "fst")
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (case xs of x:_ -> (s,x)) else (s,i)",p 57,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if nonempty xs then (case xs of [] -> (s,i)) else (i,s)",p 61,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else let xs = forest s in case xs of x:_ -> (s,x)",p 88,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else case xs of _:ys -> case ys of x:_ -> (s,x)",p 86,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else case xs of _:x:_ -> (s,x)",p 80,36,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) (forest s))\nf xs a = if null xs then a else case a of _:ys -> f ys a",Pos "" 2 33,36,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if null xs then a else case xs of x:ys -> f xs x",Pos "" 2 52,24,zeroV)
  -- A later guard on the use of f cannot justify its eager binding.
  , ("step (_, (s,i)) =\n  let xs = forest i\n      f = case xs of x:_ -> extendTree x\n  in if null xs then (s,i) else (s,f s)\n",Pos "" 3 11,36,zeroV)
  , ("step (_, (s,i)) = (s,pick (forest i))\npick (x:_) = x",Pos "" 2 7,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (\\(x:_) -> (s,x)) xs else (i,s)",p 59,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if nonempty xs then (\\[] -> (s,s)) xs else (i,s)",p 62,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else pick xs (forest s)\npick _ (x:_) = (x,x)",Pos "" 2 9,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else (\\(_:ys) -> (s,head ys)) xs",p 82,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else pick xs\npick (_:x:_) = (x,x)",Pos "" 2 9,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else (\\(xs,_) -> (s,head xs)) (forest s,xs)",p 82,42,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else (s,walk xs xs)\nwalk ys (a:_) = case ys of [] -> a; _:zs -> walk zs zs",Pos "" 2 10,36,zeroV)
  , ("step (_, (s,i)) = let xs = forest i in if null xs then (s,i) else (s,walk xs xs)\nwalk ys zs = case ys of [] -> head zs; _:rest -> walk rest rest",Pos "" 2 31,42,zeroV)
  , (unchanged,Pos "" 2 38,24,zeroV)
  , ("step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if length xs >= n then keep n (tailOrEmpty xs) else xs",Pos "" 2 36,24,zeroV)
  , ("step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if n < length xs then keep n xs else xs",Pos "" 2 35,24,zeroV)
  , ("step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if length xs > length (tail xs) then keep n (tail xs) else xs",Pos "" 2 36,42,zeroV)
  , ("step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if n < length xs then keep n (tail (tail xs)) else xs",Pos "" 2 43,42,zeroV)
  , ("step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if n < length xs then keep n (tail xs) else xs\nlength _ = 1",Pos "" 2 43,42,zeroV)
  , ("step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if n < length xs then keep n (tail xs) else [head xs]",Pos "" 2 58,42,zeroV)
  , ("step ((n,_),(_,i)) = ((),keep n (forest i))\nkeep n xs = if n < length xs then keep n (tail xs) else case xs of [] -> []",Pos "" 2 57,36,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs >= 1 then f xs a else a",Pos "" 2 33,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs < 2 then f (tailOrEmpty xs) a else a",Pos "" 2 32,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs /= 1 then f (tailOrEmpty xs) a else a",Pos "" 2 33,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs >= 0 then f (tailOrEmpty xs) a else a",Pos "" 2 33,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs >= 1 then f (tailOrEmpty xs) a else a\nlength _ = 1",Pos "" 2 33,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs >= 2 then f (tail xs) a else (case xs of [] -> a)",Pos "" 2 53,36,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs == 2 then f (tail xs) a else head xs",Pos "" 2 52,42,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if length xs >= 1 then f (tail xs) (head (tail xs)) else a",Pos "" 2 46,42,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if nonempty xs then a else f (tailOrEmpty xs) a",Pos "" 2 37,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if null xs then f (tailOrEmpty xs) a else a",Pos "" 2 26,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) (forest s))\nf xs a = if nonempty xs then f (tailOrEmpty a) a else a",Pos "" 2 30,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if nonempty xs then f xs a else a",Pos "" 2 30,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if nonempty xs then f (tailOrEmpty xs) a else a\nnonempty x = True",Pos "" 2 30,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = f (tailOrEmpty xs) a",Pos "" 2 10,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) (forest s))\nf xs a = case xs of [] -> a; _ -> f (tailOrEmpty a) a",Pos "" 2 35,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; _ -> f (tailOrEmpty xs) a\ntailOrEmpty x = x",Pos "" 2 35,24,zeroV)
  , ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of _ -> f (tailOrEmpty xs) a; [] -> a",Pos "" 2 10,36,zeroV)
  , ("step (_, (s,i)) = case forest i of x:xs -> (x,x)",p 19,36,zeroV)
  , ("step (_, (s,i)) = case forest i of [] -> (s,i)",p 19,36,zeroV)
  , ("step x = case (forest (snd (snd x)),x) of ([],a) -> a",p 44,36,zeroV)
  , ("step (_, (s,i)) = case forest i of [] -> (s,i); [] -> (s,s)",p 19,36,zeroV)
  , ("step x = if True then fst else snd",p 23,28,text "fst")
  ]
  where p = Pos "" 1

-- The location belongs to the failing operation after specialization.
-- Back edges must all decrease the same register, and a call site
-- cannot lend its initial shape to later iterations.
proofFailures :: [(String,Pos,Natural,Val)]
proofFailures =
  [ bad 42 "step (_,(_,i)) = let ignored = " "head (forest i) in (i,i)"
  , bad 42 "step (_,(_,i)) = (i,if True then i else " "head (forest i))"
  , bad 44 "step ((n,m),_) = (n,let unused = n " "/ m in n)"
  , bad 42 "step (_, (s,i)) = (s,case forest i of [] -> s; x:_ -> " "head (forest x))"
  , bad 42 "step (_, (s,i)) = if nonempty (pick (forest s)) then (s," "head (pick (forest i))) else (s,i); pick xs = let ys = filter (fewerChildren emptyTree) xs in ys"
  , bad 42 (worker ++ "if length xs >= n then keep n (") "tail xs) else xs"
  , bad 42 (worker ++ "if length xs >= n+1 then keep n (") "tail (tail xs)) else xs"
  , bad 42 (worker ++ "if length xs >= n then (if n > 0 then xs else ") "tail xs) else xs"
  , bad 42 (worker ++ "if length (") "tail xs) >= n + 1 then keep n (tail xs) else xs"
  , bad 24 (worker ++ "if n < length xs then ") "keep (n+1) xs else xs"
  , bad 24 (worker ++ "if nonempty xs then ") "keep n (head xs:tail xs) else xs"
  , bad 24 ("step (_, (s,i)) = ((),f (forest s) (forest i)); f xs ys = " ++
            "if nonempty xs then f (tail xs) ys else if nonempty ys then ") "f xs (tail ys) else xs"
  , bad 42 "step (_,(_,i)) = ((),f [i]); f xs = if nonempty xs then f (tail xs) else [" "head xs]"
  , bad 42 "step (_, (s,i)) = if nonempty (forest s) then (s,map (\\x -> " "head (forest x)) (forest i)) else (s,[])"
  ]
  where
    worker = "step ((n,_),(_,i)) = ((),keep n (forest i)); keep n xs = "
    bad code prefix body = (prefix ++ body,Pos "" 1 (length prefix + 1),code,zeroV)

unchanged :: String
unchanged = "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; x:ys -> f xs (extendTree a x)"

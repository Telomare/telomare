-- Requirements planning for one arena step. Native preparation only
-- needs the staging tree. When a final pair does not determine it,
-- use the same descriptor pass as the portable accounting expression.
module Backend.Arena.Planner (staging, accounting) where

import qualified Backend.Arena.ArithmeticRule as Rule
import qualified Backend.Arena.Planner.SurveyDemand as SD
import Backend.Arena.Planner.CutPlacement (shareCuts)
import Backend.Arena.Planner.StatePlacement (trimState)
import qualified Data.Set as S
import Backend.Arena.Planner.BranchPlacement (localize,pruneFields)
import qualified Backend.Arena.Planner.JoinPlan as J
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Roots as R
import Control.Monad (foldM)
import Backend.Arena.Planner.PlanBuild
import Backend.Arena.Planner.Surveys
import Backend.Arena.Machine (Stage(..))
import Core.Library
import Core.Term (Term(Id))
import qualified Data.IntMap.Strict as M

-- len counts the whole right spine. pref counts its ordinary pairs.
-- fuel bounds logical node count for future subtree scans. A constructed
-- pair also retains its exact child descriptions at generation time.
data D = D { val :: E, len :: E, pref :: E, cells :: E, fuel :: E,
             children :: (Maybe D,Maybe D), cachedTail :: Maybe E, path :: Maybe Path,
             headRemainder :: Maybe E }

zero :: D
zero = D Z Z Z Z Z (Nothing,Nothing) Nothing Nothing Nothing

root,numberCells :: D -> E
root x = IfZ (pref x) (cells x) oneE
numberCells x | Just trail <- path x = pathWidth trail
numberCells x = IfZ (pref x) (cells x) Z

number :: E -> G D
number v = do
  n <- share v
  k <- share (Ap limbs n)
  pure (D n n Z k n (Nothing,Nothing) Nothing Nothing Nothing)

surveyed :: E -> E -> G D
surveyed v n = do
  x <- share v
  l <- share (times oneE x)
  info <- share (IfZ (minus n l) (Z :& Ap limbs x) (Ap survey (n :& l :& x)))
  pure (D x l (Fs info) (Sn info) n (Nothing,Nothing) Nothing Nothing Nothing)

pair :: D -> D -> G D
pair a b = do
  x <- share (val a :& val b)
  l <- share (sucE (len b))
  p <- share (IfZ (val a) (IfZ (pref b) Z (sucE (pref b))) (sucE (pref b)))
  size <- share (IfZ p (Ap limbs x) (sucE (plus (cells a) (cells b))))
  bound <- share (sucE (plus (fuel a) (fuel b)))
  pure (D x l p size bound (Just a,Just b) Nothing Nothing Nothing)

-- A suffix past the last nonzero head needs no tree traversal.
remaining :: D -> E -> E
remaining x k = IfZ k (fuel x) (IfZ (minus (pref x) k) (minus (len x) k)
  (Ap suffixNodes (fuel x :& len x :& k :& val x)))

-- Removing a root link from a compressed number can change its
-- limb count. Only an ordinary parent costs one plus its children.
splitSeed :: E -> E -> G D
splitSeed v n = do
  x <- share v
  l <- share (times oneE x)
  let total = Sn n
      missing = minus n l
      a = Fs x
      b = Sn x
  (first,second) <- do
      al <- share (times oneE a)
      let bl = Sn l
          numbers = al :& (Z :& Ap limbs a) :& (Z :& Ap limbs b)
      info <- share (IfZ (minus missing al) numbers (Ap both (total :& al :& bl :& x)))
      let child y width k d = D y width (Fs d) (Sn d) k (Nothing,Nothing) Nothing Nothing Nothing
      pure (child a al (Fs info) (Fs (Sn info)),
            child b bl (minus total (Fs info)) (Sn (Sn info)))
  p <- share (IfZ missing Z (sucE (pref second)))
  size <- share (IfZ missing (Ap limbs x) (sucE (plus (cells first) (cells second))))
  pure (D x l p size n (Just first,Just second) Nothing Nothing Nothing)

-- For a boundary subtraction with a known subtrahend source, retain
-- just the tail's (cells,nodes) on a one-link cut. Z marks a miss,
-- distinct from a valid entry (0,0) for the empty tail.
guardedSeed :: E -> E -> E -> G D
guardedSeed amount v n = do
  x <- share v
  l <- share (times oneE x)
  let pack d entry = pref d :& cells d :& entry
      full = do
        d <- splitSeed x n
        case snd (children d) of
          Just t -> pure (pack d (cells t :& fuel t))
          Nothing -> error "split lost children"
      simple = do
        d <- surveyed x n
        pure (pack d Z)
  info <- ifz (ap2 eqT amount oneE) simple full >>= share
  pure (D x l (Fs info) (Fs (Sn info)) n (Nothing,Nothing) (Just (Sn (Sn info))) Nothing Nothing)

cachedDrop :: D -> E -> E -> E -> G D
cachedDrop x entry k suffix = do
  let pack d = cells d :& fuel d
      miss = do
        n <- share (remaining x k)
        pack <$> surveyed suffix n
  info <- ifz k (pure (pack x))
    (ifz (IfZ (ap2 eqT k oneE) Z entry) miss (pure entry)) >>= share
  pure (D suffix (minus (len x) k) (minus (pref x) k) (Fs info) (Sn info) (Nothing,Nothing) Nothing Nothing Nothing)

data Need = Chain Int | Always | WhenOne Int deriving Eq

-- Track boundary projections before the allocator reuses slots.
data Origin = TailOf Int Int | Seed Int | Joined Origin Origin | Other
demanded :: G.Graph -> M.IntMap Need
demanded (G.Block ops _) = snd (foldl' visit (M.singleton 0 boundary,M.empty) ops)
  where
    boundary = Joined Other (Joined (Seed 0) (Seed 1))
    child f (Joined a b) = f a b
    child _ _ = Other
    mark (Seed i) = M.insertWith merge i Always
    mark _ = id
    merge (Chain a) (Chain b) = Chain (max a b)
    merge c@(Chain _) _ = c
    merge _ c@(Chain _) = c
    merge u v = if u == v then u else Always
    visit (env,seen) (dst,G.Simple op) =
      let at i = env M.! i
          use y add = (M.insert dst y env,add seen)
      in case op of
        G.Const -> use Other id
        G.Cons i j -> use (Joined (at i) (at j)) id
        G.LeftOf i -> use (child const (at i)) (mark (at i))
        G.RightOf i -> case at i of
          Seed j -> use (TailOf j 1) (mark (at i))
          TailOf j d -> use (TailOf j (d+1)) (M.insertWith merge j (Chain (d+1)))
          src -> use (child (flip const) src) (mark src)
        G.Apply p i ->
          let cut = case (p,at i) of
                (PMonus,Joined (Seed a) (Seed b)) ->
                  M.insertWith merge a (WhenOne b)
                _ -> id
          in use Other (mark (at i) . cut)
    visit (env,seen) (dst,G.Choose _ (G.Block a _) (G.Block b _)) =
      let arm body = snd (foldl' visit (env,M.empty) body)
      in (M.insert dst Other env,M.unionsWith merge [seen,arm a,arm b])
    visit (env,seen) (dst,G.Loop f _ arg (G.Block body _)) =
      let request = case env M.! f of
            Seed j -> M.insertWith merge j (Chain 1) seen
            _ -> seen
          (_,needs) = foldl' visit (M.insert arg Other env,request) body
      in (M.insert dst Other env,needs)

counted :: E -> E -> G D
counted x n = share n >>= surveyed x

-- Logical tail path, independent of physical slot reuse. A nonzero
-- nested flag means some head is itself an ordinary tree. Width is
-- zero for ordinary pairs and the limb count for compressed numerals.
data Path = Path { pathBase :: D, pathDepth :: Int, hasNested :: E,
                   pathWidth :: E, flatCells :: E, headCells :: E, headCapacity :: Int }

pathSeed :: Int -> E -> E -> G D
pathSeed depth v n = do
  x <- share v
  l <- share (times oneE x)
  let limit = min 8 depth
      numberInfo = Z :& (Ap limbs x :& Z)
  info <- share (IfZ (minus n l) numberInfo (Ap (quickSurvey limit) (n :& l :& x)))
  let p = Fs info
      size = Fs (Sn info)
      nested = Fs (Sn (Sn info))
      totals = Sn (Sn (Sn info))
      base = D x l p size n (Nothing,Nothing) Nothing Nothing Nothing
  pure base {path = Just (Path base 0 nested (numberCells base) size totals limit)}

-- Each projection still incurs its own allocation charge. The original
-- seed and total distance suffice to reconstruct any requested suffix.
nextTail :: D -> Path -> G D
nextTail x trail = do
  let base = pathBase trail
      depth = pathDepth trail
      nested = hasNested trail
  v <- share (Sn (val x))
  l <- share (Sn (len x))
  p <- share (Sn (pref x))
  width <- share (IfZ p (Ap limbs v) Z)
  let distance = natE (fromIntegral (depth+1))
      count = remaining base distance
      scan n = Sn (Ap survey (n :& l :& v))
      result size n fast = D v l p size n (Nothing,Nothing) Nothing (Just next) Nothing
        where next = Path base (depth+1) nested width fast (Sn (headCells trail)) (headCapacity trail)
  if depth < headCapacity trail then do
    let subtractHead = minus (Sn (cells x)) (Fs (headCells trail))
    size <- share (IfZ p width subtractHead)
    pure (result size count size)
  else do
    -- Keep the cheap recurrence independent of the general survey.
    -- optE can drop any survey whose suffix never needs storage.
    let subHead = minus (Sn (flatCells trail)) (Ap limbs (Fs (val x)))
    fast <- share (IfZ nested (IfZ p Z subHead) Z)
    n <- share count
    size <- share (IfZ p width (IfZ nested fast (scan n)))
    pure (result size n fast)

left,right :: D -> G D
left x | Just a <- fst (children x) = pure a
left x = counted (Fs (val x)) (minus (Sn (fuel x)) (remaining x oneE))
right x | Just b <- snd (children x) = pure b
right x | Just trail <- path x = nextTail x trail
right x = counted (Sn (val x)) (remaining x oneE)

data Charge = Charge E E E -- allocation, bank width, extra work
plain :: Charge
plain = Charge Z Z Z

primitive :: Prim -> D -> G (D,Charge)
primitive op x = do
  a <- left x
  b <- right x
  v <- share (Ap (primTerm op) (val x))
  let dropBy k suffix | Just entry <- cachedTail a = cachedDrop a entry k suffix
      dropBy k suffix | Just t <- snd (children a) =
                          cachedDrop a (cells t :& fuel t) k suffix
      dropBy k suffix = counted suffix (remaining a k)
  (y,result) <- case op of
    PAdd -> do
      p <- share (IfZ (pref a) Z (plus (pref a) (len b)))
      size <- share (IfZ p (Ap limbs v) (plus (cells a) (len b)))
      n <- share (plus (len a) (len b))
      bound <- share (plus (fuel a) (len b))
      pure (D v n p size bound (Nothing,Nothing) Nothing Nothing Nothing,Rule.Result (IfZ p size oneE) p size Z Z)
    PMonus -> do
      r <- dropBy (len b) v
      pure (r,Rule.Result (root r) (pref r) (numberCells r) Z Z)
    PDivmod -> do
      q <- number (Fs v)
      k <- share (times (val q) (len b))
      r <- dropBy k (Sn v)
      z <- pair q r
      pure (z {val=v},Rule.Result (root z) (pref z) (cells z) (cells q) (numberCells r))
    _ -> do
      z <- number v
      pure (z,Rule.Result (root z) Z (cells z) Z Z)
  let ops = Rule.Ops Z oneE sucE plus times high IfZ constant share
      operand t = Rule.Operand (pref t) (len t) (Ap limbs (len t))
  (alloc,w,extra) <- Rule.rule ops op (root x) (operand a) (operand b) result
  pure (y,Charge alloc w extra)

operation :: M.IntMap D -> G.Op -> G (D,Charge)
operation env op = case op of
  G.Const -> pure (zero,plain)
  G.LeftOf i -> do y <- left (at i)
                   pure (y,plain)
  G.RightOf i -> do
    let x = at i
    y <- right x
    let allocated = case path y of
          Just _ -> numberCells y
          Nothing -> cells y
    pure (y,Charge (IfZ (pref x) allocated Z) (numberCells x) (numberCells x))
  G.Cons i j -> do
    y <- pair (at i) (at j)
    pure (y,Charge (root y) (numberCells y) (numberCells y))
  G.Apply p i -> primitive p (at i)
  where at = (env M.!)

-- Rebuild the size of an ordinary fuel suffix from its original
-- annotated description. This expression stays inside the refresh arm.
suffixStorage :: D -> E -> E
suffixStorage seed v =
  let l = times oneE v
      n = remaining seed (minus (len seed) l)
  in Sn (Ap survey (n :& l :& v))


-- The requirements model uses cumulative allocation. It needs no
-- collector windows, survivor simulation or runtime profile parameters.
accounting :: G.Graph -> Term
accounting = withWidth . fst . plan

staging :: G.Graph -> Stage ()
-- Reuse preserves instruction order. A final pair defining the result
-- retains both child descriptions regardless of earlier joins or surveys.
staging graph@(G.Block ops out) = case reverse ops of
  (dst,G.Simple (G.Cons _ _)):_ | dst == out -> Child
  _ -> snd (plan graph)

plan :: G.Graph -> (Term,Stage ())
plan graph = build $ \probe select boundary -> do
    ns <- number (Fs (Fs boundary))
    ni <- number (Sn (Fs boundary))
    let flatInputs = J.flatSeeds scheduled
        wanted = demanded graph
        seed j | Just need <- M.lookup j wanted =
                   case need of
                     Chain depth -> pathSeed depth
                     Always -> splitSeed
                     WhenOne b -> guardedSeed ((if b == 0 then Fs else Sn) (Sn boundary))
               | S.member j flatInputs = \v n -> do
                   x <- share v
                   l <- share (times oneE x)
                   info <- share (IfZ (minus n l) (Z :& Ap limbs x :& Z)
                                     (Ap frontSurvey (n :& l :& x)))
                   pure (D x l (Fs info) (Fs (Sn info)) n (Nothing,Nothing)
                           Nothing Nothing (Just (Sn (Sn info))))
               | otherwise = surveyed
    s <- seed 0 (Fs (Sn boundary)) (val ns)
    i <- seed 1 (Sn (Sn boundary)) (val ni)
    sizes <- pair ns ni
    values <- pair s i
    input <- pair sizes values
    pinned <- share (plus (cells s) (cells ns))
    let same (V x) (V y) = x == y
        same _ _ = False
        -- Include reads on the final overwrite of this binding.
        projections (G.LeftOf i) = Just (i,[J.L])
        projections (G.RightOf i) = Just (i,[J.R])
        projections (G.Apply _ i) = Just (i,[J.L,J.R])
        projections _ = Nothing
        -- A tail is numeric exactly when the parent's ordinary
        -- prefix has at most one link. In that case neither the
        -- head's size nor its structure needs to be inspected.
        jointTail x = do
          v <- share (Sn (val x))
          l <- share (Sn (len x))
          p <- share (Sn (pref x))
          let ordinary = do
                let h = Fs (val x)
                    total = Sn (fuel x)
                    -- A positive tail prefix proves an ordinary parent,
                    -- whose storage is one plus both child sizes.
                    difference info = minus total (Fs info) :& minus (Sn (cells x)) (Sn info)
                    scan = oneSide
                a <- share (times oneE h)
                let fromHead = a :& l :& h :& v
                    fromTail = l :& a :& v :& h
                    side inputs = Ap scan (total :& inputs)
                -- Spine length only guides cost. Either side is exact.
                shorter <- share (ap2 ltT a l)
                info <- share (side (IfZ shorter fromTail fromHead))
                pure (IfZ shorter info (difference info))
          info <- ifz p (pure (l :& Ap limbs v)) ordinary >>= share
          pure (D v l p (Sn info) (Fs info) (Nothing,Nothing) Nothing Nothing Nothing)
        deriveChildren x = do
          let a = Fs (val x)
              b = Sn (val x)
              total = Sn (fuel x)
              bl = Sn (len x)
          first <- do
            al <- share (times oneE a)
            let numbers = al :& Ap limbs a :& Z
                scan = Ap prefixSide (total :& al :& bl :& a :& b)
                -- Each ordinary prefix link costs a cell. If nothing
                -- else costs storage, no head can contain a pair.
                full = ifz (minus total (plus al bl)) (pure numbers) (pure scan)
                local = ifz (minus (cells x) (pref x)) (pure numbers) full
                choose | Just gap <- headRemainder x =
                         ifz (minus (cells x) (pref x)) (pure (al :& Z :& Z))
                           (ifz gap (pure numbers) full)
                       | otherwise = local
            info <- choose >>= share
            pure (D a al (Sn (Sn info)) (Fs (Sn info)) (Fs info) (Nothing,Nothing) Nothing Nothing Nothing)
          -- Only an ordinary parent contributes a separate root cell.
          -- Decrementing a compressed numeral can change its width.
          size <- share (IfZ (pref x) (Ap limbs b) (minus (Sn (cells x)) (cells first)))
          n <- share (minus total (fuel first))
          let second = D b bl (Sn (pref x)) size n (Nothing,Nothing) Nothing Nothing Nothing
          pure (Just first,Just second)
        tagged site side d
          | probe = let tag = SD.mark site side
                    in d {pref=tag (pref d),cells=tag (cells d),
                          fuel=tag (fuel d)}
          | otherwise = d
        enrich site frame@(slots,w0,b,t) dst op rest
          | Just (i,sides) <- projections op
          , let x = slots M.! i
          , Nothing <- path x, (Nothing,Nothing) <- children x
          , let following | i == dst = []
                          | otherwise = S.toList (J.demand i rest)
                uses = sides ++ following
          , let bothUsed = all (\side -> side `elem` uses) [J.L,J.R]
          , bothUsed
          , select site /= SD.Separate = do
              kids <- if select site == SD.Tail then do
                  r <- jointTail x
                  pure (Nothing,Just r)
                else if not probe then deriveChildren x
                else children <$> splitSeed (val x) (fuel x)
              let (l,r) = kids
                  marked = (tagged site False <$> l,tagged site True <$> r)
              pure (M.insert i (x {children=marked}) slots,w0,b,t)
          | otherwise = pure frame
        step (env,old,bank,work) (dst,op) = do
          -- The boundary has a pair on the left, so its tail is free.
          -- Its values pair can allocate on Snd only when state is
          -- zero and input is numeric. Then pinned storage is zero.
          let from d = case op of
                G.RightOf r -> same (val (env M.! r)) (val d)
                _ -> False
              project = from values
          (y,Charge rawCharge width extra) <- if from input then pure (values,plain)
            else if project then do
              ordinary <- share (IfZ (val s) (minus (val ni) (len i)) oneE)
              width <- share (IfZ ordinary (Ap limbs (val values)) Z)
              pure (i,Charge (IfZ ordinary (Ap limbs (val i)) Z) width width)
            else operation env op
          -- A numeric decrement can use the width of its result.
          -- Its charge alone need not request a full child survey.
          let charge = case op of
                G.RightOf j | probe -> IfZ (pref (env M.! j)) (Ap limbs (val y)) Z
                _ -> rawCharge
              replace state b t = pure (M.insert dst y env,state,b,t)
          case op of
            _ | from input -> replace old bank work
            G.Const -> replace old bank work
            G.LeftOf _ -> replace old bank work
            _ -> do
              a <- share charge
              next <- share (plus old a)
              b <- share (high width bank)
              t <- share (plus work (plus a extra))
              replace next b t
        initialFrame = M.singleton 0 input

        pack d = val d :& len d :& pref d :& cells d :& fuel d
        unpack d =
          let tail2 = Sn (Sn d)
          in D (Fs d) (Fs (Sn d)) (Fs tail2) (Fs (Sn tail2))
               (Sn (Sn tail2)) (Nothing,Nothing) Nothing Nothing Nothing
        child J.L = fst . children
        child J.R = snd . children
        sent J.Carry = True
        sent _ = False
        extended (a,b) = sent a || sent b
        field J.Carry _ d | Z <- val d = pure (pack zero)
        field J.Carry project d = pack <$> project d
        field _ _ _ = pure Z
        receive J.Skip _ = Nothing
        receive (J.Reuse d) _ = Just d
        receive J.Carry x = Just (unpack x)
        -- Produce the portable charge and its native policy together.
        -- A compressed result always uses width, independent of the leaf.
        stageResult d = do
          width <- share (Ap limbs (fuel d))
          let (policy,ordinary) = case fst (children d) of
                Nothing -> (Whole,times (cells d) width)
                Just v -> (Child,IfZ (pref v) Z (times (cells v) (Ap limbs (fuel v))))
          pure (IfZ (pref d) width ordinary :& width,policy)
        send routes@(a,b) d
          | extended routes = do
              l <- field a left d
              r <- field b right d
              pure (pack d :& l :& r)
          | otherwise = pure (pack d)
        decodeState transfer@(a,b) x =
          let d = unpack (if extended transfer then Fs x else x)
          in d {children=(receive a (Fs (Sn x)),receive b (Sn (Sn x)))}
        -- A zero flag cannot re-enter the body. Its parent description
        -- is still needed for the charged Snd and the loop result.
        sendReturn transfer d = do
          flag <- left d
          next <- right d
          let stopState = pure (pack next :& Z :& Z)
              carry = send transfer next
          payload <- case val flag of
            Z -> stopState
            _ -> ifz (val flag) stopState carry
          pure (pack d :& pack flag :& payload)
        -- A choice takes Test + Move even for an empty arm. Account
        -- for them in the enclosing block. Only the selected arm adds
        -- its own count. Work here excludes the instruction count.
        block scope relay bodyFlag terminal routes (env,state,bank,extra) incoming (R.CodeBlock xs result) = do
          let cost (_,R.If {}) = 2
              cost _ = 1
          ticks <- constant (sum (map cost xs))
          n <- share (plus incoming ticks)
          let walk (slots,window,b,t) k [] = do
                let resultD = slots M.! result
                (value,stage) <- case relay of
                  Just transfer -> (,Whole) <$> sendReturn transfer resultD
                  Nothing | terminal -> stageResult resultD
                          | otherwise -> (,Whole) <$> send routes resultD
                let payload = case bodyFlag of
                      Nothing -> value
                      Just flag -> val (slots M.! flag) :& value
                pure (payload :& k :& t :& b :& window,stage)
              walk frame k ((dst,R.Do op _):rest) = do
                prepared <- enrich (length rest:scope) frame dst op rest
                frame' <- step prepared (dst,op)
                walk frame' k rest
              walk frame@(slots,_,_,_) k ((dst,R.If test yes no):rest) = do
                let finish = terminal && null rest && dst == result
                    forward = case relay of
                      Just _ -> null rest && dst == result
                      Nothing -> False
                    returning = case bodyFlag of
                      Just f -> extended routes && J.returnReads dst f result rest
                      Nothing -> False
                    onward | forward = relay
                           | returning = Just routes
                           | otherwise = Nothing
                    requested@(a,b)
                      | forward || returning = (J.Skip,J.Skip)
                      | not finish = J.plan J.Available (\x z -> same (val x) (val z)) child slots dst yes no rest
                      | otherwise = (J.Skip,J.Skip)
                    arm side = block (side:length rest:scope) onward Nothing finish requested frame k
                    flag = val (slots M.! test)
                    mark | returning = Ap Id (Ap Id flag)
                         | forward = flag
                         | extended requested = Ap Id (Ap Id flag)
                         | not finish = Ap Id flag
                         | otherwise = flag
                (l,leftStage) <- scoped (arm 0 yes)
                (r,rightStage) <- scoped (arm 1 no)
                joined <- share (IfZ (Ap Id mark) l r)
                if finish || forward then pure (joined,Fork () leftStage rightStage) else do
                  let payload = Fs joined
                      base = unpack (if extended requested then Fs payload else payload)
                      y | returning = (unpack (Fs payload)) {children=
                            (Just (unpack (Fs (Sn payload))),Just (decodeState routes (Sn (Sn payload))))}
                        | otherwise = base {children=(receive a (Fs (Sn payload)),receive b (Sn (Sn payload)))}
                      more = Sn joined
                      totals = Sn (Sn more)
                      -- The allocator reserves through-slots in both
                      -- arms. Only the destination crosses this join.
                      next = (M.insert dst y slots,Sn totals,Fs totals,Fs (Sn more))
                  walk next (Fs more) rest
              walk (slots,old,b,t) k ((dst,R.Repeat f z arg _ (R.CodeBlock body (flag,y))):rest) = do
                let seed = slots M.! z
                    cached = case children seed of
                      (Just _,Just _) -> True
                      _ -> False
                    empty d = case val d of Z -> True; _ -> False
                    relayResult = relayShape flag y body && J.rebuilds (M.map empty slots) arg body
                    built = J.builtResult y body || relayResult
                    wantedSide side | built && S.member side (J.demand arg body) = J.Carry
                                    | otherwise = J.Skip
                    transfer = (wantedSide J.L,wantedSide J.R)
                    decode = decodeState transfer
                name <- fresh (if extended transfer then "children" else "repeat")
                -- A zero-trip guarded seed has no child descriptions.
                -- Only the parent is valid on every exit.
                let prepare
                      | relayResult && not cached = do
                          kids <- deriveChildren seed
                          send transfer (seed {children=kids})
                      | otherwise = send transfer seed
                initialState <- if built && extended transfer
                  then ifz (val (slots M.! f)) (pure (pack seed :& Z :& Z)) prepare
                  else prepare
                let advances = relayResult && J.advancesLeft (M.map empty slots) arg body
                evidence <- case children seed of
                  (Just source,_) | advances -> do
                    let excess = minus (cells source) (pref source)
                        scan = Ap headGap (pref source :& minus (fuel source) (len source) :& val source)
                        proof | Just known <- headRemainder source = known
                              | otherwise = IfZ excess Z scan
                    Just <$> share (IfZ (val (slots M.! f)) Z proof)
                  _ -> pure Nothing
                let seedFuel = slots M.! f
                    -- Fuel and the left state field both lose one link per
                    -- continuation. Compare bindings only at loop entry.
                    follows d = case (children seed,transfer) of
                      ((Just source,_),(J.Carry,_)) -> advances && same (val source) (val d)
                      _ -> False
                    lag = maybe False follows (snd (children seedFuel))
                    synced = follows seedFuel
                    compact = lag
                    byShape flat nested = case path seedFuel of
                      Just trail -> IfZ (hasNested trail) flat nested
                      Nothing -> nested
                    initialFuel | synced = Z
                                | compact = pref seedFuel :& cells seedFuel
                                | otherwise = val seedFuel :& pref seedFuel :& cells seedFuel
                    start = initialFuel :& initialState :& k :& t :& b :& old
                    current = V name
                    token = Fs current
                    v = Fs token
                    p | synced = pref currentLeft
                      | compact = Fs token
                      | otherwise = Fs (Sn token)
                    stored = Sn (Sn token)
                    rescan = suffixStorage seedFuel v
                    size | synced = cells currentLeft
                         | compact = Sn token
                         | lag = stored
                         | otherwise = IfZ p width (byShape stored rescan)
                    width | lag || synced = IfZ p size Z
                          | otherwise = IfZ p stored Z
                    iter = Sn current
                    counters = Sn iter
                    totals = Sn (Sn counters)
                    argument = decode (Fs iter)
                    leftField d = case children d of
                      (Just l,_) -> l
                      _ -> error "missing carried left field"
                    currentLeft = leftField argument
                    certified = case (children argument,evidence) of
                      ((Just l,r),Just gap) -> argument {children=(Just (l {headRemainder=Just gap}),r)}
                      _ -> argument
                    local = M.insert arg certified slots
                    frame = (local,Sn totals,Fs totals,Fs (Sn counters))
                h <- reset $ do
                  -- The block count includes Enter. Every body execution
                  -- pays for Back, even if it returns a zero flag.
                  (payload,_) <- block (2:length rest:scope) Nothing (Just flag) False transfer
                         frame (sucE (Fs counters)) (R.CodeBlock body y)
                  r <- share (Ap Id payload)
                  let go = Fs (Fs r)
                      next = Sn (Fs r)
                      counts = Sn r
                      costs = Sn (Sn counts)
                      stop = pure (Z :& Z :& next :& counts)
                      continue = do
                        -- Only a continuing edge guarantees a valid next child.
                        (token',charge) <- if lag || synced then do
                            let suffix = if synced then leftField (decode next) else currentLeft
                                info = pref suffix :& cells suffix
                                token' | synced = Z
                                       | compact = info
                                       | otherwise = Sn v :& info
                            pure (token',IfZ p (cells suffix) Z)
                          else do
                            -- Only a certified flat spine admits subtraction
                            -- of the removed pair and numeric head storage.
                            let ordinary = byShape (minus (Sn stored) (Ap limbs (Fs v))) Z
                            size' <- share (IfZ (Sn p) (Ap limbs (Sn v)) ordinary)
                            pure (Sn v :& Sn p :& size',IfZ p size' Z)
                        a <- share charge
                        win <- share (plus (Sn costs) a)
                        let work' = plus (Fs (Sn counts)) (plus a width)
                            bank' = high width (Fs costs)
                        pure (oneE :& token' :& next :& Fs counts :& work' :& bank' :& win)
                  ifz go stop continue
                done <- share (Sn (Loop (val seedFuel) start (name,place (optE h))))
                let counts = Sn done
                    costs = Sn (Sn counts)
                    outState = decode (Fs done)
                    exit = if built then outState {children=(Nothing,Nothing)} else outState
                    next = (M.insert dst exit slots,Sn costs,Fs costs,Fs (Sn counts))
                walk next (Fs counts) rest
          walk (env,state,bank,extra) n xs
    (summary0,stage) <- block [] Nothing Nothing True (J.Skip,J.Skip) (initialFrame,Z,oneE,Z) oneE scheduled
    summary <- share summary0
    let k = Fs (Sn summary)
        totals = Sn (Sn summary)
    let output = Fs summary
        freshCells = Sn (Sn totals)
        countCost d size = IfZ (pref d) Z (times (cells d) (cells size))
    -- Each ordinary node may need a count as wide as the whole
    -- tree. A numeric result needs only its split predecessor.
    let width = Sn output
    loaded <- share (plus pinned (cells i))
    let seed = plus (cells s) (countCost s ns)
        loading = plus loaded (countCost i ni)
        entry = foldl' plus loaded [cells ni,root sizes,root values,root input]
        staging = Fs output
        dispatch = plus entry (plus freshCells staging)
    capacityBound <- foldM (\x y -> share (high x y)) dispatch [seed,loading]
    bankBound <- foldM (\x y -> share (high x y)) (Fs (Sn totals))
      [cells ns,cells ni,root sizes,root values,root input,width]
    pure (plus k (Fs totals) :& k :& freshCells :& capacityBound :& bankBound,stage)
  where
    physical = G.lastUse G.Reuse graph
    scheduled = R.programWith (const True) physical
    relayShape flag y body = case reverse body of
      r:l:(dst,R.If _ a b):_ -> J.returnReads dst flag y [l,r] &&
        all (J.returnsPair True) [a,b]
      _ -> False
    place = localize . optE . pruneFields
    render = optE . shareCuts suffixNodes True . optE . trimState . place . optE
    -- Probe field use after pruning, then plan with the surviving surveys.
    -- Survey choices can affect which children reach a terminal result.
    build f =
      let raw probe select = runPlan (f probe select (V "boundary"))
          selected = SD.eligible True True True (render (fst (raw True (const SD.Joint))))
          (body,stage) = raw False selected
      in (compileE [("boundary",Id)] (render body),stage)

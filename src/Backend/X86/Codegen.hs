-- | x86-64 machine code generator for scheduled, register-allocated Telomare plans.
module Backend.X86.Codegen (generateCode) where

import Backend.X86.Encode
import Backend.X86.IR
import Backend.X86.RegAlloc
import Control.Monad (when)
import Control.Monad.State.Strict
import Data.Bits (shiftL, (.|.))
import Data.Int (Int32)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.Word (Word32, Word64)

-- ABI offsets into nl_vm_state (first field of struct nl_session, pinned in RBP).
offFirst, offSecond, offFrame, offFuels, offInsns, offNextFree, offUpper, offInUse :: Int32
offFirst    = 0
offSecond   = 8
offFrame    = 16
offFuels    = 24
offInsns    = 32
offNextFree = 40
offUpper    = 44
offInUse    = 48

-- Stack frame slots (40 bytes below 6 callee-saved pushes -> 16-byte aligned RSP).
stackResultOut, stackTempOut, stackTmp1, stackTmp2 :: Int32
stackResultOut = 0
stackTempOut   = 8
stackTmp1      = 16
stackTmp2      = 24

errInsnLimitCode :: Word64
errInsnLimitCode = 7 -- NL_ERR_INSTRUCTION_LIMIT

data CG = CG
  { cgPlan       :: !CompiledPlan
  , cgNextLabel  :: !Int
  , cgHot        :: ![Inst]   -- reversed hot instructions
  , cgCold       :: ![Inst]   -- reversed out-of-line cold stubs
  , cgErrLimit   :: !Label
  , cgErrReturn  :: !Label
  }

type Gen = State CG

freshLabel :: Gen Label
freshLabel = do
  n <- gets cgNextLabel
  modify' (\s -> s { cgNextLabel = n + 1 })
  pure (Label n)

emit :: Inst -> Gen ()
emit i = modify' (\s -> s { cgHot = i : cgHot s })

emits :: [Inst] -> Gen ()
emits is = modify' (\s -> s { cgHot = reverse is ++ cgHot s })

emitCold :: [Inst] -> Gen ()
emitCold is = modify' (\s -> s { cgCold = reverse is ++ cgCold s })

locOf :: Int -> Gen Loc
locOf slot = gets ((IM.! slot) . cpSlotLoc . cgPlan)

fuelLocOf :: Int -> Gen FuelLoc
fuelLocOf d = gets ((IM.! d) . cpFuelLoc . cgPlan)

frameMem :: Int -> Mem
frameMem s = MBase R15 (fromIntegral s * 8)

loadLoc :: Reg -> Loc -> Inst
loadLoc r (InReg src)
  | r == src  = Comment "noop"
  | otherwise = MovRR r src
loadLoc r (InFrame s) = Load64 r (frameMem s)

storeLoc :: Loc -> Reg -> Inst
storeLoc (InReg dst) r
  | dst == r  = Comment "noop"
  | otherwise = MovRR dst r
storeLoc (InFrame s) r = Store64 (frameMem s) r

emitLoad :: Reg -> Loc -> Gen ()
emitLoad r (InReg src) | r == src = pure ()
emitLoad r loc = emit (loadLoc r loc)

emitStore :: Loc -> Reg -> Gen ()
emitStore (InReg dst) r | dst == r = pure ()
emitStore loc r = emit (storeLoc loc r)

emitMoveWithTmp :: Reg -> Loc -> Loc -> [Inst]
emitMoveWithTmp _ dst src | dst == src = []
emitMoveWithTmp _ (InReg d) (InReg s)   = [MovRR d s]
emitMoveWithTmp _ (InReg d) (InFrame s) = [Load64 d (frameMem s)]
emitMoveWithTmp _ (InFrame d) (InReg s) = [Store64 (frameMem d) s]
emitMoveWithTmp tmp (InFrame d) (InFrame s) =
  [Load64 tmp (frameMem s), Store64 (frameMem d) tmp]

emitMove :: Loc -> Loc -> Gen ()
emitMove dst src = emits (emitMoveWithTmp RAX dst src)

-- Cycle-safe parallel move using RAX to break cycles and RCX for mem-to-mem moves.
parallelMoves :: [(Loc, Loc)] -> [Inst]
parallelMoves pairs0 = go [(d, s) | (d, s) <- pairs0, d /= s]
  where
    go [] = []
    go ms =
      let srcs = map snd ms
          ready = [m | m@(d, _) <- ms, d `notElem` srcs]
      in case ready of
        (d, s) : _ ->
          emitMoveWithTmp RCX d s ++ go (removeOne (d, s) ms)
        [] ->
          -- Cycle: save the first destination into RAX and rewrite reads of it to RAX.
          let (d, _) = head ms
              save = case d of
                InReg r   -> [MovRR RAX r]
                InFrame f -> [Load64 RAX (frameMem f)]
              rewritten = [(dst, if src == d then InReg RAX else src) | (dst, src) <- ms]
          in save ++ go rewritten
    removeOne _ [] = []
    removeOne x (y:ys)
      | x == y    = ys
      | otherwise = y : removeOne x ys

-- Pack (site, depth) into RSI's uint64_t site_depth ABI argument.
packSiteDepth :: Safepoint -> Word64
packSiteDepth sp =
  (fromIntegral (spDepth sp) `shiftL` 32)
  .|. fromIntegral (fromIntegral (spSite sp) :: Word32)

-- Flush all register-promoted roots in spRoots and all register-promoted active fuels
-- into s->frame / s->fuels so the C GC sees an exact snapshot.
flushForGC :: CompiledPlan -> Safepoint -> [Inst]
flushForGC plan sp =
  let slotMap = cpSlotLoc plan
      fuelMap = cpFuelLoc plan
      slotFlushes =
        [ Store64 (frameMem s) r
        | s <- IS.toList (spRoots sp)
        , Just (InReg r) <- [IM.lookup s slotMap]
        ]
      activeFuels =
        [ (d, r)
        | d <- [0 .. spDepth sp - 1]
        , Just (FuelInReg r) <- [IM.lookup d fuelMap]
        ]
      fuelFlushes
        | null activeFuels = []
        | otherwise =
            Load64 RAX (MBase RBP offFuels)
            : [Store64 (MBase RAX (fromIntegral d * 8)) r | (d, r) <- activeFuels]
  in slotFlushes ++ fuelFlushes

-- Reload all caller-saved registers in spReload and active fuels after a C slow call.
reloadAfterGC :: CompiledPlan -> Safepoint -> [Inst]
reloadAfterGC plan sp =
  let slotMap = cpSlotLoc plan
      fuelMap = cpFuelLoc plan
      slotReloads =
        [ Load64 r (frameMem s)
        | s <- IS.toList (spReload sp)
        , Just (InReg r) <- [IM.lookup s slotMap]
        , r `elem` callerSaved
        ]
      activeFuels =
        [ (d, r)
        | d <- [0 .. spDepth sp - 1]
        , Just (FuelInReg r) <- [IM.lookup d fuelMap]
        , r `elem` callerSaved
        ]
      fuelReloads
        | null activeFuels = []
        | otherwise =
            Load64 RAX (MBase RBP offFuels)
            : [Load64 r (MBase RAX (fromIntegral d * 8)) | (d, r) <- activeFuels]
  in slotReloads ++ fuelReloads

-- Emit a basic-block instruction budget check (1 sub + 1 predicted-not-taken branch).
emitBudgetCheck :: Int -> Gen ()
emitBudgetCheck cost = do
  errLbl <- gets cgErrLimit
  let k = fromIntegral (max 1 cost) :: Int32
  emits [SubRI R14 k, Jcc CCB errLbl]

-- Count simple ops before the first control-flow boundary in a straight-line prefix.
prefixCost :: [SInstr] -> Int
prefixCost [] = 1
prefixCost (SSimple _ _ _ : rest) = 1 + prefixCost rest
prefixCost _ = 1

--------------------------------------------------------------------------------
-- Top-level entry point
--------------------------------------------------------------------------------

generateCode :: CompiledPlan -> [Inst]
generateCode plan =
  let initCG = CG
        { cgPlan      = plan
        , cgNextLabel = 2
        , cgHot       = []
        , cgCold      = []
        , cgErrLimit  = Label 0
        , cgErrReturn = Label 1
        }
      finalCG = execState (genFunction plan) initCG
  in peephole (reverse (cgHot finalCG) ++ reverse (cgCold finalCG))

-- Local peephole cleanup: fall-through jumps, redundant moves, and no-ops.
peephole :: [Inst] -> [Inst]
peephole [] = []
peephole (MovRR a b : rest)
  | a == b = peephole rest
peephole (Jmp l1 : rest@(LabelDef l2 : _))
  | l1 == l2 = peephole rest
peephole (MovRR a b : MovRR c d : rest)
  | a == d && b == c = MovRR a b : peephole rest
peephole (i : rest) = i : peephole rest

genFunction :: CompiledPlan -> Gen ()
genFunction plan = do
  let SBlock ops outSlot = cpBody plan
  emits
    [ Comment "Prologue: nl_status dispatch(nl_session *s, nl_val boundary, nl_val *result_out)"
    , Push RBP
    , Push RBX
    , Push R12
    , Push R13
    , Push R14
    , Push R15
    , SubRI RSP 40
    , MovRR RBP RDI
    , Store64 (MBase RSP stackResultOut) RDX
    , Load64 R12 (MBase RBP offFirst)
    , Load64 R13 (MBase RBP offSecond)
    , Load64 R15 (MBase RBP offFrame)
    , Load64 R14 (MBase RBP offInsns)
    ]
  -- Move boundary (RSI) into slot 0's allocated location.
  slot0Loc <- locOf 0
  emitMove slot0Loc (InReg RSI)

  -- Emit entry body.
  emitBudgetCheck (prefixCost ops)
  genOps ops

  -- Normal epilogue: store result into *result_out and return NL_OK (0).
  outLoc <- locOf outSlot
  emitLoad RAX outLoc
  emits
    [ Comment "Epilogue: return NL_OK"
    , Load64 RDX (MBase RSP stackResultOut)
    , Store64 (MBase RDX 0) RAX
    , Store64 (MBase RBP offInsns) R14
    , XorRR32 RAX RAX
    , AddRI RSP 40
    , Pop R15
    , Pop R14
    , Pop R13
    , Pop R12
    , Pop RBX
    , Pop RBP
    , Ret
    ]

  -- Cold error epilogues.
  errLimit <- gets cgErrLimit
  errRet   <- gets cgErrReturn
  emitCold
    [ Comment "Cold error paths"
    , LabelDef errLimit
    , MovImm64 RAX errInsnLimitCode
    , LabelDef errRet
    , AddRI RSP 40
    , Pop R15
    , Pop R14
    , Pop R13
    , Pop R12
    , Pop RBX
    , Pop RBP
    , Ret
    ]

--------------------------------------------------------------------------------
-- Straight-line instruction sequences and control flow
--------------------------------------------------------------------------------

genOps :: [SInstr] -> Gen ()
genOps [] = pure ()
genOps (ins : rest) = case ins of
  SSimple dst op mSp -> do
    genSimple dst op mSp
    genOps rest
  SChoose dsts cond l r -> do
    genChoose dsts cond l r
    when (not (null rest)) (emitBudgetCheck (prefixCost rest))
    genOps rest
  SLoop dst depth fuel inits initPk initSP initExtraSP params body -> do
    genLoop dst depth fuel inits initPk initSP initExtraSP params body
    when (not (null rest)) (emitBudgetCheck (prefixCost rest))
    genOps rest

genChoose :: [Int] -> Int -> SBlock [Int] -> SBlock [Int] -> Gen ()
genChoose dsts cond (SBlock lops louts) (SBlock rops routs) = do
  lblRight <- freshLabel
  lblJoin  <- freshLabel
  cLoc <- locOf cond
  case cLoc of
    InReg r -> emits [TestRR r r, Jcc CCNE lblRight]
    InFrame f -> emits [Load64 RAX (frameMem f), TestRR RAX RAX, Jcc CCNE lblRight]

  -- Left arm (cond == 0)
  emitBudgetCheck (prefixCost lops)
  genOps lops
  dstLocs <- mapM locOf dsts
  loutLocs <- mapM locOf louts
  emits (parallelMoves (zip dstLocs loutLocs))
  emit (Jmp lblJoin)

  -- Right arm (cond /= 0)
  emit (LabelDef lblRight)
  emitBudgetCheck (prefixCost rops)
  genOps rops
  routLocs <- mapM locOf routs
  emits (parallelMoves (zip dstLocs routLocs))

  emit (LabelDef lblJoin)

--------------------------------------------------------------------------------
-- Loops
--------------------------------------------------------------------------------

data LoopCtx = LoopCtx
  { lcHead      :: !Label
  , lcExit      :: !Label
  , lcDst       :: !Int
  , lcDepth     :: !Int
  , lcParams    :: ![Int]
  }

genLoop
  :: Int -> Int -> Int -> [Int] -> PackTree
  -> Maybe Safepoint -> Maybe Safepoint -> [Int] -> SBlock STail -> Gen ()
genLoop dst depth fuel inits initPk initSP initExtraSP params body = do
  lblHead      <- freshLabel
  lblExit      <- freshLabel
  lblEnterZero <- freshLabel

  fuelInLoc <- locOf fuel
  fLoc <- fuelLocOf depth

  -- Enter: test fuel == 0
  case fuelInLoc of
    InReg r   -> emits [TestRR r r, Jcc CCE lblEnterZero]
    InFrame f -> emits [Load64 RAX (frameMem f), TestRR RAX RAX, Jcc CCE lblEnterZero]

  -- Save initial fuel into fuelLoc depth.
  case (fLoc, fuelInLoc) of
    (FuelInReg fr, InReg ir)     -> when (fr /= ir) (emit (MovRR fr ir))
    (FuelInReg fr, InFrame fi)   -> emit (Load64 fr (frameMem fi))
    (FuelInMem d, InReg ir)      -> emits [Load64 RAX (MBase RBP offFuels), Store64 (MBase RAX (fromIntegral d * 8)) ir]
    (FuelInMem d, InFrame fi)    -> emits [Load64 RCX (frameMem fi), Load64 RAX (MBase RBP offFuels), Store64 (MBase RAX (fromIntegral d * 8)) RCX]

  -- Initialize loop parameters via parallel move.
  paramLocs <- mapM locOf params
  initLocs  <- mapM locOf inits
  emits (parallelMoves (zip paramLocs initLocs))

  -- Cold fuel == 0 entry exit stub.
  emitColdPackExit lblEnterZero lblExit dst initPk initSP initExtraSP

  -- Loop body: always charge at least 1 at loop header.
  emit (LabelDef lblHead)
  let ctx = LoopCtx lblHead lblExit dst depth params
  genTailBlock True ctx body

  emit (LabelDef lblExit)

genTailBlock :: Bool -> LoopCtx -> SBlock STail -> Gen ()
genTailBlock isHead ctx (SBlock ops tl) = do
  when (isHead || not (null ops)) (emitBudgetCheck (prefixCost ops))
  genOps ops
  genTail ctx tl

genTail :: LoopCtx -> STail -> Gen ()
genTail ctx tl = case tl of
  STailStop resSlot -> do
    dstLoc <- locOf (lcDst ctx)
    resLoc <- locOf resSlot
    emitMove dstLoc resLoc
    emit (Jmp (lcExit ctx))

  STailChoose cond l r -> do
    lblR <- freshLabel
    cLoc <- locOf cond
    case cLoc of
      InReg cr  -> emits [TestRR cr cr, Jcc CCNE lblR]
      InFrame f -> emits [Load64 RAX (frameMem f), TestRR RAX RAX, Jcc CCNE lblR]
    genTailBlock False ctx l
    emit (LabelDef lblR)
    genTailBlock False ctx r

  STailDynamic flSlot stSlot backSP -> do
    lblStop <- freshLabel
    flLoc <- locOf flSlot
    case flLoc of
      InReg fr  -> emits [TestRR fr fr, Jcc CCE lblStop]
      InFrame f -> emits [Load64 RAX (frameMem f), TestRR RAX RAX, Jcc CCE lblStop]
    emitLoopBack ctx [stSlot] (PLeaf stSlot) backSP Nothing Nothing
    emit (LabelDef lblStop)
    dstLoc <- locOf (lcDst ctx)
    stLoc <- locOf stSlot
    emitMove dstLoc stLoc
    emit (Jmp (lcExit ctx))

  STailContinue nextSlots exhPk backSP exhSP exhExtraSP ->
    emitLoopBack ctx nextSlots exhPk backSP exhSP exhExtraSP

emitLoopBack
  :: LoopCtx -> [Int] -> PackTree -> Safepoint
  -> Maybe Safepoint -> Maybe Safepoint -> Gen ()
emitLoopBack ctx nextSlots exhPk backSP exhSP exhExtraSP = do
  lblColdTail  <- freshLabel
  lblColdExh   <- freshLabel
  lblContinue  <- freshLabel
  let d = lcDepth ctx
  fLoc <- fuelLocOf d
  -- Hot immediate fuel decrement path:
  case fLoc of
    FuelInReg fr -> emits
      [ TestRR fr fr
      , Jcc CCS lblColdTail     -- tagged fuel (pair or limb) -> slow path
      , DecR fr
      , Jcc CCE lblColdExh      -- fuel reached 0 -> exit loop
      ]
    FuelInMem fd -> emits
      [ Load64 RCX (MBase RBP offFuels)
      , Load64 RAX (MBase RCX (fromIntegral fd * 8))
      , TestRR RAX RAX
      , Jcc CCS lblColdTail
      , DecR RAX
      , Jcc CCE lblColdExh
      , Store64 (MBase RCX (fromIntegral fd * 8)) RAX
      ]

  emit (LabelDef lblContinue)
  paramLocs <- mapM locOf (lcParams ctx)
  nextLocs  <- mapM locOf nextSlots
  emits (parallelMoves (zip paramLocs nextLocs))
  emit (Jmp (lcHead ctx))

  -- Cold stub: wide/pair fuel decrement via nl_x86_back_tail.
  plan <- gets cgPlan
  errRet <- gets cgErrReturn
  let storeNextFuel = case fLoc of
        FuelInReg fr -> [MovRR fr RAX]
        FuelInMem fd -> [Load64 RCX (MBase RBP offFuels), Store64 (MBase RCX (fromIntegral fd * 8)) RAX]
  emitCold $
    [ LabelDef lblColdTail ]
    ++ flushForGC plan backSP
    ++ [ MovRR RDI RBP
       , MovImm64 RSI (packSiteDepth backSP)
       , Load64 RAX (MBase RBP offFuels)
       , Load64 RDX (MBase RAX (fromIntegral d * 8)) -- fuel
       , XorRR32 RCX RCX                             -- state already in bitmap[site]
       , Lea R8 (MBase RSP stackTempOut)
       , CallExt "nl_x86_back_tail"
       , TestRR32 RAX RAX
       , Jcc CCNE errRet
       ]
    ++ reloadAfterGC plan backSP
    ++ [ Load64 RAX (MBase RSP stackTempOut)
       , TestRR RAX RAX
       , Jcc CCE lblColdExh
       ]
    ++ storeNextFuel
    ++ [ Jmp lblContinue ]

  -- Cold stub: fuel exhaustion exit (materialize exhPk into dst and jump to exit).
  emitColdPackExit lblColdExh (lcExit ctx) (lcDst ctx) exhPk exhSP exhExtraSP

-- Cold stub to materialize a PackTree on fuel==0 exit (at Enter or Back exhaustion).
emitColdPackExit
  :: Label -> Label -> Int -> PackTree
  -> Maybe Safepoint -> Maybe Safepoint -> Gen ()
emitColdPackExit lblEntry lblExit dstSlot pk mSp mExtraSp = do
  plan <- gets cgPlan
  errRet <- gets cgErrReturn
  dstLoc <- locOf dstSlot
  case pk of
    PLeaf s -> do
      srcLoc <- locOf s
      emitCold $
        [ LabelDef lblEntry ]
        ++ emitMoveWithTmp RAX dstLoc srcLoc
        ++ [ Jmp lblExit ]
    PCons _ _ -> do
      let sp = case mSp of
            Just x -> x
            Nothing -> error "missing safepoint for cold PackTree materialization"
          -- Helper: call nl_x86_cons(s, site_depth, x, y, &temp_out), leaving result in RAX.
          -- Operands are already flushed to s->frame / stackTmp1 before calling!
          callCons curSp loadX loadY =
            [ MovRR RDI RBP
            , MovImm64 RSI (packSiteDepth curSp)
            ]
            ++ loadX RDX
            ++ loadY RCX
            ++ [ Lea R8 (MBase RSP stackTempOut)
               , CallExt "nl_x86_cons"
               , TestRR32 RAX RAX
               , Jcc CCNE errRet
               , Load64 RAX (MBase RSP stackTempOut)
               ]
          emitPack :: PackTree -> [Inst]
          emitPack (PLeaf s) = [Load64 RAX (frameMem s)]
          emitPack (PCons (PLeaf a) (PLeaf b)) =
            callCons sp (\r -> [Load64 r (frameMem a)]) (\r -> [Load64 r (frameMem b)])
          emitPack (PCons (PLeaf a) rhs) =
            emitPack rhs
            ++ [Store64 (MBase RSP stackTmp1) RAX]
            ++ callCons sp (\r -> [Load64 r (frameMem a)]) (\r -> [Load64 r (MBase RSP stackTmp1)])
          emitPack (PCons lhs (PLeaf b)) =
            emitPack lhs
            ++ [Store64 (MBase RSP stackTmp1) RAX]
            ++ callCons sp (\r -> [Load64 r (MBase RSP stackTmp1)]) (\r -> [Load64 r (frameMem b)])
          emitPack (PCons lhs rhs) =
            let extraSlot = case cpExtraSlot plan of
                  Just es -> es
                  Nothing -> error "missing extraSlot for balanced PackTree"
                extraSp = case mExtraSp of
                  Just esp -> esp
                  Nothing -> error "missing extra safepoint for balanced PackTree"
            in emitPack lhs
               ++ [Store64 (frameMem extraSlot) RAX]
               ++ emitPackWith extraSp rhs
               ++ [Store64 (MBase RSP stackTmp1) RAX]
               ++ callCons extraSp (\r -> [Load64 r (frameMem extraSlot)]) (\r -> [Load64 r (MBase RSP stackTmp1)])
          emitPackWith curSp (PCons (PLeaf a) (PLeaf b)) =
            callCons curSp (\r -> [Load64 r (frameMem a)]) (\r -> [Load64 r (frameMem b)])
          emitPackWith curSp other = case other of
            PLeaf s -> [Load64 RAX (frameMem s)]
            PCons (PLeaf a) r ->
              emitPackWith curSp r
              ++ [Store64 (MBase RSP stackTmp1) RAX]
              ++ callCons curSp (\reg -> [Load64 reg (frameMem a)]) (\reg -> [Load64 reg (MBase RSP stackTmp1)])
            PCons l (PLeaf b) ->
              emitPackWith curSp l
              ++ [Store64 (MBase RSP stackTmp1) RAX]
              ++ callCons curSp (\reg -> [Load64 reg (MBase RSP stackTmp1)]) (\reg -> [Load64 reg (frameMem b)])
            _ -> error "PackTree exceeds maxLoopArity=4"
      emitCold $
        [ LabelDef lblEntry ]
        ++ flushForGC plan sp
        ++ emitPack pk
        ++ [ Store64 (MBase RSP stackTempOut) RAX ]
        ++ reloadAfterGC plan sp
        ++ [ Load64 RAX (MBase RSP stackTempOut) ]
        ++ (case dstLoc of
              InReg r   -> [MovRR r RAX]
              InFrame f -> [Store64 (frameMem f) RAX])
        ++ [ Jmp lblExit ]

--------------------------------------------------------------------------------
-- Simple operations (inline fast paths + out-of-line cold stubs)
--------------------------------------------------------------------------------

genSimple :: Int -> XOp -> Maybe Safepoint -> Gen ()
genSimple dst op mSp = do
  dstLoc <- locOf dst
  case op of
    XImm k -> case dstLoc of
      InReg r   -> emit (MovImm64 r k)
      InFrame f -> emits [MovImm64 RAX k, Store64 (frameMem f) RAX]

    XCopy src -> do
      srcLoc <- locOf src
      emitMove dstLoc srcLoc

    -- Branchless fst (relies on first[0] == 0).
    XLeft src -> do
      srcLoc <- locOf src
      emitLoad RAX srcLoc
      emits
        [ MovRR RCX RAX
        , BtrRI RAX 63
        , ShrRI RCX 62
        , XorRR32 RDX RDX
        , CmpRI32 RCX 2
        , Cmov CCNE RAX RDX
        , Load64 RAX (MIndex R12 RAX 8 0)
        ]
      emitStore dstLoc RAX

    -- Fast inline snd for immediates and ordinary pairs; cold stub for wide limbs.
    XRight src -> do
      let sp = mustSP mSp "XRight"
      lblTagged <- freshLabel
      lblCold   <- freshLabel
      lblDone   <- freshLabel
      srcLoc <- locOf src
      emitLoad RAX srcLoc
      emits
        [ TestRR RAX RAX
        , Jcc CCS lblTagged
        , Lea RCX (MBase RAX (-1))
        , Cmov CCNE RAX RCX
        , Jmp lblDone
        , LabelDef lblTagged
        , BtRI RAX 62
        , Jcc CCB lblCold
        , BtrRI RAX 63
        , Load64 RAX (MIndex R13 RAX 8 0)
        , LabelDef lblDone
        ]
      emitStore dstLoc RAX
      emitColdStub sp dstLoc lblCold lblDone "nl_x86_tail"
        [Load64 RDX (frameMem src), Lea RCX (MBase RSP stackTempOut)]

    -- Fast inline succ (cons 0 y): immediate increment, ordinary pair alloc, or cold limb.
    XSucc y -> do
      let sp = mustSP mSp "XSucc"
      lblTagged <- freshLabel
      lblCold   <- freshLabel
      lblDone   <- freshLabel
      yLoc <- locOf y
      emitLoad RAX yLoc
      emits
        [ TestRR RAX RAX
        , Jcc CCS lblTagged
        , IncR RAX
        , Jcc CCS lblCold       -- overflowed 2^63-1 -> 1-limb
        , Jmp lblDone
        , LabelDef lblTagged
        , BtRI RAX 62
        , Jcc CCB lblCold       -- limb -> wide increment
        ]
      -- y is an ordinary pair (still in RAX): inline pair alloc (0, y)!
      emits [MovRR RDX RAX]
      emitInlineAllocPairWith (Left 0) (Right RDX) lblCold
      emit (LabelDef lblDone)
      emitStore dstLoc RAX
      emitColdStub sp dstLoc lblCold lblDone "nl_x86_cons"
        [XorRR32 RDX RDX, Load64 RCX (frameMem y), Lea R8 (MBase RSP stackTempOut)]

    -- Inline pair allocation when x is statically known nonzero.
    XConsNZ x y -> do
      let sp = mustSP mSp "XConsNZ"
      lblCold <- freshLabel
      lblDone <- freshLabel
      xLoc <- locOf x
      yLoc <- locOf y
      emitInlineAllocPairLoc xLoc yLoc lblCold
      emit (LabelDef lblDone)
      emitStore dstLoc RAX
      emitColdStub sp dstLoc lblCold lblDone "nl_x86_alloc_pair"
        [Load64 RDX (frameMem x), Load64 RCX (frameMem y), Lea R8 (MBase RSP stackTempOut)]

    -- General cons(x, y): check x == 0 fast path, else inline pair alloc.
    XCons x y -> do
      let sp = mustSP mSp "XCons"
      lblAlloc    <- freshLabel
      lblYTagged  <- freshLabel
      lblColdCons <- freshLabel
      lblColdPair <- freshLabel
      lblDone     <- freshLabel
      xLoc <- locOf x
      yLoc <- locOf y
      case xLoc of
        InReg xr  -> emits [TestRR xr xr, Jcc CCNE lblAlloc]
        InFrame f -> emits [Load64 RAX (frameMem f), TestRR RAX RAX, Jcc CCNE lblAlloc]
      -- x == 0
      emitLoad RAX yLoc
      emits
        [ TestRR RAX RAX
        , Jcc CCS lblYTagged
        , IncR RAX
        , Jcc CCS lblColdCons
        , Jmp lblDone
        , LabelDef lblYTagged
        , BtRI RAX 62
        , Jcc CCB lblColdCons
        , LabelDef lblAlloc
        ]
      emitInlineAllocPairLoc xLoc yLoc lblColdPair
      emit (LabelDef lblDone)
      emitStore dstLoc RAX
      emitColdStub sp dstLoc lblColdCons lblDone "nl_x86_cons"
        [Load64 RDX (frameMem x), Load64 RCX (frameMem y), Lea R8 (MBase RSP stackTempOut)]
      emitColdStub sp dstLoc lblColdPair lblDone "nl_x86_alloc_pair"
        [Load64 RDX (frameMem x), Load64 RCX (frameMem y), Lea R8 (MBase RSP stackTempOut)]

    -- A shared body has its own register allocation. Publish the caller's
    -- live roots and remaining budget, then resume with the callee's budget.
    XCall target arg -> do
      plan <- gets cgPlan
      errRet <- gets cgErrReturn
      let sp = mustSP mSp "XCall"
      emits $ flushForGC plan sp ++
        [ Store64 (MBase RBP offInsns) R14
        , MovRR RDI RBP
        , MovImm64 RSI (packSiteDepth sp)
        , MovImm64 RDX (fromIntegral target)
        , Load64 RCX (frameMem arg)
        , Lea R8 (MBase RSP stackTempOut)
        , CallExt "nl_x86_call"
        , TestRR32 RAX RAX
        , Jcc CCNE errRet
        , Load64 R14 (MBase RBP offInsns)
        ] ++ reloadAfterGC plan sp
      emit (Load64 RAX (MBase RSP stackTempOut))
      emitStore dstLoc RAX

    -- Unfused unary-pair primitive: check ordinary pair of immediates or call nl_x86_prim1.
    XPrim1 p x -> do
      let sp = mustSP mSp "XPrim1"
      lblCold <- freshLabel
      lblDone <- freshLabel
      -- Cold stub handles all cases for unfused Prim1 (rare since Opt fuses Cons+Prim -> Prim2).
      emit (Jmp lblCold)
      emit (LabelDef lblDone)
      emitStore dstLoc RAX
      emitColdStub sp dstLoc lblCold lblDone "nl_x86_prim1"
        [ MovImm64 RDX (fromIntegral (fromEnum p))
        , Load64 RCX (frameMem x)
        , Lea R8 (MBase RSP stackTempOut)
        ]

    -- Fused 2-operand primitive: pure register fast paths for 63-bit immediates!
    XPrim2 p2 a b -> genPrim2 dstLoc p2 a b (mustSP mSp "XPrim2")

mustSP :: Maybe Safepoint -> String -> Safepoint
mustSP (Just sp) _ = sp
mustSP Nothing name = error ("missing safepoint for " ++ name)

-- Inline freelist allocation for pair (xLoc, yLoc) -> result in RAX.
-- Jumps to lblCold if next_free == 0 (without modifying any session state).
emitInlineAllocPairLoc :: Loc -> Loc -> Label -> Gen ()
emitInlineAllocPairLoc xLoc yLoc lblCold = do
  emits
    [ Load32Z RAX (MBase RBP offNextFree)
    , TestRR32 RAX RAX
    , Jcc CCE lblCold
    , Load64 RCX (MIndex R13 RAX 8 0)        -- link = second[i]
    , Store32 (MBase RBP offNextFree) RCX    -- next_free = link
    , Load32Z RDX (MBase RBP offUpper)
    , CmpRR32 RAX RDX
    , Cmov32 CCG RDX RAX
    , Store32 (MBase RBP offUpper) RDX       -- upper = max(upper, i)
    ]
  case xLoc of
    InReg xr  -> emit (Store64 (MIndex R12 RAX 8 0) xr)
    InFrame f -> emits [Load64 RCX (frameMem f), Store64 (MIndex R12 RAX 8 0) RCX]
  case yLoc of
    InReg yr  -> emit (Store64 (MIndex R13 RAX 8 0) yr)
    InFrame f -> emits [Load64 RDX (frameMem f), Store64 (MIndex R13 RAX 8 0) RDX]
  emits
    [ IncMem32 (MBase RBP offInUse)
    , BtsRI RAX 63                           -- PAIR_TAG | i
    ]

-- Inline freelist allocation where x is either constant 0 or in a reg, and y is in a reg
-- (neither in RAX or RCX, except y may be in RDX; handled carefully below).
emitInlineAllocPairWith :: Either Word64 Reg -> Either Word64 Reg -> Label -> Gen ()
emitInlineAllocPairWith xVal yVal lblCold = do
  -- Save yVal/xVal if they live in RDX because upper-update uses RDX; use stackTmp1/2?
  -- Better: only touch RAX and RCX here, and use stackTmp1 only if needed!
  -- Actually: we check next_free in RAX, link in RCX, upper in RDX — so preserve RDX first if needed.
  case yVal of
    Right RDX -> emit (Store64 (MBase RSP stackTmp1) RDX)
    _         -> pure ()
  case xVal of
    Right RCX -> emit (Store64 (MBase RSP stackTmp2) RCX)
    _         -> pure ()
  emits
    [ Load32Z RAX (MBase RBP offNextFree)
    , TestRR32 RAX RAX
    , Jcc CCE lblCold
    , Load64 RCX (MIndex R13 RAX 8 0)
    , Store32 (MBase RBP offNextFree) RCX
    , Load32Z RDX (MBase RBP offUpper)
    , CmpRR32 RAX RDX
    , Cmov32 CCG RDX RAX
    , Store32 (MBase RBP offUpper) RDX
    ]
  case xVal of
    Left k    -> emits [MovImm64 RCX k, Store64 (MIndex R12 RAX 8 0) RCX]
    Right RCX -> emits [Load64 RCX (MBase RSP stackTmp2), Store64 (MIndex R12 RAX 8 0) RCX]
    Right rx  -> emit (Store64 (MIndex R12 RAX 8 0) rx)
  case yVal of
    Left k    -> emits [MovImm64 RDX k, Store64 (MIndex R13 RAX 8 0) RDX]
    Right RDX -> emits [Load64 RDX (MBase RSP stackTmp1), Store64 (MIndex R13 RAX 8 0) RDX]
    Right ry  -> emit (Store64 (MIndex R13 RAX 8 0) ry)
  emits
    [ IncMem32 (MBase RBP offInUse)
    , BtsRI RAX 63
    ]

-- Emit an out-of-line cold stub calling fnName(s, site_depth, extraArgs...) -> [rsp+8] -> dstLoc.
emitColdStub :: Safepoint -> Loc -> Label -> Label -> String -> [Inst] -> Gen ()
emitColdStub sp dstLoc lblCold lblDone fnName argSetup = do
  plan <- gets cgPlan
  errRet <- gets cgErrReturn
  emitCold $
    [ LabelDef lblCold ]
    ++ flushForGC plan sp
    ++ [ MovRR RDI RBP
       , MovImm64 RSI (packSiteDepth sp)
       ]
    ++ argSetup
    ++ [ CallExt fnName
       , TestRR32 RAX RAX
       , Jcc CCNE errRet
       ]
    ++ reloadAfterGC plan sp
    ++ [ Load64 RAX (MBase RSP stackTempOut)
       , Jmp lblDone
       ]
  -- Note: lblDone immediately stores RAX into dstLoc!
  let _ = dstLoc
  pure ()

--------------------------------------------------------------------------------
-- Fused 2-operand primitives (P2Add, P2Monus, P2Mul, P2Lt, P2Eq, P2Divmod, P2Quot, P2Rem)
--------------------------------------------------------------------------------

genPrim2 :: Loc -> Prim2Op -> Int -> Int -> Safepoint -> Gen ()
genPrim2 dstLoc op a b sp = do
  lblCold <- freshLabel
  lblDone <- freshLabel
  aLoc <- locOf a
  bLoc <- locOf b

  case op of
    P2Add -> do
      emitLoad RAX aLoc
      emitLoad RCX bLoc
      emits
        [ MovRR RDX RAX
        , OrRR RDX RCX
        , Jcc CCS lblCold
        , AddRR RAX RCX
        , Jcc CCS lblCold         -- sum >= 2^63 -> 1-limb
        , LabelDef lblDone
        ]
      emitStore dstLoc RAX

    P2Monus -> do
      emitLoad RAX aLoc
      emitLoad RCX bLoc
      emits
        [ MovRR RDX RAX
        , OrRR RDX RCX
        , Jcc CCS lblCold
        , XorRR32 RDX RDX
        , SubRR RAX RCX
        , Cmov CCB RAX RDX        -- unsigned borrow -> 0
        , LabelDef lblDone
        ]
      emitStore dstLoc RAX

    P2Mul -> do
      emitLoad RAX aLoc
      emitLoad RCX bLoc
      emits
        [ MovRR RDX RAX
        , OrRR RDX RCX
        , Jcc CCS lblCold
        , MulR RCX                -- RDX:RAX = RAX * RCX; OF=1 iff RDX != 0
        , Jcc CCO lblCold
        , TestRR RAX RAX
        , Jcc CCS lblCold         -- product >= 2^63 -> 1-limb
        , LabelDef lblDone
        ]
      emitStore dstLoc RAX

    P2Lt -> do
      emitLoad RDX aLoc
      emitLoad RCX bLoc
      emits
        [ MovRR RAX RDX
        , OrRR RAX RCX
        , Jcc CCS lblCold
        , XorRR32 RAX RAX
        , CmpRR RDX RCX
        , SetCCAl CCB
        , LabelDef lblDone
        ]
      emitStore dstLoc RAX

    P2Eq -> do
      emitLoad RDX aLoc
      emitLoad RCX bLoc
      emits
        [ MovRR RAX RDX
        , OrRR RAX RCX
        , Jcc CCS lblCold
        , XorRR32 RAX RAX
        , CmpRR RDX RCX
        , SetCCAl CCE
        , LabelDef lblDone
        ]
      emitStore dstLoc RAX

    P2Quot -> do
      lblZero <- freshLabel
      emitLoad RAX aLoc
      emitLoad RCX bLoc
      emits
        [ MovRR RDX RAX
        , OrRR RDX RCX
        , Jcc CCS lblCold
        , TestRR RCX RCX
        , Jcc CCE lblZero
        , XorRR32 RDX RDX
        , DivR RCX                -- RAX = a / b
        , Jmp lblDone
        , LabelDef lblZero
        , XorRR32 RAX RAX
        , LabelDef lblDone
        ]
      emitStore dstLoc RAX

    P2Rem -> do
      emitLoad RAX aLoc
      emitLoad RCX bLoc
      emits
        [ MovRR RDX RAX
        , OrRR RDX RCX
        , Jcc CCS lblCold
        , TestRR RCX RCX
        , Jcc CCE lblDone         -- b == 0 -> rem = a (already in RAX!)
        , XorRR32 RDX RDX
        , DivR RCX                -- RDX = a % b
        , MovRR RAX RDX
        , LabelDef lblDone
        ]
      emitStore dstLoc RAX

    P2Divmod -> do
      lblAlloc <- freshLabel
      emitLoad RAX aLoc
      emitLoad RCX bLoc
      emits
        [ MovRR RDX RAX
        , OrRR RDX RCX
        , Jcc CCS lblCold
        , TestRR RCX RCX
        , Jcc CCE lblCold         -- b == 0 -> cons(0, a) via slow path
        , XorRR32 RDX RDX
        , DivR RCX                -- RAX = q, RDX = r
        , TestRR RAX RAX
        , Jcc CCNE lblAlloc
        , Lea RAX (MBase RDX 1)   -- q == 0 => cons(0, r) = r + 1 (< 2^63 since r < b < 2^63)
        , Jmp lblDone
        , LabelDef lblAlloc
        , MovRR RCX RAX           -- RCX = q, RDX = r
        ]
      emitInlineAllocPairWith (Right RCX) (Right RDX) lblCold
      emit (LabelDef lblDone)
      emitStore dstLoc RAX

  emitColdStub sp dstLoc lblCold lblDone "nl_x86_prim2"
    [ MovImm64 RDX (fromIntegral (prim2Code op))
    , Load64 RCX (frameMem a)
    , Load64 R8 (frameMem b)
    , Lea R9 (MBase RSP stackTempOut)
    ]

-- Two-player Tic-Tac-Toe with ASCII text graphics.
--
-- Boundary types for host binding generation (`newlang bindgen`):
--   newlang bindgen examples/tictactoe.nl --lang haskell -o examples/tictactoe-hs --name TicTacToe
--   newlang bindgen examples/tictactoe.nl --lang c       -o examples/tictactoe-c  --name tictactoe

data Input = Start | Play Nat | Quit | BadInput
data Action = Print Text | Prompt Text | Exit Nat
Output xs = List Action xs

-- Internal game state (not exported to hosts).
data Cell = Empty | MarkX | MarkO
data Player = TurnX | TurnO
data Status = Playing Player | Won Player | Draw
data Game = MkGame (List Cell) Status
data Notice = Ok | Taken | BadMove | Finished

emptyBoard = [Empty, Empty, Empty, Empty, Empty, Empty, Empty, Empty, Empty]
newGame = MkGame emptyBoard (Playing TurnX)

validState (MkGame b st) = Game (MkGame b st) && length b == 9
validState _ = 0

markOf TurnX = MarkX
markOf _ = MarkO

other TurnX = TurnO
other _ = TurnX

isMark MarkX MarkX = 1
isMark MarkO MarkO = 1
isMark _ _ = 0

cellAt _ [] = Empty
cellAt 1 (c : _) = c
cellAt n (_ : cs) = cellAt (n - 1) cs

placeAt _ _ [] = (0, [])
placeAt 1 m (Empty : cs) = (1, m : cs)
placeAt 1 _ (c : cs) = (0, c : cs)
placeAt n m (c : cs) =
  let r = placeAt (n - 1) m cs
  in (fst r, c : snd r)

boardFull [] = 1
boardFull (Empty : _) = 0
boardFull (_ : cs) = boardFull cs

winLines =
  [ (1, (2, 3)), (4, (5, 6)), (7, (8, 9))
  , (1, (4, 7)), (2, (5, 8)), (3, (6, 9))
  , (1, (5, 9)), (3, (5, 7))
  ]

hasWon _ _ [] = 0
hasWon m b ((x, (y, z)) : ls) =
  if isMark m (cellAt x b) && isMark m (cellAt y b) && isMark m (cellAt z b)
    then 1
    else hasWon m b ls
hasWon m b (_ : ls) = hasWon m b ls

cellChar MarkX _ = 88
cellChar MarkO _ = 79
cellChar _ d = d

renderCells [] _ rest = rest
renderCells (c : cs) idx rest =
  let ch = cellChar c (48 + idx)
      after = renderCells cs (idx + 1) rest
  in if idx == 3 || idx == 6
       then 32 : ch : 10 : append "---+---+---\n" after
       else if idx == 9
         then 32 : ch : 10 : after
         else 32 : ch : 32 : 124 : after

turnMsg TurnX = "Player X's turn (1-9, 0=new, q=quit): "
turnMsg _ = "Player O's turn (1-9, 0=new, q=quit): "

statusMsg (Playing p) = turnMsg p
statusMsg (Won TurnX) = "Player X wins! Enter 0 for a new game, q to quit: "
statusMsg (Won _) = "Player O wins! Enter 0 for a new game, q to quit: "
statusMsg _ = "Draw! Enter 0 for a new game, q to quit: "

noticePrefix Taken = "Square taken! "
noticePrefix BadMove = "Enter 1-9 (0=new, q=quit). "
noticePrefix Finished = "Game over! "
noticePrefix _ = ""

renderActions (MkGame b st) note =
  [ Print (10 : renderCells b 1 "\n")
  , Prompt (append (noticePrefix note) (statusMsg st))
  ]
renderActions _ _ = []

play (MkGame b st) pos =
  if pos == 0 then (newGame, Ok)
  else if pos > 9 then (MkGame b st, BadMove)
  else case st of
    Playing p ->
      let m = markOf p
          placed = placeAt pos m b
          b' = snd placed
      in if fst placed
           then if hasWon m b' winLines then (MkGame b' (Won p), Ok)
                else if boardFull b' then (MkGame b' Draw, Ok)
                else (MkGame b' (Playing (other p)), Ok)
           else (MkGame b st, Taken)
    _ -> (MkGame b st, Finished)
play g _ = (g, BadMove)

handle g Start = (newGame, renderActions newGame Ok)
handle g (Play pos) =
  let res = if Nat pos then play g pos else (g, BadMove)
  in (fst res, renderActions (fst res) (snd res))
handle g Quit = (g, [Print "Goodbye!\n", Exit 0])
handle g _ = (g, renderActions g BadMove)

step (_, (s, i)) =
  let g = if validState s then s else newGame
  in handle g i

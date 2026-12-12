-- input: 5
-- output: (1, 5)
-- input: 3
-- output: (2, 8)
-- input: 8
-- output: (3, 16)
-- input: (1, 2)
-- output: 0
-- input: 4
-- output: (1, 4)
-- Tree recursion with fuel from threaded size bounds (11.2, 11.7), two
-- non-tail calls per node, and data contracts (9.3).
data Tree = Leaf | Node Tree Nat Tree

size :: Tree -> Nat
size Leaf = 0
size (Node l _ r) = 1 + size l + size r

total :: Tree -> Nat
total Leaf = 0
total (Node l v r) = total l + v + total r

insert :: Nat -> Tree -> Tree
insert x Leaf = Node Leaf x Leaf
insert x (Node l v r) =
  if x < v then Node (insert x l) v r else Node l v (insert x r)

step (_, (s, i)) =
  let t = if Tree s then s else Leaf
  in if Nat i
       then let t' = insert i t in (t', (size t', total t'))
       else (Leaf, 0)

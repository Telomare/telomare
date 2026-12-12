-- Tree recursion: fuel comes from the size of the input (spec 11.2, 11.7).
data Tree = Leaf | Node Tree Nat Tree

size :: Tree -> Nat
size Leaf = 0
size (Node l _ r) = 1 + size l + size r

insert :: Nat -> Tree -> Tree
insert x Leaf = Node Leaf x Leaf
insert x (Node l v r) =
  if x < v then Node (insert x l) v r else Node l v (insert x r)

-- The state is a search tree; each input number is inserted into it.
-- The first state is 0 (8.3), and anything else that is not a tree resets.
step (_, (s, i)) =
  let t = if Tree s then s else Leaf
  in if Nat i
       then let t' = insert i t in (t', size t')
       else (Leaf, 0)

# The uncompressed mask algebra used in structural recursion analysis.
import ./Budget.bend as B
import ./Charges.bend as C

type Path is Data:
  Here{}
  Left{+p: Path}
  Right{+p: Path}

type Mask is Data:
  All{+k: B.Count}
  Node{+k: B.Count, +l: Mask, +r: Mask}

type Mode is Data:
  Together{}
  Alternative{}

def larger(a: B.Count, b: B.Count) -> B.Count:
  match a b:
    case B.None{} y:
      y
    case B.Next{x} B.None{}:
      B.Next{x}
    case B.Next{x} B.Next{y}:
      B.Next{larger(x,y)}

def join(mode: Mode, a: B.Count, b: B.Count) -> B.Count:
  match mode:
    case Together{}:
      C.plus(a,b)
    case Alternative{}:
      larger(a,b)

def weight(m: Mask, p: Path) -> B.Count:
  match m:
    case All{k}:
      k
    case Node{k,l,r}:
      match p:
        case Here{}:
          k
        case Left{q}:
          weight(l,q)
        case Right{q}:
          weight(r,q)

def merge(+mode: Mode, +a: Mask, +b: Mask) -> Mask:
  match a b:
    case All{x} All{y}:
      All{join(mode,x,y)}
    case All{x} Node{y,l,r}:
      Node{join(mode,x,y), merge(mode,a,l), merge(mode,a,r)}
    case Node{x,l,r} All{y}:
      Node{join(mode,x,y), merge(mode,l,b), merge(mode,r,b)}
    case Node{x,l,r} Node{y,u,v}:
      Node{join(mode,x,y), merge(mode,l,u), merge(mode,r,v)}

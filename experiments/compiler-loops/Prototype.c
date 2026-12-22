/* Experimental stagevm interpreter adapted to read the same scheduled
   bodies as Arena.c. Trusted study files only, with assertions enabled.
   This preserves its cached lengths, 128-bit arithmetic and copying GC. */
#include "newlang_arena.h"
#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
typedef uint64_t V;
typedef unsigned __int128 Num;
typedef struct {
  V a, b;
  Num len;
} Cell;
typedef struct {
  uint32_t op, d, a, b, h;
} Op;
typedef struct {
  Op *inst;
  V *slot;
  uint32_t n, m, r, active, id;
  V ticks;
} Fn;
static Fn *functions;
static Fn **ids;
static uint32_t count, root;
static Cell *heap, *copy;
static V size, old, cut, filled, limit, allocs;
static time_t begun;
#define CAP 480000000ull
#define CHUNK 10000000ull
#define REF (1ull << 63)
#define BIG (UINT64_MAX - 2)
#define MOVED (UINT64_MAX - 1)
#define CELL(x) heap[(x) & ~REF]
static inline V lift(V x) {
  if (x < REF + cut)
    return x;
  Cell *p = &CELL(x);
  if (p->a == MOVED)
    return p->b;
  assert(filled < CAP);
  copy[filled] = *p;
  p->a = MOVED;
  return p->b = REF + filled++;
}
static void collect() {
  int full = old > limit;
  cut = full ? 0 : old;
  copy = calloc(CAP, sizeof(Cell));
  assert(copy);
  filled = cut;
  for (unsigned i = 0; i < count; i++) {
    Fn *f = functions + i;
    if (f->active) {
      for (unsigned j = 0; j < f->m; j++)
        f->slot[j] = lift(f->slot[j]);
    } else
      memset(f->slot, 0, f->m * sizeof(V));
  }
  for (V i = cut; i < filled; i++) {
    Cell *c = copy + i;
    if (c->a != BIG) {
      c->a = lift(c->a);
      c->b = lift(c->b);
    }
  }
  if (full) {
    free(heap);
    heap = copy;
    limit = filled + 50000000;
  } else {
    memcpy(heap + cut, copy + cut, (filled - cut) * sizeof(Cell));
    free(copy);
  }
  allocs += size - old;
  old = size = filled;
  static long elapsed;
  if (time(0) - begun >= elapsed + 15) {
    elapsed = time(0) - begun;
    fprintf(stderr, "%ld sec allocated %luM live %luM %s\n", elapsed,
            allocs / 1000000, old / 1000000, full ? "full" : "");
  }
}
static inline int nat(V v) { return v < REF || CELL(v).a == BIG; }
static inline Num len(V x) { return x < REF ? x : CELL(x).len; }
static inline V num(Num x) {
  if (x < REF)
    return x;
  assert(size < CAP);
  heap[size] = (Cell){BIG, 0, x};
  return REF + size++;
}
static inline V pair(V a, V b) {
  Num n = len(b) + 1;
  assert(n != 0);
  if (!a && nat(b))
    return num(n);
  assert(size < CAP);
  heap[size] = (Cell){a, b, n};
  return REF + size++;
}
static inline V fst(V x) { return nat(x) ? 0 : CELL(x).a; }
static inline V snd(V x) {
  return x < REF ? (x ? x - 1 : 0)
                 : (CELL(x).a == BIG ? num(len(x) - 1) : CELL(x).b);
}
static inline V drop(V x, Num n) {
  if (n >= len(x))
    return 0;
  while (n && !nat(x)) {
    x = snd(x);
    --n;
  }
  return n ? num(len(x) - n) : x;
}
static inline V prim(int op, V x) {
  V a = fst(x), b = snd(x);
  Num m = len(a), n = len(b), q, t;
  switch (op) {
  case 10:
    if (nat(a)) {
      assert(m + n >= m);
      return num(m + n);
    }
    while (n) {
      a = pair(0, a);
      --n;
    }
    return a;
  case 11:
    return drop(a, n);
  case 12:
    assert(!__builtin_mul_overflow(m, n, &t));
    return num(t);
  case 13:
    return m < n;
  case 14:
    return m == n;
  case 15:
    q = n ? m / n : 0;
    return pair(num(q), drop(a, q * n));
  default:
    abort();
  }
}
static V eval(Fn *f, Num fuel, V input, int top) {
  assert(!f->active);
  f->active = 1;
  V *r = f->slot;
  Op *end = f->inst + f->n;
  while (fuel) {
    r[0] = input;
    if (size > old + CHUNK)
      collect();
    ++f->ticks;
    Op *p = f->inst;
    while (p != end) {
      switch (p->op) {
      case 0:
        r[p->d] = 0;
        break;
      case 1:
        r[p->d] = fst(r[p->a]);
        break;
      case 2:
        r[p->d] = snd(r[p->a]);
        break;
      case 3:
        r[p->d] = pair(r[p->a], r[p->b]);
        break;
      case 4:
        r[p->d] = eval(ids[p->h], len(r[p->a]), r[p->b], 0);
        ++p;
        break;
      case 5:
        if (r[p->a]) {
          p += p->b;
          continue;
        }
        break;
      case 6:
        r[p->d] = r[p->a];
        p += p->b;
        continue;
      default:
        if (p->op == 10 &&
            len(fst(r[p->a])) + len(snd(r[p->a])) < len(fst(r[p->a]))) {
          fprintf(stderr, "overflow at %d %ld %lu + %lu\n", f->id, p - f->inst,
                  (V)(len(fst(r[p->a])) >> 64), (V)(len(snd(r[p->a])) >> 64));
          for (unsigned i = 0; i < count; i++)
            if (functions[i].active)
              fprintf(stderr, "frame %d %lu\n", functions[i].id,
                      functions[i].ticks);
          exit(1);
        }
        r[p->d] = prim(p->op, r[p->a]);
        break;
      }
      ++p;
    }
    V out = r[f->r];
    if (top) {
      input = out;
      break;
    }
    input = snd(out);
    if (!fst(out))
      break;
    --fuel;
  }
  f->active = 0;
  return input;
}
/* Recover the prototype's compact opcodes. The slot following a shared
   call is reserved for the arena's back edge and skipped by both VMs. */
static void readops(char *path) {
  FILE *f = fopen(path, "rb");
  uint32_t hdr[2], h[6];
  assert(f && fread(hdr, sizeof hdr, 1, f) == 1);
  root = hdr[0];
  count = hdr[1];
  functions = calloc(count, sizeof(Fn));
  ids = calloc(root + 1, sizeof(Fn *));
  for (unsigned i = 0; i < count; i++) {
    assert(fread(h, sizeof h, 1, f) == 1 && h[0] <= root);
    assert(fseek(f, h[4] + h[5], SEEK_CUR) == 0);
    Fn *b = functions + i;
    ids[h[0]] = b;
    b->id = h[0];
    b->m = h[1];
    b->n = h[3] - 1;
    b->inst = calloc(b->n + 1, sizeof(Op));
    b->slot = calloc(b->m, sizeof(V));
    for (unsigned j = 0; j <= b->n; j++) {
      nl_instr p;
      assert(fread(&p, sizeof p, 1, f) == 1);
      Op *o = b->inst + j;
      switch (p.op) {
      case NL_OP_HALT:
        if (j == b->n)
          b->r = p.a;
        break;
      case NL_OP_SET_ZERO:
      case NL_OP_GET_LEFT:
      case NL_OP_GET_RIGHT:
      case NL_OP_MAKE_PAIR:
        *o = (Op){p.op - 1, p.a, p.b, p.c, 0};
        break;
      case NL_OP_COMPUTE:
        *o = (Op){10 + p.prim, p.a, p.b, 0, 0};
        break;
      case NL_OP_TEST:
        *o = (Op){5, 0, p.a, p.b - j, 0};
        break;
      case NL_OP_MOVE:
        *o = (Op){6, p.a, p.b, p.c - j, 0};
        break;
      case 10:
        *o = (Op){4, p.d, p.b, p.c, p.a};
        break;
      default:
        abort();
      }
    }
  }
  fclose(f);
}
static V readval(FILE *f) {
  V head, rev = 0;
  for (;;) {
    assert(fread(&head, 8, 1, f) == 1);
    if (head != UINT64_MAX)
      break;
    V a = readval(f);
    rev = pair(a, rev);
  }
  while (rev) {
    head = pair(fst(rev), head);
    rev = snd(rev);
  }
  return head;
}
static void writeval(FILE *f, V x) {
  while (!nat(x)) {
    V tag = UINT64_MAX;
    fwrite(&tag, 8, 1, f);
    writeval(f, fst(x));
    x = snd(x);
  }
  assert(x < REF);
  fwrite(&x, 8, 1, f);
}
static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec * 1e-9;
}
int main(int argc, char **argv) {
  assert(argc == 3);
  readops(argv[1]);
  heap = calloc(CAP, sizeof(Cell));
  assert(heap);
  limit = 20000000;
  FILE *f = fopen(argv[2], "rb");
  assert(f);
  V x = readval(f);
  fclose(f);
  begun = time(0);
  double start = now();
  V y = eval(ids[root], 1, x, 1);
  fprintf(stderr, "execute %.6f s\n", now() - start);
  writeval(stdout, y);
}

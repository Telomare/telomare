/* C99 arena and host services for native programs. */
#if defined(__linux__) && !defined(_DEFAULT_SOURCE)
#define _DEFAULT_SOURCE /* madvise */
#endif
#include "newlang_arena.h"

#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#if defined(__linux__)
#include <sys/mman.h>
#endif

/* Where an allocation happens. A native call site is nonnegative. Hosts
   use a negative kind and never collect during an allocation. The extra
   roots stay in the helper's frame so that this fits in two registers. */
enum { CTX_FINISHED = -3, CTX_LOADING = -2, CTX_STAGING = -1 };

typedef struct {
  int32_t site;
  int32_t extra_count;
  const nl_val *extra;
} nl_ctx;
typedef char nl_chk_ctx[(sizeof(nl_ctx) <= 16) ? 1 : -1];

#if defined(__GNUC__)
#define NL_COLD __attribute__((noinline, cold))
#else
#define NL_COLD
#endif

typedef enum {
  BANK_A = 0,
  BANK_B = 1,
  BANK_C = 2,
  BANK_D = 3
} nl_bank;

typedef struct nl_chunk {
  struct nl_chunk *next;
  size_t cap;
  size_t used;
  uint64_t align_pad;
  unsigned char data[1];
} nl_chunk;

#ifndef NL_BLOCK_SHIFT
#define NL_BLOCK_SHIFT 13
#endif
enum { NL_TASK_ARGS = 16 };

typedef struct nl_caller {
  const struct nl_caller *parent;
  const nl_native_program *program;
  nl_val *frame;
  int32_t site;
  const nl_val *inner; /* the native stack of code from version 5 compilers */
} nl_caller;

/* A fork that has not joined yet, written by generated code. The debit
   clock turns the oldest one into a task. Word holds the target in its low
   26 bits, then the argument count, then whether the target is internal. */
typedef struct {
  struct nl_task *task;
  uint64_t level, word;
  const nl_val *frame;
  nl_val args[NL_TASK_ARGS];
} nl_fork;
typedef char nl_chk_fork[(sizeof(nl_fork) == 160 && offsetof(nl_fork, args) == 32) ? 1 : -1];

/* One task's own debits, leaving out every task it has joined. Its forks
   start at base, and those below next are already tasks. A record of
   level zero below base ends the walk back to an outer fork. */
typedef struct {
  int64_t start, joined, beat, counted;
  size_t base, next;
} nl_turn;

/* The meter calls this when it runs out. It passes RAX through. */
typedef struct {
  nl_val value;
  uint64_t status;
} nl_beat;

/* The arena is divided into equal blocks. Each is unclaimed or belongs to
   one heap. A stamp orders its last claim among those claims and the
   starts of tasks. Free holds the first free run while no heap is
   filling the block, or -1 once it is released. Next links the blocks of
   one list. A sized block has cells whose memo keeps their logical size. */
typedef struct {
  pthread_mutex_t lock;
  int shift;
  int32_t count, high, released, available; /* high blocks have been claimed */
  int32_t *next, *free;
  uint8_t *sized;
  uint64_t *stamp, clock;
} nl_blocks;

typedef struct {
  int32_t first, last;
} nl_run;

typedef struct {
  int32_t first, last;
} nl_list;

/* The blocks a thread fills while it runs a task, along with those of the
   tasks it has joined. Values are immutable, so a cell only refers to older
   ones. Everything a task can reach is therefore in a block claimed before
   it started or in one of its own. It can mark and sweep its own blocks
   while its ancestors and descendants run, as long as it keeps the
   arguments of its unjoined tasks. */
typedef struct {
  uint64_t start;
  int32_t current;    /* its first run lies between vm.next_free and vm.upper */
  int32_t run;        /* the next one, or zero */
  nl_list open, full; /* with and without free cells */
  int32_t held;       /* blocks */
  bool stale;         /* collect before claiming another block */
  int32_t base;       /* cells in use at the last collection */
  int32_t marked, settled; /* cells still marked; as of the last full trace */
  int64_t made;       /* cells allocated before then */
  int32_t collections;
} nl_heap;

struct nl_session {
  /* Fixed ABI prefix accessed directly by compiled x86-64 machine code. */
  nl_vm_state vm;
  int32_t parallel;
  uint32_t jobs;
  nl_val taken;
  /* Pending native continuations. Generated code pushes and pops whole
     frames between frames and frames_end. Each job has its own. */
  nl_val *frames_top, *frames_end;
  /* Objects from version 3 compilers read this count before each fork.
     It stays zero, so they never offer work. */
  const unsigned *wanted;
  /* Generated code counts nested forks and pushes a record for each one
     while there is room. Offered is the level of the top record. A
     session that runs alone has no room. */
  uint64_t level, offered;
  nl_fork *fork_top, *fork_end;
  nl_beat (*meter)(struct nl_session *, nl_val);
  int64_t credits; /* beyond the ones left until the next beat */
  nl_val *frames;
  struct nl_pool *pool;
  nl_turn turn;
  nl_fork *forks;
  size_t fork_cap;
  unsigned outstanding, task_depth; /* unjoined tasks; ancestors of this one */
  nl_val *frame_end;
  nl_blocks *blocks;
  nl_heap heap;
  nl_parallel_stats stats;

  int32_t slots;
  const nl_native_program *module, *active;
  const nl_caller *caller;
  unsigned call_depth;
  /* Code from version 5 compilers numbers its sites across the module. Its
     routines leave their call records on the native stack. Inner is the
     innermost one at a helper call, and outer where dispatch resumes. */
  bool direct;
  const nl_val *inner, *outer;

  nl_limits limits;

  uint8_t *marks;  /* [cap + 1], 1-indexed */
  nl_val *stack;   /* [cap + 1], 1-indexed */
  nl_val *memo;    /* [cap + 1], 1-indexed */
  /* Edges into every cell of the committed state, and the free runs filled
     since the commit. Both are only valid while indexed_live is positive. */
  uint32_t *refs;
  nl_run *runs;
  int32_t indexed_live, ref_limit, run_count, run_cap;
  bool native_counts; /* memo and marks hold sizes during native execution */

  /* 4 arithmetic scratch banks, base 2^32 little-endian, 2*bank_words digits each. */
  int32_t bank_cap;
  uint32_t *banks;
  int32_t bank_len[4];

  /* Committed state and size annotation, plus pending commit during output decode. */
  nl_val state;
  nl_val state_size;
  nl_val pending_state;
  nl_val pending_size;

  bool stream_reserve;
  /* A directly supplied input may share pairs differently in the two
     sessions. Its descendants can survive until the next reseed. */
  bool direct_state, pending_direct;
  /* An immediate payload bound travels with the committed state.
     Zero means no usable bound. Neither field is an arena root. */
  uint64_t state_bound, pending_bound;

  /* Decode bump arena for C outputs. */
  nl_chunk *decode_chunks;
};

/* Compile-time ABI offset checks matching Backend.X86.Codegen. */
typedef char nl_chk_vm_prefix[(offsetof(struct nl_session, vm) == 0) ? 1 : -1];
typedef char nl_chk_parallel[(offsetof(struct nl_session, parallel) == 56) ? 1 : -1];
typedef char nl_chk_jobs[(offsetof(struct nl_session, jobs) == 60) ? 1 : -1];
typedef char nl_chk_taken[(offsetof(struct nl_session, taken) == 64) ? 1 : -1];
typedef char nl_chk_frames[(offsetof(struct nl_session, frames_top) == 72 &&
                            offsetof(struct nl_session, frames_end) == 80) ? 1 : -1];
typedef char nl_chk_forks[(offsetof(struct nl_session, wanted) == 88 &&
                           offsetof(struct nl_session, level) == 96 &&
                           offsetof(struct nl_session, offered) == 104 &&
                           offsetof(struct nl_session, fork_top) == 112 &&
                           offsetof(struct nl_session, fork_end) == 120 &&
                           offsetof(struct nl_session, meter) == 128) ? 1 : -1];
typedef char nl_chk_off_first[(offsetof(nl_vm_state, first) == 0) ? 1 : -1];
typedef char nl_chk_off_second[(offsetof(nl_vm_state, second) == 8) ? 1 : -1];
typedef char nl_chk_off_frame[(offsetof(nl_vm_state, frame) == 16) ? 1 : -1];
typedef char nl_chk_off_insns[(offsetof(nl_vm_state, instructions) == 32) ? 1 : -1];
typedef char nl_chk_off_nfree[(offsetof(nl_vm_state, next_free) == 40) ? 1 : -1];
typedef char nl_chk_off_upper[(offsetof(nl_vm_state, upper) == 44) ? 1 : -1];
typedef char nl_chk_off_inuse[(offsetof(nl_vm_state, in_use) == 48) ? 1 : -1];
typedef char nl_chk_off_cap[(offsetof(nl_vm_state, cap) == 52) ? 1 : -1];
typedef char nl_chk_np_slots[(offsetof(nl_native_program, slots) == 0) ? 1 : -1];
typedef char nl_chk_np_sites[(offsetof(nl_native_program, sites) == 4) ? 1 : -1];
typedef char nl_chk_np_count[(offsetof(nl_native_program, body_count) == 12) ? 1 : -1];
typedef char nl_chk_np_bmap[(offsetof(nl_native_program, bitmap) == 16) ? 1 : -1];
typedef char nl_chk_np_disp[(offsetof(nl_native_program, dispatch) == 32) ? 1 : -1];
typedef char nl_chk_np_size[(sizeof(nl_native_program) == 40) ? 1 : -1];

static inline int32_t addr_of(nl_val v) {
  return (int32_t)(v & NL_ADDR_MASK);
}

static inline bool is_ordinary(nl_val v) {
  return v >= NL_PAIR_TAG && v < NL_LIMB_TAG;
}

nl_limits nl_default_limits(void) {
  nl_limits l;
  l.cells = 65536;
  l.bank_words = 256;
  l.instructions = 2000000;
  l.stack = 0;
  return l;
}

const char *nl_status_name(nl_status st) {
  switch (st) {
    case NL_OK: return "OK";
    case NL_ERR_INVALID_ARG: return "InvalidArg";
    case NL_ERR_INVALID_CAPACITY: return "InvalidCapacity";
    case NL_ERR_OOM: return "OutOfMemory";
    case NL_ERR_INPUT_TOO_LARGE: return "InputTooLarge";
    case NL_ERR_EXHAUSTED: return "Exhausted";
    case NL_ERR_SCRATCH_EXHAUSTED: return "ScratchExhausted";
    case NL_ERR_INSTRUCTION_LIMIT: return "InstructionLimit";
    case NL_ERR_DECODE: return "DecodeError";
    case NL_ERR_INVALID_SYNTAX: return "InvalidSyntax";
    case NL_ERR_INPUT_LIMIT: return "InputLimit";
    case NL_ERR_PARSE_STACK_FULL: return "ParseStackFull";
    case NL_ERR_OUTPUT_LIMIT: return "OutputLimit";
    case NL_ERR_STACK_EXHAUSTED: return "StackExhausted";
    default: return "UnknownError";
  }
}

/* --- Decode bump arena --- */

static void decode_reset(nl_session *s) {
  nl_chunk *c = s->decode_chunks;
  while (c) {
    nl_chunk *next = c->next;
    free(c);
    c = next;
  }
  s->decode_chunks = NULL;
}

void *nl_decode_alloc(nl_session *s, size_t bytes) {
  if (!s) return NULL;
  if (bytes == 0) bytes = 1;
  size_t aligned = (bytes + 7U) & ~(size_t)7U;
  nl_chunk *c = s->decode_chunks;
  if (!c || c->cap - c->used < aligned) {
    size_t cap = aligned > 4096U ? aligned : 4096U;
    c = (nl_chunk *)malloc(offsetof(nl_chunk, data) + cap);
    if (!c) return NULL;
    c->next = s->decode_chunks;
    c->cap = cap;
    c->used = 0;
    s->decode_chunks = c;
  }
  void *ptr = c->data + c->used;
  c->used += aligned;
  return ptr;
}

/* --- Multi-word arithmetic scratch banks (base 2^32, little-endian) --- */

static inline uint32_t *bank_ptr(nl_session *s, nl_bank b) {
  return s->banks + (size_t)b * (size_t)s->bank_cap;
}

static nl_status bank_reserve(nl_session *s, nl_bank b, int32_t n) {
  int32_t lim = (b == BANK_C) ? (2 * s->bank_cap) : s->bank_cap;
  return (n > lim) ? NL_ERR_SCRATCH_EXHAUSTED : NL_OK;
}

static void bank_trim(nl_session *s, nl_bank b, int32_t n) {
  uint32_t *p = bank_ptr(s, b);
  while (n > 0 && p[n - 1] == 0) n--;
  s->bank_len[b] = n;
}

static nl_status load_bank(nl_session *s, nl_bank b, nl_val v) {
  if (v < NL_PAIR_TAG) {
    nl_status st = bank_reserve(s, b, 2);
    if (st != NL_OK) return st;
    uint32_t *p = bank_ptr(s, b);
    p[0] = (uint32_t)(v & 0xffffffffULL);
    p[1] = (uint32_t)(v >> 32);
    bank_trim(s, b, 2);
    return NL_OK;
  }
  int32_t n = 0;
  for (nl_val cur = v; cur != 0; cur = s->vm.second[addr_of(cur)]) n++;
  nl_status st = bank_reserve(s, b, 2 * n);
  if (st != NL_OK) return st;
  uint32_t *p = bank_ptr(s, b);
  nl_val cur = v;
  for (int32_t i = n; i > 0; i--) {
    int32_t a = addr_of(cur);
    uint64_t x = s->vm.first[a];
    p[2 * i - 2] = (uint32_t)(x & 0xffffffffULL);
    p[2 * i - 1] = (uint32_t)(x >> 32);
    cur = s->vm.second[a];
  }
  bank_trim(s, b, 2 * n);
  return NL_OK;
}

static bool bank_tiny(const nl_session *s, nl_bank b, uint64_t *out) {
  int32_t n = s->bank_len[b];
  if (n > 2) return false;
  const uint32_t *p = s->banks + (size_t)b * (size_t)s->bank_cap;
  uint64_t lo = (n >= 1) ? p[0] : 0;
  uint64_t hi = (n >= 2) ? p[1] : 0;
  *out = (hi << 32) | lo;
  return true;
}

static int bank_compare(const nl_session *s, nl_bank x, nl_bank y) {
  int32_t nx = s->bank_len[x];
  int32_t ny = s->bank_len[y];
  if (nx != ny) return (nx < ny) ? -1 : 1;
  const uint32_t *px = s->banks + (size_t)x * (size_t)s->bank_cap;
  const uint32_t *py = s->banks + (size_t)y * (size_t)s->bank_cap;
  for (int32_t i = nx; i > 0; i--) {
    if (px[i - 1] != py[i - 1]) return (px[i - 1] < py[i - 1]) ? -1 : 1;
  }
  return 0;
}

static nl_status bank_increment(nl_session *s, nl_bank b, uint64_t k) {
  int32_t n = s->bank_len[b];
  uint32_t *p = bank_ptr(s, b);
  int32_t i = 0;
  uint64_t carry = k;
  while (carry != 0) {
    nl_status st = bank_reserve(s, b, i + 1);
    if (st != NL_OK) return st;
    uint64_t x = (i < n) ? p[i] : 0;
    uint64_t sum = x + (carry & 0xffffffffULL);
    p[i] = (uint32_t)(sum & 0xffffffffULL);
    if (i >= n) {
      n = i + 1;
      s->bank_len[b] = n;
    }
    carry = (carry >> 32) + (sum >> 32);
    i++;
  }
  return NL_OK;
}

static void bank_decrement(nl_session *s, nl_bank b) {
  int32_t n = s->bank_len[b];
  if (n == 0) return;
  uint32_t *p = bank_ptr(s, b);
  for (int32_t i = 0; i < n; i++) {
    uint32_t v = p[i];
    p[i] = v - 1U;
    if (v != 0) break;
  }
  bank_trim(s, b, n);
}

static nl_status bank_add(nl_session *s, nl_bank x, nl_bank y) {
  int32_t nx = s->bank_len[x];
  int32_t ny = s->bank_len[y];
  int32_t n = (nx > ny) ? nx : ny;
  nl_status st = bank_reserve(s, x, n);
  if (st != NL_OK) return st;
  uint32_t *px = bank_ptr(s, x);
  const uint32_t *py = bank_ptr(s, y);
  uint64_t carry = 0;
  for (int32_t i = 0; i < n; i++) {
    uint64_t a = (i < nx) ? px[i] : 0;
    uint64_t b = (i < ny) ? py[i] : 0;
    uint64_t sum = a + b + carry;
    px[i] = (uint32_t)(sum & 0xffffffffULL);
    carry = sum >> 32;
  }
  if (carry != 0) {
    st = bank_reserve(s, x, n + 1);
    if (st != NL_OK) return st;
    px[n] = (uint32_t)carry;
    s->bank_len[x] = n + 1;
  } else {
    s->bank_len[x] = n;
  }
  return NL_OK;
}

static void bank_subtract(nl_session *s, nl_bank x, nl_bank y) {
  int32_t nx = s->bank_len[x];
  int32_t ny = s->bank_len[y];
  if (nx < ny) {
    s->bank_len[x] = 0;
    return;
  }
  uint32_t *px = bank_ptr(s, x);
  const uint32_t *py = bank_ptr(s, y);
  uint64_t borrow = 0;
  for (int32_t i = 0; i < nx; i++) {
    uint64_t a = px[i];
    uint64_t b = (i < ny) ? py[i] : 0;
    uint64_t sub = b + borrow;
    px[i] = (uint32_t)((a - sub) & 0xffffffffULL);
    borrow = (a < sub) ? 1ULL : 0ULL;
  }
  if (borrow != 0) s->bank_len[x] = 0;
  else bank_trim(s, x, nx);
}

static void bank_multiply(nl_session *s) {
  int32_t nx = s->bank_len[BANK_A];
  int32_t ny = s->bank_len[BANK_B];
  s->bank_len[BANK_D] = 0;
  if (nx == 0 || ny == 0) {
    s->bank_len[BANK_C] = 0;
    return;
  }
  const uint32_t *pa = bank_ptr(s, BANK_A);
  const uint32_t *pb = bank_ptr(s, BANK_B);
  uint32_t *pc = bank_ptr(s, BANK_C);
  memset(pc, 0, (size_t)(nx + ny) * sizeof(uint32_t));
  for (int32_t i = 0; i < nx; i++) {
    uint64_t a = pa[i];
    uint64_t carry = 0;
    for (int32_t j = 0; j < ny; j++) {
      uint64_t prod = a * (uint64_t)pb[j] + (uint64_t)pc[i + j] + carry;
      pc[i + j] = (uint32_t)(prod & 0xffffffffULL);
      carry = prod >> 32;
    }
    pc[i + ny] = (uint32_t)carry;
  }
  bank_trim(s, BANK_C, nx + ny);
}

static int clz32(uint32_t x) {
  int n = 0;
  if (x == 0) return 32;
  while ((x & 0x80000000U) == 0) {
    n++;
    x <<= 1;
  }
  return n;
}

/* Precondition: A >= B > 0. Quotient in C, remainder in D. Preserves A and B. */
static void bank_divide(nl_session *s) {
  int32_t n = s->bank_len[BANK_A];
  int32_t m = s->bank_len[BANK_B];
  const uint32_t *pa = bank_ptr(s, BANK_A);
  const uint32_t *pb = bank_ptr(s, BANK_B);
  uint32_t *pc = bank_ptr(s, BANK_C);
  uint32_t *pd = bank_ptr(s, BANK_D);
  uint64_t top = pb[m - 1];
  if (m == 1) {
    uint64_t r = 0;
    for (int32_t i = n; i > 0; i--) {
      uint64_t num = (r << 32) | pa[i - 1];
      pc[i - 1] = (uint32_t)(num / top);
      r = num % top;
    }
    pd[0] = (uint32_t)r;
    bank_trim(s, BANK_D, 1);
    bank_trim(s, BANK_C, n);
    return;
  }
  memcpy(pd, pa, (size_t)n * sizeof(uint32_t));
  uint64_t second = pb[m - 2];
  int sh = clz32((uint32_t)top);
  uint64_t divisor = (sh == 0) ? top : ((top << sh) | (second >> (32 - sh)));
  for (int32_t j = n - m; j >= 0; j--) {
    uint64_t hi = (j + m < n) ? pd[j + m] : 0;
    uint64_t mid = pd[j + m - 1];
    uint64_t lo = pd[j + m - 2];
    uint64_t prefix = (sh == 0) ? ((hi << 32) | mid)
                                : ((((hi << 32) | mid) << sh) | (lo >> (32 - sh)));
    uint64_t q = prefix / divisor;
    if (q > 0xffffffffULL) q = 0xffffffffULL;
    uint64_t carry = 0;
    for (int32_t i = 0; i < m; i++) {
      uint64_t z = (uint64_t)pb[i] * q + carry;
      uint64_t zlo = z & 0xffffffffULL;
      uint64_t a = pd[j + i];
      pd[j + i] = (uint32_t)((a - zlo) & 0xffffffffULL);
      carry = (z >> 32) + (a < zlo ? 1ULL : 0ULL);
    }
    int64_t debt = (int64_t)carry - (int64_t)hi;
    while (debt > 0) {
      uint64_t add_c = 0;
      for (int32_t i = 0; i < m; i++) {
        uint64_t z = (uint64_t)pd[j + i] + (uint64_t)pb[i] + add_c;
        pd[j + i] = (uint32_t)(z & 0xffffffffULL);
        add_c = z >> 32;
      }
      q--;
      debt -= (int64_t)add_c;
    }
    pc[j] = (uint32_t)q;
  }
  bank_trim(s, BANK_C, n - m + 1);
  bank_trim(s, BANK_D, m);
}

/* --- Garbage collection --- */

/* The first cell of a free run stores its last cell and the start of the
   next run in its block. The others are untouched, so an arena only
   touches the pages it has filled. */
static inline void set_run(nl_session *s, int32_t first, int32_t last, int32_t next) {
  s->vm.first[first] = (nl_val)last;
  s->vm.second[first] = (nl_val)next;
}

static inline void fill_run(nl_session *s, int32_t first, int32_t last, int32_t next) {
  s->vm.next_free = first;
  s->vm.upper = last;
  s->heap.run = next;
}

/* A small commit visits the cells allocated since the last one. They are
   the runs filled since then, up to the next free cell. */
static void note_run(nl_session *s) {
  if (!s->indexed_live) return;
  if (s->run_count == s->run_cap) {
    int32_t room = s->run_cap ? 2*s->run_cap : 64;
    nl_run *runs = room > s->ref_limit + 64 ? NULL : realloc(s->runs, (size_t)room*sizeof(*runs));
    if (!runs) { s->indexed_live = 0; return; }
    s->runs = runs;
    s->run_cap = room;
  }
  s->runs[s->run_count++] = (nl_run){s->vm.next_free, s->vm.upper};
  if (s->vm.upper > s->ref_limit) s->indexed_live = 0;
}

static inline bool next_run(nl_session *s) {
  int32_t i = s->heap.run;
  if (!i) return false;
  fill_run(s, i, (int32_t)s->vm.first[i], (int32_t)s->vm.second[i]);
  note_run(s);
  return true;
}

/* Free cells outside a collection. Only a serial session does this, so
   its next run can lie in any block of its heap. A sweep starts afresh.
   A pair often dies right before the cells allocated just before it, so
   try to extend the last run. */
static void free_run(nl_session *s, int32_t first, int32_t last) {
  for (int32_t i = first; i <= last; ++i) s->memo[i] = 0;
  s->vm.in_use -= last - first + 1;
  int32_t next = s->heap.run;
  if (next && s->vm.first[next] == (nl_val)first - 1) {
    s->vm.first[next] = (nl_val)last;
    return;
  }
  if (next == last + 1) {
    last = (int32_t)s->vm.first[next];
    next = (int32_t)s->vm.second[next];
  }
  set_run(s, first, last, next);
  s->heap.run = first;
}

/* Free one cell while a record is still being read or run. A run noted for
   the next small commit may already cover the cell, and the commit would
   free it again. Drop the index, so that the commit collects instead. */
static void release_cell(nl_session *s, int32_t i) {
  s->indexed_live = 0;
  free_run(s, i, i);
}

static const unsigned no_workers;
static void go_serial(nl_session *s) {
  s->parallel = 0;
  s->fork_end = NULL;
  s->vm.instructions += s->credits;
  s->credits = 0;
}

/* --- Blocks ---
   Block b holds cells (b << shift) + 1 up to the start of the next. */

static int32_t block_of(const nl_blocks *b, int32_t cell) {
  return (cell - 1) >> b->shift;
}

static int32_t block_first(const nl_blocks *b, int32_t i) {
  return (i << b->shift) + 1;
}

static int32_t block_last(const nl_session *s, int32_t i) {
  int64_t last = ((int64_t)i + 1) << s->blocks->shift;
  return last < s->vm.cap ? (int32_t)last : s->vm.cap;
}

static void list_push(nl_blocks *b, nl_list *l, int32_t i) {
  b->next[i] = l->first;
  if (l->first < 0) l->last = i;
  l->first = i;
}

static int32_t list_pop(nl_blocks *b, nl_list *l) {
  int32_t i = l->first;
  if (i >= 0) l->first = b->next[i];
  return i;
}

/* Move every block of the second list to the first. */
static void list_append(nl_blocks *b, nl_list *l, nl_list *from) {
  if (from->first < 0) return;
  b->next[from->last] = l->first;
  if (l->first < 0) l->last = from->last;
  l->first = from->first;
  from->first = -1;
}

static uint64_t tick(nl_blocks *b) {
  pthread_mutex_lock(&b->lock);
  uint64_t now = ++b->clock;
  pthread_mutex_unlock(&b->lock);
  return now;
}

static void open_heap(nl_heap *h, uint64_t start) {
  *h = (nl_heap){.start = start, .current = -1, .open = {-1, -1}, .full = {-1, -1}};
}

/* Stop filling the current block. */
static void close_block(nl_session *s) {
  nl_heap *h = &s->heap;
  if (h->current < 0) {
    fill_run(s, 1, 0, 0);
    return;
  }
  int32_t rest = h->run;
  if (s->vm.next_free <= s->vm.upper) {
    rest = s->vm.next_free;
    set_run(s, rest, s->vm.upper, h->run);
  }
  s->blocks->free[h->current] = rest;
  list_push(s->blocks, rest ? &h->open : &h->full, h->current);
  h->current = -1;
  fill_run(s, 1, 0, 0);
}

static bool open_block(nl_session *s) {
  nl_heap *h = &s->heap;
  close_block(s);
  if ((h->current = list_pop(s->blocks, &h->open)) < 0) return false;
  h->run = s->blocks->free[h->current];
  return next_run(s);
}

/* Reuse a released block before touching a new one. */
static bool claim_block(nl_session *s) {
  nl_heap *h = &s->heap;
  nl_blocks *b = s->blocks;
  close_block(s);
  pthread_mutex_lock(&b->lock);
  int32_t i = b->released;
  if (i >= 0) b->released = b->next[i];
  else if (b->high < b->count) i = b->high++;
  if (i >= 0) {
    b->stamp[i] = ++b->clock;
    __atomic_store_n(&b->available, b->available - 1, __ATOMIC_RELAXED);
  }
  pthread_mutex_unlock(&b->lock);
  if (i < 0) return false;
  h->current = i;
  ++h->held;
  b->free[i] = 0;
  fill_run(s, block_first(b, i), block_last(s, i), 0);
  note_run(s);
  return true;
}

static void clear_block(nl_session *s, int32_t i) {
  int32_t first = block_first(s->blocks, i);
  memset(s->marks + first, 0, (size_t)(block_last(s, i) - first + 1));
}

static void clear_marks(nl_session *s) {
  const nl_heap *h = &s->heap;
  s->heap.marked = 0;
  s->native_counts = false;
  if (!s->pool) {
    int64_t used = (int64_t)s->blocks->high << s->blocks->shift;
    memset(s->marks + 1, 0, (size_t)(used < s->vm.cap ? used : s->vm.cap));
    return;
  }
  if (h->current >= 0) clear_block(s, h->current);
  for (int k = 0; k < 2; ++k) {
    const nl_list *l = k ? &h->open : &h->full;
    for (int32_t i = l->first; i >= 0; i = i == l->last ? -1 : s->blocks->next[i]) clear_block(s, i);
  }
}

/* Take over the blocks of a finished task. */
static void absorb(nl_session *s, nl_heap *t, int32_t in_use) {
  nl_heap *h = &s->heap;
  list_append(s->blocks, &h->open, &t->open);
  list_append(s->blocks, &h->full, &t->full);
  h->held += t->held;
  h->base += t->base;
  h->made += t->made;
  h->collections += t->collections;
  s->vm.in_use += in_use;
}

static void gc_push(nl_session *s, int32_t *top, nl_val v) {
  if (v < NL_PAIR_TAG) return;
  int32_t a = addr_of(v);
  if (s->blocks->stamp[block_of(s->blocks, a)] < s->heap.start) return;
  if (s->marks[a] == 0) {
    s->marks[a] = is_ordinary(v) ? 1 : 2;
    (*top)++;
    s->stack[*top] = v;
  }
}

static void trace_frame(nl_session *s, int32_t *top, const nl_native_program *p,
                        const nl_val *frame, int32_t site) {
  int32_t width = (p->slots + 7) / 8;
  const uint8_t *bits = p->bitmap + (size_t)site * (size_t)width;
  for (int32_t j = 0; j < width; j++) {
    uint8_t w = bits[j];
    while (w != 0) {
      int bit = 0;
      while (((w >> bit) & 1U) == 0) bit++;
      gc_push(s, top, frame[8 * j + bit]);
      w = (uint8_t)(w & (w - 1U));
    }
  }
}

static void task_roots(nl_session *s, int32_t *top);

/* Find the routine that a site belongs to, and its number there. Routines
   without sites share the first site of the next one. */
static const nl_native_program *site_owner(const nl_session *s, int32_t *site) {
  if (!s->direct) return s->active;
  int32_t low = 0, high = s->module->body_count;
  while (low < high) {
    int32_t middle = low + (high - low + 1) / 2;
    if (s->module[middle].first_site <= *site) low = middle; else high = middle - 1;
  }
  *site -= s->module[low].first_site;
  return s->module + low;
}

/* A record is a return address, the site, a spare word and the frame. */
static void trace_calls(nl_session *s, int32_t *top, const nl_val *inner) {
  for (const nl_val *r = inner; r && (int64_t)r[1] >= 0; r += 4) {
    int32_t site = (int32_t)r[1];
    const nl_native_program *p = site_owner(s, &site);
    trace_frame(s, top, p, (const nl_val *)(uintptr_t)r[3], site);
  }
}

/* The first marked cell from a on, or last + 1. */
static int32_t next_mark(const nl_session *s, int32_t a, int32_t last) {
  uint64_t word;
  for (; last - a >= 8; a += 8) {
    memcpy(&word, s->marks + a, sizeof(word));
    if (word) break;
  }
  while (a <= last && !s->marks[a]) ++a;
  return a;
}

static void session_roots(nl_session *s, int32_t *top, int32_t site) {
  gc_push(s, top, s->state);
  gc_push(s, top, s->state_size);
  if (site >= 0) {
    const nl_native_program *p = site_owner(s, &site);
    trace_frame(s, top, p, s->vm.frame, site);
    trace_calls(s, top, s->inner);
    for (const nl_val *v = s->frames; v < s->frames_top; v++) gc_push(s, top, *v);
  }
  for (const nl_caller *c = s->caller; c; c = c->parent) {
    trace_frame(s, top, c->program, c->frame, c->site);
    trace_calls(s, top, c->inner);
  }
  if (s->outstanding) task_roots(s, top);
}

/* Cells keep their marks from one collection to the next. A marked cell
   only refers to marked ones, so tracing can stop there. No write barrier
   is needed because no cell ever changes. A full trace starts by clearing
   the marks, which also finds the cells that died since. */
static void trace_heap(nl_session *s, int32_t site, const nl_val *extra, int32_t extra_count) {
  int32_t top = 0;
  for (int32_t i = 0; i < extra_count; i++) gc_push(s, &top, extra[i]);
  if (site != CTX_FINISHED) session_roots(s, &top, site);

  while (top > 0) {
    nl_val v = s->stack[top--];
    int32_t a = addr_of(v);
    if (is_ordinary(v)) gc_push(s, &top, s->vm.first[a]);
    gc_push(s, &top, s->vm.second[a]);
    s->heap.marked++;
  }
}

/* A reused address must never inherit the old pair's size. */
static void forget_sizes(nl_session *s, int32_t i, int32_t first, int32_t last) {
  if (s->blocks->sized[i]) memset(s->memo + first, 0, (size_t)(last - first + 1)*sizeof(nl_val));
}

static void sweep(nl_session *s) {
  /* Find the free runs of every block and release the empty ones. */
  nl_heap *h = &s->heap;
  nl_blocks *b = s->blocks;
  close_block(s);
  nl_list all = h->full, empty = {-1, -1};
  h->full.first = -1;
  list_append(b, &all, &h->open);
  int32_t released = 0;
  for (int32_t i; (i = list_pop(b, &all)) >= 0;) {
    int32_t first = block_first(b, i), last = block_last(s, i), end = 0;
    int32_t a = next_mark(s, first, last);
    if (a > last) {
      forget_sizes(s, i, first, last);
      b->sized[i] = 0;
      b->free[i] = -1;
      list_push(b, &empty, i);
      ++released;
      continue;
    }
    b->free[i] = a > first ? first : 0;
    if (a > first) {
      set_run(s, end = first, a - 1, 0);
      forget_sizes(s, i, first, a - 1);
    }
    while (a <= last) {
      if (++a > last || s->marks[a]) continue;
      int32_t start = a;
      a = next_mark(s, a, last);
      if (end) s->vm.second[end] = (nl_val)start; else b->free[i] = start;
      set_run(s, end = start, a - 1, 0);
      forget_sizes(s, i, start, a - 1);
    }
    list_push(b, end ? &h->open : &h->full, i);
  }
  if (released) {
    pthread_mutex_lock(&b->lock);
    b->next[empty.last] = b->released;
    b->released = empty.first;
    __atomic_store_n(&b->available, b->available + released, __ATOMIC_SEQ_CST);
    pthread_mutex_unlock(&b->lock);
  }
  h->made += s->vm.in_use - h->base;
  h->base = s->vm.in_use = h->marked;
  h->held -= released;
  h->stale = false;
}

static void wake_starved(nl_session *s);

/* Where compact left a cell. One without a mark holds its new address. */
static nl_val moved(const nl_session *s, nl_val v) {
  if (v < NL_PAIR_TAG) return v;
  int32_t a = addr_of(v);
  if (s->marks[a] || s->blocks->stamp[block_of(s->blocks, a)] < s->heap.start) return v;
  return (v & ~(nl_val)NL_ADDR_MASK) | s->vm.first[a];
}

/* Only the result refers to the cells of a finished task, so they can move.
   Keep as few blocks as hold the marked cells, and fill their gaps with
   those of the other blocks. All cells have the same size. */
static void compact(nl_session *s, nl_val *result) {
  nl_heap *h = &s->heap;
  nl_blocks *b = s->blocks;
  close_block(s);
  nl_list rest = h->full;
  h->full.first = -1;
  list_append(b, &rest, &h->open);
  for (int32_t room = 0; room < h->marked;) {
    int32_t i = list_pop(b, &rest);
    room += block_last(s, i) - block_first(b, i) + 1;
    list_push(b, &h->full, i);
  }
  int32_t to = h->full.first, gap = to < 0 ? 0 : block_first(b, to);
  for (int32_t i = rest.first; i >= 0; i = b->next[i]) {
    int32_t last = block_last(s, i);
    for (int32_t a = block_first(b, i); (a = next_mark(s, a, last)) <= last; ++a) {
      while (s->marks[gap])
        if (gap++ == block_last(s, to)) gap = block_first(b, to = b->next[to]);
      s->vm.first[gap] = s->vm.first[a];
      s->vm.second[gap] = s->vm.second[a];
      s->marks[gap] = s->marks[a];
      s->marks[a] = 0;
      s->vm.first[a] = (nl_val)gap;
    }
  }
  if (rest.first < 0) return;
  for (int32_t i = h->full.first; i >= 0; i = b->next[i]) {
    int32_t last = block_last(s, i);
    for (int32_t a = block_first(b, i); (a = next_mark(s, a, last)) <= last; ++a) {
      if (s->marks[a] == 1) s->vm.first[a] = moved(s, s->vm.first[a]);
      s->vm.second[a] = moved(s, s->vm.second[a]);
    }
  }
  *result = moved(s, *result);
  list_append(b, &h->full, &rest);
}

/* Only the result of a finished task is live. Nobody else uses its heap. */
static void collect_result(nl_session *s, nl_val *result) {
  clear_marks(s);
  trace_heap(s, CTX_FINISHED, result, 1);
  compact(s, result);
  sweep(s);
  clear_marks(s);
  ++s->heap.collections;
  wake_starved(s);
}

/* Hosts and the node counter need a full trace, and hosts expect every
   mark to be clear afterwards. */
static void collect(nl_session *s, int32_t site, const nl_val *extra, int32_t extra_count) {
  nl_heap *h = &s->heap;
  s->indexed_live = 0;
  bool full = site < 0 || s->native_counts || !h->marked || h->marked / 2 > h->settled;
  if (full) clear_marks(s);
  trace_heap(s, site, extra, extra_count);
  sweep(s);
  /* Too little came back from the young cells alone. */
  int64_t cells = (int64_t)h->held << s->blocks->shift;
  if (cells > s->vm.cap) cells = s->vm.cap;
  if (!full && cells - h->marked <= cells / 8 &&
      !__atomic_load_n(&s->blocks->available, __ATOMIC_RELAXED)) {
    full = true;
    clear_marks(s);
    trace_heap(s, site, extra, extra_count);
    sweep(s);
  }
  if (full) h->settled = h->marked;
  if (site < 0) clear_marks(s);
  ++h->collections;
  wake_starved(s);
}

/* --- Allocation & value operations --- */

static inline nl_ctx ctx_roots(int32_t site, const nl_val *extra, int32_t count) {
  nl_ctx c = {site, count, extra};
  return c;
}

static inline nl_ctx make_ctx(int32_t site) {
  return ctx_roots(site, NULL, 0);
}

/* The allocating helper's operands may no longer be live in its frame.
   A parallel checkpoint must also preserve the serial retry boundary. */
static void collect_at(nl_session *s, nl_ctx ctx, nl_val tag, nl_val x, nl_val y,
                       nl_val boundary) {
  nl_val roots[9];
  int32_t n = 0;
  if (tag == NL_PAIR_TAG) roots[n++] = x;
  roots[n++] = y;
  roots[n++] = boundary;
  for (int32_t i = 0; i < ctx.extra_count; i++) roots[n++] = ctx.extra[i];
  collect(s, ctx.site, roots, n);
}

/* Take the next cell of the current run. */
static inline bool take_cell(nl_session *s, nl_val tag, nl_val x, nl_val y, nl_val *out) {
  int32_t i = s->vm.next_free;
  if (i > s->vm.upper) return false;
  s->vm.next_free = i + 1;
  s->vm.first[i] = x;
  s->vm.second[i] = y;
  s->vm.in_use++;
  *out = tag | (nl_val)i;
  return true;
}

static nl_val retry_boundary(const nl_session *s);
static bool should_collect(const nl_session *s);
static void finish_serially(nl_session *s);
static bool starving(const nl_session *s);
static bool await_space(nl_session *s);

/* Find a block with free cells. Hosts never collect here. Once some thread
   starves, the others stop reusing their own scraps and collect with it. */
static bool more_cells(nl_session *s, nl_ctx ctx, nl_val tag, nl_val x, nl_val y) {
  nl_heap *h = &s->heap;
  bool collected = ctx.site < 0, shared = s->parallel && !collected;
  if (!h->stale && next_run(s)) return true;
  if (!shared || !starving(s)) {
    if (!h->stale && open_block(s)) return true;
    if (!collected && (h->stale || should_collect(s))) {
      collect_at(s, ctx, tag, x, y, retry_boundary(s));
      collected = true;
      if (open_block(s)) return true;
    }
    if (claim_block(s)) return true;
  }
  if (!collected) {
    collect_at(s, ctx, tag, x, y, retry_boundary(s));
    if ((!shared || !starving(s)) && (open_block(s) || claim_block(s))) return true;
  }
  while (shared && await_space(s))
    if (open_block(s) || claim_block(s)) return true;
  return false;
}

static NL_COLD nl_status refill_cell(nl_session *s, nl_ctx ctx, nl_val tag, nl_val x, nl_val y,
                                     nl_val *out) {
  bool more = more_cells(s, ctx, tag, x, y);
  /* The record's own thread can drop its tasks, take over their cells and
     resume this allocation in the same frame. It drops the finished ones
     only if it runs out again. */
  while (!more && ctx.site >= 0 && (s->parallel ? retry_boundary(s) != 0 : s->outstanding != 0)) {
    finish_serially(s);
    more = more_cells(s, ctx, tag, x, y);
  }
  if (!more) return ctx.site == CTX_LOADING ? NL_ERR_INPUT_TOO_LARGE : NL_ERR_EXHAUSTED;
  return take_cell(s, tag, x, y, out) ? NL_OK : NL_ERR_EXHAUSTED;
}

static inline nl_status allocate_cell(nl_session *s, nl_ctx ctx, nl_val tag, nl_val x, nl_val y,
                                      nl_val *out) {
  if (take_cell(s, tag, x, y, out)) return NL_OK;
  if (!s->heap.stale && next_run(s) && take_cell(s, tag, x, y, out)) return NL_OK;
  return refill_cell(s, ctx, tag, x, y, out);
}

static nl_status save_bank(nl_session *s, nl_ctx ctx, nl_bank b, nl_val *out) {
  uint64_t v = 0;
  if (bank_tiny(s, b, &v) && v < NL_PAIR_TAG) {
    *out = v;
    return NL_OK;
  }
  int32_t n = s->bank_len[b];
  const uint32_t *p = bank_ptr(s, b);
  nl_val acc = 0;
  for (int32_t i = 0; i < n; i += 2) {
    uint64_t lo = p[i];
    uint64_t hi = (i + 1 < n) ? p[i + 1] : 0;
    nl_status st = allocate_cell(s, ctx, NL_LIMB_TAG, (hi << 32) | lo, acc, &acc);
    if (st != NL_OK) return st;
  }
  *out = acc;
  return NL_OK;
}

static nl_status word_val(nl_session *s, nl_ctx ctx, uint64_t n, nl_val *out) {
  if (n < NL_PAIR_TAG) {
    *out = n;
    return NL_OK;
  }
  return allocate_cell(s, ctx, NL_LIMB_TAG, n, 0, out);
}

static nl_status cons_val(nl_session *s, nl_ctx ctx, nl_val x, nl_val y, nl_val *out) {
  if (x == 0) {
    if (y < NL_PAIR_TAG) return word_val(s, ctx, y + 1ULL, out);
    if (y >= NL_LIMB_TAG) {
      nl_status st = load_bank(s, BANK_A, y);
      if (st != NL_OK) return st;
      st = bank_increment(s, BANK_A, 1ULL);
      if (st != NL_OK) return st;
      return save_bank(s, ctx, BANK_A, out);
    }
  }
  return allocate_cell(s, ctx, NL_PAIR_TAG, x, y, out);
}

static nl_status tail_val(nl_session *s, nl_ctx ctx, nl_val v, nl_val *out) {
  if (is_ordinary(v)) {
    *out = s->vm.second[addr_of(v)];
    return NL_OK;
  }
  if (v < NL_PAIR_TAG) {
    *out = (v == 0) ? 0 : (v - 1ULL);
    return NL_OK;
  }
  /* Wide numeral predecessor: borrow bank A to reverse big-endian limbs. */
  int32_t i = 0;
  uint32_t *pa = bank_ptr(s, BANK_A);
  for (nl_val cur = v; cur != 0; cur = s->vm.second[addr_of(cur)]) {
    nl_status st = bank_reserve(s, BANK_A, i + 2);
    if (st != NL_OK) return st;
    uint64_t w = s->vm.first[addr_of(cur)];
    pa[i] = (uint32_t)(w & 0xffffffffULL);
    pa[i + 1] = (uint32_t)(w >> 32);
    i += 2;
  }
  s->bank_len[BANK_A] = 0;
  uint64_t borrow = 1;
  nl_val acc = 0;
  for (int32_t j = i - 2; j >= 0; j -= 2) {
    uint64_t x = ((uint64_t)pa[j + 1] << 32) | pa[j];
    uint64_t y = x - borrow;
    if (j == 0) {
      if (y == 0) { *out = acc; return NL_OK; }
      if (acc == 0 && y < NL_PAIR_TAG) { *out = y; return NL_OK; }
      return allocate_cell(s, ctx, NL_LIMB_TAG, y, acc, out);
    }
    nl_status st = allocate_cell(s, ctx, NL_LIMB_TAG, y, acc, &acc);
    if (st != NL_OK) return st;
    borrow = (x < borrow) ? 1ULL : 0ULL;
  }
  *out = acc;
  return NL_OK;
}

static void spine_of(const nl_session *s, nl_val v, uint64_t *prefix_out, nl_val *tail_out) {
  uint64_t n = 0;
  while (is_ordinary(v)) {
    n++;
    v = s->vm.second[addr_of(v)];
  }
  *prefix_out = n;
  *tail_out = v;
}

static nl_status fill_bank(nl_session *s, nl_bank b, uint64_t prefix, nl_val tail) {
  nl_status st = load_bank(s, b, tail);
  if (st != NL_OK) return st;
  if (prefix != 0) return bank_increment(s, b, prefix);
  return NL_OK;
}

static nl_val skip_pairs(const nl_session *s, uint64_t k, nl_val v) {
  while (k > 0) {
    v = s->vm.second[addr_of(v)];
    k--;
  }
  return v;
}

/* Order two values by the length of their right spines. A list compared
   with a small tag must not cost a walk over the list, so stop at the end
   of the shorter spine. Two wide lengths, or a wide length and an ordinary
   prefix, still need the arithmetic banks. */
typedef enum { SPINE_LT, SPINE_EQ, SPINE_GT, SPINE_WIDE } spine_order;

static spine_order compare_spines(const nl_session *s, nl_val x, nl_val y) {
  while (x != y) {
    if (x >= NL_LIMB_TAG || y >= NL_LIMB_TAG) return SPINE_WIDE;
    if (x == 0) return SPINE_LT;
    if (y == 0) return SPINE_GT;
    bool px = is_ordinary(x), py = is_ordinary(y);
    if (!px && !py) return x < y ? SPINE_LT : SPINE_GT;
    x = px ? s->vm.second[addr_of(x)] : x - 1ULL;
    y = py ? s->vm.second[addr_of(y)] : y - 1ULL;
  }
  return SPINE_EQ;
}

static nl_status exec_primitive(nl_session *s, int32_t site, nl_prim op, nl_val x, nl_val *out) {
  nl_val roots[2] = {x, 0};
  nl_ctx ctx = ctx_roots(site, roots, 1);
  bool take_tail = !is_ordinary(x);
  nl_val l = take_tail ? 0 : s->vm.first[addr_of(x)];
  if (!take_tail && (op == NL_PRIM_LT || op == NL_PRIM_EQ)) {
    spine_order order = compare_spines(s, l, s->vm.second[addr_of(x)]);
    if (order != SPINE_WIDE) {
      *out = order == (op == NL_PRIM_LT ? SPINE_LT : SPINE_EQ);
      return NL_OK;
    }
  }
  uint64_t pb = 0;
  nl_val tb = 0;
  if (take_tail) {
    tb = x;
  } else {
    spine_of(s, s->vm.second[addr_of(x)], &pb, &tb);
  }
  bool small_b = (tb < NL_PAIR_TAG);
  uint64_t b = take_tail ? (tb == 0 ? 0 : tb - 1ULL) : (pb + tb);

  if (op == NL_PRIM_ADD) {
    if (small_b && b == 0) { *out = l; return NL_OK; }
    if (is_ordinary(l)) {
      if (!small_b || b > (uint64_t)s->vm.cap) return NL_ERR_EXHAUSTED;
      nl_val z = l;
      for (uint64_t k = b; k > 0; k--) {
        nl_status st = allocate_cell(s, ctx, NL_PAIR_TAG, 0, z, &z);
        if (st != NL_OK) return st;
      }
      *out = z;
      return NL_OK;
    }
  } else if (op == NL_PRIM_MONUS && small_b) {
    uint64_t k = b;
    nl_val v = l;
    while (k > 0 && is_ordinary(v)) {
      v = s->vm.second[addr_of(v)];
      k--;
    }
    if (k == 0) { *out = v; return NL_OK; }
    if (v < NL_PAIR_TAG) { *out = (v > k) ? (v - k) : 0; return NL_OK; }
    nl_status st = load_bank(s, BANK_A, v);
    if (st != NL_OK) return st;
    /* k is a count and can reach the pair tag, so it is not a value. */
    st = fill_bank(s, BANK_B, k, 0);
    if (st != NL_OK) return st;
    bank_subtract(s, BANK_A, BANK_B);
    return save_bank(s, ctx, BANK_A, out);
  } else if (op == NL_PRIM_DIVMOD && small_b && b == 0) {
    return cons_val(s, ctx, 0, l, out);
  }

  uint64_t pa = 0;
  nl_val ta = 0;
  spine_of(s, l, &pa, &ta);
  if (small_b && ta < NL_PAIR_TAG) {
    uint64_t n = pa + ta;
    switch (op) {
      case NL_PRIM_ADD:
        if (n <= UINT64_MAX - b) return word_val(s, ctx, n + b, out);
        break;
      case NL_PRIM_MONUS: {
        uint64_t rem = (n > b) ? (n - b) : 0;
        if (b <= pa) { *out = skip_pairs(s, b, l); return NL_OK; }
        return word_val(s, ctx, rem, out);
      }
      case NL_PRIM_MUL:
        if (b == 0 || n <= UINT64_MAX / b) return word_val(s, ctx, n * b, out);
        break;
      case NL_PRIM_LT:
        *out = (n < b) ? 1ULL : 0ULL;
        return NL_OK;
      case NL_PRIM_EQ:
        *out = (n == b) ? 1ULL : 0ULL;
        return NL_OK;
      case NL_PRIM_DIVMOD: {
        uint64_t q = n / b;
        uint64_t r = n % b;
        nl_val rem_v = 0, q_v = 0;
        nl_status st;
        if (n - r <= pa) rem_v = skip_pairs(s, n - r, l);
        else { st = word_val(s, ctx, r, &rem_v); if (st != NL_OK) return st; }
        roots[1] = rem_v;
        st = word_val(s, ctx_roots(ctx.site, roots, 2), q, &q_v);
        if (st != NL_OK) return st;
        return cons_val(s, ctx, q_v, rem_v, out);
      }
    }
  }

  /* Wide path using scratch banks A and B. */
  nl_status st = fill_bank(s, BANK_A, pa, ta);
  if (st != NL_OK) return st;
  st = fill_bank(s, BANK_B, pb, tb);
  if (st != NL_OK) return st;
  if (take_tail) bank_decrement(s, BANK_B);

  switch (op) {
    case NL_PRIM_ADD:
      st = bank_add(s, BANK_A, BANK_B);
      if (st != NL_OK) return st;
      return save_bank(s, ctx, BANK_A, out);
    case NL_PRIM_MONUS: {
      uint64_t k = 0;
      if (bank_tiny(s, BANK_B, &k) && k <= pa) {
        *out = skip_pairs(s, k, l);
        return NL_OK;
      }
      bank_subtract(s, BANK_A, BANK_B);
      return save_bank(s, ctx, BANK_A, out);
    }
    case NL_PRIM_MUL:
      bank_multiply(s);
      return save_bank(s, ctx, BANK_C, out);
    case NL_PRIM_LT:
      *out = (bank_compare(s, BANK_A, BANK_B) < 0) ? 1ULL : 0ULL;
      return NL_OK;
    case NL_PRIM_EQ:
      *out = (bank_compare(s, BANK_A, BANK_B) == 0) ? 1ULL : 0ULL;
      return NL_OK;
    case NL_PRIM_DIVMOD: {
      if (s->bank_len[BANK_B] == 0 || bank_compare(s, BANK_A, BANK_B) < 0) {
        return cons_val(s, ctx, 0, l, out);
      }
      bank_divide(s);
      nl_val rem_v = 0, q_v = 0;
      if (pa == 0) {
        st = save_bank(s, ctx, BANK_D, &rem_v);
      } else {
        bank_subtract(s, BANK_A, BANK_D);
        uint64_t k = 0;
        if (bank_tiny(s, BANK_A, &k) && k <= pa) rem_v = skip_pairs(s, k, l);
        else st = save_bank(s, ctx, BANK_D, &rem_v);
      }
      if (st != NL_OK) return st;
      roots[1] = rem_v;
      st = save_bank(s, ctx_roots(ctx.site, roots, 2), BANK_C, &q_v);
      if (st != NL_OK) return st;
      return cons_val(s, ctx, q_v, rem_v, out);
    }
  }
  return NL_ERR_INVALID_ARG;
}

/* --- Node counting & staging helpers --- */

/* Both measures charge every occurrence but evaluate a shared subtree
   once. A numeral contributes its value to logical size. In the reserve
   it contributes one cell per limb, with no charge for an immediate.
   Tag reserve entries so clearing the marks can never make them look
   like persistent logical sizes. The mark distinguishes a tagged
   immediate (including bit 62) from an actual limb reference. */
enum { NODE_COUNT = 3, CELL_COUNT = 4, WIDE_CELL_COUNT = 5,
       ONE_USE = 8, COUNT_TAG = ONE_USE - 1, MANY_USES = UINT8_MAX & ~COUNT_TAG };

static bool known_count(nl_session *s, nl_val v, bool cells, nl_val *out) {
  if (cells) {
    if (v < NL_PAIR_TAG) { *out = 0; return true; }
    int32_t a = addr_of(v);
    if (s->marks[a] == CELL_COUNT) {
      *out = s->memo[a] & ~NL_PAIR_TAG;
      return true;
    }
    if (s->marks[a] != WIDE_CELL_COUNT) return false;
    *out = s->memo[a];
    return true;
  }
  if (v == s->state) { *out = s->state_size; return true; }
  if (!is_ordinary(v)) { *out = v; return true; }
  int32_t a = addr_of(v);
  if ((s->marks[a] & COUNT_TAG) != NODE_COUNT && (!s->memo[a] || s->memo[a] >= NL_PAIR_TAG))
    return false;
  *out = s->memo[a];
  return true;
}

/* Only on a host retry after collection, count the incoming edges of
   the sums we have to compute. The low three bits still describe the
   postorder walk. Saturation pins a sum for the rest of that walk. */
static void count_use(nl_session *s, int32_t *top, nl_val v) {
  nl_val known;
  if (known_count(s, v, false, &known)) return;
  uint8_t *mark = &s->marks[addr_of(v)];
  if (!*mark) s->stack[++*top] = v;
  if (*mark < MANY_USES) *mark += ONE_USE;
}

static void count_uses(nl_session *s, nl_val root) {
  int32_t top = 0;
  count_use(s, &top, root);
  while (top) {
    int32_t a = addr_of(s->stack[top--]);
    count_use(s, &top, s->vm.first[a]);
    count_use(s, &top, s->vm.second[a]);
  }
}

/* Only a newly computed sum owns its limbs. Numeral leaves and the
   committed size are borrowed. */
static void consume_count(nl_session *s, nl_val v) {
  if (!is_ordinary(v)) return;
  int32_t a = addr_of(v);
  if (s->marks[a] < ONE_USE || s->marks[a] >= MANY_USES) return;
  s->marks[a] -= ONE_USE;
  nl_val sum = s->memo[a];
  if (s->marks[a] != NODE_COUNT || sum < NL_LIMB_TAG) return;
  s->memo[a] = 0;
  s->marks[a] = 0;
  while (sum) {
    int32_t i = addr_of(sum);
    sum = s->vm.second[i];
    release_cell(s, i);
  }
}

static nl_status add_sizes(nl_session *s, int32_t a, nl_val l, nl_val r, nl_val *out) {
  if (l < NL_PAIR_TAG && r < NL_PAIR_TAG && l + r + 1ULL < NL_PAIR_TAG) {
    *out = l + r + 1ULL;
    return NL_OK;
  }
  nl_status st = load_bank(s, BANK_A, l);
  if (st != NL_OK) return st;
  st = load_bank(s, BANK_B, r);
  if (st != NL_OK) return st;
  st = bank_add(s, BANK_A, BANK_B);
  if (st != NL_OK) return st;
  st = bank_increment(s, BANK_A, 1ULL);
  if (st != NL_OK) return st;
  /* Both arguments are now in scratch storage. The result can reuse
     the last child's cells even when no other cell is free. */
  if (s->marks[a] >= ONE_USE) {
    consume_count(s, s->vm.first[a]);
    consume_count(s, s->vm.second[a]);
  }
  return save_bank(s, make_ctx(CTX_STAGING), BANK_A, out);
}

static nl_status count_tree(nl_session *s, nl_val root, bool cells, nl_val *out, bool *used_marks) {
  *used_marks = false;
  int32_t d = 0;
  nl_val cur = root, total;
  for (;;) {
    while (!known_count(s, cur, cells, &total)) {
      *used_marks = true;
      s->stack[++d] = cur;
      int32_t a = addr_of(cur);
      s->marks[a] = (s->marks[a] & ~COUNT_TAG) | 1;
      /* The first word of a limb is payload, never an arena edge. */
      cur = is_ordinary(cur) ? s->vm.first[a] : 0;
    }
    while (d > 0) {
      nl_val v = s->stack[d];
      int32_t a = addr_of(v);
      if ((s->marks[a] & COUNT_TAG) == 1) {
        ++s->marks[a];
        cur = s->vm.second[a];
        break;
      }
      nl_val left = 0;
      if (is_ordinary(v) && !known_count(s, s->vm.first[a], cells, &left))
        return NL_ERR_INVALID_ARG;
      nl_status st = add_sizes(s, a, left, total, &total);
      if (st != NL_OK) return st;
      s->memo[a] = cells ? NL_PAIR_TAG | total : total;
      if (!cells) s->blocks->sized[block_of(s->blocks, a)] = 1;
      s->marks[a] = cells ? (total < NL_PAIR_TAG ? CELL_COUNT : WIDE_CELL_COUNT)
                          : (s->marks[a] & ~COUNT_TAG) | NODE_COUNT;
      d--;
    }
    if (d == 0) { *out = total; return NL_OK; }
  }
}

static nl_status count_nodes(nl_session *s, nl_val root, nl_val *out, bool *used_marks) {
  return count_tree(s, root, false, out, used_marks);
}

/* --- x86-64 native slow-path runtime helpers --- */

static inline nl_ctx x86_ctx(uint64_t site) {
  return make_ctx((int32_t)site);
}

/* Bound the system stack independently of the arena and per-step budget. A
   call between version 5 routines takes only four words. */
enum { CALL_DEPTH = 512, DIRECT_BODIES = 1 << 16 };

/* Targets strictly increase along a call chain. Each frame therefore fits
   in the sum of the module's slot counts, including on error paths. */
nl_status nl_x86_call(nl_session *s, uint64_t site, uint32_t target,
                      nl_val state, nl_val *out) {
  const nl_native_program *p = s->active;
  nl_ctx ctx = x86_ctx(site);
  if (!p || target > (uint32_t)s->module->body_count || s->module + target <= p ||
      ctx.site < 0 || ctx.site >= p->sites)
    return NL_ERR_INVALID_ARG;
  if (s->call_depth >= CALL_DEPTH) return NL_ERR_EXHAUSTED;
  nl_caller caller = {s->caller, p, s->vm.frame, ctx.site, NULL};
  s->caller = &caller;
  s->call_depth++;
  s->active = s->module + target;
  s->vm.frame += p->slots;
  nl_status st = s->active->dispatch(s, state, out);
  s->vm.frame = caller.frame;
  s->active = p;
  s->call_depth--;
  s->caller = caller.parent;
  return st;
}

nl_status nl_x86_cons(nl_session *s, uint64_t site, nl_val x, nl_val y, nl_val *out) {
  if (x != 0) return allocate_cell(s, x86_ctx(site), NL_PAIR_TAG, x, y, out);
  return cons_val(s, x86_ctx(site), x, y, out);
}

nl_status nl_x86_tail(nl_session *s, uint64_t site, nl_val v, nl_val *out) {
  return tail_val(s, x86_ctx(site), v, out);
}

/* A structural rank needs the logical tree size, counting a shared child
   at every occurrence. Reuse completed counts until the next collection.
   Counting uses the GC stack itself, so a wide result that runs out of
   cells must restart after collection with the operand protected. */
/* The counters use the mark table for every cell they can reach. */
static bool own_marks(nl_session *s) {
  if (s->parallel && !retry_boundary(s)) return false;
  if (s->parallel && s->outstanding) finish_serially(s);
  if (!s->native_counts && s->heap.marked) clear_marks(s);
  go_serial(s);
  return true;
}

static nl_status native_count(nl_session *s, uint64_t site, nl_val v, bool cells, nl_val *out) {
  if (!own_marks(s)) return NL_ERR_EXHAUSTED;
  bool used_marks;
  nl_status st = count_tree(s, v, cells, out, &used_marks);
  s->native_counts |= used_marks;
  if (st == NL_ERR_EXHAUSTED) {
    nl_ctx ctx = x86_ctx(site);
    collect(s, ctx.site, &v, 1);
    st = count_tree(s, v, cells, out, &used_marks);
    s->native_counts |= used_marks;
  }
  return st;
}

nl_status nl_x86_nodes(nl_session *s, uint64_t site, nl_val v, nl_val *out) {
  return native_count(s, site, v, false, out);
}

nl_status nl_x86_cells(nl_session *s, uint64_t site, nl_val v, nl_val *out) {
  return native_count(s, site, v, true, out);
}

/* A matching text stream preserves ordinary pair sharing through the
   native plan. Count each pair once, but charge every incoming edge to
   a wide numeral. A numeric shortcut may reuse limbs the step copied.
   Cache the width so repeated references still cost one chain walk. */
static uint64_t payload_edge(nl_session *s, int32_t *top, nl_val v) {
  if (v < NL_PAIR_TAG) return 0;
  if (is_ordinary(v)) {
    gc_push(s, top, v);
    return 0;
  }
  int32_t a = addr_of(v);
  if (s->marks[a] != CELL_COUNT) {
    uint64_t width = 0;
    for (; v; v = s->vm.second[addr_of(v)]) ++width;
    s->memo[a] = NL_PAIR_TAG | width;
    s->marks[a] = CELL_COUNT;
  }
  return s->memo[a] & ~NL_PAIR_TAG;
}

static uint64_t payload_cells(nl_session *s, nl_val v) {
  if (s->native_counts) clear_marks(s);
  s->native_counts = true;
  int32_t top = 0;
  /* At most two edges per pair, each with at most INT32_MAX limbs.
     Even charging all edges this way fits an immediate numeral. */
  uint64_t cells = payload_edge(s, &top, v);
  while (top) {
    int32_t a = addr_of(s->stack[top--]);
    ++cells;
    cells += payload_edge(s, &top, s->vm.first[a]);
    cells += payload_edge(s, &top, s->vm.second[a]);
  }
  return cells;
}

/* A successful dispatch held every cell of its successor at return.
   A compressed result has an empty successor. The host computes the
   next size annotation separately, so only cap the state payload. */
nl_status nl_x86_state_cells(nl_session *s, uint64_t site, nl_val v, nl_val *out) {
  if (s->stream_reserve && !s->direct_state && v == s->state) {
    if (!own_marks(s)) return NL_ERR_EXHAUSTED;
    *out = payload_cells(s, v);
  } else {
    nl_status st = nl_x86_cells(s, site, v, out);
    if (st != NL_OK) return st;
  }
  if (s->state_bound && *out > s->state_bound)
    *out = s->state_bound;
  return NL_OK;
}

nl_status nl_x86_record_reserve(nl_session *s, uint64_t site, nl_val v, nl_val *out) {
  (void)site;
  /* An ordinary result always pays for its root, which cannot be
     reachable from its own first child. A numeral has empty state. */
  s->pending_bound = s->stream_reserve && v && v < NL_PAIR_TAG ? v - 1 : 0;
  *out = v;
  return NL_OK;
}

nl_status nl_x86_prim1(nl_session *s, uint64_t site, uint32_t prim, nl_val x, nl_val *out) {
  return exec_primitive(s, (int32_t)site, (nl_prim)prim, x, out);
}

nl_status nl_x86_prim2(nl_session *s, uint64_t site, uint32_t prim2,
                       nl_val l, nl_val r_val, nl_val *out) {
  nl_val roots[3] = {l, r_val, 0};
  nl_ctx ctx = ctx_roots((int32_t)site, roots, 2);
  nl_x86_prim2_op op = (nl_x86_prim2_op)prim2;
  if (op == NL_X86_PRIM_LT || op == NL_X86_PRIM_EQ) {
    spine_order order = compare_spines(s, l, r_val);
    if (order != SPINE_WIDE) {
      *out = order == (op == NL_X86_PRIM_LT ? SPINE_LT : SPINE_EQ);
      return NL_OK;
    }
  }
  uint64_t pb = 0;
  nl_val tb = 0;
  spine_of(s, r_val, &pb, &tb);
  bool small_b = (tb < NL_PAIR_TAG);
  uint64_t b = pb + tb;

  if (op == NL_X86_PRIM_ADD) {
    if (small_b && b == 0) { *out = l; return NL_OK; }
    if (is_ordinary(l)) {
      if (!small_b || b > (uint64_t)s->vm.cap) return NL_ERR_EXHAUSTED;
      nl_val z = l;
      for (uint64_t k = b; k > 0; k--) {
        nl_status st = allocate_cell(s, ctx, NL_PAIR_TAG, 0, z, &z);
        if (st != NL_OK) return st;
      }
      *out = z;
      return NL_OK;
    }
  } else if (op == NL_X86_PRIM_MONUS && small_b) {
    uint64_t k = b;
    nl_val v = l;
    while (k > 0 && is_ordinary(v)) {
      v = s->vm.second[addr_of(v)];
      k--;
    }
    if (k == 0) { *out = v; return NL_OK; }
    if (v < NL_PAIR_TAG) { *out = (v > k) ? (v - k) : 0; return NL_OK; }
    nl_status st = load_bank(s, BANK_A, v);
    if (st != NL_OK) return st;
    /* k is a count and can reach the pair tag, so it is not a value. */
    st = fill_bank(s, BANK_B, k, 0);
    if (st != NL_OK) return st;
    bank_subtract(s, BANK_A, BANK_B);
    return save_bank(s, ctx, BANK_A, out);
  } else if (small_b && b == 0) {
    if (op == NL_X86_PRIM_DIVMOD) return cons_val(s, ctx, 0, l, out);
    if (op == NL_X86_PRIM_QUOT) { *out = 0; return NL_OK; }
    if (op == NL_X86_PRIM_REM) { *out = l; return NL_OK; }
  }

  uint64_t pa = 0;
  nl_val ta = 0;
  spine_of(s, l, &pa, &ta);
  if (small_b && ta < NL_PAIR_TAG) {
    uint64_t n = pa + ta;
    switch (op) {
      case NL_X86_PRIM_ADD:
        if (n <= UINT64_MAX - b) return word_val(s, ctx, n + b, out);
        break;
      case NL_X86_PRIM_MONUS: {
        uint64_t rem = (n > b) ? (n - b) : 0;
        if (b <= pa) { *out = skip_pairs(s, b, l); return NL_OK; }
        return word_val(s, ctx, rem, out);
      }
      case NL_X86_PRIM_MUL:
        if (b == 0 || n <= UINT64_MAX / b) return word_val(s, ctx, n * b, out);
        break;
      case NL_X86_PRIM_LT:
        *out = (n < b) ? 1ULL : 0ULL;
        return NL_OK;
      case NL_X86_PRIM_EQ:
        *out = (n == b) ? 1ULL : 0ULL;
        return NL_OK;
      case NL_X86_PRIM_QUOT:
        return word_val(s, ctx, n / b, out);
      case NL_X86_PRIM_REM: {
        uint64_t r = n % b;
        if (n - r <= pa) { *out = skip_pairs(s, n - r, l); return NL_OK; }
        return word_val(s, ctx, r, out);
      }
      case NL_X86_PRIM_DIVMOD: {
        uint64_t q = n / b;
        uint64_t r = n % b;
        nl_val rem_v = 0, q_v = 0;
        nl_status st;
        if (n - r <= pa) rem_v = skip_pairs(s, n - r, l);
        else { st = word_val(s, ctx, r, &rem_v); if (st != NL_OK) return st; }
        roots[2] = rem_v;
        st = word_val(s, ctx_roots(ctx.site, roots, 3), q, &q_v);
        if (st != NL_OK) return st;
        return cons_val(s, ctx, q_v, rem_v, out);
      }
    }
  }

  /* Wide path using scratch banks A and B. */
  nl_status st = fill_bank(s, BANK_A, pa, ta);
  if (st != NL_OK) return st;
  st = fill_bank(s, BANK_B, pb, tb);
  if (st != NL_OK) return st;

  switch (op) {
    case NL_X86_PRIM_ADD:
      st = bank_add(s, BANK_A, BANK_B);
      if (st != NL_OK) return st;
      return save_bank(s, ctx, BANK_A, out);
    case NL_X86_PRIM_MONUS: {
      uint64_t k = 0;
      if (bank_tiny(s, BANK_B, &k) && k <= pa) {
        *out = skip_pairs(s, k, l);
        return NL_OK;
      }
      bank_subtract(s, BANK_A, BANK_B);
      return save_bank(s, ctx, BANK_A, out);
    }
    case NL_X86_PRIM_MUL:
      bank_multiply(s);
      return save_bank(s, ctx, BANK_C, out);
    case NL_X86_PRIM_LT:
      *out = (bank_compare(s, BANK_A, BANK_B) < 0) ? 1ULL : 0ULL;
      return NL_OK;
    case NL_X86_PRIM_EQ:
      *out = (bank_compare(s, BANK_A, BANK_B) == 0) ? 1ULL : 0ULL;
      return NL_OK;
    case NL_X86_PRIM_QUOT:
      if (s->bank_len[BANK_B] == 0 || bank_compare(s, BANK_A, BANK_B) < 0) {
        *out = 0;
        return NL_OK;
      }
      bank_divide(s);
      return save_bank(s, ctx, BANK_C, out);
    case NL_X86_PRIM_REM:
      if (s->bank_len[BANK_B] == 0 || bank_compare(s, BANK_A, BANK_B) < 0) {
        *out = l;
        return NL_OK;
      }
      bank_divide(s);
      if (pa == 0) return save_bank(s, ctx, BANK_D, out);
      bank_subtract(s, BANK_A, BANK_D);
      {
        uint64_t k = 0;
        if (bank_tiny(s, BANK_A, &k) && k <= pa) {
          *out = skip_pairs(s, k, l);
          return NL_OK;
        }
      }
      return save_bank(s, ctx, BANK_D, out);
    case NL_X86_PRIM_DIVMOD: {
      if (s->bank_len[BANK_B] == 0 || bank_compare(s, BANK_A, BANK_B) < 0) {
        return cons_val(s, ctx, 0, l, out);
      }
      bank_divide(s);
      nl_val rem_v = 0, q_v = 0;
      if (pa == 0) {
        st = save_bank(s, ctx, BANK_D, &rem_v);
      } else {
        bank_subtract(s, BANK_A, BANK_D);
        uint64_t k = 0;
        if (bank_tiny(s, BANK_A, &k) && k <= pa) rem_v = skip_pairs(s, k, l);
        else st = save_bank(s, ctx, BANK_D, &rem_v);
      }
      if (st != NL_OK) return st;
      roots[2] = rem_v;
      st = save_bank(s, ctx_roots(ctx.site, roots, 3), BANK_C, &q_v);
      if (st != NL_OK) return st;
      return cons_val(s, ctx, q_v, rem_v, out);
    }
  }
  return NL_ERR_INVALID_ARG;
}

/* --- Tasks on a debit clock ---
   Every NL_BEAT debits of its own work, a task turns its oldest waiting
   fork into a new task. Debits depend only on the program and its input,
   so the tasks do too. Threads only decide who runs each one and when.
   A task that nobody has started runs in place when its parent needs it. */

#ifndef NL_BEAT
#define NL_BEAT 4000
#endif
enum { NL_SPARES = 2, NL_MAX_JOBS = 64, NL_TASK_DEPTH = 1024, NL_FRAME_ROOM = 1 << 20, NL_FORKS = 1 << 14 };
enum task_state { QUEUED, RUNNING, FINISHED };

typedef struct nl_task {
  enum task_state state;
  struct nl_task *before, *after; /* in the queue or among the idle ones */
  bool awaited, idle;
  uint32_t target, count, call_depth, task_depth;
  bool internal;
  nl_val args[NL_TASK_ARGS], result;
  int64_t budget, spent;
  nl_status status;
  nl_heap heap; /* what it leaves for the task that joins it */
  int32_t in_use;
} nl_task;

typedef struct {
  pthread_t thread;
  nl_session local;
} nl_worker;

typedef struct {
  nl_task *first, *last;
} nl_queue;

/* At most limit threads run tasks at once. A thread waiting for a join
   gives up its place, so spare threads keep the others busy.

   A thread that finds no space gives up its place too, and waits while
   idle heaps are collected. It collects those of finished tasks itself.
   A thread waiting for a join collects its own. If that doesn't free an
   eighth of the arena, the live cells barely fit and the attempt fails. */
typedef struct nl_pool {
  pthread_mutex_t lock;
  pthread_cond_t work, done;
  bool stop;
  unsigned count, limit, running, resuming;
  unsigned starved;     /* threads waiting for space */
  unsigned collecting;  /* threads collecting an idle heap */
  unsigned uncollected; /* threads that wait for a join and can collect */
  bool failed;
  nl_session *owner;
  nl_val boundary;
  nl_parallel_stats *stats;
  nl_queue queued, idle; /* idle: finished tasks nobody collected or joined */
  int64_t debits; /* charged by all tasks up to their last beats */
  nl_worker workers[];
} nl_pool;

/* Only the record's own thread can fall back to serial execution. It keeps
   the original boundary for a retry. */
static nl_val retry_boundary(const nl_session *s) {
  return s->parallel && s == s->pool->owner ? s->pool->boundary : 0;
}

/* The arguments of unjoined tasks. A finished one also has a result, but
   the cells of this heap that it can reach are all reachable from there. */
static void task_roots(nl_session *s, int32_t *top) {
  for (const nl_fork *f = s->forks; f < s->fork_top; ++f)
    if (f->task)
      for (uint32_t i = 0; i < f->task->count; ++i) gc_push(s, top, f->task->args[i]);
}

/* A collection can only free unmarked cells. It is due once a heap has as
   many as the arena has left, so big heaps collect before small ones. They
   must fill a block, or every join would collect once nothing is left. */
static bool should_collect(const nl_session *s) {
  int32_t left = __atomic_load_n(&s->blocks->available, __ATOMIC_RELAXED);
  int32_t fresh = (s->vm.in_use - s->heap.marked) >> s->blocks->shift;
  return s->parallel && fresh > 0 && fresh >= left;
}

nl_status nl_x86_offer(nl_session *s, uint64_t site, uint32_t target,
                       uint32_t flags, const nl_val *args, nl_val *out) {
  (void)s, (void)site, (void)target, (void)flags, (void)args;
  *out = 0;
  return NL_OK;
}

nl_status nl_x86_join(nl_session *s, uint64_t site, nl_val *ready) {
  (void)s, (void)site;
  *ready = 0;
  return NL_OK;
}

static void enqueue(nl_queue *q, nl_task *t) {
  t->before = q->last;
  t->after = NULL;
  if (q->last) q->last->after = t; else q->first = t;
  q->last = t;
}

static void dequeue(nl_queue *q, nl_task *t) {
  if (t->before) t->before->after = t->after; else q->first = t->after;
  if (t->after) t->after->before = t->before; else q->last = t->before;
}

/* Credits left for the record. Generated code only sees those before the
   next beat, so its ordinary limit check also rings the clock. */
static int64_t remaining(const nl_session *s) {
  return s->vm.instructions + s->credits;
}

static int64_t elapsed(const nl_session *s) {
  return s->turn.start - remaining(s) - s->turn.joined;
}

static void refill(nl_session *s, int64_t total) {
  int64_t until = s->parallel ? s->turn.beat - (s->turn.start - total - s->turn.joined) : total;
  s->vm.instructions = until < total ? until : total;
  s->credits = total - s->vm.instructions;
}

static size_t fork_count(const nl_session *s) {
  return (size_t)(s->fork_top - s->forks);
}

static void resume_turn(nl_session *s, nl_turn turn) {
  s->turn = turn;
  s->fork_end = s->parallel ? s->forks + turn.base + NL_FORKS : NULL;
}

/* Only the oldest NL_FORKS forks of a turn can become tasks. */
static bool begin_turn(nl_session *s, int64_t start) {
  size_t count = fork_count(s), need = count + 1 + NL_FORKS;
  if (s->fork_cap < need) {
    nl_fork *forks = realloc(s->forks, 2*need*sizeof(*forks));
    if (!forks) return false;
    s->forks = forks;
    s->fork_cap = 2*need;
  }
  s->forks[count].level = 0;
  s->forks[count].task = NULL;
  s->fork_top = s->forks + count + 1;
  s->level = s->offered = 0;
  resume_turn(s, (nl_turn){start, 0, NL_BEAT, 0, count + 1, count + 1});
  return true;
}

static unsigned fork_args(const nl_fork *f) { return (f->word >> 26) & 31; }
static bool fork_internal(const nl_fork *f) { return (f->word >> 31) & 1; }

/* The clock can ring in a call below the one that forked. Only code from
   older compilers limits the depth. */
static unsigned fork_depth(const nl_session *s, const nl_fork *f) {
  if (s->direct) return 0;
  unsigned depth = s->call_depth;
  const nl_val *frame = s->vm.frame;
  for (const nl_caller *c = s->caller; c && frame != f->frame; c = c->parent) {
    frame = c->frame;
    --depth;
  }
  return depth;
}

static bool promote(nl_session *s, nl_fork *f) {
  nl_pool *p = s->pool;
  nl_task *t = malloc(sizeof(*t));
  if (!t) return false;
  t->target = f->word & ((1U << 26) - 1);
  t->count = fork_args(f);
  t->internal = fork_internal(f);
  t->call_depth = fork_depth(s, f) + !t->internal;
  t->task_depth = s->task_depth + 1;
  t->budget = remaining(s);
  t->spent = 0;
  t->state = QUEUED;
  t->awaited = t->idle = false;
  memcpy(t->args, f->args, t->count * sizeof(nl_val));
  f->task = t;
  ++s->outstanding;
  pthread_mutex_lock(&p->lock);
  ++p->stats->tasks;
  enqueue(&p->queued, t);
  if (p->running < p->limit) pthread_cond_signal(&p->work);
  pthread_mutex_unlock(&p->lock);
  return true;
}

/* Every task's work is needed, so the record is over its limit as soon as
   the shared tally is. */
static int64_t count_debits(nl_session *s, int64_t now) {
  int64_t fresh = now - s->turn.counted;
  s->turn.counted = now;
  return fresh + __atomic_fetch_add(&s->pool->debits, fresh, __ATOMIC_RELAXED);
}

/* The meter ran out, either at a beat or at the record's limit. */
static nl_beat ring(nl_session *s, nl_val value) {
  int64_t total = remaining(s);
  nl_turn *turn = &s->turn;
  if (total < 0 || !s->parallel) return (nl_beat){value, NL_ERR_INSTRUCTION_LIMIT};
  int64_t now = elapsed(s);
  if (count_debits(s, now) > s->limits.instructions) return (nl_beat){value, NL_ERR_INSTRUCTION_LIMIT};
  while (now >= turn->beat) {
    if (turn->next == fork_count(s) || s->task_depth == NL_TASK_DEPTH || !promote(s, &s->forks[turn->next])) {
      turn->beat = now - now % NL_BEAT + NL_BEAT;
      break;
    }
    ++turn->next;
    turn->beat += NL_BEAT;
  }
  refill(s, total);
  return (nl_beat){value, NL_OK};
}

/* Give up this thread's place, or take one again. */
static void leave(nl_pool *p) {
  --p->running;
  if (p->resuming || p->starved) pthread_cond_broadcast(&p->done);
  if (!p->resuming && p->queued.first) pthread_cond_signal(&p->work);
}

/* The caller has already been counted as resuming. */
static void reenter(nl_pool *p) {
  while (p->running >= p->limit) pthread_cond_wait(&p->done, &p->lock);
  --p->resuming;
  ++p->running;
}

static void finish_task(nl_pool *p, nl_task *t) {
  t->state = FINISHED;
  if (t->awaited) ++p->resuming;
  pthread_cond_broadcast(&p->done);
}

/* Wait for a running task, letting another thread use this one's place.
   At a call site this heap can be collected while it is idle. */
static void await_task(nl_session *s, nl_task *t, int32_t site, nl_val boundary) {
  nl_pool *p = s->pool;
  if (t->idle) {
    dequeue(&p->idle, t);
    t->idle = false;
  }
  if (t->state == FINISHED) return;
  t->awaited = true;
  bool garbage = site >= 0 && s->parallel && s->vm.in_use > s->heap.marked;
  if (garbage) ++p->uncollected;
  leave(p);
  while (t->state != FINISHED) {
    if (garbage && p->starved && !p->failed) {
      garbage = false;
      --p->uncollected;
      ++p->collecting;
      pthread_mutex_unlock(&p->lock);
      collect(s, site, &boundary, 1);
      pthread_mutex_lock(&p->lock);
      --p->collecting;
      pthread_cond_broadcast(&p->done);
    } else pthread_cond_wait(&p->done, &p->lock);
  }
  if (garbage) --p->uncollected;
  reenter(p);
}

/* Collect the heap a finished task left. Only its result is live. */
static void collect_finished(nl_session *s, nl_task *t) {
  nl_heap heap = s->heap;
  nl_vm_state vm = s->vm;
  bool counts = s->native_counts;
  s->heap = t->heap;
  s->vm.in_use = t->in_use;
  fill_run(s, 1, 0, 0);
  if (t->status != NL_OK) t->result = 0;
  collect_result(s, &t->result);
  t->heap = s->heap;
  t->in_use = s->vm.in_use;
  s->heap = heap;
  s->vm.next_free = vm.next_free;
  s->vm.upper = vm.upper;
  s->vm.in_use = vm.in_use;
  s->native_counts = counts;
}

/* A thread that starves counts itself before it looks for space, and one
   that collects frees space before it looks for starved threads. */
static void wake_starved(nl_session *s) {
  nl_pool *p = s->pool;
  if (!s->parallel || !__atomic_load_n(&p->starved, __ATOMIC_SEQ_CST)) return;
  pthread_mutex_lock(&p->lock);
  pthread_cond_broadcast(&p->done);
  pthread_mutex_unlock(&p->lock);
}

static bool starving(const nl_session *s) {
  return __atomic_load_n(&s->pool->starved, __ATOMIC_RELAXED);
}

/* With less than this, threads would collect again after a few blocks. */
static bool scarce(const nl_blocks *b) {
  return __atomic_load_n(&b->available, __ATOMIC_SEQ_CST) < (b->count + 7) / 8;
}

/* Wait until there is space again. Other threads can still take it first. */
static bool await_space(nl_session *s) {
  nl_pool *p = s->pool;
  pthread_mutex_lock(&p->lock);
  __atomic_add_fetch(&p->starved, 1, __ATOMIC_SEQ_CST);
  leave(p);
  pthread_cond_broadcast(&p->done);
  while (!p->failed && scarce(s->blocks)) {
    nl_task *t = p->idle.first;
    if (t) {
      dequeue(&p->idle, t);
      t->idle = false;
      t->state = RUNNING;
      ++p->collecting;
      pthread_mutex_unlock(&p->lock);
      collect_finished(s, t);
      pthread_mutex_lock(&p->lock);
      --p->collecting;
      finish_task(p, t);
    } else if (!p->running && !p->resuming && !p->collecting && !p->uncollected) {
      p->failed = true;
      pthread_cond_broadcast(&p->done);
    } else pthread_cond_wait(&p->done, &p->lock);
  }
  bool space = !p->failed;
  ++p->resuming;
  __atomic_sub_fetch(&p->starved, 1, __ATOMIC_SEQ_CST);
  reenter(p);
  /* No queued task starts during a shortage. */
  if (!p->starved && p->queued.first) pthread_cond_broadcast(&p->work);
  pthread_mutex_unlock(&p->lock);
  return space;
}

/* Drop the tasks this session has not joined, or only those without a
   result. Tasks are pure, so the only trace of a dropped one is the time
   and memory it used. */
static int64_t drain(nl_session *s, bool keep) {
  nl_pool *p = s->pool;
  int64_t spent = 0;
  unsigned kept = 0;
  if (s->outstanding) {
    pthread_mutex_lock(&p->lock);
    for (size_t i = 0; i < fork_count(s); ++i) {
      nl_task *t = s->forks[i].task;
      if (!t) continue;
      if (t->state == QUEUED) dequeue(&p->queued, t);
      else await_task(s, t, -1, 0);
      if (keep && t->state == FINISHED && t->status == NL_OK) {
        ++kept;
        continue;
      }
      if (t->state == FINISHED) absorb(s, &t->heap, t->in_use);
      spent += t->spent;
      s->forks[i].task = NULL;
      free(t);
    }
    pthread_mutex_unlock(&p->lock);
    s->outstanding = kept;
  }
  return spent;
}

/* The owner still has the serial continuation and all the arguments of
   its forks, so it can finish the record alone. The first time, it keeps
   the results it already has. */
static void finish_serially(nl_session *s) {
  int64_t discarded = drain(s, s->parallel);
  s->stats.serial_finishes = 1;
  s->stats.attempt_debits += discarded;
  /* Before the next allocation, collect at its normal root map. The
     discarded children must not occupy addresses alongside their
     replacements beyond the forecast's fresh-space bound. */
  if (discarded) {
    close_block(s);
    s->heap.stale = true;
  }
  go_serial(s);
}

/* Run a task on this thread. It keeps its own turn, so its tasks are the
   ones it would make on any other thread. Its first run of zero frames
   cannot extend the one below it as in a serial step. Allow a word for
   that, so that a stack bound for the serial step still suffices. */
static nl_status run_here(nl_session *s, uint64_t site, const nl_task *t, nl_val *out) {
  int32_t local = x86_ctx(site).site;
  const nl_native_program *active = s->active, *owner = site_owner(s, &local);
  nl_caller caller = {s->caller, owner, s->vm.frame, local, s->inner};
  nl_turn turn = s->turn;
  nl_val *base = s->frames_top;
  uint64_t level = s->level, offered = s->offered;
  unsigned call_depth = s->call_depth;
  int64_t before = remaining(s);
  if (!begin_turn(s, before)) return NL_ERR_OOM;
  refill(s, before + t->internal);
  ++s->frames_end;
  s->caller = &caller;
  s->vm.frame += caller.program->slots;
  s->active = s->module + t->target;
  s->call_depth = t->call_depth;
  s->task_depth = t->task_depth;
  memcpy(s->vm.frame, t->args, t->count*sizeof(nl_val));
  nl_status st = s->active->dispatch(s, UINT64_MAX, out);
  /* A refusal here ends every enclosing turn too. */
  if (st != NL_OK) drain(s, false);
  count_debits(s, elapsed(s));
  s->task_depth = t->task_depth - 1;
  int64_t after = remaining(s);
  s->fork_top = s->forks + s->turn.base - 1;
  turn.joined += before - after;
  resume_turn(s, turn);
  refill(s, after);
  s->level = level;
  s->offered = offered;
  s->call_depth = call_depth;
  s->frames_top = base;
  --s->frames_end;
  s->active = active;
  s->inner = caller.inner;
  s->vm.frame = caller.frame;
  s->caller = caller.parent;
  return st;
}

/* The innermost fork became a task. Take its result, or run it here if no
   other thread has started it. */
nl_status nl_x86_claim(nl_session *s, uint64_t site, nl_val *ready) {
  *ready = 0;
  nl_pool *p = s->pool;
  nl_task *t = s->fork_top[-1].task;
  if (!t) return NL_ERR_INVALID_ARG;
  /* Leave no garbage behind that other threads could use while this one
     waits or runs the task. */
  nl_val boundary = retry_boundary(s);
  if (should_collect(s)) collect(s, x86_ctx(site).site, &boundary, 1);
  nl_status st = NL_OK;
  pthread_mutex_lock(&p->lock);
  bool here = t->state == QUEUED;
  if (!here) {
    await_task(s, t, x86_ctx(site).site, boundary);
    st = t->status == NL_OK && t->spent > remaining(s) ? NL_ERR_INSTRUCTION_LIMIT : t->status;
  } else if (s->frame_end - s->vm.frame < 2*(ptrdiff_t)s->slots) st = NL_ERR_EXHAUSTED;
  else dequeue(&p->queued, t);
  pthread_mutex_unlock(&p->lock);
  if (st != NL_OK) {
    if (s != p->owner) return st;
    t->status = st;
    finish_serially(s);
  } else --s->outstanding;
  --s->fork_top;
  s->offered = s->fork_top[-1].level;
  s->turn.next = fork_count(s);
  if (st != NL_OK) return NL_OK;
  nl_task task = *t;
  free(t);
  if (here) {
    st = run_here(s, site, &task, &task.result);
    if (st != NL_OK) return st;
  } else {
    absorb(s, &task.heap, task.in_use);
    s->turn.joined += task.spent;
    refill(s, remaining(s) - task.spent);
  }
  s->taken = task.result;
  *ready = 1;
  return NL_OK;
}

static void *worker_main(void *arg) {
  nl_session *s = arg;
  nl_pool *p = s->pool;
  pthread_mutex_lock(&p->lock);
  while (!p->stop) {
    nl_task *t = p->queued.first;
    if (!t || p->starved || p->running + p->resuming >= p->limit) {
      pthread_cond_wait(&p->work, &p->lock);
      continue;
    }
    dequeue(&p->queued, t);
    t->state = RUNNING;
    ++p->stats->stolen;
    if (++p->running > (unsigned)p->stats->peak_workers) p->stats->peak_workers = (int32_t)p->running;
    pthread_mutex_unlock(&p->lock);

    s->active = s->module + t->target;
    s->frames_top = s->frames;
    s->call_depth = t->call_depth;
    s->task_depth = t->task_depth;
    memcpy(s->vm.frame, t->args, t->count * sizeof(nl_val));
    s->fork_top = s->forks;
    open_heap(&s->heap, tick(s->blocks));
    fill_run(s, 1, 0, 0);
    s->vm.in_use = 0;
    /* An internal transfer already pays the group header, but it
       doesn't pay the function entry that starts a detached worker. */
    if (begin_turn(s, t->budget)) {
      refill(s, t->budget + t->internal);
      t->status = s->active->dispatch(s, UINT64_MAX, &t->result);
      drain(s, false);
      count_debits(s, elapsed(s));
    } else t->status = NL_ERR_OOM;
    t->spent = t->budget - remaining(s);
    /* Only the result is live now. Give whole blocks back at once, because
       many finished tasks can be waiting for their joins. */
    bool tidy = t->status == NL_OK && s->heap.held > 1;
    if (tidy) collect_result(s, &t->result);
    close_block(s);
    /* Its cells can refer to the parent's, which may be unmarked. */
    if (s->heap.marked) clear_marks(s);
    t->heap = s->heap;
    t->in_use = s->vm.in_use;

    pthread_mutex_lock(&p->lock);
    --p->running;
    if (!t->awaited && !tidy) {
      enqueue(&p->idle, t);
      t->idle = true;
    }
    finish_task(p, t);
    if (p->queued.first && p->running < p->limit) pthread_cond_signal(&p->work);
  }
  pthread_mutex_unlock(&p->lock);
  return NULL;
}

/* An untouched page costs nothing, so give every job room for the
   deepest serial path. Popping a frame of zeros writes them above the
   top, so leave room for the largest frame beyond the limit. Every nested
   task that runs in place raises the limit by one word. */
static bool open_frames(nl_session *s) {
  size_t words = (size_t)(s->limits.stack ? s->limits.stack : 2 * (int64_t)s->limits.cells);
  s->frames = s->frames_top = calloc(words + NL_TASK_DEPTH + (size_t)s->slots, sizeof(nl_val));
  if (!s->frames) return false;
  s->frames_end = s->frames + words;
  return true;
}

static void close_pool(nl_pool *p) {
  if (!p) return;
  pthread_mutex_lock(&p->lock);
  p->stop = true;
  pthread_cond_broadcast(&p->work);
  pthread_mutex_unlock(&p->lock);
  for (unsigned i = 0; i < p->count; ++i) {
    nl_worker *w = &p->workers[i];
    pthread_join(w->thread, NULL);
    free(w->local.vm.frame);
    free(w->local.forks);
    free(w->local.frames);
    free(w->local.stack);
    free(w->local.banks);
  }
  pthread_cond_destroy(&p->work);
  pthread_cond_destroy(&p->done);
  pthread_mutex_destroy(&p->lock);
  free(p);
}
void nl_session_set_stream_reserve(nl_session *s, bool enabled) {
  if (!s) return;
  s->stream_reserve = enabled;
  s->state_bound = s->pending_bound = 0;
}

nl_status nl_session_set_jobs(nl_session *s, unsigned jobs) {
  if (!s || !s->module || s->pool || !jobs || jobs > NL_MAX_JOBS)
    return NL_ERR_INVALID_ARG;
  if (jobs == 1) return NL_OK;
  unsigned threads = jobs-1 + NL_SPARES*jobs;
  nl_pool *p = calloc(1, sizeof(*p) + threads*sizeof(nl_worker));
  if (!p) return NL_ERR_OOM;
  if (pthread_mutex_init(&p->lock, NULL)) { free(p); return NL_ERR_OOM; }
  if (pthread_cond_init(&p->work, NULL)) {
    pthread_mutex_destroy(&p->lock); free(p); return NL_ERR_OOM;
  }
  if (pthread_cond_init(&p->done, NULL)) {
    pthread_cond_destroy(&p->work); pthread_mutex_destroy(&p->lock);
    free(p); return NL_ERR_OOM;
  }
  p->stats = &s->stats;
  p->owner = s;
  pthread_mutex_lock(&p->lock);
  for (; p->count < threads; ++p->count) {
    nl_worker *w = &p->workers[p->count];
    nl_session *child = &w->local;
    child->pool = p;
    child->module = s->module;
    child->limits = s->limits;
    child->slots = s->slots;
    child->parallel = 1;
    child->wanted = &no_workers;
    child->meter = ring;
    child->jobs = jobs;
    child->vm.first = s->vm.first;
    child->vm.second = s->vm.second;
    child->vm.cap = s->vm.cap;
    child->direct = s->direct;
    child->marks = s->marks;
    child->blocks = s->blocks;
    child->stack = calloc((size_t)s->vm.cap + 1, sizeof(nl_val));
    child->bank_cap = s->bank_cap;
    child->banks = calloc(4*(size_t)s->bank_cap, sizeof(uint32_t));
    child->vm.frame = calloc((size_t)s->slots + NL_FRAME_ROOM, sizeof(nl_val));
    child->frame_end = child->vm.frame ? child->vm.frame + s->slots + NL_FRAME_ROOM : NULL;
    if (!child->vm.frame || !child->banks || !child->stack || !open_frames(child) ||
        pthread_create(&w->thread, NULL, worker_main, child)) {
      free(child->vm.frame);
      free(child->frames);
      free(child->banks);
      free(child->stack);
      pthread_mutex_unlock(&p->lock);
      close_pool(p);
      return NL_ERR_OOM;
    }
  }
  p->limit = jobs;
  p->running = 1;
  pthread_mutex_unlock(&p->lock);
  s->pool = p;
  s->jobs = jobs;
  return NL_OK;
}

nl_parallel_stats nl_session_parallel_stats(const nl_session *s) {
  return s->stats;
}

/* All children join before collection. If we cannot resume in the current
   frame (for example, the owner's slice ran out), replay from the unchanged
   boundary with the original limits. The host alone commits. */
static nl_status native_dispatch(nl_session *s, nl_val boundary, nl_val *result) {
  nl_pool *p = s->pool;
  s->stats = (nl_parallel_stats){.peak_workers = 1};
  s->frames_top = s->frames;
  s->level = s->offered = 0;
  s->vm.instructions = s->limits.instructions;
  s->credits = 0;
  if (p && s->vm.instructions >= 256) {
    s->outstanding = s->task_depth = 0;
    p->debits = 0;
    p->failed = false;
    s->fork_top = s->forks;
    s->parallel = 1;
    if (!begin_turn(s, s->vm.instructions)) go_serial(s);
    else refill(s, s->vm.instructions);
    p->boundary = boundary;
    s->heap.made = s->heap.collections = 0;
    s->heap.base = s->vm.in_use;
    nl_status st = s->module->dispatch(s, boundary, result);
    int64_t left = remaining(s);
    drain(s, false);
    /* Tasks still count new ones until they are drained. */
    bool retry = st != NL_OK && s->parallel && s->stats.tasks;
    go_serial(s);
    s->stats.fresh = s->heap.made + s->vm.in_use - s->heap.base;
    s->stats.collections = s->heap.collections;
    if (!retry) {
      s->stats.debits = s->limits.instructions - (left > 0 ? left : 0);
      return st;
    }
    s->stats.retries = 1;
    s->stats.attempt_debits = s->limits.instructions - (left > 0 ? left : 0);
    s->frames_top = s->frames;
    collect(s, -1, &boundary, 1);
    s->vm.instructions = s->limits.instructions;
  }
  nl_status st = s->module->dispatch(s, boundary, result);
  s->stats.debits = s->limits.instructions -
                    (s->vm.instructions > 0 ? s->vm.instructions : 0);
  return st;
}

/* --- Session lifecycle --- */

/* Use at least NL_FORKS blocks if that leaves 64 cells in each. A finished
   task keeps a block or more until its join, and that many can be waiting.
   With fewer blocks they could hold most of the arena while nearly empty. */
static nl_blocks *open_blocks(int32_t cells) {
  nl_blocks *b = calloc(1, sizeof(*b));
  if (!b) return NULL;
  b->shift = 6;
  while (b->shift < NL_BLOCK_SHIFT && cells >> b->shift >= 2*NL_FORKS) ++b->shift;
  b->count = b->available = (int32_t)(((int64_t)cells + (1 << b->shift) - 1) >> b->shift);
  b->released = -1;
  size_t n = (size_t)b->count + 1;
  b->next = calloc(n, sizeof(*b->next));
  b->free = calloc(n, sizeof(*b->free));
  b->sized = calloc(n, sizeof(*b->sized));
  b->stamp = calloc(n, sizeof(*b->stamp));
  if (b->next && b->free && b->sized && b->stamp && !pthread_mutex_init(&b->lock, NULL)) return b;
  free(b->next);
  free(b->free);
  free(b->sized);
  free(b->stamp);
  free(b);
  return NULL;
}

static void close_blocks(nl_blocks *b) {
  pthread_mutex_destroy(&b->lock);
  free(b->next);
  free(b->free);
  free(b->sized);
  free(b->stamp);
  free(b);
}

/* Zeroed storage with an element per cell. Programs follow pointers all over
   it, so ask for huge pages if it is large enough to need many entries of
   the translation buffer. Small ones would only take longer to touch. */
enum { HUGE_PAGE = 1 << 21, HUGE_ARRAY = 1 << 26 };
static void *cell_array(size_t count, size_t size) {
  char *p = calloc(count, size);
#if defined(__linux__) && defined(MADV_HUGEPAGE)
  if (p && count * size >= HUGE_ARRAY) {
    size_t skip = -(uintptr_t)p % HUGE_PAGE;
    (void)madvise(p + skip, (count * size - skip) / HUGE_PAGE * HUGE_PAGE, MADV_HUGEPAGE);
  }
#endif
  return p;
}

nl_status nl_session_open_native(const nl_native_program *module, const nl_limits *limits, nl_session **out) {
  if (!module || module->body_count < 0) return NL_ERR_INVALID_ARG;
  bool direct = module->entry != 0;
  if (direct && module->body_count >= DIRECT_BODIES) return NL_ERR_EXHAUSTED;
  int32_t slots = 0, sites = 0;
  for (int64_t i = 0; i <= module->body_count; i++) {
    const nl_native_program *p = module + i;
    if (!p->dispatch || p->slots <= 0 || p->sites < 0 || (p->entry != 0) != direct ||
        p->first_site != sites || (p->sites && !p->bitmap)) return NL_ERR_INVALID_ARG;
    if (direct && p->sites > INT32_MAX - sites) return NL_ERR_INVALID_CAPACITY;
    if (direct) sites += p->sites;
    if (p->slots > INT32_MAX - 7 - slots) return NL_ERR_INVALID_CAPACITY;
    slots += p->slots;
  }
  if (!out) return NL_ERR_INVALID_ARG;
  *out = NULL;
  nl_limits lim = limits ? *limits : nl_default_limits();
  if (lim.cells < 0 || lim.bank_words < 1 || lim.bank_words > INT32_MAX / 32 || lim.instructions < 0 ||
      lim.stack < 0 || lim.stack > PTRDIFF_MAX / 16) {
    return NL_ERR_INVALID_CAPACITY;
  }

  nl_session *s = (nl_session *)calloc(1, sizeof(nl_session));
  if (!s) return NL_ERR_OOM;
  s->slots = slots;
  s->jobs = 1;
  s->wanted = &no_workers;
  s->meter = ring;
  go_serial(s);
  s->module = s->active = module;
  s->limits = lim;
  s->vm.instructions = lim.instructions;
  s->vm.cap = lim.cells;
  s->direct = direct;
  s->bank_cap = 2 * lim.bank_words;

  size_t ncells = (size_t)lim.cells + 1U;
  if (!(s->blocks = open_blocks(lim.cells))) {
    free(s);
    return NL_ERR_OOM;
  }
  s->vm.first = cell_array(ncells, sizeof(nl_val));
  s->vm.second = cell_array(ncells, sizeof(nl_val));
  s->marks = (uint8_t *)calloc(ncells, sizeof(uint8_t));
  s->stack = (nl_val *)calloc(ncells, sizeof(nl_val));
  s->memo = (nl_val *)calloc(ncells, sizeof(nl_val));
  s->vm.frame = (nl_val *)calloc((size_t)slots + NL_FRAME_ROOM, sizeof(nl_val));
  if (s->vm.frame) s->frame_end = s->vm.frame + slots + NL_FRAME_ROOM;
  s->banks = (uint32_t *)calloc((size_t)(4 * s->bank_cap), sizeof(uint32_t));

  if (!s->vm.first || !s->vm.second || !s->marks || !s->stack || !s->memo || !s->vm.frame ||
      !s->banks || !open_frames(s)) {
    nl_session_close(s);
    return NL_ERR_OOM;
  }

  open_heap(&s->heap, 0);
  fill_run(s, 1, 0, 0);

  *out = s;
  return NL_OK;
}

void nl_session_close(nl_session *s) {
  if (!s) return;
  close_pool(s->pool);
  close_blocks(s->blocks);
  decode_reset(s);
  free(s->vm.first);
  free(s->vm.second);
  free(s->marks);
  free(s->stack);
  free(s->refs);
  free(s->runs);
  free(s->memo);
  free(s->vm.frame);
  free(s->forks);
  free(s->frames);
  free(s->banks);
  free(s);
}

void nl_session_begin_marshal(nl_session *s) {
  if (!s) return;
  s->stats = (nl_parallel_stats){0};
  decode_reset(s);
}

void nl_session_abort_marshal(nl_session *s) {
  if (!s) return;
  collect(s, -1, NULL, 0);
}

/* Only committed edges count. A change from zero to one exposes a node's
   two outgoing edges exactly once, even in a DAG. The inverse walk stops
   at any node still reachable from the new roots. Each node can have at
   most two edges per other cell plus two roots, which fits uint32_t. */
static void change_edge(nl_session *s, int32_t *top, nl_val v, bool add) {
  if (v < NL_PAIR_TAG) return;
  uint32_t *refs = &s->refs[addr_of(v)];
  if (add ? (*refs)++ == 0 : --(*refs) == 0)
    s->stack[++*top] = v;
}

static void change_roots(nl_session *s, nl_val state, nl_val size, bool add) {
  int32_t top = 0;
  change_edge(s, &top, state, add);
  change_edge(s, &top, size, add);
  while (top) {
    nl_val v = s->stack[top--];
    int32_t a = addr_of(v);
    if (is_ordinary(v)) change_edge(s, &top, s->vm.first[a], add);
    change_edge(s, &top, s->vm.second[a], add);
    if (!add) free_run(s, a, a);
  }
}

/* A full collection has just released every block without live cells. Take
   the lowest ones first from now on, so the index can stay small. */
static void order_blocks(nl_blocks *b) {
  while (b->high && b->free[b->high-1] < 0) --b->high;
  b->released = -1;
  for (int32_t i = b->high; i-- > 0;)
    if (b->free[i] < 0) {
      b->next[i] = b->released;
      b->released = i;
    }
}

/* Count the edges between the cells of the state. Allocation needs no
   write barrier, because it only fills runs that note_run records. A
   collection invalidates the index. */
static bool index_state(nl_session *s) {
  /* Cover the live set, at most as many fresh cells and a few blocks. A
     large configured arena need not imply a large auxiliary allocation. */
  nl_blocks *b = s->blocks;
  order_blocks(b);
  int64_t want = 2*(int64_t)s->vm.in_use + ((int64_t)2 << b->shift);
  int32_t limit = want < s->vm.cap ? block_last(s, block_of(b, (int32_t)want)) : s->vm.cap;
  if (b->high && block_last(s, b->high-1) > limit) return false;
  size_t bytes = ((size_t)limit + 1) * sizeof(*s->refs);
  if (limit != s->ref_limit) {
    uint32_t *refs = realloc(s->refs, bytes);
    if (!refs) return false;
    s->refs = refs;
    s->ref_limit = limit;
  }
  memset(s->refs, 0, bytes);
  change_roots(s, s->state, s->state_size, true);
  return true;
}

static void commit_changes(nl_session *s) {
  change_roots(s, s->pending_state, s->pending_size, true);
  s->runs[s->run_count-1].last = s->vm.next_free - 1;
  for (int32_t i = 0; i < s->run_count; ++i) {
    nl_run r = s->runs[i];
    for (int32_t a = r.first; a <= r.last; ++a) {
      if (s->refs[a]) continue;
      int32_t start = a;
      while (a < r.last && !s->refs[a+1]) ++a;
      free_run(s, start, a);
    }
  }
  change_roots(s, s->state, s->state_size, false);
}

void nl_session_commit(nl_session *s) {
  if (!s) return;
  int32_t fresh = s->vm.in_use - s->indexed_live;
  bool small = s->indexed_live && fresh <= s->indexed_live && !s->pool;
  if (small) commit_changes(s);
  s->state_bound = s->pending_bound;
  s->direct_state = s->pending_direct;
  s->state = s->pending_state;
  s->state_size = s->pending_size;
  if (!small) {
    int32_t before = s->vm.in_use;
    collect(s, -1, NULL, 0);
    /* Amortize indexing over streams with more state than garbage. */
    if (s->pool || s->vm.in_use < 256 || before - s->vm.in_use > s->vm.in_use ||
        !index_state(s)) return;
  }
  s->indexed_live = s->vm.in_use;
  s->run_count = 0;
  note_run(s);
}

void nl_session_rollback(nl_session *s) {
  if (!s) return;
  collect(s, -1, NULL, 0);
}

static nl_status host_split(nl_session *s, nl_val v, nl_val *fst_out, nl_val *snd_out) {
  if (is_ordinary(v)) {
    *fst_out = s->vm.first[addr_of(v)];
    *snd_out = s->vm.second[addr_of(v)];
    return NL_OK;
  }
  *fst_out = 0;
  return tail_val(s, make_ctx(CTX_STAGING), v, snd_out);
}

static nl_status step_value(nl_session *s, nl_val input, nl_val *output_out, bool parsed) {
  if (!s || !output_out) return NL_ERR_INVALID_ARG;
  nl_ctx stg = make_ctx(CTX_STAGING);
  nl_val count = 0;
  bool used_marks = false;
  nl_status st = count_nodes(s, input, &count, &used_marks);
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  /* Parsing retains every allocated cell in the input. An immediate
     size means all subtree sizes were immediate too, so there are no
     temporary limbs to reclaim. Direct marshalling may leave garbage. */
  if (is_ordinary(input) && input != s->state && (!parsed || count >= NL_PAIR_TAG)) {
    nl_val roots[2] = { input, count };
    collect(s, -1, roots, 2);
  } else if (used_marks) {
    clear_marks(s);
  }

  nl_val sizes = 0, values = 0, boundary = 0;
  st = cons_val(s, stg, s->state_size, count, &sizes);
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  st = cons_val(s, stg, s->state, input, &values);
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  st = cons_val(s, stg, sizes, values, &boundary);
  if (st != NL_OK) { nl_session_rollback(s); return st; }

  nl_val result = 0;
  s->pending_bound = 0;
  st = native_dispatch(s, boundary, &result);
  if (st != NL_OK) { nl_session_rollback(s); return st; }

  nl_val candidate = 0, output = 0;
  st = host_split(s, result, &candidate, &output);
  if (st == NL_ERR_EXHAUSTED) {
    nl_val roots[1] = { result };
    collect(s, -1, roots, 1);
    st = host_split(s, result, &candidate, &output);
  }
  if (st != NL_OK) { nl_session_rollback(s); return st; }

  nl_val next_size = 0;
  used_marks = false;
  st = count_nodes(s, candidate, &next_size, &used_marks);
  if (st == NL_ERR_EXHAUSTED) {
    nl_val roots[2] = { candidate, output };
    collect(s, -1, roots, 2);
    count_uses(s, candidate);
    st = count_nodes(s, candidate, &next_size, &used_marks);
  }
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  if (used_marks || s->native_counts) clear_marks(s);

  s->pending_direct = s->direct_state || !parsed;
  s->pending_state = candidate;
  s->pending_size = next_size;
  *output_out = output;
  return NL_OK;
}

nl_status nl_session_step_val(nl_session *s, nl_val input, nl_val *output_out) {
  return step_value(s, input, output_out, false);
}

/* --- Direct arena value marshalling helpers --- */

static bool is_valid_scalar(uint64_t cp) {
  return cp <= 0x10FFFFULL && (cp < 0xD800ULL || cp > 0xDFFFULL);
}

nl_status nl_val_u64(nl_session *s, uint64_t n, nl_val *out) {
  return word_val(s, make_ctx(CTX_LOADING), n, out);
}

nl_status nl_val_char(nl_session *s, uint32_t cp, nl_val *out) {
  if (!is_valid_scalar((uint64_t)cp)) return NL_ERR_INVALID_ARG;
  return nl_val_u64(s, (uint64_t)cp, out);
}

nl_status nl_val_pair(nl_session *s, nl_val a, nl_val b, nl_val *out) {
  return cons_val(s, make_ctx(CTX_LOADING), a, b, out);
}

static bool decode_utf8_cp(const unsigned char *p, size_t len, size_t *pos, uint32_t *cp) {
  if (*pos >= len) return false;
  unsigned char b0 = p[*pos];
  if (b0 < 0x80) {
    *cp = b0;
    *pos += 1;
    return true;
  } else if ((b0 & 0xE0) == 0xC0 && *pos + 1 < len) {
    unsigned char b1 = p[*pos + 1];
    if ((b1 & 0xC0) != 0x80) return false;
    uint32_t v = ((uint32_t)(b0 & 0x1F) << 6) | (uint32_t)(b1 & 0x3F);
    if (v < 0x80) return false;
    *cp = v;
    *pos += 2;
    return true;
  } else if ((b0 & 0xF0) == 0xE0 && *pos + 2 < len) {
    unsigned char b1 = p[*pos + 1], b2 = p[*pos + 2];
    if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80) return false;
    uint32_t v = ((uint32_t)(b0 & 0x0F) << 12) | ((uint32_t)(b1 & 0x3F) << 6) | (uint32_t)(b2 & 0x3F);
    if (v < 0x800 || (v >= 0xD800 && v <= 0xDFFF)) return false;
    *cp = v;
    *pos += 3;
    return true;
  } else if ((b0 & 0xF8) == 0xF0 && *pos + 3 < len) {
    unsigned char b1 = p[*pos + 1], b2 = p[*pos + 2], b3 = p[*pos + 3];
    if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80) return false;
    uint32_t v = ((uint32_t)(b0 & 0x07) << 18) | ((uint32_t)(b1 & 0x3F) << 12)
               | ((uint32_t)(b2 & 0x3F) << 6) | (uint32_t)(b3 & 0x3F);
    if (v < 0x10000 || v > 0x10FFFF) return false;
    *cp = v;
    *pos += 4;
    return true;
  }
  return false;
}

nl_status nl_val_text(nl_session *s, const char *utf8, size_t len, nl_val *out) {
  if (len > 0 && !utf8) return NL_ERR_INVALID_ARG;
  /* Decode code points into a temporary buffer so we can cons right-to-left. */
  uint32_t *cps = NULL;
  size_t count = 0;
  if (len > 0) {
    cps = (uint32_t *)malloc(len * sizeof(uint32_t));
    if (!cps) return NL_ERR_OOM;
    size_t pos = 0;
    while (pos < len) {
      uint32_t cp = 0;
      if (!decode_utf8_cp((const unsigned char *)utf8, len, &pos, &cp)) {
        free(cps);
        return NL_ERR_INVALID_ARG;
      }
      cps[count++] = cp;
    }
  }
  nl_val acc = 0;
  nl_status st = NL_OK;
  for (size_t i = count; i > 0; i--) {
    st = nl_val_pair(s, (nl_val)cps[i - 1], acc, &acc);
    if (st != NL_OK) break;
  }
  free(cps);
  if (st != NL_OK) return st;
  *out = acc;
  return NL_OK;
}

nl_val nl_val_fst(const nl_session *s, nl_val v) {
  return is_ordinary(v) ? s->vm.first[addr_of(v)] : 0;
}

nl_val nl_val_snd(const nl_session *s, nl_val v) {
  if (is_ordinary(v)) return s->vm.second[addr_of(v)];
  if (v < NL_PAIR_TAG) return (v == 0) ? 0 : (v - 1ULL);
  return 0;
}

nl_status nl_val_as_u64(const nl_session *s, nl_val v, uint64_t *out) {
  if (is_ordinary(v)) return NL_ERR_DECODE;
  if (v < NL_PAIR_TAG) {
    *out = v;
    return NL_OK;
  }
  /* 1-limb numeral fits in uint64_t; multi-limb overflows uint64_t. */
  int32_t a = addr_of(v);
  if (s->vm.second[a] != 0) return NL_ERR_DECODE;
  *out = s->vm.first[a];
  return NL_OK;
}

nl_status nl_val_as_bool(const nl_session *s, nl_val v, bool *out) {
  uint64_t n = 0;
  nl_status st = nl_val_as_u64(s, v, &n);
  if (st != NL_OK) return st;
  if (n > 1ULL) return NL_ERR_DECODE;
  *out = (n != 0);
  return NL_OK;
}

nl_status nl_val_as_char(const nl_session *s, nl_val v, uint32_t *out) {
  uint64_t cp = 0;
  nl_status st = nl_val_as_u64(s, v, &cp);
  if (st != NL_OK || !is_valid_scalar(cp)) return NL_ERR_DECODE;
  *out = (uint32_t)cp;
  return NL_OK;
}

static size_t utf8_cp_len(uint32_t cp) {
  if (cp < 0x80) return 1;
  if (cp < 0x800) return 2;
  if (cp < 0x10000) return 3;
  return 4;
}

static void utf8_write_cp(char *dst, size_t *pos, uint32_t cp) {
  if (cp < 0x80) {
    dst[(*pos)++] = (char)cp;
  } else if (cp < 0x800) {
    dst[(*pos)++] = (char)(0xC0 | (cp >> 6));
    dst[(*pos)++] = (char)(0x80 | (cp & 0x3F));
  } else if (cp < 0x10000) {
    dst[(*pos)++] = (char)(0xE0 | (cp >> 12));
    dst[(*pos)++] = (char)(0x80 | ((cp >> 6) & 0x3F));
    dst[(*pos)++] = (char)(0x80 | (cp & 0x3F));
  } else {
    dst[(*pos)++] = (char)(0xF0 | (cp >> 18));
    dst[(*pos)++] = (char)(0x80 | ((cp >> 12) & 0x3F));
    dst[(*pos)++] = (char)(0x80 | ((cp >> 6) & 0x3F));
    dst[(*pos)++] = (char)(0x80 | (cp & 0x3F));
  }
}

nl_status nl_val_read_text(nl_session *s, nl_val v, nl_str *out) {
  size_t total_bytes = 0;
  nl_val cur = v;
  while (!nl_val_is_zero(cur)) {
    if (nl_val_is_limb(cur)) return NL_ERR_DECODE;
    uint32_t cp = 0;
    nl_status st = nl_val_as_char(s, nl_val_fst(s, cur), &cp);
    if (st != NL_OK) return st;
    total_bytes += utf8_cp_len(cp);
    cur = nl_val_snd(s, cur);
  }
  char *buf = (char *)nl_decode_alloc(s, total_bytes + 1U);
  if (!buf) return NL_ERR_OOM;
  size_t pos = 0;
  cur = v;
  while (!nl_val_is_zero(cur)) {
    uint32_t cp = 0;
    (void)nl_val_as_char(s, nl_val_fst(s, cur), &cp);
    utf8_write_cp(buf, &pos, cp);
    cur = nl_val_snd(s, cur);
  }
  buf[pos] = '\0';
  out->data = buf;
  out->len = pos;
  return NL_OK;
}

/* --- Canonical text boundary (parser and formatter) --- */

static nl_status bank_mul_add_u32(nl_session *s, nl_bank b, uint32_t factor, uint32_t addend) {
  int32_t n = s->bank_len[b];
  uint32_t *p = bank_ptr(s, b);
  uint64_t carry = addend;
  for (int32_t i = 0; i < n; i++) {
    uint64_t cur = (uint64_t)p[i] * (uint64_t)factor + carry;
    p[i] = (uint32_t)(cur & 0xffffffffULL);
    carry = cur >> 32;
  }
  while (carry != 0) {
    nl_status st = bank_reserve(s, b, n + 1);
    if (st != NL_OK) return st;
    p[n] = (uint32_t)(carry & 0xffffffffULL);
    carry >>= 32;
    n++;
  }
  s->bank_len[b] = n;
  return NL_OK;
}

static uint32_t bank_divmod_u32(nl_session *s, nl_bank b, uint32_t divisor) {
  int32_t n = s->bank_len[b];
  uint32_t *p = bank_ptr(s, b);
  uint64_t rem = 0;
  for (int32_t i = n; i > 0; i--) {
    uint64_t num = (rem << 32) | (uint64_t)p[i - 1];
    p[i - 1] = (uint32_t)(num / divisor);
    rem = num % divisor;
  }
  bank_trim(s, b, n);
  return (uint32_t)rem;
}

static nl_status input_cons(nl_session *s, nl_val x, nl_val y, nl_val *out) {
  if (x == 0 && y >= NL_LIMB_TAG) {
    nl_status st = load_bank(s, BANK_A, y);
    if (st != NL_OK) return st;
    st = bank_increment(s, BANK_A, 1ULL);
    if (st != NL_OK) return st;
    nl_val cur = y;
    while (cur != 0) {
      int32_t a = addr_of(cur);
      cur = s->vm.second[a];
      release_cell(s, a);
    }
    return save_bank(s, make_ctx(CTX_LOADING), BANK_A, out);
  }
  return cons_val(s, make_ctx(CTX_LOADING), x, y, out);
}

static bool is_ascii_space(uint32_t cp) {
  return cp == ' ' || cp == '\t' || cp == '\n' || cp == '\r' || cp == '\v' || cp == '\f';
}

typedef enum {
  P_WANT = 0,
  P_DONE,
  P_DECIMAL,
  P_WIDE,
  P_QUOTED,
  P_ESCAPED
} parse_phase;

static nl_status parse_close(nl_session *s, uint8_t *kinds, nl_val *vals,
                             int32_t *depth, uint8_t end_tag) {
  int32_t i = *depth;
  bool first = true;
  nl_val acc = 0;
  while (i > 0) {
    uint8_t tag = kinds[i - 1];
    if (tag == 'v') {
      nl_val v = vals[i - 1];
      if (first && end_tag == ')') {
        acc = v;
      } else {
        nl_status st = input_cons(s, v, acc, &acc);
        if (st != NL_OK) return st;
      }
      first = false;
      i--;
    } else {
      if (tag != end_tag) return NL_ERR_INVALID_SYNTAX;
      kinds[i - 1] = 'v';
      vals[i - 1] = acc;
      *depth = i;
      return NL_OK;
    }
  }
  return NL_ERR_INVALID_SYNTAX;
}

static nl_status parse_canonical_value(nl_session *s, const char *utf8, size_t len,
                                       int32_t parse_slots, nl_val *out) {
  if (parse_slots < 0) return NL_ERR_INVALID_CAPACITY;
  uint8_t *kinds = parse_slots > 0 ? (uint8_t *)malloc((size_t)parse_slots) : NULL;
  nl_val *vals = parse_slots > 0 ? (nl_val *)malloc((size_t)parse_slots * sizeof(nl_val)) : NULL;
  if (parse_slots > 0 && (!kinds || !vals)) {
    free(kinds);
    free(vals);
    return NL_ERR_OOM;
  }

  int32_t d = 0;
  parse_phase phase = P_WANT;
  uint64_t dec_val = 0;
  uint32_t wide_factor = 1;
  uint32_t wide_chunk = 0;
  size_t pos = 0;
  nl_status st = NL_OK;

  while (pos < len) {
    uint32_t cp = 0;
    if (!decode_utf8_cp((const unsigned char *)utf8, len, &pos, &cp)) {
      st = NL_ERR_INVALID_SYNTAX;
      goto cleanup;
    }

    if (phase == P_DECIMAL) {
      if (cp >= '0' && cp <= '9') {
        uint64_t dig = (uint64_t)(cp - '0');
        if (dec_val <= ((NL_PAIR_TAG - 1ULL) - dig) / 10ULL) {
          dec_val = dec_val * 10ULL + dig;
        } else {
          st = load_bank(s, BANK_A, dec_val);
          if (st != NL_OK) goto cleanup;
          st = bank_mul_add_u32(s, BANK_A, 10U, (uint32_t)dig);
          if (st != NL_OK) goto cleanup;
          phase = P_WIDE;
          wide_factor = 1U;
          wide_chunk = 0U;
        }
        continue;
      }
      if (d == parse_slots) { st = NL_ERR_PARSE_STACK_FULL; goto cleanup; }
      kinds[d] = 'v';
      vals[d] = dec_val;
      d++;
      phase = P_DONE;
    } else if (phase == P_WIDE) {
      if (cp >= '0' && cp <= '9') {
        uint32_t dig = (uint32_t)(cp - '0');
        wide_factor *= 10U;
        wide_chunk = wide_chunk * 10U + dig;
        if (wide_factor == 1000000000U) {
          st = bank_mul_add_u32(s, BANK_A, wide_factor, wide_chunk);
          if (st != NL_OK) goto cleanup;
          wide_factor = 1U;
          wide_chunk = 0U;
        }
        continue;
      }
      if (wide_factor > 1U) {
        st = bank_mul_add_u32(s, BANK_A, wide_factor, wide_chunk);
        if (st != NL_OK) goto cleanup;
      }
      nl_val v = 0;
      st = save_bank(s, make_ctx(CTX_LOADING), BANK_A, &v);
      if (st != NL_OK) goto cleanup;
      if (d == parse_slots) { st = NL_ERR_PARSE_STACK_FULL; goto cleanup; }
      kinds[d] = 'v';
      vals[d] = v;
      d++;
      phase = P_DONE;
    }

    if (phase == P_DONE) {
      if (is_ascii_space(cp)) {
        continue;
      } else if (cp == ',' && d > 1) {
        phase = P_WANT;
      } else if (cp == ')' || cp == ']') {
        st = parse_close(s, kinds, vals, &d, (uint8_t)cp);
        if (st != NL_OK) goto cleanup;
      } else {
        st = NL_ERR_INVALID_SYNTAX;
        goto cleanup;
      }
    } else if (phase == P_ESCAPED) {
      uint32_t ch = (cp == 'n') ? (uint32_t)'\n' : cp;
      if (d == parse_slots) { st = NL_ERR_PARSE_STACK_FULL; goto cleanup; }
      kinds[d] = 'v';
      vals[d] = (nl_val)ch;
      d++;
      phase = P_QUOTED;
    } else if (phase == P_QUOTED) {
      if (cp == '"') {
        st = parse_close(s, kinds, vals, &d, (uint8_t)'"');
        if (st != NL_OK) goto cleanup;
        phase = P_DONE;
      } else if (cp == '\\') {
        phase = P_ESCAPED;
      } else {
        if (d == parse_slots) { st = NL_ERR_PARSE_STACK_FULL; goto cleanup; }
        kinds[d] = 'v';
        vals[d] = (nl_val)cp;
        d++;
      }
    } else { /* P_WANT */
      if (is_ascii_space(cp)) {
        continue;
      } else if (cp >= '0' && cp <= '9') {
        dec_val = (uint64_t)(cp - '0');
        phase = P_DECIMAL;
      } else if (cp == '(') {
        if (d == parse_slots) { st = NL_ERR_PARSE_STACK_FULL; goto cleanup; }
        kinds[d] = ')';
        vals[d] = 0;
        d++;
      } else if (cp == '[') {
        if (d == parse_slots) { st = NL_ERR_PARSE_STACK_FULL; goto cleanup; }
        kinds[d] = ']';
        vals[d] = 0;
        d++;
      } else if (cp == '"') {
        if (d == parse_slots) { st = NL_ERR_PARSE_STACK_FULL; goto cleanup; }
        kinds[d] = '"';
        vals[d] = 0;
        d++;
        phase = P_QUOTED;
      } else if (cp == ')' || cp == ']') {
        st = parse_close(s, kinds, vals, &d, (uint8_t)cp);
        if (st != NL_OK) goto cleanup;
        phase = P_DONE;
      } else {
        st = NL_ERR_INVALID_SYNTAX;
        goto cleanup;
      }
    }
  }

  if (phase == P_DECIMAL) {
    if (d == parse_slots) { st = NL_ERR_PARSE_STACK_FULL; goto cleanup; }
    kinds[d] = 'v';
    vals[d] = dec_val;
    d++;
  } else if (phase == P_WIDE) {
    if (wide_factor > 1U) {
      st = bank_mul_add_u32(s, BANK_A, wide_factor, wide_chunk);
      if (st != NL_OK) goto cleanup;
    }
    nl_val v = 0;
    st = save_bank(s, make_ctx(CTX_LOADING), BANK_A, &v);
    if (st != NL_OK) goto cleanup;
    if (d == parse_slots) { st = NL_ERR_PARSE_STACK_FULL; goto cleanup; }
    kinds[d] = 'v';
    vals[d] = v;
    d++;
  } else if (phase != P_DONE) {
    st = NL_ERR_INVALID_SYNTAX;
    goto cleanup;
  }

  if (d != 1 || kinds[0] != 'v') {
    st = NL_ERR_INVALID_SYNTAX;
    goto cleanup;
  }
  *out = vals[0];

cleanup:
  free(kinds);
  free(vals);
  return st;
}

static size_t u64_dec_len(uint64_t v) {
  size_t k = 1;
  while (v >= 10ULL) { v /= 10ULL; k++; }
  return k;
}

static void u64_emit(char *buf, size_t *pos, uint64_t v) {
  char tmp[24];
  size_t n = 0;
  do {
    tmp[n++] = (char)('0' + (v % 10ULL));
    v /= 10ULL;
  } while (v != 0);
  while (n > 0) buf[(*pos)++] = tmp[--n];
}

/* Convert wide limb value into reverse-order decimal digits in dbuf. */
static nl_status wide_to_digits(nl_session *s, nl_val v, uint8_t *dbuf, size_t *len_out) {
  nl_status st = load_bank(s, BANK_A, v);
  if (st != NL_OK) return st;
  size_t i = 0;
  for (;;) {
    uint32_t chunk = bank_divmod_u32(s, BANK_A, 1000000000U);
    bool final = (s->bank_len[BANK_A] == 0);
    for (int k = 0; k < 9; k++) {
      dbuf[i++] = (uint8_t)(chunk % 10U);
      chunk /= 10U;
      if (final && chunk == 0U) {
        *len_out = i;
        return NL_OK;
      }
    }
  }
}

static nl_status measure_val_bytes(nl_session *s, nl_val v, uint8_t *dbuf,
                                   size_t budget, size_t *out) {
  if (is_ordinary(v)) {
    *out = (size_t)(s->memo[addr_of(v)] & ~NL_PAIR_TAG);
    return NL_OK;
  }
  if (v < NL_PAIR_TAG) {
    size_t k = u64_dec_len(v);
    if (k > budget) return NL_ERR_OUTPUT_LIMIT;
    *out = k;
    return NL_OK;
  }
  size_t k = 0;
  nl_status st = wide_to_digits(s, v, dbuf, &k);
  if (st != NL_OK) return st;
  if (k > budget) return NL_ERR_OUTPUT_LIMIT;
  *out = k;
  return NL_OK;
}

static nl_status format_canonical_value(nl_session *s, nl_val root, int32_t output_bytes,
                                        const char **out_data, size_t *out_len) {
  if (output_bytes < 0) return NL_ERR_INVALID_CAPACITY;
  size_t budget = (size_t)output_bytes;

  if (root < NL_PAIR_TAG) {
    size_t total = u64_dec_len(root);
    if (total > budget) return NL_ERR_OUTPUT_LIMIT;
    char *buf = (char *)nl_decode_alloc(s, total + 1U);
    if (!buf) return NL_ERR_OOM;
    size_t pos = 0;
    u64_emit(buf, &pos, root);
    buf[pos] = '\0';
    *out_data = buf;
    *out_len = pos;
    return NL_OK;
  }

  /* Maximum decimal digits in one bank: 20 * bank_words + 16. */
  size_t dbuf_cap = (size_t)s->limits.bank_words * 20U + 32U;
  uint8_t *dbuf = (uint8_t *)malloc(dbuf_cap);
  if (!dbuf) return NL_ERR_OOM;

  if (!is_ordinary(root)) {
    size_t k = 0;
    nl_status st = wide_to_digits(s, root, dbuf, &k);
    if (st != NL_OK) { free(dbuf); return st; }
    if (k > budget) { free(dbuf); return NL_ERR_OUTPUT_LIMIT; }
    char *buf = (char *)nl_decode_alloc(s, k + 1U);
    if (!buf) { free(dbuf); return NL_ERR_OOM; }
    for (size_t i = 0; i < k; i++) buf[i] = (char)('0' + dbuf[k - 1U - i]);
    buf[k] = '\0';
    free(dbuf);
    *out_data = buf;
    *out_len = k;
    return NL_OK;
  }

  /* Tag byte lengths so a later node count cannot mistake them for
     persistent sizes. The output budget is bounded by INT32_MAX. */
  /* Pass 1: measure total formatted size and classify tuple (3) vs list (4). */
  int32_t d = 0;
  nl_val cur = root;
  nl_status st = NL_OK;
  for (;;) {
    while (is_ordinary(cur)) {
      int32_t a = addr_of(cur);
      if (s->marks[a] >= 3) break;
      s->stack[++d] = cur;
      s->marks[a] = 1;
      cur = s->vm.first[a];
    }
    while (d > 0) {
      nl_val v = s->stack[d];
      int32_t a = addr_of(v);
      nl_val b = s->vm.second[a];
      if (s->marks[a] == 1) {
        s->marks[a] = 2;
        cur = b;
        break;
      } else {
        size_t x = 0, y = 0;
        st = measure_val_bytes(s, s->vm.first[a], dbuf, budget, &x);
        if (st != NL_OK) goto done_marks;
        st = measure_val_bytes(s, b, dbuf, budget, &y);
        if (st != NL_OK) goto done_marks;
        bool is_list = is_ordinary(b) ? (s->marks[addr_of(b)] == 4) : (b == 0);
        bool singleton = is_ordinary(b) && (s->vm.second[addr_of(b)] == 0);
        size_t total = 0;
        if (singleton) {
          if (y > budget - (x - 1U)) { st = NL_ERR_OUTPUT_LIMIT; goto done_marks; }
          total = (x - 1U) + y;
        } else {
          size_t extra = is_ordinary(b) ? 2U : 4U;
          if (x > budget || y > budget - x || extra > budget - x - y) {
            st = NL_ERR_OUTPUT_LIMIT;
            goto done_marks;
          }
          total = x + y + extra;
        }
        s->memo[a] = NL_PAIR_TAG | (nl_val)total;
        s->marks[a] = is_list ? 4 : 3;
        d--;
      }
    }
    if (d == 0) break;
  }

  size_t total = (size_t)(s->memo[addr_of(root)] & ~NL_PAIR_TAG);
  char *buf = (char *)nl_decode_alloc(s, total + 1U);
  if (!buf) { st = NL_ERR_OOM; goto done_marks; }

  /* Pass 2: render flattened spines into buf using stack (bit 62 = list flag). */
  size_t pos = 0;
  d = 0;
  cur = root;
  for (;;) {
    if (!is_ordinary(cur)) {
      if (cur < NL_PAIR_TAG) {
        u64_emit(buf, &pos, cur);
      } else {
        size_t k = 0;
        (void)wide_to_digits(s, cur, dbuf, &k);
        for (size_t i = 0; i < k; i++) buf[pos++] = (char)('0' + dbuf[k - 1U - i]);
      }
    } else {
      int32_t a = addr_of(cur);
      nl_val b = s->vm.second[a];
      bool is_list = (s->marks[a] == 4) && is_ordinary(b);
      buf[pos++] = is_list ? '[' : '(';
      s->stack[++d] = is_list ? (cur | ((uint64_t)1ULL << 62)) : cur;
      cur = s->vm.first[a];
      continue;
    }

    while (d > 0) {
      nl_val item = s->stack[d];
      bool is_list = (item & ((uint64_t)1ULL << 62)) != 0;
      nl_val node = item & ~((uint64_t)1ULL << 62);
      nl_val b = s->vm.second[addr_of(node)];
      if (is_list && b == 0) {
        buf[pos++] = ']';
        d--;
      } else {
        buf[pos++] = ',';
        buf[pos++] = ' ';
        if (is_ordinary(b)) {
          s->stack[d] = is_list ? (b | ((uint64_t)1ULL << 62)) : b;
          cur = s->vm.first[addr_of(b)];
          goto next_node;
        } else {
          if (b < NL_PAIR_TAG) {
            u64_emit(buf, &pos, b);
          } else {
            size_t k = 0;
            (void)wide_to_digits(s, b, dbuf, &k);
            for (size_t i = 0; i < k; i++) buf[pos++] = (char)('0' + dbuf[k - 1U - i]);
          }
          buf[pos++] = ')';
          d--;
        }
      }
    }
    break;
  next_node:
    ;
  }

  buf[pos] = '\0';
  *out_data = buf;
  *out_len = pos;

done_marks:
  clear_marks(s);
  free(dbuf);
  return st;
}

nl_status nl_session_seed_str(nl_session *s, const char *utf8, size_t len, int32_t parse_slots) {
  if (!s || (!utf8 && len > 0)) return NL_ERR_INVALID_ARG;
  nl_val v = 0;
  nl_status st = parse_canonical_value(s, utf8, len, parse_slots, &v);
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  nl_val sz = 0;
  bool used_marks = false;
  st = count_nodes(s, v, &sz, &used_marks);
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  s->state_bound = 0;
  s->direct_state = false;
  s->state = v;
  s->state_size = sz;
  collect(s, -1, NULL, 0);
  return NL_OK;
}

nl_status nl_session_step_str(nl_session *s, const char *utf8, size_t len,
                              int32_t parse_slots, int32_t output_bytes,
                              const char **out_data, size_t *out_len) {
  if (!s || (!utf8 && len > 0) || !out_data || !out_len) return NL_ERR_INVALID_ARG;
  nl_session_begin_marshal(s);
  nl_val input = 0;
  nl_status st = parse_canonical_value(s, utf8, len, parse_slots, &input);
  if (st != NL_OK) { nl_session_abort_marshal(s); return st; }
  nl_val output = 0;
  st = step_value(s, input, &output, true);
  if (st != NL_OK) return st;
  st = format_canonical_value(s, output, output_bytes, out_data, out_len);
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  nl_session_commit(s);
  return NL_OK;
}

/* --- Entry points for code from version 5 compilers --- */

/* Generated routines call each other directly and have no prologue. RBX
   holds the session, RBP the routine's frame, R12 and R14 the two halves of
   the arena, R15 the limb tag and R13 the next free cell with the tag of an
   ordinary pair. Every other register is volatile. A routine takes a value
   in RAX or finds its arguments at the start of its frame, and returns one
   in RAX.

   These stubs take the call site in ESI and other operands in RCX, RDX and
   R8, and return a value in RAX. Sites are numbered across the module. A
   refusal drops the whole native stack and returns the status to C, so
   generated code has no test after a call.

   A call between routines leaves a record above its return address: the
   site, a spare word and the caller's frame. The collector walks these from
   the innermost routine to the -1 that dispatch pushes. */
#if defined(__x86_64__) && defined(__GNUC__) && defined(__ELF__)

#define NL_ENTRY(name) \
  ".globl " #name "\n.type " #name ",@function\n.p2align 4\n" #name ":\n"

/* Give the allocator's state back to the session. Preserves RAX. */
#define NL_SYNC \
  "  movl %%r13d, %%ecx\n" \
  "  subl %c[next](%%rbx), %%ecx\n" \
  "  addl %%ecx, %c[used](%%rbx)\n" \
  "  movl %%r13d, %c[next](%%rbx)\n"

/* Take it again. Preserves RAX. */
#define NL_RELOAD \
  "  movslq %c[next](%%rbx), %%r13\n" \
  "  btsq $63, %%r13\n" \
  "  movslq %c[upper](%%rbx), %%rcx\n" \
  "  btsq $63, %%rcx\n" \
  "  movq %%rcx, %c[last](%%rbx)\n"

/* OUT is the argument register for the pointer to the helper's result.
   RCX and RDX still hold the operands on entry. */
#define NL_CALL(helper, out) \
  "  movl %%r13d, %%eax\n" \
  "  subl %c[next](%%rbx), %%eax\n" \
  "  addl %%eax, %c[used](%%rbx)\n" \
  "  movl %%r13d, %c[next](%%rbx)\n" \
  "  movq %%rbp, %c[frame](%%rbx)\n" \
  "  leaq 8(%%rsp), %%rax\n" \
  "  movq %%rax, %c[inner](%%rbx)\n" \
  "  movq %%rbx, %%rdi\n" \
  "  subq $16, %%rsp\n" \
  "  movq %%rsp, %%" #out "\n" \
  "  call " #helper "\n" \
  "  testl %%eax, %%eax\n" \
  "  jne nl_x64_refuse\n" \
  NL_RELOAD \
  "  popq %%rax\n" \
  "  addq $8, %%rsp\n" \
  "  ret\n"

/* Extended assembly can name the offsets of the session, but only inside a
   function. This one is never called. */
__attribute__((used, noinline)) static void native_entries(void) {
  __asm__ volatile(
    ".pushsection .text\n"
    /* A program's dispatch function. Run the active routine. */
    NL_ENTRY(nl_x64_dispatch)
    "  pushq %%rbx\n"
    "  pushq %%rbp\n"
    "  pushq %%r12\n"
    "  pushq %%r13\n"
    "  pushq %%r14\n"
    "  pushq %%r15\n"
    "  pushq %%rdx\n"
    "  movq %%rdi, %%rbx\n"
    "  pushq %c[outer](%%rbx)\n"
    "  pushq %c[inner](%%rbx)\n"
    "  movq %c[frame](%%rbx), %%rbp\n"
    "  pushq %%rbp\n"
    "  pushq $-1\n"
    "  movq %%rsp, %c[outer](%%rbx)\n"
    "  movq %c[first](%%rbx), %%r12\n"
    "  movq %c[second](%%rbx), %%r14\n"
    "  movabsq %[limb], %%r15\n"
    NL_RELOAD
    "  movq %%rsi, %%rax\n"
    "  movq %c[active](%%rbx), %%rcx\n"
    "  call *%c[entry](%%rcx)\n"
    NL_SYNC
    "  movq 32(%%rsp), %%rcx\n"
    "  movq %%rax, (%%rcx)\n"
    "  xorl %%eax, %%eax\n"
    "1: popq %%rcx\n"
    "  popq %c[frame](%%rbx)\n"
    "  popq %c[inner](%%rbx)\n"
    "  popq %c[outer](%%rbx)\n"
    "  popq %%rcx\n"
    "  popq %%r15\n"
    "  popq %%r14\n"
    "  popq %%r13\n"
    "  popq %%r12\n"
    "  popq %%rbp\n"
    "  popq %%rbx\n"
    "  ret\n"
    /* The continuation stack is full. */
    NL_ENTRY(nl_x64_exhausted)
    "  movl %[full], %%eax\n"
    "nl_x64_stop:\n"
    NL_SYNC
    "nl_x64_refuse:\n"
    "  movq %c[outer](%%rbx), %%rsp\n"
    "  jmp 1b\n"
    /* RDX is the first field and RCX the second. A zero above an immediate
       numeral is its successor. A wide numeral or an empty run takes the
       full helper. */
    NL_ENTRY(nl_x64_cons)
    "  testq %%rdx, %%rdx\n"
    "  je 3f\n"
    "2: cmpq %c[last](%%rbx), %%r13\n"
    "  ja 5f\n"
    "  movq %%rdx, (%%r12,%%r13,8)\n"
    "  movq %%rcx, (%%r14,%%r13,8)\n"
    "  movq %%r13, %%rax\n"
    "  incq %%r13\n"
    "  ret\n"
    "3: leaq 1(%%rcx), %%rax\n"
    "  testq %%rax, %%rax\n"
    "  js 4f\n"
    "  ret\n"
    "4: cmpq %%r15, %%rcx\n"
    "  jl 2b\n"
    "5:\n"
    NL_CALL(nl_x86_cons, r8)
    NL_ENTRY(nl_x64_tail) NL_CALL(nl_x86_tail, rcx)
    NL_ENTRY(nl_x64_prim1) NL_CALL(nl_x86_prim1, r8)
    NL_ENTRY(nl_x64_prim2) NL_CALL(nl_x86_prim2, r9)
    NL_ENTRY(nl_x64_claim) NL_CALL(nl_x86_claim, rdx)
    NL_ENTRY(nl_x64_nodes) NL_CALL(nl_x86_nodes, rcx)
    NL_ENTRY(nl_x64_cells) NL_CALL(nl_x86_cells, rcx)
    NL_ENTRY(nl_x64_state_cells) NL_CALL(nl_x86_state_cells, rcx)
    NL_ENTRY(nl_x64_record_reserve) NL_CALL(nl_x86_record_reserve, rcx)
    /* The instruction meter ran out. RAX passes through unless it refuses. */
    NL_ENTRY(nl_x64_meter)
    "  movq %%rax, %%rsi\n"
    "  movq %%rbx, %%rdi\n"
    "  call *%c[meter](%%rbx)\n"
    "  testl %%edx, %%edx\n"
    "  jne 6f\n"
    "  ret\n"
    "6: movl %%edx, %%eax\n"
    "  jmp nl_x64_stop\n"
    ".popsection\n"
    :: [first] "i"(offsetof(struct nl_session, vm.first)),
       [second] "i"(offsetof(struct nl_session, vm.second)),
       [frame] "i"(offsetof(struct nl_session, vm.frame)),
       [last] "i"(offsetof(struct nl_session, vm.last)),
       [next] "i"(offsetof(struct nl_session, vm.next_free)),
       [upper] "i"(offsetof(struct nl_session, vm.upper)),
       [used] "i"(offsetof(struct nl_session, vm.in_use)),
       [meter] "i"(offsetof(struct nl_session, meter)),
       [active] "i"(offsetof(struct nl_session, active)),
       [inner] "i"(offsetof(struct nl_session, inner)),
       [outer] "i"(offsetof(struct nl_session, outer)),
       [entry] "i"(offsetof(nl_native_program, entry)),
       [limb] "i"(NL_LIMB_TAG), [full] "i"(NL_ERR_STACK_EXHAUSTED));
}
#endif

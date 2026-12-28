/* C99 arena and host services for native programs. */
#include "newlang_arena.h"

#include <stdlib.h>
#include <string.h>
#include <pthread.h>

/* Where an allocation happens. A native call site is nonnegative. Hosts
   use a negative kind and never collect during an allocation. The extra
   roots stay in the helper's frame so that this fits in two registers. */
enum { CTX_LOADING = -2, CTX_STAGING = -1 };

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

typedef struct nl_caller {
  const struct nl_caller *parent;
  const nl_native_program *program;
  nl_val *frame;
  int32_t site;
} nl_caller;

/* The owner of an offer is the only reader and writer of its history.
   A collision forgets the observation instead of penalizing a new body. */
typedef struct {
  uint32_t target, delay, skip;
  int64_t cells;
} nl_history;
enum { NL_HISTORY = 128 };

struct nl_session {
  /* Fixed ABI prefix accessed directly by compiled x86-64 machine code. */
  nl_vm_state vm;
  int32_t parallel;
  uint32_t jobs;
  nl_val taken;
  /* Pending native continuations. Generated code pushes and pops whole
     frames between frames and frames_end. Each job has its own. */
  nl_val *frames_top, *frames_end;
  /* Generated code counts nested forks and only calls the scheduler to
     offer work while it wants some, or to join an outstanding offer. */
  const unsigned *wanted;
  uint64_t level, offered;
  nl_val *frames;
  struct nl_pool *pool;
  struct nl_task *pending;
  nl_history history[NL_HISTORY];
  int32_t region_end;
  nl_parallel_stats stats;

  int32_t slots;
  const nl_native_program *module, *active;
  const nl_caller *caller;
  unsigned call_depth;

  nl_limits limits;

  uint8_t *marks;  /* [cap + 1], 1-indexed */
  nl_val *stack;   /* [cap + 1], 1-indexed */
  nl_val *memo;    /* [cap + 1], 1-indexed */
  uint32_t *refs;
  int32_t indexed_live, saved_free, ref_limit;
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
                           offsetof(struct nl_session, offered) == 104) ? 1 : -1];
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

/* A free cell stores the distance from its successor to the next free
   cell, so zeroed memory is already a list of consecutive cells. An
   arena touches only the pages below its high-water mark. */
static inline int32_t free_link(const nl_session *s, int32_t i) {
  return (int32_t)((int64_t)s->vm.second[i] + i + 1);
}

static inline void set_free_link(nl_session *s, int32_t i, int32_t next) {
  s->vm.second[i] = (nl_val)((int64_t)next - i - 1);
}

/* A serial session points at a count of idle workers that stays zero. */
static const unsigned no_workers;
static void go_serial(nl_session *s) {
  s->parallel = 0;
  s->wanted = &no_workers;
}

static void clear_marks(nl_session *s) {
  memset(s->marks + 1, 0, (size_t)s->vm.upper);
  s->native_counts = false;
}

static void gc_push(nl_session *s, int32_t *top, nl_val v) {
  if (v < NL_PAIR_TAG) return;
  int32_t a = addr_of(v);
  if (s->marks[a] == 0) {
    s->marks[a] = 1;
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

static void collect(nl_session *s, int32_t site,
                    const nl_val *extra, int32_t extra_count) {
  s->indexed_live = 0;
  if (site < 0 || s->native_counts) clear_marks(s);
  int32_t top = 0;
  gc_push(s, &top, s->state);
  gc_push(s, &top, s->state_size);
  for (int32_t i = 0; i < extra_count; i++) gc_push(s, &top, extra[i]);
  if (site >= 0) {
    trace_frame(s, &top, s->active, s->vm.frame, site);
    for (const nl_val *p = s->frames; p < s->frames_top; p++) gc_push(s, &top, *p);
  }
  for (const nl_caller *c = s->caller; c; c = c->parent)
    trace_frame(s, &top, c->program, c->frame, c->site);

  int32_t live = 0;
  while (top > 0) {
    nl_val v = s->stack[top--];
    int32_t a = addr_of(v);
    if (is_ordinary(v)) gc_push(s, &top, s->vm.first[a]);
    gc_push(s, &top, s->vm.second[a]);
    live++;
  }

  int32_t upper = s->vm.upper;
  s->vm.next_free = (upper == s->vm.cap) ? 0 : (upper + 1);
  int32_t hi = 0;
  for (int32_t i = upper; i >= 1; i--) {
    if (s->marks[i] == 1) {
      s->marks[i] = 0;
      if (i > hi) hi = i;
    } else {
      /* A reused address must never inherit the old pair's size. */
      s->memo[i] = 0;
      set_free_link(s, i, s->vm.next_free);
      s->vm.next_free = i;
    }
  }
  s->vm.upper = hi;
  s->vm.in_use = live;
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

static bool claim_cells(nl_session *s, nl_ctx ctx, nl_val tag, nl_val x, nl_val y);

/* Bump the private region of a parallel record, or pop the free list. */
static inline bool take_cell(nl_session *s, nl_val tag, nl_val x, nl_val y, nl_val *out) {
  int32_t i;
  if (s->parallel && s->region_end >= 0) {
    if (s->vm.upper >= s->region_end) return false;
    i = ++s->vm.upper;
  } else {
    i = s->vm.next_free;
    if (i == 0) return false;
    s->vm.next_free = free_link(s, i);
    if (i > s->vm.upper) s->vm.upper = i;
  }
  s->vm.first[i] = x;
  s->vm.second[i] = y;
  s->vm.in_use++;
  *out = tag | (nl_val)i;
  return true;
}

static NL_COLD nl_status refill_cell(nl_session *s, nl_ctx ctx, nl_val tag, nl_val x, nl_val y,
                                     nl_val *out) {
  if (s->parallel && !claim_cells(s, ctx, tag, x, y) && s->parallel)
    return NL_ERR_EXHAUSTED;
  /* If the owner retired its outstanding offers, resume this allocation
     in the same frame with the ordinary collector. */
  if (!s->parallel && s->vm.next_free == 0) {
    if (ctx.site == CTX_LOADING) return NL_ERR_INPUT_TOO_LARGE;
    if (ctx.site >= 0) collect_at(s, ctx, tag, x, y, 0);
  }
  return take_cell(s, tag, x, y, out) ? NL_OK : NL_ERR_EXHAUSTED;
}

static inline nl_status allocate_cell(nl_session *s, nl_ctx ctx, nl_val tag, nl_val x, nl_val y,
                                      nl_val *out) {
  return take_cell(s, tag, x, y, out) ? NL_OK : refill_cell(s, ctx, tag, x, y, out);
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
   committed size are borrowed. Collection invalidated the free-list
   snapshot before the retry, so we can return these limbs directly. */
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
    set_free_link(s, i, s->vm.next_free);
    s->vm.next_free = i;
    --s->vm.in_use;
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

/* Targets strictly increase along a call chain. Each frame therefore fits
   in the sum of the module's slot counts, including on error paths. */
nl_status nl_x86_call(nl_session *s, uint64_t site, uint32_t target,
                      nl_val state, nl_val *out) {
  const nl_native_program *p = s->active;
  nl_ctx ctx = x86_ctx(site);
  if (!p || target > (uint32_t)s->module->body_count || s->module + target <= p ||
      ctx.site < 0 || ctx.site >= p->sites)
    return NL_ERR_INVALID_ARG;
  /* Bound the system stack independently of the arena and per-step budget. */
  if (s->call_depth >= 512) return NL_ERR_EXHAUSTED;
  nl_caller caller = {s->caller, p, s->vm.frame, ctx.site};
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
static nl_status native_count(nl_session *s, uint64_t site, nl_val v, bool cells, nl_val *out) {
  /* The node counter uses the collector's stack and mark table. */
  if (s->parallel && s->region_end >= 0) return NL_ERR_EXHAUSTED;
  go_serial(s);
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
    if (s->parallel && s->region_end >= 0) return NL_ERR_EXHAUSTED;
    go_serial(s);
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

/* --- Structured native work stealing ---
   At most jobs-1 private offers can exist. A worker continues down the
   left path and idle workers steal the oldest exposed sibling. The
   owner's join consumes that exact offer or withdraws it and continues
   with the generated serial transfer. No thread waits on unstarted work. */

enum { NL_MAX_JOBS = 64, NL_TASK_ARGS = 16, NL_REGION = 128, NL_MIN_WORK = 256 };
/* A chain of external offers can run ahead of an unbounded local
   traversal. Bound both its width and its share of the meter. */
enum { NL_LOOP_WIDTH = 4 };
enum task_state { FREE_TASK, OFFERED, RUNNING, FINISHED };

typedef struct nl_task {
  enum task_state state;
  struct nl_task *outer;
  uint64_t level, order;
  uint32_t target, count, depth;
  bool internal, batch;
  uint8_t loop_slots; /* including this offer, zero for other kinds */
  int32_t room;
  nl_val args[NL_TASK_ARGS], result;
  int64_t budget, reserved;
  nl_status status;
} nl_task;

typedef struct {
  pthread_t thread;
  nl_session local;
} nl_worker;

typedef struct nl_pool {
  pthread_mutex_t lock;
  pthread_cond_t work, done;
  bool stop;
  unsigned count, busy;
  nl_session *owner;
  nl_val boundary;
  int32_t high, next, remaining, threshold, base, inspected;
  nl_parallel_stats *stats;
  nl_task tasks[NL_MAX_JOBS-1];
  /* Every job polls this count at every fork. Keep it on its own line. */
  char before[64];
  unsigned available;
  char after[64];
  nl_worker workers[];
} nl_pool;

/* Between collections, upper is a private allocation cursor. The pool
   owns the unclaimed free list and the high-water mark for the arena. */
static void begin_regions(nl_session *s) {
  nl_pool *p = s->pool;
  s->region_end = p->high = s->vm.upper;
  p->next = s->vm.next_free;
  p->remaining = s->vm.cap - s->vm.in_use;
  p->threshold = p->remaining / 8;
  p->inspected = 0;
  for (unsigned i = 0; i < p->count; ++i) {
    nl_session *w = &p->workers[i].local;
    w->region_end = w->vm.upper = w->vm.in_use = 0;
  }
}

/* Called only by the owner after all published work has joined. */
static void end_regions(nl_session *s) {
  nl_pool *p = s->pool;
  s->vm.upper = p->high;
  s->vm.next_free = p->next;
  for (unsigned i = 0; i < p->count; ++i) {
    nl_session *w = &p->workers[i].local;
    s->vm.in_use += w->vm.in_use;
    w->vm.in_use = 0;
  }
  s->stats.fresh += s->vm.in_use - p->base;
  p->base = s->vm.in_use;
}

/* The first gap in the free list ends the claim. Above high the suffix
   is contiguous, so the common case needs no per-cell traversal. */
static bool take_region(nl_session *s, int32_t reserve) {
  nl_pool *p = s->pool;
  int32_t room = p->remaining - reserve;
  if (room <= 0) return false;
  int32_t count = room < NL_REGION ? room : NL_REGION;
  int32_t first = p->next;
  int32_t last = first;
  if (first > p->high) {
    last += count - 1;
    p->high = last;
  } else {
    while (last - first < count - 1 && last < p->high &&
           free_link(s, last) == last + 1) ++last;
  }
  p->next = free_link(s, last);
  p->remaining -= last - first + 1;
  s->vm.upper = first - 1;
  s->region_end = last;
  return true;
}

static bool finish_serially(nl_session *s, int64_t discarded);

static bool claim_cells(nl_session *s, nl_ctx ctx, nl_val tag, nl_val x, nl_val y) {
  nl_pool *p = s->pool;
  /* Every outstanding task is a descendant of an offer on the owner's
     pending stack. With that stack empty no worker can touch the arena
     until the owner publishes another offer. */
  if (s == p->owner && !s->pending) {
    /* A long serial prefix can reach collection before the first fork.
       Pin the retry boundary here too so later offers remain possible. */
    if (s->region_end < 0) begin_regions(s);
    if (p->remaining <= p->threshold) {
      end_regions(s);
      collect_at(s, ctx, tag, x, y, p->boundary);
      ++s->stats.collections;
      p->base = s->vm.in_use;
      begin_regions(s);
    }
    return take_region(s, 0);
  }
  pthread_mutex_lock(&p->lock);
  /* Keep room for the owner to finish serially. */
  bool ok = take_region(s, p->threshold / 2);
  pthread_mutex_unlock(&p->lock);
  if (!ok && s == p->owner) finish_serially(s, 0);
  return ok;
}

static void availability(nl_pool *p, unsigned n) {
  __atomic_store_n(&p->available, n, __ATOMIC_RELAXED);
}

static unsigned capacity(nl_pool *p) {
  return __atomic_load_n(&p->available, __ATOMIC_RELAXED);
}

/* A bounded grain heuristic, never a semantic premise. Looking at an
   entire subtree to decide whether to fork could itself cost the walk. */
static bool enough_work(const nl_session *s, const nl_val *args, unsigned n) {
  for (unsigned i = 0; i < n; ++i) {
    nl_val x = args[i];
    for (int j = 0; j < 7 && is_ordinary(x); ++j) {
      nl_val a = s->vm.first[addr_of(x)], b = s->vm.second[addr_of(x)];
      x = is_ordinary(b) ? b : a;
    }
    if (x >= 16) return true;
  }
  return false;
}

/* Only the first offer carries the other heads. Estimate room for the
   whole group before publishing any task. Probe at most one ordinary
   pair per four cells claimed since the last collection, even on shared
   trees. The owner has exclusive use of the GC stack here. */
static bool batch_checkpoint(nl_session *s, uint64_t site, const nl_val *args,
                             unsigned n, unsigned peers, nl_history *h) {
  nl_pool *p = s->pool;
  if (s != p->owner || s->pending || s->region_end < 0) return true;
  /* A scheduling heuristic for allocation-heavy kernels. An underestimate
     still has the usual serial recovery path. */
  const int32_t expansion = 48;
  int32_t room = s->vm.cap - p->base;
  int32_t limit = room / expansion;
  if (!limit || limit > (room - p->remaining)/4 - p->inspected) return true;
  int32_t start = p->inspected;
  int32_t top = 0;
  for (unsigned i = 0; i <= peers && limit; ++i) {
    nl_val x = args[i ? n+i-1 : 0];
    while (limit && (is_ordinary(x) || top)) {
      if (!is_ordinary(x)) {
        x = s->stack[--top];
        continue;
      }
      nl_val head = s->vm.first[addr_of(x)];
      if (is_ordinary(head)) s->stack[top++] = head;
      x = s->vm.second[addr_of(x)];
      ++p->inspected;
      --limit;
    }
  }
  if (!limit) {
    /* Even a fresh interval looks too small. Run these lanes locally
       so the collector can run inside a single element. */
    h->skip = peers;
    return true;
  }
  if (p->inspected - start < p->remaining / expansion) return true;
  end_regions(s);
  nl_val roots[2*NL_TASK_ARGS + 1];
  memcpy(roots, args, (n+peers)*sizeof(nl_val));
  roots[n+peers] = p->boundary;
  nl_ctx ctx = x86_ctx(site);
  collect(s, ctx.site, roots, n+peers+1);
  ++s->stats.collections;
  p->base = s->vm.in_use;
  begin_regions(s);
  return true;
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

nl_status nl_x86_fork(nl_session *s, uint64_t site, uint32_t target,
                      uint32_t flags, const nl_val *args, nl_val *out) {
  nl_pool *p = s->pool;
  unsigned n = (flags & 63) >> 1, local = flags >> 8;
  bool internal = (flags & 1) != 0;
  bool batch = (flags & 64) != 0;
  bool loop = (flags & 128) != 0;
  *out = 0;
  if (!s->parallel) return NL_OK;
  unsigned lanes = loop && s->pending && s->pending->loop_slots
                 ? s->pending->loop_slots - 1 : NL_LOOP_WIDTH;
  if (!target || !lanes || !capacity(p) || s->vm.instructions < NL_MIN_WORK ||
      (!internal && s->call_depth >= 512)) return NL_OK;
  if (target > (uint32_t)s->module->body_count || n > NL_TASK_ARGS || local > NL_TASK_ARGS ||
      n > (unsigned)s->module[target].slots || (batch && (internal || !n)))
    return NL_ERR_INVALID_ARG;
  nl_history *h = &s->history[target % NL_HISTORY];
  if (h->target != target) *h = (nl_history){.target=target};
  if (!h->skip && batch && local && !batch_checkpoint(s, site, args, n, local, h))
    return NL_ERR_EXHAUSTED;
  if (h->skip) {
    --h->skip;
    return NL_OK;
  }
  if (!batch && (!enough_work(s, args, n) || !enough_work(s, args+n, local))) return NL_OK;

  pthread_mutex_lock(&p->lock);
  int32_t room = s->region_end < 0 ? s->vm.cap - s->vm.in_use : p->remaining;
  unsigned slots = capacity(p);
  if (slots && room >= 2*NL_REGION && (s->region_end < 0 || room - p->threshold > h->cells)) {
    if (s->region_end < 0) begin_regions(s);
    unsigned i = 0;
    while (p->tasks[i].state != FREE_TASK) ++i;
    nl_task *t = &p->tasks[i];
    t->state = OFFERED;
    t->order = ++p->stats->offers;
    t->level = s->level;
    t->outer = s->pending;
    s->pending = t;
    s->offered = t->level;
    t->target = target;
    t->room = room;
    t->count = n;
    t->internal = internal;
    t->batch = batch;
    if (batch) ++p->stats->batch_offers;
    t->depth = s->call_depth + !internal;
    memcpy(t->args, args, n * sizeof(nl_val));
    /* A local back edge can expose more siblings before this join.
       Give one share to each available lane and keep a full group's
       worth for the traversal. Never grow the group mid-descent. */
    t->loop_slots = loop ? (slots < lanes ? slots : lanes) : 0;
    int64_t loan = s->vm.instructions / (loop ? t->loop_slots + NL_LOOP_WIDTH : 2);
    if (batch) {
      /* The first lane carries all its peers. Reuse its share for
         successive offers, even if a worker has already finished. */
      if (local) loan = s->vm.instructions / (local + 1);
      else if (t->outer && t->outer->batch && t->outer->target == target &&
               t->outer->reserved < loan)
        loan = t->outer->reserved;
    }
    t->reserved = t->budget = loan;
    s->vm.instructions -= t->budget;
    availability(p, slots - 1);
    pthread_cond_signal(&p->work);
  }
  pthread_mutex_unlock(&p->lock);
  return NL_OK;
}

static nl_status finish_task(nl_session *s, nl_val *ready, int64_t *spent) {
  nl_pool *p = s->pool;
  nl_task *t = s->pending;
  pthread_mutex_lock(&p->lock);
  while (t->state == RUNNING) pthread_cond_wait(&p->done, &p->lock);
  nl_status st = NL_OK;
  if (ready && t->state == FINISHED) {
    st = t->status;
    if (st == NL_OK) {
      s->taken = t->result;
      *ready = 1;
    }
  }
  if (s->vm.instructions < 0) s->vm.instructions = 0;
  s->vm.instructions += t->budget;
  int64_t cost = t->reserved - t->budget;
  *spent += cost;
  if (t->batch && t->state == FINISHED) {
    ++p->stats->batch_stolen;
    if (s == p->owner && ready && st == NL_OK) p->stats->batch_debits += cost;
  }
  /* Cheap steals and withdrawn offers throttle only the same callee.
     A profitable sample reopens it immediately. */
  nl_history *h = &s->history[t->target % NL_HISTORY];
  if (h->target != t->target || cost >= 1024) *h = (nl_history){.target=t->target};
  if (cost < 1024) {
    if (h->delay < 1023u) h->delay = 2*h->delay+1;
    h->skip = h->delay;
  }
  /* Only an outer pair gives an isolated sample. If withdrawn, only
     the local half has run. Batches inspect their current heads instead. */
  if (s == p->owner && !t->outer && !t->batch)
    h->cells = (t->room - p->remaining) * (t->state == OFFERED ? 2LL : 1LL);
  s->pending = t->outer;
  s->offered = t->outer ? t->outer->level : 0;
  t->state = FREE_TASK;
  availability(p, capacity(p) + 1);
  pthread_mutex_unlock(&p->lock);
  return st;
}

static int64_t drain(nl_session *s) {
  int64_t spent = 0;
  while (s->pending) finish_task(s, NULL, &spent);
  return spent;
}

/* A pending task has no observable effect yet. Its owner still has the
   serial continuation and all the arguments needed to run it locally.
   Refund just the discarded work and disable offers for the rest of
   this record. A failed accounting check still takes the full retry. */
static bool finish_serially(nl_session *s, int64_t discarded) {
  discarded += drain(s);
  end_regions(s);
  s->stats.serial_finishes++;
  s->stats.attempt_debits = discarded;
  s->vm.instructions += discarded;
  /* Before the next allocation, collect at its normal root map. The
     discarded children must not occupy addresses alongside their
     replacements beyond the forecast's fresh-space bound. */
  if (discarded) s->vm.next_free = 0;
  go_serial(s);
  s->region_end = -1;
  return true;
}

nl_status nl_x86_claim(nl_session *s, uint64_t site, nl_val *ready) {
  (void)site;
  *ready = 0;
  /* The caller has already left this level. */
  if (!s->parallel || !s->pending || s->pending->level != s->level + 1) return NL_OK;
  int64_t spent = 0;
  nl_status st = finish_task(s, ready, &spent);
  if (st != NL_OK && s == s->pool->owner && finish_serially(s, spent)) return NL_OK;
  return st;
}

static nl_task *steal(nl_pool *p) {
  nl_task *oldest = NULL;
  for (unsigned i = 0; i < p->count; ++i) {
    nl_task *t = &p->tasks[i];
    if (t->state == OFFERED && (!oldest || t->order < oldest->order)) oldest = t;
  }
  return oldest;
}

static void *worker_main(void *arg) {
  nl_session *s = arg;
  nl_pool *p = s->pool;
  pthread_mutex_lock(&p->lock);
  while (!p->stop) {
    nl_task *t = steal(p);
    if (!t) {
      pthread_cond_wait(&p->work, &p->lock);
      continue;
    }
    t->state = RUNNING;
    ++p->stats->stolen;
    int32_t active = (int32_t)++p->busy + 1;
    if (active > p->stats->peak_workers) p->stats->peak_workers = active;
    pthread_mutex_unlock(&p->lock);

    s->active = s->module + t->target;
    s->frames_top = s->frames;
    s->level = 0;
    s->call_depth = t->depth;
    memcpy(s->vm.frame, t->args, t->count * sizeof(nl_val));
    /* An internal transfer already pays the group header, but it
       doesn't pay the function entry that starts a detached worker. */
    s->vm.instructions = t->budget + t->internal;
    t->status = s->active->dispatch(s, UINT64_MAX, &t->result);
    drain(s);
    t->budget = s->vm.instructions > 0 ? s->vm.instructions : 0;

    pthread_mutex_lock(&p->lock);
    --p->busy;
    t->state = FINISHED;
    pthread_cond_broadcast(&p->done);
  }
  pthread_mutex_unlock(&p->lock);
  return NULL;
}

/* An untouched page costs nothing, so give every job room for the
   deepest serial path. Popping a frame of zeros writes them above the
   top, so leave room for the largest frame beyond the limit. */
static bool open_frames(nl_session *s) {
  size_t words = (size_t)(s->limits.stack ? s->limits.stack : 2 * (int64_t)s->limits.cells);
  s->frames = s->frames_top = calloc(words + (size_t)s->slots, sizeof(nl_val));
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
    free(w->local.frames);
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
  nl_pool *p = calloc(1, sizeof(*p) + (jobs-1)*sizeof(nl_worker));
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
  for (; p->count < jobs-1; ++p->count) {
    nl_worker *w = &p->workers[p->count];
    nl_session *child = &w->local;
    child->pool = p;
    child->module = s->module;
    child->limits = s->limits;
    child->slots = s->slots;
    child->parallel = 1;
    child->wanted = &p->available;
    child->jobs = jobs;
    child->vm.first = s->vm.first;
    child->vm.second = s->vm.second;
    child->vm.cap = s->vm.cap;
    child->bank_cap = s->bank_cap;
    child->banks = calloc(4*(size_t)s->bank_cap, sizeof(uint32_t));
    child->vm.frame = calloc((size_t)s->slots, sizeof(nl_val));
    if (!child->vm.frame || !child->banks || !open_frames(child) ||
        pthread_create(&w->thread, NULL, worker_main, child)) {
      free(child->vm.frame);
      free(child->frames);
      free(child->banks);
      pthread_mutex_unlock(&p->lock);
      close_pool(p);
      return NL_ERR_OOM;
    }
  }
  availability(p, p->count);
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
  s->level = 0;
  s->vm.instructions = s->limits.instructions;
  if (p && s->vm.cap - s->vm.in_use >= 2*NL_REGION && s->vm.instructions >= 256) {
    memset(s->history, 0, sizeof(s->history));
    s->parallel = 1;
    s->wanted = &p->available;
    p->base = s->vm.in_use;
    p->boundary = boundary;
    /* Use the normal allocator until the first admitted fork or GC. */
    s->region_end = -1;
    nl_status st = s->module->dispatch(s, boundary, result);
    drain(s);
    go_serial(s);
    if (s->region_end < 0) {
      s->stats.debits = s->limits.instructions -
                        (s->vm.instructions > 0 ? s->vm.instructions : 0);
      return st;
    }
    end_regions(s);
    if (st == NL_OK) {
      s->stats.debits = s->limits.instructions - s->vm.instructions;
      return NL_OK;
    }
    s->stats.retries = 1;
    s->stats.attempt_debits = s->limits.instructions -
                             (s->vm.instructions > 0 ? s->vm.instructions : 0);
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

nl_status nl_session_open_native(const nl_native_program *module, const nl_limits *limits, nl_session **out) {
  if (!module || module->body_count < 0) return NL_ERR_INVALID_ARG;
  int32_t slots = 0;
  for (int64_t i = 0; i <= module->body_count; i++) {
    const nl_native_program *p = module + i;
    if (!p->dispatch || p->slots <= 0 || p->sites < 0 || p->reserved || p->reserved_ptr ||
        (p->sites && !p->bitmap)) return NL_ERR_INVALID_ARG;
    if (p->slots > INT32_MAX - 7 - slots) return NL_ERR_INVALID_CAPACITY;
    slots += p->slots;
  }
  if (!out) return NL_ERR_INVALID_ARG;
  *out = NULL;
  nl_limits lim = limits ? *limits : nl_default_limits();
  if (lim.cells < 0 || lim.bank_words < 1 || lim.instructions < 0 ||
      lim.stack < 0 || lim.stack > PTRDIFF_MAX / 16) {
    return NL_ERR_INVALID_CAPACITY;
  }

  nl_session *s = (nl_session *)calloc(1, sizeof(nl_session));
  if (!s) return NL_ERR_OOM;
  s->slots = slots;
  s->jobs = 1;
  go_serial(s);
  s->module = s->active = module;
  s->limits = lim;
  s->vm.instructions = lim.instructions;
  s->vm.cap = lim.cells;
  s->bank_cap = 2 * lim.bank_words;

  size_t ncells = (size_t)lim.cells + 1U;
  s->vm.first = (nl_val *)calloc(ncells, sizeof(nl_val));
  s->vm.second = (nl_val *)calloc(ncells, sizeof(nl_val));
  s->marks = (uint8_t *)calloc(ncells, sizeof(uint8_t));
  s->stack = (nl_val *)calloc(ncells, sizeof(nl_val));
  s->memo = (nl_val *)calloc(ncells, sizeof(nl_val));
  s->vm.frame = (nl_val *)calloc((size_t)slots, sizeof(nl_val));
  s->banks = (uint32_t *)calloc((size_t)(4 * s->bank_cap), sizeof(uint32_t));

  if (!s->vm.first || !s->vm.second || !s->marks || !s->stack || !s->memo || !s->vm.frame ||
      !s->banks || !open_frames(s)) {
    nl_session_close(s);
    return NL_ERR_OOM;
  }

  if (lim.cells > 0) set_free_link(s, lim.cells, 0);
  s->vm.next_free = (lim.cells > 0) ? 1 : 0;

  *out = s;
  return NL_OK;
}

void nl_session_close(nl_session *s) {
  if (!s) return;
  close_pool(s->pool);
  decode_reset(s);
  free(s->vm.first);
  free(s->vm.second);
  free(s->marks);
  free(s->stack);
  free(s->refs);
  free(s->memo);
  free(s->vm.frame);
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

static void recycle(nl_session *s, int32_t a) {
  s->memo[a] = 0;
  s->refs[a] = s->vm.next_free;
  set_free_link(s, a, s->vm.next_free);
  s->vm.next_free = a;
  --s->vm.in_use;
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
    if (!add) recycle(s, a);
  }
}

/* Serial allocations consume a prefix of the old free list. Save its
   links in the same table as live reference counts, so even inline
   machine-code allocations need no write barrier. A collection or a
   parallel region invalidates the snapshot. */
static bool index_state(nl_session *s) {
  /* Cover the live set and at most as many fresh cells. A large
     configured arena need not imply a large auxiliary allocation. */
  int32_t live = s->vm.in_use;
  int32_t limit = live > s->vm.cap / 2 ? s->vm.cap : 2 * live;
  if (s->vm.upper > limit) return false;
  size_t bytes = ((size_t)limit + 1) * sizeof(*s->refs);
  if (limit != s->ref_limit) {
    uint32_t *refs = realloc(s->refs, bytes);
    if (!refs) return false;
    s->refs = refs;
    s->ref_limit = limit;
  }
  memset(s->refs, 0, bytes);
  change_roots(s, s->state, s->state_size, true);
  for (int32_t a = s->vm.next_free; a && a <= limit; a = (int32_t)s->refs[a])
    s->refs[a] = (uint32_t)free_link(s, a);
  return true;
}

static void commit_changes(nl_session *s, int32_t fresh) {
  /* Record the consumed addresses at the high end of the scratch stack.
     Retaining can push at most fresh cells at the low end, since every
     old cell already has a reference. Release uses the whole stack. */
  int32_t a = s->saved_free;
  for (int32_t i = 0; i < fresh; ++i) {
    s->stack[s->vm.cap - i] = a;
    int32_t next = (int32_t)s->refs[a];
    s->refs[a] = 0;
    a = next;
  }
  change_roots(s, s->pending_state, s->pending_size, true);
  for (int32_t i = fresh; i > 0; --i) {
    a = (int32_t)s->stack[s->vm.cap - i + 1];
    if (!s->refs[a]) recycle(s, a);
  }
  change_roots(s, s->state, s->state_size, false);
}

void nl_session_commit(nl_session *s) {
  if (!s) return;
  int32_t fresh = s->vm.in_use - s->indexed_live;
  bool small = s->indexed_live && fresh <= s->indexed_live &&
               s->vm.upper <= s->ref_limit && !s->pool;
  if (small) commit_changes(s, fresh);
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
  s->saved_free = s->vm.next_free;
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
      nl_val next = s->vm.second[a];
      set_free_link(s, a, s->vm.next_free);
      s->vm.next_free = a;
      s->vm.in_use--;
      cur = next;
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

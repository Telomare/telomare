/* Standalone C99 arena runtime matching Backend.Arena.Machine semantics. */
#include "newlang_arena.h"

#include <stdlib.h>
#include <string.h>

typedef enum {
  CTX_LOADING = 0,
  CTX_STAGING,
  CTX_DISPATCH
} nl_ctx_kind;

typedef struct {
  nl_ctx_kind kind;
  int32_t site;
  int32_t depth;
  nl_val extra[4];
  int32_t extra_count;
} nl_ctx;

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

struct nl_session {
  const nl_program *prog;
  nl_limits limits;

  int32_t cap;
  int32_t next_free;
  int32_t in_use;
  int32_t upper;

  nl_val *first;   /* [cap + 1], 1-indexed */
  nl_val *second;  /* [cap + 1], 1-indexed */
  uint8_t *marks;  /* [cap + 1], 1-indexed */
  nl_val *stack;   /* [cap + 1], 1-indexed */
  nl_val *memo;    /* [cap + 1], 1-indexed */

  nl_val *frame;   /* [prog->slots] */
  nl_val *fuels;   /* [prog->fuel_slots] */

  /* 4 arithmetic scratch banks, base 2^32 little-endian, 2*bank_words digits each. */
  int32_t bank_cap;
  uint32_t *banks;
  int32_t bank_len[4];

  /* Committed state and size annotation, plus pending commit during output decode. */
  nl_val state;
  nl_val state_size;
  nl_val pending_state;
  nl_val pending_size;

  /* Decode bump arena for C outputs. */
  nl_chunk *decode_chunks;
};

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
  for (nl_val cur = v; cur != 0; cur = s->second[addr_of(cur)]) n++;
  nl_status st = bank_reserve(s, b, 2 * n);
  if (st != NL_OK) return st;
  uint32_t *p = bank_ptr(s, b);
  nl_val cur = v;
  for (int32_t i = n; i > 0; i--) {
    int32_t a = addr_of(cur);
    uint64_t x = s->first[a];
    p[2 * i - 2] = (uint32_t)(x & 0xffffffffULL);
    p[2 * i - 1] = (uint32_t)(x >> 32);
    cur = s->second[a];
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

static void clear_marks(nl_session *s) {
  for (int32_t i = 1; i <= s->upper; i++) s->marks[i] = 0;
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

static void collect(nl_session *s, int32_t site, int32_t active_fuels,
                    const nl_val *extra, int32_t extra_count) {
  if (site < 0) clear_marks(s);
  int32_t top = 0;
  gc_push(s, &top, s->state);
  gc_push(s, &top, s->state_size);
  for (int32_t i = 0; i < extra_count; i++) gc_push(s, &top, extra[i]);
  for (int32_t k = 0; k < active_fuels; k++) gc_push(s, &top, s->fuels[k]);

  if (site >= 0) {
    int32_t width = (s->prog->slots + 7) / 8;
    int32_t row = s->prog->indices ? (int32_t)s->prog->indices[site] : site;
    const uint8_t *bits = s->prog->bitmap + (size_t)row * (size_t)width;
    for (int32_t j = 0; j < width; j++) {
      uint8_t w = bits[j];
      while (w != 0) {
        int bit = 0;
        while (((w >> bit) & 1U) == 0) bit++;
        gc_push(s, &top, s->frame[8 * j + bit]);
        w = (uint8_t)(w & (w - 1U));
      }
    }
  }

  int32_t live = 0;
  while (top > 0) {
    nl_val v = s->stack[top--];
    int32_t a = addr_of(v);
    if (is_ordinary(v)) gc_push(s, &top, s->first[a]);
    gc_push(s, &top, s->second[a]);
    live++;
  }

  int32_t upper = s->upper;
  s->next_free = (upper == s->cap) ? 0 : (upper + 1);
  int32_t hi = 0;
  for (int32_t i = upper; i >= 1; i--) {
    if (s->marks[i] == 1) {
      s->marks[i] = 0;
      if (i > hi) hi = i;
    } else {
      s->second[i] = (nl_val)s->next_free;
      s->next_free = i;
    }
  }
  s->upper = hi;
  s->in_use = live;
}

/* --- Allocation & core value operations --- */

static nl_ctx make_ctx(nl_ctx_kind kind, int32_t site, int32_t depth) {
  nl_ctx c;
  c.kind = kind;
  c.site = site;
  c.depth = depth;
  c.extra_count = 0;
  return c;
}

static nl_ctx ctx_protect(nl_ctx c, nl_val v) {
  if (c.kind == CTX_DISPATCH && c.extra_count < 4) {
    c.extra[c.extra_count++] = v;
  }
  return c;
}

static nl_status allocate_cell(nl_session *s, nl_ctx ctx, nl_val tag, nl_val x, nl_val y, nl_val *out) {
  if (s->next_free == 0) {
    if (ctx.kind == CTX_LOADING) return NL_ERR_INPUT_TOO_LARGE;
    if (ctx.kind == CTX_DISPATCH) {
      nl_val roots[6];
      int32_t n = 0;
      if (tag == NL_PAIR_TAG) roots[n++] = x;
      roots[n++] = y;
      for (int32_t i = 0; i < ctx.extra_count; i++) roots[n++] = ctx.extra[i];
      collect(s, ctx.site, ctx.depth, roots, n);
    }
  }
  if (s->next_free == 0) return NL_ERR_EXHAUSTED;
  int32_t i = s->next_free;
  s->next_free = (int32_t)s->second[i];
  if (i > s->upper) s->upper = i;
  s->first[i] = x;
  s->second[i] = y;
  s->in_use++;
  *out = tag | (nl_val)i;
  return NL_OK;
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
    *out = s->second[addr_of(v)];
    return NL_OK;
  }
  if (v < NL_PAIR_TAG) {
    *out = (v == 0) ? 0 : (v - 1ULL);
    return NL_OK;
  }
  /* Wide numeral predecessor: borrow bank A to reverse big-endian limbs. */
  int32_t i = 0;
  uint32_t *pa = bank_ptr(s, BANK_A);
  for (nl_val cur = v; cur != 0; cur = s->second[addr_of(cur)]) {
    nl_status st = bank_reserve(s, BANK_A, i + 2);
    if (st != NL_OK) return st;
    uint64_t w = s->first[addr_of(cur)];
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
    v = s->second[addr_of(v)];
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
    v = s->second[addr_of(v)];
    k--;
  }
  return v;
}

static nl_status exec_primitive(nl_session *s, nl_ctx ctx, nl_prim op, nl_val x, nl_val *out) {
  bool take_tail = !is_ordinary(x);
  nl_val l = take_tail ? 0 : s->first[addr_of(x)];
  uint64_t pb = 0;
  nl_val tb = 0;
  if (take_tail) {
    tb = x;
  } else {
    spine_of(s, s->second[addr_of(x)], &pb, &tb);
  }
  bool small_b = (tb < NL_PAIR_TAG);
  uint64_t b = take_tail ? (tb == 0 ? 0 : tb - 1ULL) : (pb + tb);

  if (op == NL_PRIM_ADD) {
    if (small_b && b == 0) { *out = l; return NL_OK; }
    if (is_ordinary(l)) {
      if (!small_b || b > (uint64_t)s->cap) return NL_ERR_EXHAUSTED;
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
      v = s->second[addr_of(v)];
      k--;
    }
    if (k == 0) { *out = v; return NL_OK; }
    if (v < NL_PAIR_TAG) { *out = (v > k) ? (v - k) : 0; return NL_OK; }
    nl_status st = load_bank(s, BANK_A, v);
    if (st != NL_OK) return st;
    st = load_bank(s, BANK_B, k);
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
        st = word_val(s, ctx_protect(ctx, rem_v), q, &q_v);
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
      st = save_bank(s, ctx_protect(ctx, rem_v), BANK_C, &q_v);
      if (st != NL_OK) return st;
      return cons_val(s, ctx, q_v, rem_v, out);
    }
  }
  return NL_ERR_INVALID_ARG;
}

/* --- Node counting & staging helpers --- */

static nl_status add_sizes(nl_session *s, nl_val l, nl_val r, nl_val *out) {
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
  return save_bank(s, make_ctx(CTX_STAGING, -1, 0), BANK_A, out);
}

static nl_status count_nodes(nl_session *s, nl_val root, nl_val *out, bool *used_marks) {
  *used_marks = false;
  if (root == s->state) { *out = s->state_size; return NL_OK; }
  if (!is_ordinary(root)) { *out = root; return NL_OK; }

  int32_t d = 0;
  nl_val cur = root;
  for (;;) {
    while (cur != s->state && is_ordinary(cur)) {
      int32_t a = addr_of(cur);
      if (s->marks[a] == 3) break;
      *used_marks = true;
      s->stack[++d] = cur;
      s->marks[a] = 1;
      cur = s->first[a];
    }
    while (d > 0) {
      nl_val v = s->stack[d];
      int32_t a = addr_of(v);
      nl_val b = s->second[a];
      if (s->marks[a] == 1) {
        s->marks[a] = 2;
        cur = b;
        break;
      } else {
        nl_val lv = s->first[a];
        nl_val ls = (lv == s->state) ? s->state_size : (is_ordinary(lv) ? s->memo[addr_of(lv)] : lv);
        nl_val rs = (b == s->state) ? s->state_size : (is_ordinary(b) ? s->memo[addr_of(b)] : b);
        nl_val total = 0;
        nl_status st = add_sizes(s, ls, rs, &total);
        if (st != NL_OK) return st;
        s->memo[a] = total;
        s->marks[a] = 3;
        d--;
      }
    }
    if (d == 0) {
      *out = s->memo[addr_of(root)];
      return NL_OK;
    }
  }
}

/* --- Flat tape dispatcher --- */

static nl_status dispatch(nl_session *s, nl_val boundary, nl_val *result_out) {
  s->frame[0] = boundary;
  int32_t pc = 0;
  int64_t remaining = s->limits.instructions;
  const nl_instr *code = s->prog->code;

  for (;;) {
    if (remaining == 0) return NL_ERR_INSTRUCTION_LIMIT;
    remaining--;
    const nl_instr *ins = &code[pc];
    nl_status st;
    switch ((nl_opcode)ins->op) {
      case NL_OP_HALT:
        *result_out = s->frame[ins->a];
        return NL_OK;
      case NL_OP_SET_ZERO:
        s->frame[ins->a] = 0;
        pc++;
        break;
      case NL_OP_GET_LEFT: {
        nl_val v = s->frame[ins->b];
        s->frame[ins->a] = is_ordinary(v) ? s->first[addr_of(v)] : 0;
        pc++;
        break;
      }
      case NL_OP_GET_RIGHT: {
        nl_val r = 0;
        st = tail_val(s, make_ctx(CTX_DISPATCH, ins->e, ins->d), s->frame[ins->b], &r);
        if (st != NL_OK) return st;
        s->frame[ins->a] = r;
        pc++;
        break;
      }
      case NL_OP_MAKE_PAIR: {
        nl_val r = 0;
        st = cons_val(s, make_ctx(CTX_DISPATCH, ins->e, ins->d),
                      s->frame[ins->b], s->frame[ins->c], &r);
        if (st != NL_OK) return st;
        s->frame[ins->a] = r;
        pc++;
        break;
      }
      case NL_OP_COMPUTE: {
        nl_val r = 0;
        st = exec_primitive(s, make_ctx(CTX_DISPATCH, ins->e, ins->d),
                            (nl_prim)ins->prim, s->frame[ins->b], &r);
        if (st != NL_OK) return st;
        s->frame[ins->a] = r;
        pc++;
        break;
      }
      case NL_OP_TEST:
        pc = (s->frame[ins->a] == 0) ? (pc + 1) : ins->b;
        break;
      case NL_OP_MOVE:
        s->frame[ins->a] = s->frame[ins->b];
        pc = ins->c;
        break;
      case NL_OP_ENTER: {
        nl_val fuel = s->frame[ins->b];
        nl_val state = s->frame[ins->c];
        if (fuel == 0) {
          s->frame[ins->e] = state;
          pc = ins->f;
        } else {
          s->fuels[ins->a] = fuel;
          s->frame[ins->d] = state;
          pc++;
        }
        break;
      }
      case NL_OP_BACK: {
        nl_val flag = s->frame[ins->b];
        nl_val state = s->frame[ins->c];
        if (flag == 0) {
          s->frame[ins->e] = state;
          pc++;
        } else {
          nl_val fuel = s->fuels[ins->a];
          nl_val next_fuel = 0;
          if (fuel < NL_PAIR_TAG) {
            next_fuel = fuel - 1ULL;
          } else {
            nl_ctx ctx = ctx_protect(make_ctx(CTX_DISPATCH, ins->g, ins->a + 1), state);
            st = tail_val(s, ctx, fuel, &next_fuel);
            if (st != NL_OK) return st;
          }
          if (next_fuel == 0) {
            s->frame[ins->e] = state;
            pc++;
          } else {
            s->fuels[ins->a] = next_fuel;
            s->frame[ins->d] = state;
            pc = ins->f;
          }
        }
        break;
      }
    }
  }
}

/* --- Session lifecycle --- */

nl_status nl_session_open(const nl_program *prog, const nl_limits *limits, nl_session **out) {
  if (!prog || !out) return NL_ERR_INVALID_ARG;
  *out = NULL;
  nl_limits lim = limits ? *limits : nl_default_limits();
  if (lim.cells < 0 || lim.bank_words < 1 || lim.instructions < 0 || prog->slots <= 0) {
    return NL_ERR_INVALID_CAPACITY;
  }

  nl_session *s = (nl_session *)calloc(1, sizeof(nl_session));
  if (!s) return NL_ERR_OOM;
  s->prog = prog;
  s->limits = lim;
  s->cap = lim.cells;
  s->bank_cap = 2 * lim.bank_words;

  size_t ncells = (size_t)lim.cells + 1U;
  s->first = (nl_val *)calloc(ncells, sizeof(nl_val));
  s->second = (nl_val *)calloc(ncells, sizeof(nl_val));
  s->marks = (uint8_t *)calloc(ncells, sizeof(uint8_t));
  s->stack = (nl_val *)calloc(ncells, sizeof(nl_val));
  s->memo = (nl_val *)calloc(ncells, sizeof(nl_val));
  s->frame = (nl_val *)calloc((size_t)prog->slots, sizeof(nl_val));
  s->fuels = prog->fuel_slots > 0 ? (nl_val *)calloc((size_t)prog->fuel_slots, sizeof(nl_val)) : NULL;
  s->banks = (uint32_t *)calloc((size_t)(4 * s->bank_cap), sizeof(uint32_t));

  if (!s->first || !s->second || !s->marks || !s->stack || !s->memo || !s->frame ||
      (prog->fuel_slots > 0 && !s->fuels) || !s->banks) {
    nl_session_close(s);
    return NL_ERR_OOM;
  }

  for (int32_t i = 1; i < lim.cells; i++) s->second[i] = (nl_val)(i + 1);
  if (lim.cells > 0) s->second[lim.cells] = 0;
  s->next_free = (lim.cells > 0) ? 1 : 0;

  *out = s;
  return NL_OK;
}

void nl_session_close(nl_session *s) {
  if (!s) return;
  decode_reset(s);
  free(s->first);
  free(s->second);
  free(s->marks);
  free(s->stack);
  free(s->memo);
  free(s->frame);
  free(s->fuels);
  free(s->banks);
  free(s);
}

void nl_session_begin_marshal(nl_session *s) {
  if (!s) return;
  decode_reset(s);
}

void nl_session_abort_marshal(nl_session *s) {
  if (!s) return;
  collect(s, -1, 0, NULL, 0);
}

void nl_session_commit(nl_session *s) {
  if (!s) return;
  s->state = s->pending_state;
  s->state_size = s->pending_size;
  collect(s, -1, 0, NULL, 0);
}

void nl_session_rollback(nl_session *s) {
  if (!s) return;
  collect(s, -1, 0, NULL, 0);
}

static nl_status host_split(nl_session *s, nl_val v, nl_val *fst_out, nl_val *snd_out) {
  if (is_ordinary(v)) {
    *fst_out = s->first[addr_of(v)];
    *snd_out = s->second[addr_of(v)];
    return NL_OK;
  }
  *fst_out = 0;
  return tail_val(s, make_ctx(CTX_STAGING, -1, 0), v, snd_out);
}

nl_status nl_session_step_val(nl_session *s, nl_val input, nl_val *output_out) {
  if (!s || !output_out) return NL_ERR_INVALID_ARG;
  nl_ctx stg = make_ctx(CTX_STAGING, -1, 0);
  nl_val count = 0;
  bool used_marks = false;
  nl_status st = count_nodes(s, input, &count, &used_marks);
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  /* Always reclaim temporary counting limbs / clear marks before staging pairs. */
  if (used_marks) {
    nl_val roots[2] = { input, count };
    collect(s, -1, 0, roots, 2);
  }

  nl_val sizes = 0, values = 0, boundary = 0;
  st = cons_val(s, stg, s->state_size, count, &sizes);
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  st = cons_val(s, stg, s->state, input, &values);
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  st = cons_val(s, stg, sizes, values, &boundary);
  if (st != NL_OK) { nl_session_rollback(s); return st; }

  nl_val result = 0;
  st = dispatch(s, boundary, &result);
  if (st != NL_OK) { nl_session_rollback(s); return st; }

  nl_val candidate = 0, output = 0;
  st = host_split(s, result, &candidate, &output);
  if (st == NL_ERR_EXHAUSTED) {
    nl_val roots[1] = { result };
    collect(s, -1, 0, roots, 1);
    st = host_split(s, result, &candidate, &output);
  }
  if (st != NL_OK) { nl_session_rollback(s); return st; }

  nl_val next_size = 0;
  used_marks = false;
  st = count_nodes(s, candidate, &next_size, &used_marks);
  if (st == NL_ERR_EXHAUSTED) {
    nl_val roots[2] = { candidate, output };
    collect(s, -1, 0, roots, 2);
    st = count_nodes(s, candidate, &next_size, &used_marks);
  }
  if (st != NL_OK) { nl_session_rollback(s); return st; }
  if (used_marks) clear_marks(s);

  s->pending_state = candidate;
  s->pending_size = next_size;
  *output_out = output;
  return NL_OK;
}

/* --- Direct arena value marshalling helpers --- */

static bool is_valid_scalar(uint64_t cp) {
  return cp <= 0x10FFFFULL && (cp < 0xD800ULL || cp > 0xDFFFULL);
}

nl_status nl_val_u64(nl_session *s, uint64_t n, nl_val *out) {
  return word_val(s, make_ctx(CTX_LOADING, -1, 0), n, out);
}

nl_status nl_val_char(nl_session *s, uint32_t cp, nl_val *out) {
  if (!is_valid_scalar((uint64_t)cp)) return NL_ERR_INVALID_ARG;
  return nl_val_u64(s, (uint64_t)cp, out);
}

nl_status nl_val_pair(nl_session *s, nl_val a, nl_val b, nl_val *out) {
  return cons_val(s, make_ctx(CTX_LOADING, -1, 0), a, b, out);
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
  return is_ordinary(v) ? s->first[addr_of(v)] : 0;
}

nl_val nl_val_snd(const nl_session *s, nl_val v) {
  if (is_ordinary(v)) return s->second[addr_of(v)];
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
  if (s->second[a] != 0) return NL_ERR_DECODE;
  *out = s->first[a];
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

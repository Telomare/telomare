/* Standalone C99 arena runtime for native Telomare programs. */
#ifndef NEWLANG_ARENA_H
#define NEWLANG_ARENA_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef uint64_t nl_val;

#define NL_PAIR_TAG ((uint64_t)1ULL << 63)
#define NL_LIMB_TAG (((uint64_t)1ULL << 63) | ((uint64_t)1ULL << 62))
#define NL_ADDR_MASK (((uint64_t)1ULL << 62) - 1ULL)

typedef enum {
  NL_OK = 0,
  NL_ERR_INVALID_ARG,
  NL_ERR_INVALID_CAPACITY,
  NL_ERR_OOM,
  NL_ERR_INPUT_TOO_LARGE,
  NL_ERR_EXHAUSTED,
  NL_ERR_SCRATCH_EXHAUSTED,
  NL_ERR_INSTRUCTION_LIMIT,
  NL_ERR_DECODE,
  NL_ERR_INVALID_SYNTAX,
  NL_ERR_INPUT_LIMIT,
  NL_ERR_PARSE_STACK_FULL,
  NL_ERR_OUTPUT_LIMIT,
  NL_ERR_STACK_EXHAUSTED
} nl_status;

typedef enum {
  NL_PRIM_ADD = 0,
  NL_PRIM_MONUS,
  NL_PRIM_MUL,
  NL_PRIM_LT,
  NL_PRIM_EQ,
  NL_PRIM_DIVMOD
} nl_prim;

/* Each job has its own continuation stack of at most stack 64-bit words.
   Zero allows two words per cell. Untouched pages cost nothing. */
typedef struct {
  int32_t cells;
  int32_t bank_words;
  int64_t instructions;
  int64_t stack;
} nl_limits;

typedef struct {
  const char *data;
  size_t len;
} nl_str;

typedef struct nl_session nl_session;

/* Fixed ABI prefix of nl_session accessed directly by x86-64 machine code. */
typedef struct {
  nl_val *first;        /* offset  0 */
  nl_val *second;       /* offset  8 */
  nl_val *frame;        /* offset 16 */
  uint64_t last;        /* offset 24, upper with a pair tag, in version 5 code */
  int64_t instructions; /* offset 32 */
  int32_t next_free;    /* offset 40, start of the free run being filled */
  int32_t upper;        /* offset 44, its last cell */
  int32_t in_use;       /* offset 48 */
  int32_t cap;          /* offset 52 */
} nl_vm_state;

typedef nl_status (*nl_native_dispatch_fn)(nl_session *s, nl_val boundary, nl_val *result_out);

typedef struct {
  int32_t slots;
  int32_t sites;
  /* The number of its first call site in the module, for code from version 5
     compilers. Zero for older code. */
  int32_t first_site;
  /* Number of additional descriptors following the entry in this object.
     Occupies the old zero padding. Keep the entire object live per session. */
  int32_t body_count;
  const uint8_t *bitmap;
  /* Its code, which nl_x64_dispatch runs. Zero for older code, where
     dispatch is the code itself. */
  uintptr_t entry;
  nl_native_dispatch_fn dispatch;
} nl_native_program;

typedef enum {
  NL_X86_PRIM_ADD = 0,
  NL_X86_PRIM_MONUS = 1,
  NL_X86_PRIM_MUL = 2,
  NL_X86_PRIM_LT = 3,
  NL_X86_PRIM_EQ = 4,
  NL_X86_PRIM_DIVMOD = 5,
  NL_X86_PRIM_QUOT = 6,
  NL_X86_PRIM_REM = 7
} nl_x86_prim2_op;

nl_limits nl_default_limits(void);
const char *nl_status_name(nl_status st);

nl_status nl_session_open_native(const nl_native_program *prog, const nl_limits *limits, nl_session **out);
void nl_session_close(nl_session *s);

/* Configure once before running a native stream. The caller is one job.
   Counters describe the latest dispatch, including abandoned attempts. */
typedef struct {
  uint64_t tasks, stolen, retries;
  int64_t debits, attempt_debits;
  uint64_t fresh, collections, serial_finishes;
  int32_t peak_workers;
} nl_parallel_stats;
/* Enable only when step and forecast advance together from the same seed. */
void nl_session_set_stream_reserve(nl_session *s, bool enabled);
nl_status nl_session_set_jobs(nl_session *s, unsigned jobs);
nl_parallel_stats nl_session_parallel_stats(const nl_session *s);
/* Generated code records each fork itself and calls claim only at the
   join of one that became a task. */
nl_status nl_x86_claim(nl_session *s, uint64_t site, nl_val *ready);
/* Objects from older compilers call these at every fork. They never offer
   work, so such objects run on one worker. */
nl_status nl_x86_offer(nl_session *s, uint64_t site, uint32_t target,
                       uint32_t flags, const nl_val *args, nl_val *out);
nl_status nl_x86_join(nl_session *s, uint64_t site, nl_val *ready);

/* Slow-path runtime helpers invoked directly by compiled x86-64 machine code. */
nl_status nl_x86_call(nl_session *s, uint64_t site, uint32_t target, nl_val state, nl_val *out);
nl_status nl_x86_cons(nl_session *s, uint64_t site, nl_val x, nl_val y, nl_val *out);
nl_status nl_x86_tail(nl_session *s, uint64_t site, nl_val v, nl_val *out);
nl_status nl_x86_nodes(nl_session *s, uint64_t site, nl_val v, nl_val *out);
nl_status nl_x86_state_cells(nl_session *s, uint64_t site, nl_val v, nl_val *out);
nl_status nl_x86_record_reserve(nl_session *s, uint64_t site, nl_val v, nl_val *out);
nl_status nl_x86_cells(nl_session *s, uint64_t site, nl_val v, nl_val *out);
nl_status nl_x86_prim1(nl_session *s, uint64_t site, uint32_t prim, nl_val x, nl_val *out);
nl_status nl_x86_prim2(nl_session *s, uint64_t site, uint32_t prim2, nl_val a, nl_val b, nl_val *out);

/* Canonical text boundary helpers for standalone native hosts. */
nl_status nl_session_seed_str(nl_session *s, const char *utf8, size_t len, int32_t parse_slots);
nl_status nl_session_step_str(nl_session *s, const char *utf8, size_t len,
                              int32_t parse_slots, int32_t output_bytes,
                              const char **out_data, size_t *out_len);

/* Step transaction lifecycle used by generated C bindings. */
void nl_session_begin_marshal(nl_session *s);
void nl_session_abort_marshal(nl_session *s);
nl_status nl_session_step_val(nl_session *s, nl_val input, nl_val *output_out);
void nl_session_commit(nl_session *s);
void nl_session_rollback(nl_session *s);

/* Bump allocator for decoded C outputs; reset on each step and freed on close. */
void *nl_decode_alloc(nl_session *s, size_t bytes);

/* Direct arena value marshalling helpers. */
static inline bool nl_val_is_zero(nl_val v) { return v == 0; }
static inline bool nl_val_is_pair(nl_val v) { return v >= NL_PAIR_TAG && v < NL_LIMB_TAG; }
static inline bool nl_val_is_limb(nl_val v) { return v >= NL_LIMB_TAG; }

nl_status nl_val_u64(nl_session *s, uint64_t n, nl_val *out);
nl_status nl_val_char(nl_session *s, uint32_t cp, nl_val *out);
nl_status nl_val_pair(nl_session *s, nl_val a, nl_val b, nl_val *out);
nl_status nl_val_text(nl_session *s, const char *utf8, size_t len, nl_val *out);

nl_val nl_val_fst(const nl_session *s, nl_val v);
nl_val nl_val_snd(const nl_session *s, nl_val v);
nl_status nl_val_as_u64(const nl_session *s, nl_val v, uint64_t *out);
nl_status nl_val_as_bool(const nl_session *s, nl_val v, bool *out);
nl_status nl_val_as_char(const nl_session *s, nl_val v, uint32_t *out);
nl_status nl_val_read_text(nl_session *s, nl_val v, nl_str *out);

#ifdef __cplusplus
}
#endif

#endif /* NEWLANG_ARENA_H */

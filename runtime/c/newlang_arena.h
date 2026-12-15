/* Standalone C99 arena runtime for executing compiled newlang flat tapes. */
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
  NL_ERR_DECODE
} nl_status;

typedef enum {
  NL_OP_HALT = 0,
  NL_OP_SET_ZERO,
  NL_OP_GET_LEFT,
  NL_OP_GET_RIGHT,
  NL_OP_MAKE_PAIR,
  NL_OP_COMPUTE,
  NL_OP_TEST,
  NL_OP_MOVE,
  NL_OP_ENTER,
  NL_OP_BACK
} nl_opcode;

typedef enum {
  NL_PRIM_ADD = 0,
  NL_PRIM_MONUS,
  NL_PRIM_MUL,
  NL_PRIM_LT,
  NL_PRIM_EQ,
  NL_PRIM_DIVMOD
} nl_prim;

typedef struct {
  uint8_t op;
  uint8_t prim;
  int32_t a;
  int32_t b;
  int32_t c;
  int32_t d;
  int32_t e;
  int32_t f;
  int32_t g;
} nl_instr;

typedef struct {
  int32_t slots;
  int32_t sites;
  int32_t fuel_slots;
  int32_t instr_count;
  const nl_instr *code;
  const uint8_t *bitmap;
  const uint16_t *indices;
} nl_program;

typedef struct {
  int32_t cells;
  int32_t bank_words;
  int64_t instructions;
} nl_limits;

typedef struct {
  const char *data;
  size_t len;
} nl_str;

typedef struct nl_session nl_session;

nl_limits nl_default_limits(void);
const char *nl_status_name(nl_status st);

nl_status nl_session_open(const nl_program *prog, const nl_limits *limits, nl_session **out);
void nl_session_close(nl_session *s);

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

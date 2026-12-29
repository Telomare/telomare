/* Test host for small native forecast fixtures. Wrap only the entry
   descriptor so nested calls are included once and staging is excluded. */
#include "newlang_arena.h"
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern const nl_native_program nl_main_native_prog[];

/* Check that the generated step only calls the arithmetic helper when
   an operand is tagged, a result is wide, or division needs the full
   pair or has a zero divisor.
   Use a division bound to check multiplication independently of IMUL. */
void check_prim2(uint32_t op, nl_val a, nl_val b);
void check_prim2(uint32_t op, nl_val a, nl_val b) {
  if (op == NL_X86_PRIM_DIVMOD || a >= NL_PAIR_TAG || b >= NL_PAIR_TAG) return;
  bool zero_divisor = (op == NL_X86_PRIM_QUOT || op == NL_X86_PRIM_REM) && !b;
  bool wide_sum = op == NL_X86_PRIM_ADD && a + b >= NL_PAIR_TAG;
  bool wide_product = op == NL_X86_PRIM_MUL && b && a > (NL_PAIR_TAG - 1) / b;
  if (wide_sum || wide_product || zero_divisor) return;
  fprintf(stderr, "unexpected arithmetic helper %u(%" PRIu64 ", %" PRIu64 ")\n", op, a, b);
  exit(1);
}
/* The stub takes the site in ESI, the operation in EDX and the operands
   in RCX and R8. A stub starts with an aligned stack, and four pushes keep
   it so. */
__asm__(
  ".pushsection .text\n"
  ".globl __wrap_nl_x64_prim2\n"
  "__wrap_nl_x64_prim2:\n"
  "  pushq %rsi\n  pushq %rdx\n  pushq %rcx\n  pushq %r8\n"
  "  movl %edx, %edi\n  movq %rcx, %rsi\n  movq %r8, %rdx\n"
  "  call check_prim2\n"
  "  popq %r8\n  popq %rcx\n  popq %rdx\n  popq %rsi\n"
  "  jmp __real_nl_x64_prim2\n"
  ".popsection\n");

/* Rerun the step with other limits to find the least stack it needs.
   The ABI keeps the stack top at offset 72 and its end at 80. */
static nl_status least_stack(nl_session *s, nl_val boundary, int64_t budget, int64_t *least) {
  nl_vm_state *vm = (nl_vm_state *)s;
  nl_val **stack = (nl_val **)s, *base = stack[9], *end = stack[10];
  int64_t low = -1, high = end - base;
  while (high - low > 1) {
    int64_t middle = low < 0 ? 0 : low == 0 ? 1 : high > 2 * low ? 2 * low : low + (high - low) / 2;
    nl_val ignored;
    stack[9] = base;
    stack[10] = base + middle;
    vm->instructions = budget;
    nl_status status = nl_main_native_prog[0].dispatch(s, boundary, &ignored);
    if (status == NL_OK) high = middle;
    else if (status == NL_ERR_STACK_EXHAUSTED) low = middle;
    else return status;
  }
  stack[9] = base;
  stack[10] = end;
  *least = high;
  return NL_OK;
}

static nl_status measure(nl_session *s, nl_val boundary, nl_val *out) {
  nl_vm_state *vm = (nl_vm_state *)s;
  int64_t start = vm->instructions;
  int32_t before = vm->in_use;
  nl_status status = nl_main_native_prog[0].dispatch(s, boundary, out);
  if (status != NL_OK) return status;
  /* With ample space and no collection, occupied cells grow monotonically.
     A net increase is always a lower bound on cumulative allocation. */
  if (vm->in_use < before || vm->upper == vm->cap) return NL_ERR_EXHAUSTED;
  int64_t spent = start - vm->instructions, stack = 0;
  int32_t live = vm->in_use;
  status = least_stack(s, boundary, start, &stack);
  printf("(%" PRId64 ", %" PRId64 ", %d, %d)\n", spent, stack, live, live - before);
  vm->instructions = start - spent;
  return status;
}

int main(int argc, char **argv) {
  size_t bytes = (1 + (size_t)nl_main_native_prog[0].body_count) * sizeof(nl_native_program);
  nl_native_program *module = malloc(bytes);
  if (!module || argc < 3) return 1;
  memcpy(module, nl_main_native_prog, bytes);
  module[0].dispatch = measure;
  nl_limits limits = nl_default_limits();
  limits.cells = 1 << 22;
  nl_session *s = NULL;
  nl_status status = nl_session_open_native(module, &limits, &s);
  if (status == NL_OK) status = nl_session_seed_str(s, argv[1], strlen(argv[1]), 4096);
  for (int i = 2; status == NL_OK && i < argc; ++i) {
    const char *out;
    size_t len;
    status = nl_session_step_str(s, argv[i], strlen(argv[i]), 4096, 65536, &out, &len);
  }
  nl_session_close(s);
  free(module);
  if (status != NL_OK) fprintf(stderr, "%s\n", nl_status_name(status));
  return status != NL_OK;
}

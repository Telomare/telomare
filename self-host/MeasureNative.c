/* Test host for small native forecast fixtures. Wrap only the entry
   descriptor so nested calls are included once and staging is excluded. */
#include "newlang_arena.h"
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern const nl_native_program nl_main_native_prog[];

static nl_status measure(nl_session *s, nl_val boundary, nl_val *out) {
  const nl_vm_state *vm = (const nl_vm_state *)s;
  int64_t start = vm->instructions;
  int32_t before = vm->in_use;
  nl_status status = nl_main_native_prog[0].dispatch(s, boundary, out);
  if (status != NL_OK) return status;
  /* With ample space and no collection, occupied cells grow monotonically.
     A net increase is always a lower bound on cumulative allocation. */
  if (vm->in_use < before || vm->upper == vm->cap) return NL_ERR_EXHAUSTED;
  printf("(%" PRId64 ", %d, %d)\n", start - vm->instructions,
         vm->in_use, vm->in_use - before);
  return NL_OK;
}

int main(int argc, char **argv) {
  size_t bytes = (1 + (size_t)nl_main_native_prog[0].body_count) * sizeof(nl_native_program);
  nl_native_program *module = malloc(bytes);
  if (!module || argc < 3) return 1;
  memcpy(module, nl_main_native_prog, bytes);
  module[0].dispatch = measure;
  nl_limits limits = nl_default_limits();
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

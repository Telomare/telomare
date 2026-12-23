/* Test-only host. Inspect the committed state even after the last record,
   without adding a state accessor or a tracing flag to the public runtime. */
#include "newlang_arena.c"
#include <stdio.h>

extern const nl_native_program nl_main_native_prog;

int main(int argc, char **argv) {
  nl_limits limits = nl_default_limits();
  limits.cells = 1000000;
  limits.instructions = 1000000000;
  nl_session *s = NULL;
  if (argc < 2) return 1;
  nl_status status = nl_session_open_native(&nl_main_native_prog, &limits, &s);
  if (status == NL_OK) status = nl_session_seed_str(s, argv[1], strlen(argv[1]), 65536);
  for (int i = 2; status == NL_OK && i < argc; ++i) {
    const char *text;
    size_t n;
    status = nl_session_step_str(s, argv[i], strlen(argv[i]), 65536, 1048576, &text, &n);
    if (status != NL_OK) break;
    printf("%.*s\n", (int)n, text);
    status = format_canonical_value(s, s->state, 1048576, &text, &n);
    if (status == NL_OK) printf("%.*s\n", (int)n, text);
  }
  nl_session_close(s);
  if (status != NL_OK) fprintf(stderr, "%s\n", nl_status_name(status));
  return status != NL_OK;
}

// One trusted, precomputed boundary per process.
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include "runtime.c"

extern const nl_native_program nl_main_native_prog;

static void check(nl_status status) {
  if (status != NL_OK) {
    fprintf(stderr, "%s\n", nl_status_name(status));
    exit(1);
  }
}

// Little-endian words on x86-64. Iterate over the long right spines of
// source files and function bodies. Only their nesting uses the C stack.
static nl_val read_value(nl_session *s) {
  nl_val v, rev = 0;
  for (;;) {
    if (fread(&v, sizeof v, 1, stdin) != 1) exit(2);
    if (v != UINT64_MAX) break;
    nl_val x = read_value(s);
    check(nl_val_pair(s, x, rev, &rev));
  }
  if (v >= NL_PAIR_TAG) exit(2);
  while (rev) {
    nl_val x = nl_val_fst(s, rev);
    rev = nl_val_snd(s, rev);
    check(nl_val_pair(s, x, v, &v));
  }
  return v;
}

static void write_value(nl_session *s, nl_val v) {
  nl_val pair = UINT64_MAX;
  while (nl_val_is_pair(v)) {
    if (fwrite(&pair, sizeof pair, 1, stdout) != 1) exit(2);
    write_value(s, nl_val_fst(s, v));
    v = nl_val_snd(s, v);
  }
  if (v >= NL_PAIR_TAG || fwrite(&v, sizeof v, 1, stdout) != 1) exit(2);
}

int main(void) {
  nl_session *s;
  nl_limits lim = nl_default_limits();
  lim.cells = SELF_BUILD_CELLS;
  lim.instructions = INT64_MAX;
  check(nl_session_open_native(&nl_main_native_prog, &lim, &s));
  nl_val input = read_value(s), output;
  if (getchar() != EOF) return 2;
  check(nl_main_native_prog.dispatch(s, input, &output));
  write_value(s, output);
  nl_session_close(s);
  return fflush(stdout) == 0 ? 0 : 2;
}

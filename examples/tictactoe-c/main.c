/* Interactive two-player Tic-Tac-Toe host in C99 using generated bindings. */
#include "tictactoe.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static tictactoe_Input parse_line(const char *buf) {
  tictactoe_Input inp;
  while (*buf && isspace((unsigned char)*buf)) buf++;
  size_t len = strlen(buf);
  while (len > 0 && isspace((unsigned char)buf[len - 1])) len--;

  if (len == 0) {
    inp.tag = TICTACTOE_INPUT_BADINPUT;
    return inp;
  }
  if ((len == 1 && (buf[0] == 'q' || buf[0] == 'Q')) ||
      (len == 4 && (memcmp(buf, "quit", 4) == 0 || memcmp(buf, "exit", 4) == 0))) {
    inp.tag = TICTACTOE_INPUT_QUIT;
    return inp;
  }
  uint64_t val = 0;
  for (size_t i = 0; i < len; i++) {
    if (!isdigit((unsigned char)buf[i])) {
      inp.tag = TICTACTOE_INPUT_BADINPUT;
      return inp;
    }
    if (val > (UINT64_MAX - 9ULL) / 10ULL) {
      inp.tag = TICTACTOE_INPUT_BADINPUT;
      return inp;
    }
    val = val * 10ULL + (uint64_t)(buf[i] - '0');
  }
  inp.tag = TICTACTOE_INPUT_PLAY;
  inp.as.play.f0 = val;
  return inp;
}

static bool run_actions(const tictactoe_Output *out, int *exit_code) {
  for (size_t i = 0; i < out->len; i++) {
    const tictactoe_Action *a = &out->items[i];
    switch (a->tag) {
      case TICTACTOE_ACTION_PRINT:
        fwrite(a->as.print.f0.data, 1, a->as.print.f0.len, stdout);
        fflush(stdout);
        break;
      case TICTACTOE_ACTION_PROMPT:
        fwrite(a->as.prompt.f0.data, 1, a->as.prompt.f0.len, stdout);
        fflush(stdout);
        break;
      case TICTACTOE_ACTION_EXIT:
        *exit_code = (int)a->as.exit.f0;
        return false;
    }
  }
  return true;
}

int main(void) {
  nl_limits lim = nl_default_limits();
  tictactoe_session *session = NULL;
  nl_status st = tictactoe_open(&lim, &session);
  if (st != NL_OK) {
    fprintf(stderr, "tictactoe_open failed: %s\n", nl_status_name(st));
    return 1;
  }

  int exit_code = 0;
  tictactoe_Input inp;
  tictactoe_Output out;

  inp.tag = TICTACTOE_INPUT_START;
  st = tictactoe_step(session, &inp, &out);
  if (st != NL_OK) {
    fprintf(stderr, "tictactoe_step failed: %s\n", nl_status_name(st));
    tictactoe_close(session);
    return 1;
  }
  bool keep_going = run_actions(&out, &exit_code);

  char line[256];
  while (keep_going) {
    if (!fgets(line, sizeof(line), stdin)) {
      inp.tag = TICTACTOE_INPUT_QUIT;
    } else {
      const char *p = line;
      while (*p && isspace((unsigned char)*p)) p++;
      if (*p == '\0') continue;
      inp = parse_line(line);
    }
    st = tictactoe_step(session, &inp, &out);
    if (st != NL_OK) {
      fprintf(stderr, "tictactoe_step failed: %s\n", nl_status_name(st));
      tictactoe_close(session);
      return 1;
    }
    keep_going = run_actions(&out, &exit_code);
  }

  tictactoe_close(session);
  return exit_code;
}

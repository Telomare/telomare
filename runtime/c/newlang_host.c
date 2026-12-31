/* Standalone native host driver linked with compiled x86-64 Telomare objects. */
#include "newlang_arena.h"

#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern const nl_native_program nl_main_native_prog;

static bool parse_i64_range(const char *s, int64_t lo, int64_t hi, int64_t *out) {
  if (!s || *s == '\0') return false;
  if (*s == '+' || *s == ' ' || *s == '\t') return false;
  errno = 0;
  char *end = NULL;
  long long v = strtoll(s, &end, 10);
  if (errno != 0 || end == s || *end != '\0') return false;
  if ((int64_t)v < lo || (int64_t)v > hi) return false;
  *out = (int64_t)v;
  return true;
}

static void usage(const char *prog) {
  fprintf(stderr,
          "usage: %s [options]\n"
          "  --state VALUE      initial state (default 0)\n"
          "  --jobs N           native workers including the caller (1..64, default 1)\n"
          "  --stream-reserve   tighten forecasts for a matching uninterrupted step stream\n"
          "  --parallel-stats   print scheduling counters per record to stderr\n"
          "  --cells N          value arena capacity (65536)\n"
          "  --stack N          continuation words per worker (default: twice --cells)\n"
          "  --bank-words N     64-bit words per scratch bank (256)\n"
          "  --input-bytes N    UTF-8 bytes per record (1048576)\n"
          "  --parse-slots N    pending values and delimiters (65536)\n"
          "  --output-bytes N   ASCII bytes per output (1048576)\n"
          "  --instructions N   instruction budget per step (2000000)\n",
          prog);
}

int main(int argc, char **argv) {
  nl_limits lim = nl_default_limits();
  int32_t input_bytes = 1048576;
  int32_t parse_slots = 65536;
  int32_t output_bytes = 1048576;
  const char *seed = NULL;
  unsigned jobs = 1;
  bool stats = false, stream_reserve = false;

  for (int i = 1; i < argc; i++) {
    const char *arg = argv[i];
    if (strcmp(arg, "--help") == 0 || strcmp(arg, "-h") == 0) {
      usage(argv[0]);
      return 0;
    }
    if (strcmp(arg, "--stream-reserve") == 0) {
      stream_reserve = true;
      continue;
    }
    if (strcmp(arg, "--parallel-stats") == 0) {
      stats = true;
      continue;
    }
    if (i + 1 >= argc) {
      fprintf(stderr, "missing value for %s\n", arg);
      return 1;
    }
    const char *val = argv[++i];
    int64_t n = 0;
    if (strcmp(arg, "--state") == 0) {
      seed = val;
    } else if (strcmp(arg, "--jobs") == 0) {
      if (!parse_i64_range(val, 1, 64, &n)) {
        fprintf(stderr, "invalid --jobs value: %s\n", val);
        return 1;
      }
      jobs = (unsigned)n;
    } else if (strcmp(arg, "--cells") == 0) {
      if (!parse_i64_range(val, 0, INT32_MAX / 8, &n)) {
        fprintf(stderr, "invalid --cells value: %s\n", val);
        return 1;
      }
      lim.cells = (int32_t)n;
    } else if (strcmp(arg, "--stack") == 0) {
      if (!parse_i64_range(val, 1, INT64_C(1) << 40, &n)) {
        fprintf(stderr, "invalid --stack value: %s\n", val);
        return 1;
      }
      lim.stack = n;
    } else if (strcmp(arg, "--bank-words") == 0) {
      if (!parse_i64_range(val, 1, INT32_MAX / 32, &n)) {
        fprintf(stderr, "invalid --bank-words value: %s\n", val);
        return 1;
      }
      lim.bank_words = (int32_t)n;
    } else if (strcmp(arg, "--input-bytes") == 0) {
      if (!parse_i64_range(val, 0, INT32_MAX - 1, &n)) {
        fprintf(stderr, "invalid --input-bytes value: %s\n", val);
        return 1;
      }
      input_bytes = (int32_t)n;
    } else if (strcmp(arg, "--parse-slots") == 0) {
      if (!parse_i64_range(val, 0, INT32_MAX / 8, &n)) {
        fprintf(stderr, "invalid --parse-slots value: %s\n", val);
        return 1;
      }
      parse_slots = (int32_t)n;
    } else if (strcmp(arg, "--output-bytes") == 0) {
      if (!parse_i64_range(val, 0, INT32_MAX - 1, &n)) {
        fprintf(stderr, "invalid --output-bytes value: %s\n", val);
        return 1;
      }
      output_bytes = (int32_t)n;
    } else if (strcmp(arg, "--instructions") == 0) {
      if (!parse_i64_range(val, 0, INT64_MAX, &n)) {
        fprintf(stderr, "invalid --instructions value: %s\n", val);
        return 1;
      }
      lim.instructions = n;
    } else {
      fprintf(stderr, "unknown option %s\n", arg);
      return 1;
    }
  }

  nl_session *s = NULL;
  nl_status st = nl_session_open_native(&nl_main_native_prog, &lim, &s);
  if (st != NL_OK) {
    fprintf(stderr, "arena initialization failed (%s)\n", nl_status_name(st));
    return 1;
  }

  nl_session_set_stream_reserve(s, stream_reserve);
  st = nl_session_set_jobs(s, jobs);
  if (st != NL_OK) {
    fprintf(stderr, "worker initialization failed (%s)\n", nl_status_name(st));
    nl_session_close(s);
    return 1;
  }
  if (seed != NULL) {
    size_t seed_len = strlen(seed);
    if (seed_len > (size_t)input_bytes) {
      fprintf(stderr, "arena initialization failed (InputLimit)\n");
      nl_session_close(s);
      return 1;
    }
    st = nl_session_seed_str(s, seed, seed_len, parse_slots);
    if (st != NL_OK) {
      fprintf(stderr, "arena initialization failed (%s)\n", nl_status_name(st));
      nl_session_close(s);
      return 1;
    }
  }

  size_t buf_cap = 4096U;
  char *buf = (char *)malloc(buf_cap);
  if (!buf) {
    nl_session_close(s);
    return 1;
  }

  bool any_failed = false, output_failed = false;
  uint64_t line_no = 0;

  for (;;) {
    size_t len = 0;
    size_t blanks = 0;
    bool saw_nonblank = false;
    bool over_limit = false;
    int ch = EOF;

    for (;;) {
      ch = getchar();
      if (ch == EOF) break;
      if (ch == '\r') {
        int next = getchar();
        if (next == '\n') {
          ch = '\n';
          break;
        }
        if (next != EOF) ungetc(next, stdin);
        /* Lone CR counts as whitespace byte toward input limit. */
      }
      if (ch == '\n') break;

      if (!saw_nonblank && (ch == ' ' || ch == '\t' || ch == '\r')) {
        if (blanks < (size_t)input_bytes) blanks++;
        else over_limit = true;
        continue;
      }
      if (!saw_nonblank) {
        saw_nonblank = true;
        if (blanks > 0) {
          if (blanks > (size_t)input_bytes) {
            over_limit = true;
          } else {
            if (blanks + 1U > buf_cap) {
              while (blanks + 1U > buf_cap) buf_cap *= 2U;
              char *nb = (char *)realloc(buf, buf_cap);
              if (!nb) { free(buf); nl_session_close(s); return 1; }
              buf = nb;
            }
            memset(buf, ' ', blanks);
            len = blanks;
          }
        }
      }
      if (over_limit || len >= (size_t)input_bytes) {
        over_limit = true;
        continue;
      }
      if (len + 1U >= buf_cap) {
        buf_cap *= 2U;
        char *nb = (char *)realloc(buf, buf_cap);
        if (!nb) { free(buf); nl_session_close(s); return 1; }
        buf = nb;
      }
      buf[len++] = (char)ch;
    }

    if (ch == EOF && !saw_nonblank && blanks == 0) break;
    line_no++;
    if (!saw_nonblank) {
      if (ch == EOF) break;
      continue;
    }

    if (over_limit) {
      fprintf(stderr, "arena refused line %llu (InputLimit)\n", (unsigned long long)line_no);
      any_failed = true;
      if (ch == EOF) break;
      continue;
    }

    const char *out_data = NULL;
    size_t out_len = 0;
    st = nl_session_step_str(s, buf, len, parse_slots, output_bytes, &out_data, &out_len);
    if (stats) {
      nl_parallel_stats p = nl_session_parallel_stats(s);
      fprintf(stderr, "parallel line=%llu tasks=%" PRIu64 " stolen=%" PRIu64
              " peak=%d retries=%" PRIu64 " debits=%" PRId64
              " attempt_debits=%" PRId64 " attempt_cells=%" PRIu64 " collections=%" PRIu64
              " serial_finishes=%" PRIu64 "\n",
              (unsigned long long)line_no, p.tasks, p.stolen, p.peak_workers,
              p.retries, p.debits, p.attempt_debits, p.fresh, p.collections, p.serial_finishes);
    }
    if (st == NL_OK) {
      if (out_len > 0) fwrite(out_data, 1U, out_len, stdout);
      putchar('\n');
      /* The step is committed. Stop before another one if its reply is lost. */
      if (fflush(stdout) != 0 || ferror(stdout)) {
        fprintf(stderr, "cannot write output line %llu: %s\n", (unsigned long long)line_no, strerror(errno));
        output_failed = true;
        break;
      }
    } else if (st == NL_ERR_INVALID_SYNTAX) {
      fprintf(stderr, "arena refused line %llu (InvalidSyntax)\n", (unsigned long long)line_no);
      free(buf);
      nl_session_close(s);
      return 1;
    } else {
      fprintf(stderr, "arena refused line %llu (%s)\n",
              (unsigned long long)line_no, nl_status_name(st));
      any_failed = true;
    }

    if (ch == EOF) break;
  }

  if (!output_failed && ferror(stdin)) {
    fprintf(stderr, "cannot read input\n");
    any_failed = true;
  }
  free(buf);
  nl_session_close(s);
  return any_failed || output_failed ? 1 : 0;
}

// Time the generated entry inside a real, committing stream. Child
// descriptors are unchanged so nested calls contribute exactly once.
#define _POSIX_C_SOURCE 200809L
#include "newlang_arena.h"
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

extern const nl_native_program nl_main_native_prog[];
static uint64_t dispatch_ns;

static uint64_t now(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) abort();
    return (uint64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

static nl_status measure(nl_session *s, nl_val boundary, nl_val *result) {
    uint64_t start = now();
    nl_status status = nl_main_native_prog[0].dispatch(s, boundary, result);
    dispatch_ns += now() - start;
    return status;
}

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    size_t bytes = (1 + (size_t)nl_main_native_prog[0].body_count) * sizeof(nl_native_program);
    nl_native_program *program = malloc(bytes);
    if (!program) return 1;
    memcpy(program, nl_main_native_prog, bytes);
    program[0].dispatch = measure;
    nl_limits limits = nl_default_limits();
    nl_session *s = NULL;
    nl_status status = nl_session_open_native(program, &limits, &s);
    if (status == NL_OK) status = nl_session_seed_str(s, argv[1], strlen(argv[1]), 4096);
    // Timed edits only replace small shifts at existing keys. Each
    // commit must restore the checkpoint's exact physical occupancy.
    int32_t live = status == NL_OK ? ((nl_vm_state *)s)->in_use : 0;
    char input[128];
    uint64_t stream_ns = 0;
    while (status == NL_OK && fgets(input, sizeof(input), stdin)) {
        const char *out;
        size_t size, len = strcspn(input, "\n");
        uint64_t start = now();
        status = nl_session_step_str(s, input, len, 4096, 1024, &out, &size);
        stream_ns += now() - start;
        if (status == NL_OK && ((nl_vm_state *)s)->in_use != live) {
            fprintf(stderr, "live cells changed after %s", input);
            nl_session_close(s);
            free(program);
            return 1;
        }
        if (status == NL_OK) printf("%.*s\n", (int)size, out);
    }
    if (status == NL_OK)
        fprintf(stderr, "%" PRIu64 " %" PRIu64 " %d\n", dispatch_ns, stream_ns,
                ((nl_vm_state *)s)->in_use);
    else fprintf(stderr, "%s\n", nl_status_name(status));
    nl_session_close(s);
    free(program);
    return status != NL_OK || ferror(stdin);
}

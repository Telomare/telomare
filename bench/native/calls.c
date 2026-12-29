// GNU ld redirects calls from the generated objects in a separate,
// untimed build. Keep the original runtime and machine code intact.
// These entry points take their operands in registers and treat every
// volatile register as lost, so a counter may use R11 before going on.
#include <stdio.h>
#include <string.h>

unsigned long cons, tails, ops[8];

#define ENTRY(name, count) \
    ".globl __wrap_" #name "\n__wrap_" #name ":\n" count "  jmp __real_" #name "\n"

__asm__(".text\n"
        ENTRY(nl_x64_cons, "  incq cons(%rip)\n")
        ENTRY(nl_x64_tail, "  incq tails(%rip)\n")
        // The operation is in EDX.
        ENTRY(nl_x64_prim2, "  leaq ops(%rip), %r11\n  incq (%r11,%rdx,8)\n"));

void report_calls(const char *name) {
    printf("%s,%lu,%lu", name, cons, tails);
    for (int i = 0; i < 8; i++) printf(",%lu", ops[i]);
    putchar('\n');
    cons = tails = 0;
    memset(ops, 0, sizeof(ops));
}

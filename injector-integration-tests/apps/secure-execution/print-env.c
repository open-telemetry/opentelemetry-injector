// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

// Prints the effective user ID, the value of AT_SECURE from the auxiliary vector, and the values of the environment
// variables given as arguments, e.g.:
//
//   euid=0 at_secure=1 NODE_OPTIONS: --require /path/to/register.cjs
//
// The binary is installed both as a regular executable and as a setuid-root executable. Printing euid and AT_SECURE
// lets the test cases verify that the process actually ran in secure-execution mode, so that a test case cannot pass
// by accident if the setuid bit is not effective (e.g. because of no-new-privileges or a nosuid mount).

#include <stdio.h>
#include <stdlib.h>
#include <sys/auxv.h>
#include <unistd.h>

// The injector only modifies NODE_OPTIONS in processes it recognizes as Node.js, by the executable exporting
// node::Start(int, char**) (see src/js_runtime.zig). This dummy definition, exported via
// -Wl,--export-dynamic-symbol in the Dockerfile, makes the injector treat this program as Node.js. It is never called.
int _ZN4node5StartEiPPc(int argc, char *argv[]) {
    (void)argc;
    (void)argv;
    return 0;
}

int main(int argc, char *argv[]) {
    printf("euid=%d at_secure=%lu", (int)geteuid(), getauxval(AT_SECURE));
    for (int i = 1; i < argc; i++) {
        const char *value = getenv(argv[i]);
        printf(" %s: %s", argv[i], value == NULL ? "-" : value);
    }
    return 0;
}

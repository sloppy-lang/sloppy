// Cross the same C ABI as a compiler or lab built separately from native.so.
#define _GNU_SOURCE
#include "../../kit/lab.h"
#include <assert.h>
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(sizeof(LabModule) == 40 && sizeof(LabFn) == 104 && sizeof(LabInst) == 72 && sizeof(LabRelease) == 48, "writer ABI");

enum { ARM64 = 183, X86_64 = 62 }; // e_machine
#ifdef __aarch64__
enum { HERE = ARM64 };
#else
enum { HERE = X86_64 };
#endif

static char error[256];
static LabInst code[2];
static LabFn f = {.sig = {"f", LAB_I64, 0, {0}}, .code = code, .count = 2};
static LabModule m = {12, sizeof(LabInst), &f, 1, NULL, 0};

// The header's e_machine.
static int machine(const char *path) {
    FILE *file = fopen(path, "rb");
    assert(file && !fseek(file, 18, SEEK_SET));
    int low = getc(file), high = getc(file);
    assert(high != EOF && !fclose(file));
    return low | high << 8;
}

static void refused(const LabModule *module, const char *path) {
    error[0] = 0;
    assert(lab_emit(module, path, error, sizeof error) && *error);
    error[0] = 0;
    assert(lab_emit_release(module, path, error, sizeof error) && *error);
}

static void arguments(int releases) {
    LabSig callee = {"other", LAB_I64, 0, {0}};
    code[0] = (LabInst){.op = OP_CALL, .kind = LAB_I64, .callee = &callee};
    code[1] = (LabInst){.op = OP_RETURN};
    const char *out = "one.o";
    refused(NULL, out);
    refused(&m, NULL);
    refused(&m, "");
    refused(&m, ".");
    m.version--;
    refused(&m, out);
    m.version++;
    m.inst_size--;
    refused(&m, out);
    m.inst_size++;
    m.count = SIZE_MAX;
    refused(&m, out);
    m.count = 1;
    m.functions = NULL;
    refused(&m, out);
    m.functions = &f;
    f.count = SIZE_MAX;
    refused(&m, out);
    f.count = 0;
    refused(&m, out);
    f.count = 2;
    f.code = NULL;
    refused(&m, out);
    f.code = code;
    f.sig.name = NULL;
    refused(&m, out);
    f.sig.name = "";
    refused(&m, out);
    f.sig.name = "f";
    f.sig.count = LAB_MAX_PARAMS + 1;
    refused(&m, out);
    f.sig.count = 0;
    // This exact wrapper could bypass frame construction and jump straight to the callee.
    callee.name = NULL;
    refused(&m, out);
    callee.name = "";
    refused(&m, out);
    callee.name = "other";
    callee.count = LAB_MAX_PARAMS + 1;
    refused(&m, out);
    callee.count = 1;
    callee.params[0] = LAB_I64;
    refused(&m, out);
    callee.params[0] = LAB_ADDR;
    refused(&m, out);
    code[0].callee = NULL;
    refused(&m, out);
    code[0].op = OP_TEXT;
    refused(&m, out);
    code[0].op = OP_LITERAL;
    refused(&m, out);
    code[0].op = OP_SYMBOL;
    refused(&m, out);
    // An indirect call has a signature without a name.
    callee = (LabSig){.result = LAB_I64};
    code[0] = (LabInst){.op = OP_ARG, .kind = LAB_I64};
    code[1] = (LabInst){.op = OP_CALL_PTR, .kind = LAB_I64, .callee = &callee};
    LabInst indirect[] = {code[0], code[1], {.op = OP_RETURN, .a = 1}};
    f = (LabFn){.sig = {"f", LAB_I64, 1, {LAB_I64}}, .code = indirect, .count = 3};
    assert(!lab_emit(&m, out, error, sizeof error));
    assert((lab_emit_release(&m, out, error, sizeof error) == 0) == releases);
    code[0] = (LabInst){.op = OP_CONST, .kind = LAB_I64, .value = 42};
    code[1] = (LabInst){.op = OP_RETURN};
    f = (LabFn){.sig = {"f", LAB_I64, 0, {0}}, .code = code, .count = 2};
}

// One process writes for both in turns, when a program is for ARM64 and the
// compiler runs some of it here to build it.
static void targets(void) {
    const char *arm[] = {"aarch64-linux-gnu", "aarch64-linux-gnu", "aarch64-linux-musl"};
    const char *x64[] = {"x86_64-linux-gnu", "x86_64-linux-gnu", "x86_64-linux-musl"};
    (HERE == ARM64 ? arm : x64)[0] = ""; // this machine
    for (int i = 0; i < 6; ++i) {
        assert(!lab_target(arm[i % 3], error, sizeof error));
        assert(!lab_emit(&m, "one.o", error, sizeof error) && machine("one.o") == ARM64);
        assert(lab_emit_release(&m, "one.o", error, sizeof error) && strstr(error, "ARM64") && strstr(error, "LLVM"));
        arguments(0);
        assert(!lab_target(x64[i % 3], NULL, 0));
        assert(!lab_emit(&m, "one.o", error, sizeof error) && machine("one.o") == X86_64);
        assert(!lab_emit_release(&m, "one.o", error, sizeof error) && machine("one.o") == X86_64);
    }
    assert(lab_target("riscv64-linux-musl", error, sizeof error) && strstr(error, "riscv64"));
    assert(lab_target("x86_64", NULL, 0));
    assert(!lab_emit(&m, "one.o", error, sizeof error) && machine("one.o") == X86_64);
}

static void options(void) {
    assert(!strcmp(lab_release_passes(), "inline,lower"));
    char tiny[] = "xx";
    assert(lab_target("other", tiny, 1) && !tiny[0] && tiny[1] == 'x');
    const char *paths[] = {"one.o", "one.o", NULL};
    assert(lab_emit_release_parts(&m, NULL, 1, NULL, error, sizeof error));
    assert(lab_emit_release_parts(&m, paths, 0, NULL, error, sizeof error));
    assert(lab_emit_release_parts(&m, paths, SIZE_MAX, NULL, error, sizeof error));
    assert(lab_emit_release_parts(&m, paths, 2, NULL, error, sizeof error));
    assert(lab_emit_release_parts(&m, paths + 1, 2, NULL, error, sizeof error));
    LabRelease release = {.other_count = 1};
    assert(lab_emit_release_parts_with(&m, paths, 1, NULL, &release, error, sizeof error));
    release.others = paths + 2;
    assert(lab_emit_release_parts_with(&m, paths, 1, NULL, &release, error, sizeof error));
    release.other_count = SIZE_MAX;
    assert(lab_emit_release_parts_with(&m, paths, 1, NULL, &release, error, sizeof error));
    f.file = "f.slop";
    assert(lab_emit_release(&m, paths[0], error, sizeof error) && strstr(error, "debug"));
    f.file = NULL;
    const char *bad[][2] = {{"LAB_X64_THREADS", ""}, {"LAB_X64_THREADS", "0"}, {"LAB_X64_THREADS", "-1"},
                            {"LAB_X64_THREADS", "4294967296"}, {"LAB_X64_LAYOUT", "other"}, {"LAB_X64_REGS", "1"}};
    for (size_t i = 0; i < sizeof bad / sizeof *bad; ++i) {
        assert(!setenv(bad[i][0], bad[i][1], 1));
        assert(lab_emit_release(&m, paths[0], error, sizeof error) && strstr(error, bad[i][0]));
        assert(!lab_emit(&m, paths[0], error, sizeof error));
        assert(!unsetenv(bad[i][0]));
    }
}

// The caller and any workers that start have to finish the same queue.
static int allow = -1, denied;
int pthread_create(pthread_t *thread, const pthread_attr_t *attr, void *(*start)(void *), void *arg) {
    if (!allow) {
        ++denied;
        return EAGAIN;
    }
    if (allow > 0) --allow;
    __typeof__(&pthread_create) create = dlsym(RTLD_NEXT, "pthread_create");
    assert(create);
    return create(thread, attr, start, arg);
}

static void workers(void) {
    const char *first[] = {"a.o", "b.o", "c.o", "d.o"}, *again[] = {"a2.o", "b2.o", "c2.o", "d2.o"};
    assert(!setenv("LAB_X64_THREADS", "4", 1));
    assert(!lab_emit_release_parts(&m, first, 4, NULL, error, sizeof error));
    for (int n = 0; n <= 1; ++n) {
        allow = n;
        denied = 0;
        assert(!lab_emit_release_parts(&m, again, 4, NULL, error, sizeof error));
        assert(denied && !allow);
        for (int i = 0; i < 4; ++i) {
            FILE *a = fopen(first[i], "rb"), *b = fopen(again[i], "rb");
            assert(a && b);
            int byte;
            do {
                byte = getc(a);
                assert(byte == getc(b));
            } while (byte != EOF);
            assert(!ferror(a) && !ferror(b));
            fclose(a);
            fclose(b);
            assert(!remove(again[i]));
        }
    }
}

int main(void) {
    arguments(HERE == X86_64);
    targets(); // and what comes after writes for x86-64 on any machine
    options();
    workers();
}

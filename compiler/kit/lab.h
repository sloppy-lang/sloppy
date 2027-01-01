#ifndef SLOPPY_LAB_H
#define SLOPPY_LAB_H

#include <stdint.h>
#include <stddef.h>

// In-memory view after verification, Linux x86-64 and ARM64. All pointers are borrowed
// until the writer returns; text is NUL-terminated. IDs are instruction indices.
enum { LAB_MAX_PARAMS = 32 };
enum LabKind { LAB_VOID, LAB_BOOL, LAB_I64, LAB_STR, LAB_OBJ, LAB_OPTIONAL, LAB_SLOT, LAB_ADDR,
    LAB_F64, LAB_STACK, LAB_PAIR_F64, LAB_F64_I64, LAB_F64_F64, LAB_SRET };
enum LabOpcode {
    OP_ARG, OP_CONST, OP_LITERAL, OP_SLOT, OP_LOAD, OP_STORE, OP_LOOP, OP_JUMP,
    OP_LT, OP_LE, OP_GT, OP_GE, OP_EQ, OP_NE, OP_ADD, OP_SUB, OP_MUL,
    OP_WHEN, OP_UNLESS, OP_CALL, OP_GUARD, OP_BYTE_AT, OP_PANIC, OP_DEFER_PUSH,
    OP_RETURN, OP_SOME, OP_NONE, OP_UNWIND, OP_PAYLOAD,
    // Memory, for the functions generated from a type's layout.
    OP_READ, OP_WRITE, OP_OFFSET, OP_SYMBOL, OP_TEXT, OP_CALL_PTR, OP_AND,
    // C's structs by value.
    OP_ROOM, OP_PAIR,
    // The rest of what C does, for the bodies that were C.
    OP_OR, OP_XOR, OP_SHL, OP_SHR, OP_SAR, OP_WMUL, OP_DIV, OP_UDIV, OP_REM, OP_UREM, OP_ULT, OP_ULE,
    OP_AT, OP_EXTEND, OP_FLOAT, OP_CONVERT, OP_TRAP, OP_SWAP, OP_CAS
};

// Structs go as C passes them: up to 16 bytes as one or two words, and above
// that as a run of LAB_STACK words, or through an address given first when
// they're returned. Every word is an i64 value. Only a signature says how it
// travels:
//   LAB_F64:      in a float register, as a parameter or the result.
//   LAB_STACK:    in memory, even with registers left. Parameters only.
//   LAB_OPTIONAL: a result of two words, the second read by PAYLOAD.
//   LAB_PAIR_F64: the same, with the second in a float register.
//   LAB_F64_I64:  the same, with the first in one.
//   LAB_F64_F64:  the same, with both.
//   LAB_SRET:     a parameter: the address a result of more than 16 bytes is written to, as C passes it, in x8 on AArch64.
//                 Only a module for an AArch64 target has it, which only a writer with lab_target is given, so this isn't a
//                 new ABI: there LAB_OBJ in its place is what's given first, as x86-64's C has it.

// Function, runtime and field calls all use the same ABI. GUARD, BYTE_AT
// and PANIC are calls with extra semantics. GUARD branches on true, BYTE_AT
// on negative. PANIC takes two leading string addresses, BYTE_AT one.
// A CALL returning LAB_OPTIONAL defines the i64 tag. The next instruction
// is PAYLOAD (a = CALL index), defining the i64 value before any GUARD.
typedef struct {
    const char *name;
    uint8_t result, count, params[LAB_MAX_PARAMS];
} LabSig;

// READ:     the few[0] bytes (1, 2, 4 or 8) at a + value, zero-extended, or sign-extended if few[1] is 1.
// WRITE:    the low few[0] bytes of b, to a + value.
// OFFSET:   a + b * value, without an overflow check.
// SYMBOL:   the address of the symbol text[0], a function or a table. With value 1 it's weak and can be null, and with 2 it's this thread's.
// TEXT:     the address of a C string with the bytes of text[0].
// CALL_PTR: calls the address in a. Its callee has a signature and no name. With a value of 1 + n it, or a CALL, calls a variadic
//           function, whose `...` comes after the first n of the signature's parameters (from 11).
// AND:      a & b.
// ROOM:     the address of value bytes of the function's frame, aligned to 8.
// PAIR:     returns the words a and b.
// OR to ULE: 64 bits, which wrap. SHR, UDIV, UREM, ULT and ULE are unsigned. Shifts are by 0 to 63.
//           From 12, a few[0] of 1, 2 or 4 makes some of them operations on a number of that many bytes, N, to be made in that
//           many; 0 is the word's. Of OFFSET (an I64 one, by 1 or -1), WMUL, AND, OR, XOR and SHL only the low N bytes are what
//           it makes, and only they are read: by an EXTEND or a WRITE of at most N bytes, or by another of these of at most N,
//           but not as SHL's b. A writer may leave anything in the bytes above. SHL is by 0 to 8N - 1.
//           SHR, SAR, DIV and REM take numbers that are N bytes extended, zero-extended for SHR, sign-extended for SAR, and
//           for DIV and REM, signed or unsigned as few[1] is 1 or 0, by neither 0 nor -1. They give one extended the same.
//           SHR and SAR are by 0 to 8N - 1.
//           And from 12, ADD, SUB and MUL with few[0] = 4 are checked in 4 bytes, signed if few[1] is 1 and unsigned if it's
//           0, of numbers extended from 4 bytes the same way: they go to target if what they make doesn't fit, as for a word,
//           and give one extended as they take it.
// AT:       a + value.
// EXTEND:   the low few[0] bytes of a, sign-extended if value is 1.
// FLOAT:    a and b as few[0]-byte floats: value is 0 +, 1 -, 2 *, 3 /, 4 <, 5 <=, 6 ==, 7 !=.
//           A float is a word with its bits, and a 4-byte one has nothing above them.
// CONVERT:  value 0: a, a signed integer, as a few[1]-byte float. 1: the few[0]-byte float a as a signed
//           integer of few[1] bytes, 4 or 8, zero-extended. 2: the few[0]-byte float a as a few[1]-byte one.
// TRAP:     stops the program.
// SWAP:     atomically, the few[0] bytes at a, zero-extended, which become b, or with value 1 have b added to them.
// CAS:      atomically, the few[0] bytes at a, zero-extended, which become b if they were the value few[1].
//           A READ is atomic too if few[2] is 1. All are sequentially consistent.
typedef struct {
    uint8_t op, kind; // GUARD is void even though lab_unwound returns bool
    uint16_t a, b, target;
    int64_t value;
    const LabSig *callee; // null except for CALL, CALL_PTR, GUARD, BYTE_AT, PANIC
    const char *text[2];  // LITERAL: external pointer symbol; BYTE_AT: location; PANIC: location and diagnostic
    const uint16_t *args; // value IDs except for LAB_ADDR; callee->count of them
    uint16_t few[12];     // where args points when they fit
} LabInst;

// From version 9, where each function is from in the source, for line tables and debuggers. The compiler
// gives them for a function someone wrote, in a build with line tables, and leaves them null otherwise, as
// for what it generated, which a debugger is to step over. A line of 0 is the line of the instruction before.
// Nothing else depends on them: a writer that keeps objects between builds keys them on these only when it
// writes them.
// A parameter or local that has a name in the source: the instruction whose value it is, from there on, or
// the SLOT that holds it. A parameter is an ARG, or a SLOT an ARG is stored in first.
enum LabShown { LAB_SHOWN_NONE, LAB_SHOWN_INT, LAB_SHOWN_BOOL, LAB_SHOWN_FLOAT, LAB_SHOWN_STRING, LAB_SHOWN_OBJECT,
    LAB_SHOWN_UNSIGNED, LAB_SHOWN_FLOAT32 };
// From version 10 a name can have a type from the module's table, and be more than one word: `value` holds
// its first 8 bytes and each of `more` the next 8. A name made of words that are parameters is still a local
// when `local` is 1, as a closure's environment is. After each instruction in `gone` its words no longer hold
// it, as that moved it out, and a debugger is to find them 0, as it does before the value is made.
typedef struct {
    const char *name;
    uint16_t value;
    uint8_t shown, local;  // shown: how a debugger is to show its word, a LabShown, when it has no type
    uint32_t line;         // where it's declared
    uint32_t type;         // 10: 0, or 1 + which of LabModule.types it is
    uint16_t more_count, gone_count; // 10
    const uint16_t *more;  // 10
    const uint16_t *gone;  // 10
    uint16_t scope_head, scope_last; // 10: the instructions it's seen in, a loop's, when scope_last isn't 0; else the whole function
    uint32_t unused;
} LabName;

typedef struct {
    LabSig sig;
    const LabInst *code;
    size_t count;
    const char *file;      // the source file, as the compiler names it
    const char *name;      // what the source calls it: `total`, `Order.total`, `closure in main`
    const uint32_t *lines; // count of them, the source line of each instruction; from 10, none with a file and a name is a function a
                           // debugger names but that has no lines, a library's or the entry
    const LabName *names;  // name_count of them, in order of their values
    size_t name_count;
} LabFn;

// Version 10: what the values of a debug build's names are, as C would declare them, for a debugger. A type
// is one of the module's, by 1 + its index, or 0 for nothing (void). The compiler lays them out as lowering
// lays out its values, and names them as the source does: `Order`, `List<Line>`, `int?`.
enum LabTypeKind { LAB_TYPE_BASE, LAB_TYPE_POINTER, LAB_TYPE_STRUCT, LAB_TYPE_UNION, LAB_TYPE_TYPEDEF };
typedef struct {
    const char *name;
    uint32_t type, offset; // offset in bytes; a union's members are all at 0
} LabMember;
typedef struct {
    const char *name;      // null for one with none
    uint8_t kind, shown;   // a LabTypeKind; a BASE is shown as a LabShown
    uint16_t unused;
    uint32_t size;         // in bytes
    uint32_t of;           // POINTER and TYPEDEF: what it's of
    uint32_t member_count; // STRUCT and UNION
    const LabMember *members;
} LabType;

typedef struct {
    uint32_t version, inst_size; // 12 (narrow arithmetic; 11: a variadic call says where its `...` starts; 10 has types; 9 has lines; 8 has all of C's operations),
                                 // sizeof(LabInst). A LabFn before 9 had no file or lines.
    const LabFn *functions;
    size_t count;
    const LabType *types;  // 10: type_count of them, or none
    size_t type_count;
} LabModule;

#ifdef __cplusplus
extern "C" {
#endif
int lab_emit(const LabModule *module, const char *path, char *error, size_t capacity); // zero on success
// Optional. A writer exporting this entry promises optimized object code.
int lab_emit_release(const LabModule *module, const char *path, char *error, size_t capacity);
// Optional. A writer with this entry runs the named compiler passes itself
// on all its release paths. Give it the original module, even in the lab.
const char *lab_release_passes(void);
// Optional, and optimized too. Writes the module as `count` objects, one at each of `paths`.
// Which object a function goes in depends only on its name and `count`. `cache` is null, or a
// directory where the writer may keep objects between builds, keyed by everything they depend on.
int lab_emit_release_parts(const LabModule *module, const char *const *paths, size_t count,
    const char *cache, char *error, size_t capacity);
// Optional. The same, with what else goes in the link. `runtime` is null or the prepared
// runtime's bitcode, from lab_prepare_runtime: a part may inline its functions, whose code
// stays in the runtime's object. `others` are the other objects and archives the program is
// linked with, by path: whatever they refer to stays visible outside the part that defines it.
typedef struct {
    const char *runtime;
    const char *const *others;
    size_t other_count;
    // Whether our own optimizer has gone over the module (compiler/opt). After it any function can have operations on numbers narrower than a word, and
    // `narrow` names those that the compiler made for them, which a writer does well to inline first. In another module it's for the writer to see.
    int optimized;
    const char *const *narrow;
    size_t narrow_count;
} LabRelease;
int lab_emit_release_parts_with(const LabModule *module, const char *const *paths, size_t count,
    const char *cache, const LabRelease *release, char *error, size_t capacity);
// Optional. What the writer writes for until it's told again: a target's triple as `--target` names it
// (x86_64-linux-gnu, x86_64-linux-musl, aarch64-linux-musl, aarch64-linux-gnu), or "" for the host. The
// compiler says it each time it loads the writer. A writer without it writes x86-64 Linux alone.
int lab_target(const char *triple, char *error, size_t capacity);
// Optional, for preparation. Reads the runtime as bitcode from clang, makes the names that are
// local to it hidden ones, so a part can refer to them, and writes that as bitcode and as the
// object it is linked as.
int lab_prepare_runtime(const char *bitcode, const char *promoted, const char *object,
    char *error, size_t capacity);
#ifdef __cplusplus
}
#endif

#endif

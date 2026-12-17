#+build !wasi
package sloppy

import "core:hash"
import "core:strings"

// Even an unqualified clang can load a driver configuration with extra
// includes or flags. Such a build must see the program's C as usual. Ask
// each time: configuration changes don't change the runtime cache key.
lab_plain_driver :: proc() -> bool {
	run := run_child({"clang", "--version"}, capture = true, timeout_seconds = 10)
	exit_if_told_to_stop()
	info := string(run.stdout)
	return run.cant_start == "" && run.code == 0 && len(run.stderr) == 0 &&
	       strings.contains(info, "clang version ") && strings.contains(info, "Target: x86_64-") &&
	       !strings.contains(info, "Configuration file:")
}

// The plugin has already emitted a verified Linux x86-64 module. For a
// closed set of imports, assemble only the names and data peculiar to this
// program. Keep the inline runtime operations and main in one runtime object.
LAB_SMALL_END :: "  fflush(stdout);\n" + LEAK_CHECK + "  return 0;\n}\n"
LAB_SMALL_RUNTIME :: `#include <stdio.h>
#include <stdlib.h>
#include "sloppy.h"
` + LAB_RUNTIME + `
extern int64_t lab_entry_f_main(void);
int main(int argc, char **argv) {
  lab_entry_f_main();
` + LAB_SMALL_END + `
int64_t lab_print(SlString *s) { sl_print(s); return 0; }
SlString *lab_debug_int(int64_t n) {
    SlBuilder b;
    sl_b_init(&b);
    sl_b_int(&b, n);
    return sl_b_finish(&b);
}
int64_t lab_fail(SlString *s, const char *at) {
    sl_where = at;
    sl_panic_string(sl_where, s);
    return 0;
}
/* The assembler emits SL_LITERAL and loads the fields of a borrowed record. */
` + LAB_LITERAL_ABI + `typedef struct { SlObj h; SlString *s[6]; } LabStrings;
_Static_assert(offsetof(LabStrings, s) == 16 && sizeof(SlString *) == 8, "record layout");
static void lab_drop_strings(SlObj *o) {
    for (int i = 0; i < 6; ++i) sl_release(((LabStrings *)o)->s[i]);
}
void *lab_strings(SlString *a, SlString *b, SlString *c, SlString *d, SlString *e, SlString *f) {
    LabStrings *r = sl_alloc(sizeof(*r), lab_drop_strings);
    r->s[0] = a; r->s[1] = b; r->s[2] = c; r->s[3] = d; r->s[4] = e; r->s[5] = f;
    return r;
}
`

lab_runtime_object :: proc(cc: C_Compiler, name, body: string) -> string {
	stem := aprintf("%s/lab-%s-%d", cc.cache, name, hash.fnv64a(transmute([]u8)body))
	source := aprintf("%s.c", stem)
	write_once(source, body)
	return compile_once(cc, source, aprintf("%s.o", stem), {"-fwrapv"})
}

lab_small_runtime :: proc(cc: C_Compiler) -> string {
	return lab_runtime_object(cc, "entry", LAB_SMALL_RUNTIME)
}

// Only a full constructor taking ownership of one string per field.
// Read the assignments, not the order of getters in the module. No other
// operations on the record may escape into C.
lab_small_record :: proc(call: Lab_Call, defs: map[string]string, offsets: ^map[string]int) -> bool {
	n := len(call.params)
	if n == 0 || n > 6 || call.result != "obj" || len(call.records) != n+1 do return false
	owner := call.records[0]
	if call.instance != tprintf("fn_make_%s", owner) do return false
	body := strings.trim_space(defs[call.symbol])
	head := strings.builder_make()
	sbprintf(&head, "void * %s(", call.symbol)
	for p, i in call.params {
		if p != "str" || !call.takes[i] do return false
		sbprintf(&head, "%sSlString * sl_a%d", i == 0 ? "" : ", ", i)
	}
	prefix := sbprintf(&head, ") {{ sl_%s * r = sl_alloc(sizeof(sl_%s), ", owner, owner)
	if !strings.has_prefix(body, prefix) do return false
	parts := strings.split(body[len(prefix):], "; ", context.temp_allocator)
	if len(parts) != n+3 || parts[n+1] != "return r" || parts[n+2] != "}" do return false
	drop := strings.trim_suffix(parts[0], ")")
	if !is_c_name(drop) || parts[0] != tprintf("%s)", drop) do return false
	release := strings.builder_make()
	sbprintf(&release, "static void %s(SlObj *o) {{\n  sl_%s *x = (sl_%s *)o;\n", drop, owner, owner)
	for i in 0 ..< n {
		member := strings.trim_suffix(strings.trim_prefix(parts[i+1], "r->"), tprintf(" = sl_a%d", i))
		if !is_c_name(member) || parts[i+1] != tprintf("r->%s = sl_a%d", member, i) do return false
		offsets[aprintf("lab_field_%s_%s", owner, member)] = 16 + i*8
		sbprintf(&release, "  sl_release(x->%s);\n", member)
	}
	return strings.trim_space(defs[drop]) == sbprintf(&release, "}}")
}

// Keep the C entry and panic adapter's named frames for SLOPPY_BACKTRACE.
// The return address has already used eight bytes of the 16-byte alignment.
lab_small_frame :: proc(out: ^strings.Builder, name, target: string) {
	sbprintf(out, `.type %s,@function
.cfi_startproc
push %%rax
.cfi_adjust_cfa_offset 8
call %s
pop %%rcx
.cfi_adjust_cfa_offset -8
ret
.cfi_endproc
.size %s,.-%s
`, name, target, name, name)
}

// The two renderers share the entire acceptance check. Every item defines
// one global symbol. A nonempty location belongs to a panic frame.
Lab_Small_Item :: struct {
	kind: enum {Frame, Jump, Constructor, Field},
	name, target, location: string,
	arity, offset: int,
}

lab_small_items :: proc(m: Lab_Module, source: string, shim: Lab_Small_Import) -> []Lab_Small_Item {
	entry := c_layout.entry
	if m.tasks || len(program_embeds) != 0 || !is_c_name(entry) do return nil
	// Reject argv, result handling, globals, unhandled checks, library cleanup,
	// cycle tables and any other extra work at startup or shutdown.
	if source[c_layout.tail:] != tprintf("%sint main(int argc, char **argv) {{\n  SlUnit result = %s();\n  \n%s", shim.checks, entry, LAB_SMALL_END) do return nil
	// Verify the generated definitions too. A name or IR signature alone
	// doesn't identify a builtin, a particular formatter or a drop routine.
	defs := c_definitions(source[c_layout.funcs:c_layout.tail])
	target := aprintf("lab_%s", entry)
	direct: map[string]bool
	for &fn in m.functions {
		if fn.name == target && (len(fn.params) != 0 || fn.result != "i64") do return nil
		direct[fn.name] = true
	}
	if !direct[target] do return nil
	items: [dynamic]Lab_Small_Item
	append(&items, Lab_Small_Item{kind = .Frame, name = "lab_entry_f_main", target = target})
	written: map[string]bool
	offsets: map[string]int
	used_import := false
	for &fn in m.functions {
		for &call, i in fn.calls {
			if direct[call.symbol] do continue
			if lab_ref_intrinsic(&call) != "" do continue
			if call.deferred || !is_c_name(call.symbol) || call.symbol != tprintf("lab_call_%s", call.instance) do return nil
			if written[call.symbol] do continue
			written[call.symbol] = true
			body := strings.trim_space(defs[call.symbol])
			name := call.instance
			item := Lab_Small_Item{kind = .Jump, name = call.symbol}
			switch {
			case shim.name != "" && strings.has_prefix(name, "fn_extern_"):
				if body != lab_import_wrapper(call.symbol, shim.name) do return nil
				used_import = true
				item.target = aprintf("lab_import_%s", shim.name)
			case strings.has_suffix(name, "_f_print"):
				if body != tprintf("int64_t %s(SlString * sl_a0) {{ return %s(sl_a0); }}", call.symbol, name) ||
				   strings.trim_space(defs[name]) != tprintf("static SlUnit %s(SlString * sl_a0) {{\n  sl_print(sl_a0);\n  return 0;\n}}", name) {return nil}
				item.target = "lab_print"
			case strings.has_suffix(name, "_f_debug"):
				if body != tprintf("SlString * %s(int64_t sl_a0) {{ return %s(sl_a0); }}", call.symbol, name) do return nil
				debug := strings.trim_space(defs[name])
				lines := strings.split(debug, "\n", context.temp_allocator)
				if len(lines) != 6 do return nil
				show := strings.trim_suffix(strings.trim_prefix(lines[3], "  "), "(&b, sl_a0);")
				if debug != tprintf("static SlString * %s(int64_t sl_a0) {{\n  SlBuilder b;\n  sl_b_init(&b);\n  %s(&b, sl_a0);\n  return sl_b_finish(&b);\n}}", name, show) ||
				   strings.trim_space(defs[show]) != tprintf("static void %s(SlBuilder *b, int64_t a) {{\n  sl_b_int(b, a);\n}}", show) {return nil}
				item.target = "lab_debug_int"
			case strings.has_prefix(name, "fn_make_T"):
				if !lab_small_record(call, defs, &offsets) do return nil
				item.kind, item.target, item.arity = .Constructor, "lab_strings", len(call.params)
			case strings.has_prefix(name, "fn_panic_string_"):
				line := 0
				for op in fn.code do if op.op == "call" && op.a == i do line = op.line
				if line == 0 || body != tprintf("int64_t %s(SlString * sl_a0) {{ sl_where = %s; sl_panic_string(sl_where, sl_a0); return 0; }}", call.symbol, lab_location(fn.file, line)) do return nil
				item.kind, item.target, item.location = .Frame, "lab_fail", aprintf("%s:%d", fn.file, line)
			case: return nil
			}
			append(&items, item)
		}
	}
	// An unused declaration must not introduce a new link dependency.
	if shim.name != "" && !used_import do return nil
	for &fn in m.functions {
		for field in fn.fields {
			name := tprintf("lab_field_%s_%s", field.owner, field.member)
			if field.result != "str" || field.mutable || offsets[name] == 0 do return nil
			if written[name] do continue
			if strings.trim_space(defs[name]) != tprintf("SlString * %s(void *p) {{ return ((sl_%s *)p)->%s; }}", name, field.owner, field.member) do return nil
			name = strings.clone(name)
			written[name] = true
			append(&items, Lab_Small_Item{kind = .Field, name = name, offset = offsets[name]})
		}
	}
	for d in m.data do if !is_c_name(d.symbol) do return nil
	return items[:]
}

lab_small_assembly :: proc(m: Lab_Module, source: string, shim := Lab_Small_Import{}) -> string {
	items := lab_small_items(m, source, shim)
	if items == nil do return ""
	out := strings.builder_make()
	strings.write_string(&out, ".text\n")
	for item in items {
		sbprintf(&out, ".globl %s\n%s:", item.name, item.name)
		switch item.kind {
		case .Frame:
			strings.write_string(&out, "\n")
			if item.location != "" do strings.write_string(&out, "lea 1f(%rip), %rsi\n")
			lab_small_frame(&out, item.name, item.target)
			if item.location != "" {
				strings.write_string(&out, ".section .rodata\n1:\n")
				lab_small_bytes(&out, item.location)
				strings.write_string(&out, ".text\n")
			}
		case .Jump, .Constructor:
			strings.write_string(&out, "\n")
			if item.kind == .Constructor {
				regs := []string{"edi", "esi", "edx", "ecx", "r8d", "r9d"}
				for reg in regs[item.arity:] do sbprintf(&out, "xor %%%s, %%%s\n", reg, reg)
			}
			sbprintf(&out, "jmp %s\n", item.target)
		case .Field:
			sbprintf(&out, " mov %d(%%rdi), %%rax\nret\n", item.offset)
		}
	}
	for d in m.data {
		sbprintf(&out, ".section .data.rel.ro,\"aw\"\n.balign 8\n.globl %s\n%s: .quad 1f\n1: .long 1\n.short 2,0\n.quad 0,%d,2f\n.section .rodata\n2:\n", d.symbol, d.symbol, len(d.bytes))
		lab_small_bytes(&out, string(d.bytes))
	}
	strings.write_string(&out, ".section .note.GNU-stack,\"\",@progbits\n")
	return strings.to_string(out)
}

// Neither source paths nor literal bytes become assembler syntax.
lab_small_bytes :: proc(out: ^strings.Builder, text: string) {
	strings.write_string(out, ".byte ")
	for b in transmute([]u8)text do sbprintf(out, "%d,", b)
	strings.write_string(out, "0\n")
}

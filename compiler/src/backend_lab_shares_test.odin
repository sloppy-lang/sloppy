#+build !wasi
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

@(test)
lab_share_flat_offsets :: proc(t: ^testing.T) {
	gen: Gen
	b := strings.builder_make(context.temp_allocator)
	ref := C_Type{heap = true, rc = true}
	flag := C_Type{name = "bool"}
	wide := C_Type{name = "double"}
	inline := C_Type{rc = true}
	fields := []Share_Field{{ct = &ref}, {ct = &flag}, {ct = &flag}, {ct = &wide}, {ct = &ref}}
	d := Share_Def{fields = fields, plain_header = 16}
	testing.expect(t, lab_pointer_share(&gen, d, &b) != "")
	d.plain_header = 24
	testing.expect(t, lab_pointer_share(&gen, d, &b) != "")
	testing.expect_value(t, len(gen.lab_walks), 2)
	testing.expect_value(t, gen.lab_walks[0].mask, u64(1<<2 | 1<<5))
	testing.expect_value(t, gen.lab_walks[1].mask, u64(1<<3 | 1<<6))
	d.forget = true
	testing.expect_value(t, lab_pointer_share(&gen, d, &b), "")
	d.forget = false
	fields[2].ct = &inline
	testing.expect_value(t, lab_pointer_share(&gen, d, &b), "")
}

@(test)
lab_share_flat_scalars_and_tagged_options :: proc(t: ^testing.T) {
	gen: Gen
	b := strings.builder_make(context.temp_allocator)
	ref := C_Type{heap = true, rc = true}
	flag := C_Type{name = "bool"}
	int32 := C_Type{name = "int32_t"}
	option := C_Type{rc = true}
	gen.lab_inline_sizes[&option] = 16
	gen.lab_share_tags[&option] = 1
	fields := []Share_Field{{ct = &ref}, {ct = &flag}, {ct = &int32}, {ct = &option}, {ct = &ref}}
	d := Share_Def{fields = fields, plain_header = 16}
	name := lab_pointer_share(&gen, d, &b)
	testing.expect_value(t, name, "share_84_refs_4_1")
	if testing.expect_value(t, len(gen.lab_walks), 1) {
		w := gen.lab_walks[0]
		testing.expect_value(t, w.mask, u64(1<<2 | 1<<4 | 1<<6))
		if testing.expect_value(t, len(w.tagged), 1) {
			testing.expect_value(t, w.tagged[0], Lab_Tagged_Drop{4, 1})
		}
	}
	unknown := C_Type{name = "SlDecimal", rc = true}
	d.fields = []Share_Field{{ct = &unknown}}
	testing.expect_value(t, lab_pointer_share(&gen, d, &b), "")
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_shares_held_union_by_counted_tags :: proc(t: ^testing.T) {
	old_enabled, old_early, old_layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old_enabled, old_early, old_layout
	old, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", old)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, true
	file := new(Source_File)
	file.path, file.text = "share.slop", `
interface Status { fn isOk(self): bool }
type Box = { value: string }
type Left(Result<string, int>): Status
type Right(Result<int, string>): Status
type Both(Result<string, string>): Status
type Other(Result<Box, string>): Status
type Nested(Result<string?, string>): Status
fn Left.isOk(self) { return self.value.isOk() }
fn Right.isOk(self) { return self.value.isOk() }
fn Both.isOk(self) { return self.value.isOk() }
fn Other.isOk(self) { return self.value.isOk() }
fn Nested.isOk(self) { return self.value.isOk() }
fn main() {
  let xs: List<Status> = [Left(Err(42)), Right(Ok(42)), Both(Ok("a")), Other(Err("b")), Nested(Ok(Some("c")))]
  print(debug(xs.parallelMap(x => x.isOk())))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
	one := generate_c(file, .Program)
	testing.expect_value(t, len(c_layout.lab_shares), 0)
	for tag in 1 ..= 3 do testing.expect(t, !strings.contains(one, tprintf("share_%d_held", tag)))
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	testing.expect_value(t, strings.count(split, "void share_3_held("), lab_forward_native_supported() ? 0 : 1)
	if !lab_forward_native_supported() {
		testing.expect(t, strings.contains(split, "if (tag != 0) return;"))
		testing.expect(t, strings.contains(split, "if (tag != 1) return;"))
		testing.expect(t, strings.contains(split, "if (tag > 1) return;"))
	}
	count :: proc(text, name: string) -> int {
		if !lab_forward_native_supported() do return strings.count(text, tprintf(", %s, NULL}", name))
		n := 0
		for row in c_layout.lab_shares do if row.trace == name && row.refuse == "" do n += 1
		return n
	}
	if lab_forward_native_supported() {
		testing.expect(t, !strings.contains(split, "sl_share_types[] ="))
		testing.expect(t, strings.contains(split, tprintf("extern const SlShareType sl_share_types[%d]", len(c_layout.lab_shares))))
		plans := make(map[string]int, context.temp_allocator)
		for w in lab_walks() do if !w.release && w.mask == 4 && len(w.tagged) == 1 {
			testing.expect_value(t, w.tagged[0].word, 2)
			plans[w.name] = int(w.tagged[0].plan)
		}
		testing.expect_value(t, plans["share_3_held"], 0x10001)
		testing.expect_value(t, plans["share_1_held"], 1)
		testing.expect_value(t, plans["share_2_held"], 0x10000)
		testing.expect_value(t, plans["share_2_1_nested"], 0x10002)
		testing.expect(t, !strings.contains(split, "case 0: {\n    p += 8;\n    if (*p != 0) return;"))
	} else {
		testing.expect(t, strings.contains(split, "case 0: {\n    p += 8;\n    if (*p != 0) return;"))
	}
	testing.expect_value(t, count(split, "share_3_held"), 2)
	// Nested's payload needs a second tag check before the first arm's pointer.
	testing.expect_value(t, count(split, "share_1_held"), 1)
	testing.expect_value(t, count(split, "share_2_held"), 1)
	testing.expect(t, count(split, "share_2_1_nested") > 0)
	testing.expect(t, !strings.contains(one, "share_2_1_nested"))
}

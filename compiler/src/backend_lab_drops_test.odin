#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

// goes with the C path: how much C is left out before lowered helpers take its place, which a strict build has none of.
@(test)
lab_drop_budget_counts_existing_omissions :: proc(t: ^testing.T) {
	gen := Gen{lab_split_size = 100}
	strings.write_string(&gen.funcs, strings.repeat("x", 239))
	append(&gen.lab_forwards.omit, [2]int{80, 90})
	append(&gen.lab_drops,
	       Lab_Pending_Drop{{name = "drop_1", release = true}, "", {40, 60}},
	       Lab_Pending_Drop{{name = "drop_2"}, "fn_0_list_opts_drop", {90, 100}})
	lab_commit_drops(&gen)
	testing.expect(t, len(gen.lab_forwards.omit) == 1 && len(gen.lab_walks) == 0 && len(gen.lab_makers) == 0)
	strings.write_byte(&gen.funcs, 'x')
	lab_commit_drops(&gen)
	testing.expect(t, gen.lab_ref_runtime == .Shared && len(gen.lab_walks) == 1 && len(gen.lab_makers) == 1)
	if testing.expect_value(t, len(gen.lab_forwards.omit), 3) {
		for start, i in ([3]int{40, 80, 90}) do testing.expect_value(t, gen.lab_forwards.omit[i][0], start)
	}
}

@(test)
lab_drop_field_layouts :: proc(t: ^testing.T) {
	gen: Gen
	ref := C_Type{heap = true, rc = true}
	flag := C_Type{name = "bool"}
	char := C_Type{name = "uint32_t"}
	optional, nested, unknown := C_Type{rc = true}, C_Type{rc = true}, C_Type{rc = true}
	gen.lab_inline_sizes[&optional] = 16
	gen.lab_share_tags[&optional] = 2
	gen.lab_inline_sizes[&nested] = 24
	gen.lab_share_arms[&nested] = {2, 7}
	fields := []^C_Type{&flag, &char, &ref, &optional, &nested, &ref}
	for header in ([]int{16, 24}) {
		w, ok := lab_drop_walk(&gen, "drop_123", header, fields)
		testing.expect(t, ok && w.release)
		testing.expect_value(t, w.mask, u64(1<<1 | 1<<2 | 1<<4 | 1<<7) << uint(header/8))
		testing.expect_value(t, len(w.tagged), 2)
		if len(w.tagged) != 2 do return
		testing.expect_value(t, w.tagged[0], Lab_Tagged_Drop{header/8+2, 1<<16})
		testing.expect_value(t, w.tagged[1], Lab_Tagged_Drop{header/8+4, 2 | 7<<16})
	}
	gen.lab_inline_sizes[&unknown] = 16 // a width alone cannot select an active arm
	stack := C_Type{rc = true, heap = true, drop = "drop_env"}
	decimal := C_Type{rc = true, name = "SlDecimal"}
	for f in ([]^C_Type{&unknown, &stack, &decimal}) {
		_, ok := lab_drop_walk(&gen, "drop_123", 16, []^C_Type{&ref, f})
		testing.expect(t, !ok)
	}
	_, ok := lab_drop_walk(&gen, "drop_123", 504, []^C_Type{&ref, &ref})
	testing.expect(t, !ok)
}

@(test)
lab_drop_relocations_in_either_order :: proc(t: ^testing.T) {
	list := Lab_Maker{symbol = "lab_list", kind = .List, drop = "drop_1", entry = "fn_0_list_refs_0"}
	drop := Lab_Maker{symbol = list.drop, kind = .ListDrop, entry = "fn_0_list_refs_drop"}
	held := Lab_Maker{symbol = "lab_held", kind = .Held, drop = "drop_2", entry = "fn_0_held_ok", count = 32}
	walks := []Lab_Walk{
		{name = held.drop, mask = 4, release = true, tagged = []Lab_Tagged_Drop{{2, 1}}},
		{name = "drop_3", mask = 4 | 8, release = true},
		{name = "drop_4", release = true},
		{name = "drop_5", release = true},
	}
	for makers in ([][]Lab_Maker{{list, held, drop}, {drop, held, list}}) {
		obj := lab_maker_object(makers, walks = walks)
		h := cast(^Lab_ELF_Header)raw_data(obj)
		sections := cast([^]Lab_ELF_Section)&obj[h.shoff]
		syms := cast([^]Lab_ELF_Symbol)&obj[sections[5].offset]
		relocs := cast([^]Lab_ELF_Rela)&obj[sections[7].offset]
		seen: map[string]int
		pcs: map[u64le]bool
		for i in 1..<int(sections[5].size)/size_of(Lab_ELF_Symbol) {
			s := syms[i]
			name := string(cstring(&obj[sections[6].offset + u64le(s.name)]))
			seen[name] = i
			if !strings.has_prefix(name, "drop_") do continue
			testing.expect(t, s.section == 1 && s.info == 0x12 && s.other == 2 && s.size > 0)
			testing.expect(t, s.value not_in pcs)
			pcs[s.value] = true
		}
		testing.expect_value(t, len(pcs), 5)
		refs: map[int]u32le
		for i in 0..<int(sections[7].size)/size_of(Lab_ELF_Rela) {
			r := relocs[i]
			refs[int(r.symbol)] = r.kind
			testing.expect_value(t, r.addend, i64le(-4))
		}
		for name in ([]string{"drop_1", "drop_2"}) do testing.expect_value(t, refs[seen[name]], u32le(2))
		for name in ([]string{"fn_0_drop_tagged", "lab_release", "fn_0_list_refs_drop"}) do testing.expect_value(t, refs[seen[name]], u32le(4))
	}
}

package sloppy

import "core:strings"

// A with expression borrows an immutable base, transfers each replacement,
// and retains each copied reference. Only clone the payload, never the header.
// The low four bytes describe the object size and up to three stores. A store
// is a word index, or a byte offset plus 32 for bool or SlUnit. The high half is a
// bitmap of word indices to retain, excluding every replaced field.
Lab_Update :: struct {
	symbol, drop: string,
	count: int,
	plan: u64,
	guarded: bool,
}

lab_native_update :: proc(g: ^Gen, call: ^Lab_Call) -> bool {
	if !strings.has_prefix(call.instance, "fn_with_T") || g.lab_ref_runtime != .Shared ||
	   call.deferred || call.no_release || call.result != "obj" {
		return false
	}
	n := len(call.params)
	if n < 2 || n > 4 || len(call.args) != n || len(call.takes) != n || len(call.records) != n+1 ||
	   call.params[0] != "obj" || call.takes[0] || call.records[1] != call.records[0] {
		return false
	}
	shape, ok := g.lab_shapes[call.instance]
	if !ok || shape.op != .With || shape.index <= 0 do return false
	t := shape.type
	if !lab_heap_record(t) || t.info.is_mutable || c_struct_of(t) != nil || len(t.info.fields) > 63 ||
	   shape.index >> uint(len(t.info.fields)) != 0 || !lab_forward_type(t, "obj", call.records[0]) {
		return false
	}
	ct := lab_box_ctype(t)
	if ct.root || ct.drop_fn == "" || ct.name != tprintf("sl_%s *", call.records[0]) do return false
	at, arg := 16, 1
	plan: u64
	guarded := false
	for field, i in t.info.fields {
		ft := subst(field.type, t.info.params, t.args)
		f := lab_box_ctype(ft)
		if field.is_var || f.drop != "" do return false
		option := f.rc && !f.heap
		if option {
			if !lab_ref_option_slot(g, ft, f) do return false
			guarded = true
		}
		boolean := f.name == "bool"
		unit := f.name == "SlUnit"
		byte := boolean || unit
		if !byte {
			if !option && !lab_slot_word(f) do return false
			at = (at + 7) &~ 7
		}
		if at >= 224 || guarded && at >= 128 do return false
		if shape.index & (1 << uint(i)) != 0 {
			if arg >= n do return false
			kind, key := call.params[arg], call.records[arg+1]
			if call.takes[arg] != lab_reference(kind) do return false
			if option {
				if kind != "obj" || key != lab_layout_id(f.id) do return false
			} else if f.name == "double" {
				if !lab_float_type(ft) || kind != "i64" || key != "" do return false
			} else if unit {
				if kind != "i64" || key != "" || !lab_unit_param(ft) do return false
			} else if kind == "obj" && lab_enum(ft) {
				// Immortal enum pointers have no reference count.
				if key != lab_record_key(ft) do return false
			} else if !lab_forward_type(ft, kind, key) do return false
			plan |= u64(option ? 16+at/8 : byte ? at+32 : at/8) << uint(8*arg)
			arg += 1
		} else if f.rc {
			plan |= u64(1) << uint(32 + at/8)
			if option do plan |= u64(1) << uint(48 + at/8)
		}
		at += option ? 16 : byte ? 1 : 8
	}
	if arg != n || guarded && at > 128 do return false
	plan |= u64((at + 7) &~ 7)
	append(&g.lab_updates, Lab_Update{call.symbol, ct.drop_fn, n-1, plan, guarded})
	return true
}

LAB_REF_UPDATES :: `
static inline unsigned char *copy_record(const unsigned char *base, uint64_t plan, void (*drop)(SlObj *), bool guarded) {
  size_t n = (uint8_t)plan - sizeof(SlObj);
  unsigned char *p = sl_alloc_more(sizeof(SlObj), n, drop);
  // A replacement-only record can have just one payload word.
  if (n == 8) {
    memcpy(p + 16, base + 16, 8);
  } else if (n <= 32) {
    memcpy(p + 16, base + 16, 16);
    memcpy(p + n, base + n, 16);
  } else {
    memcpy(p + sizeof(SlObj), base + sizeof(SlObj), n);
  }
  // Guarded records have at most 16 words. The second bitmap marks
  // which retained words are tags, not pointers. Keep declaration order.
  uint32_t refs = plan >> 32;
  if (guarded) refs &= 65535;
  for (; refs; refs &= refs - 1) {
    unsigned at = __builtin_ctz(refs);
    if (guarded && ((plan >> 48) & (1u << at))) {
      if (p[8 * at]) continue;
      at++;
    }
    void *child;
    memcpy(&child, p + 8 * at, 8);
    sl_retain(child);
  }
  return p;
}
static inline void replace_field(unsigned char *p, uint8_t slot, uint64_t value) {
  if (slot >= 32) p[slot-32] = (uint8_t)value;
  else memcpy(p + 8 * slot, &value, 8);
}
void *fn_0_with1(void *base, uint64_t x, uint64_t plan, void (*drop)(SlObj *)) {
  unsigned char *p = copy_record(base, plan, drop, false);
  replace_field(p, plan >> 8, x);
  return p;
}
void *fn_0_with2(void *base, uint64_t x, uint64_t y, uint64_t plan, void (*drop)(SlObj *)) {
  unsigned char *p = fn_0_with1(base, x, plan, drop);
  replace_field(p, plan >> 16, y);
  return p;
}
void *fn_0_with3(void *base, uint64_t x, uint64_t y, uint64_t z, uint64_t plan, void (*drop)(SlObj *)) {
  unsigned char *p = fn_0_with2(base, x, y, plan, drop);
  replace_field(p, plan >> 24, z);
  return p;
}
static inline void replace_guarded(unsigned char *p, uint8_t slot, uint64_t value) {
  if (slot >= 16 && slot < 32) {
    p += (slot - 16) * 8;
    *p = value == 0;
    memcpy(p + 8, &value, 8);
  } else replace_field(p, slot, value);
}
void *fn_0_guarded1(void *base, uint64_t x, uint64_t plan, void (*drop)(SlObj *)) {
  unsigned char *p = copy_record(base, plan, drop, true);
  replace_guarded(p, plan >> 8, x);
  return p;
}
void *fn_0_guarded2(void *base, uint64_t x, uint64_t y, uint64_t plan, void (*drop)(SlObj *)) {
  unsigned char *p = fn_0_guarded1(base, x, plan, drop);
  replace_guarded(p, plan >> 16, y);
  return p;
}
void *fn_0_guarded3(void *base, uint64_t x, uint64_t y, uint64_t z, uint64_t plan, void (*drop)(SlObj *)) {
  unsigned char *p = fn_0_guarded2(base, x, y, plan, drop);
  replace_guarded(p, plan >> 24, z);
  return p;
}
`

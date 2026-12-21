package sloppy

// Maps and sets, and the equality, hashing and ordering of what they hold. Apart from codegen.odin so they outlive the C generator.

import "core:strings"

// Maps and sets: entries in insertion order, plus an open-addressed index into them. Removing leaves a hole, marked in the entry's hash, so it costs the same at any size,
// and everything that walks `entries` steps over holes. `used` is how far entries go. Once a quarter of the room is holes, adding closes them up instead of growing.
define_table :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d *", ct.id)
	ct.rc, ct.heap = true, true
	ct.zero = "NULL"
	id := ct.id
	k := ctype(t.args[0])
	v := ctype(len(t.args) > 1 ? t.args[1] : t_void)
	need_eq(k)
	need_hash(k)
	need_hash(k, keyed = true)
	if g.no_text {
		ct.drop_fn = "drop"
		return
	}
	// A set counts its changes, so a `for` over a `MutSet` can tell it changed. A `Set` is the same in memory, as `freeze` hands one over as the other.
	counted := t.info.name == "Set" || t.info.name == "MutSet"
	bump := counted ? "\n  m->changes++;" : ""
	sbprintf(&g.types, "typedef struct {{ %s k; %s v; uint64_t hash; }} sl_E%d;\n", debug_lines ? declared_ctype(t.args[0]) : k.name, debug_lines && len(t.args) > 1 ? declared_ctype(t.args[1]) : v.name, id)
	ct.root = is_cycle_root(t)
	room := twin_is_root(t)
	sbprintf(&g.types, "typedef struct sl_T%d {{ /* %s */\n  SlObj h;\n%s  int64_t f_length;\n  int64_t used;\n  int64_t cap;\n  sl_E%d *entries;\n  int64_t index_cap;\n  int32_t *index;\n  uint8_t *fill;\n%s  uint8_t keyed;\n}} sl_T%d;\n", id, ct.key, room ? ROOT_AT : "", id, counted ? "  int64_t changes;\n" : "", id)
	if g.lab_split_size > 0 do g.lab_table_rooms[lab_layout_id(id)] = room
	sbprintf(&g.protos, "static void table_take_%d(sl_T%d *m, int64_t e);\n", id, id)
	visit_k, visit_v := visit_of(k, t.args[0], "x->entries[i].k", `"[key]"`), len(t.args) > 1 ? visit_of(v, t.args[1], "x->entries[i].v", `"[]"`) : ""
	trace := ""
	if visit_k != "" || visit_v != "" do trace = tprintf("  for (int64_t i = 0; i < x->used; i++) {{ if (x->entries[i].hash & SL_ENTRY_DEAD) continue; %s %s }}\n", visit_k, visit_v)
	ct.drop_fn = define_drop({
		own = tprintf("%d", id),
		struct_name = tprintf("sl_T%d", id),
		body = tprintf("%s\n  sl_T%d *m = (sl_T%d *)o;\n  for (int64_t i = 0; i < m->used; i++) {{ if (m->entries[i].hash & SL_ENTRY_DEAD) continue; %s %s }}\n  sl_buf_free(m->entries);\n  sl_buf_free(m->keyed ? (char *)m->index - 16 : (char *)m->index);\n  sl_buf_free(m->fill);\n", ct.root ? "\n  sl_cycle_forget(o);" : "", id, id, release_of(k, "m->entries[i].k"), release_of(v, "m->entries[i].v")),
		share = {struct_name = tprintf("sl_T%d", id), fields = []Share_Field{{k, "x->entries[i].k", ""}, {v, "x->entries[i].v", ""}}, each = true, forget = ct.root, table = true},
		trace = trace,
		shape = {kind = .Table, header = room ? 24 : 16, root = ct.root, counts = counted, slots = []Lab_Mem_Slot{lab_mem_slot_of(k, t.args[0], "k", "[key]"), lab_mem_slot_of(v, len(t.args) > 1 ? t.args[1] : t_void, "v", "[]")}},
		label = c_string(cycle_name(t)),
		root = ct.root,
		layout = tprintf("table%s, %s, %s", room ? ", root" : "", layout_place(k), layout_place(v)),
	})
	sbprintf(&g.protos, "static uint64_t table_hash_%d(sl_T%d *m, %s k);\n", id, id, k.name)
	if g.lab_split_size == 0 do sbprintf(&g.protos, "static void table_runs_%d(sl_T%d *m);\n", id, id)
	sbprintf(&g.protos, "static void table_rekey_%d(sl_T%d *m);\n", id, id)
	sbprintf(&g.protos, "static sl_T%d *table_new_%d(void);\nstatic int64_t table_find_%d(sl_T%d *m, %s k, uint64_t h);\nstatic void table_put_%d(sl_T%d *m, %s k, %s v);\nstatic sl_T%d *table_copy_%d(sl_T%d *from);\n", id, id, id, id, k.name, id, id, k.name, v.name, id, id, id)
	// Each function that can be IR has a cut of its own, so they can end up apart.
	if g.lab_split_size > 0 {
		sbprintf(&g.protos, "static uint64_t table_khash_%d(%s k);\nstatic int32_t *table_index_new_%d(sl_T%d *m, int64_t cap);\nstatic void table_index_free_%d(sl_T%d *m);\nstatic void table_turn_%d(sl_T%d *m);\n",
		         id, k.name, id, id, id, id, id, id)
		sbprintf(&g.protos, "static void table_index_%d(sl_T%d *m);\nstatic void table_full_%d(sl_T%d *m, uint64_t at);\nstatic int64_t table_kfind_%d(const sl_T%d *m, %s k, uint64_t h);\nstatic int64_t table_miss_%d(const int32_t *index, %s k);\nstatic uint8_t *table_fill_%d(sl_T%d *m);\n",
		         id, id, id, id, id, id, k.name, id, k.name, id, id)
	}
	own :: proc(id: int, ct, k, v: ^C_Type, counted: bool, fn: Lab_Table_Fn, from: ^int) {
		if g.lab_split_size > 0 && !g.lab_in_bridges {
			lab_con_cut_again(from^, {what = .Table, ct = ct, key = k, value = v, counted = counted, odd = holds_nan(k.type), fn = fn})
			// What nothing uses is left out, one function at a time, as each can be a cut.
			#partial switch fn {
			case .Index_New, .Index_Free, .Turn, .Index, .Full, .Rekey, .Put: lab_table_part(id, .Put, from^)
			case .Take: lab_table_part(id, .Take, from^)
			case .Copy: lab_table_part(id, .Copy, from^)
			}
		}
		from^ = strings.builder_len(g.funcs)
	}
	from := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `/* A map places a key by the hash that's the same in every run until a run of taken places in its index grows too long, and from then on by its hash
 * keyed for this run: see SL_TABLE_BLOCK. A lookup starts with the first either way, so one in a map that never turns is the same code as before there
 * were two. A keyed map's empty places are SL_TABLE_KEYED, not -1, so a lookup there that finds nothing goes on to look by the second; and its index has
 * the map before it, so that look needs only what the first had in hand. */
/* What a keyed map puts a key by. A key equal to nothing, not even itself, as NaN or a list holding one is, can't be found, so it goes anywhere; a record
 * holding one is equal to itself as one object, and its keyed hash is where it is. */
static __attribute__((cold, noinline)) uint64_t table_khash_%d(%s k) {{%s return khash_%d(k); }}

`,
		id, k.name, !holds_nan(k.type) ? "" : k.type.kind == .Prim ? " if (k != k) return sl_map_hash_unequal();" : tprintf(" if (!eq_%d(k, k)) return sl_map_hash_unequal();", k.id), k.id)
	own(id, ct, k, v, counted, .Khash, &from)
	sbprintf(&g.funcs, `static __attribute__((always_inline)) uint64_t table_hash_%d(sl_T%d *m, %s k) {{
  (void)m;
  return hash_%d(k);
}}

`,
		id, id, k.name, k.id)
	// Only C that's left calls these, and each is left out where none does.
	lab_con_cut(from, aprintf("table_hash_%d", id), nil)
	from = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `/* How many of each SL_TABLE_BLOCK places are taken, one byte each, in a buffer of their own, once the index is larger than SL_TABLE_SMALL. */
static __attribute__((always_inline)) uint8_t *table_fill_%d(sl_T%d *m) {{ return m->fill; }}

`,
		id, id)
	lab_con_cut(from, aprintf("table_fill_%d", id), nil)
	from = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `/* An index for the map as it is: a keyed map's has 16 bytes before it, which hold the map. */
static int32_t *table_index_new_%d(sl_T%d *m, int64_t cap) {{
  if (!m->keyed) return sl_buf_alloc(sizeof(int32_t) * (size_t)cap);
  char *p = sl_buf_alloc(16 + sizeof(int32_t) * (size_t)cap);
  if (!p) return NULL;
  *(sl_T%d **)p = m;
  return (int32_t *)(p + 16);
}}

`, id, id, id)
	own(id, ct, k, v, counted, .Index_New, &from)
	sbprintf(&g.funcs, `static void table_index_free_%d(sl_T%d *m) {{ sl_buf_free(m->keyed ? (char *)m->index - 16 : (char *)m->index); }}

`, id, id)
	own(id, ct, k, v, counted, .Index_Free, &from)
	sbprintf(&g.funcs, `/* Makes it keyed, with an index to match, which the caller fills. */
static void table_turn_%d(sl_T%d *m) {{
  table_index_free_%d(m);
  m->keyed = 1;
  m->index = table_index_new_%d(m, m->index_cap);
  if (!m->index) abort();
}}

`, id, id, id, id)
	own(id, ct, k, v, counted, .Turn, &from)
	if g.lab_split_size > 0 {
		sbprintf(&g.funcs, `static void table_index_%d(sl_T%d *m) {{
  if (sl_table_index(m->index, m->index_cap, m->fill, m->keyed, m->entries, m->used, sizeof(sl_E%d), offsetof(sl_E%d, hash))) table_rekey_%d(m);
}}

`, id, id, id, id, id)
		own(id, ct, k, v, counted, .Index, &from)
		sbprintf(&g.funcs, `static __attribute__((cold, noinline)) void table_full_%d(sl_T%d *m, uint64_t at) {{
  if (!m->keyed && sl_table_long(m->index, m->index_cap, at)) table_rekey_%d(m);
}}

`, id, id, id)
		own(id, ct, k, v, counted, .Full, &from)
	} else {
		sbprintf(&g.funcs, `static void table_index_%d(sl_T%d *m) {{
  memset(m->index, m->keyed ? 0xfe : 0xff, sizeof(int32_t) * (size_t)m->index_cap);
  uint64_t mask = (uint64_t)m->index_cap - 1;
  if (m->index_cap <= SL_TABLE_SMALL) {{
    for (int64_t i = 0; i < m->used; i++) {{
      if (m->entries[i].hash & SL_ENTRY_DEAD) continue;
      uint64_t at = m->entries[i].hash & mask;
      while (m->index[at] >= 0) at = (at + 1) & mask;
      m->index[at] = (int32_t)i;
    }}
    return;
  }}
  uint8_t *fill = table_fill_%d(m);
  memset(fill, 0, SL_TABLE_FILL_BYTES(m->index_cap));
  for (int64_t i = 0; i < m->used; i++) {{
    if (m->entries[i].hash & SL_ENTRY_DEAD) continue;
    uint64_t at = m->entries[i].hash & mask;
    while (m->index[at] >= 0) at = (at + 1) & mask;
    m->index[at] = (int32_t)i;
    fill[at / SL_TABLE_BLOCK]++;
  }}
  if (!m->keyed) table_runs_%d(m);
}}

/* Whether the run of taken places through the place at is longer than SL_TABLE_RUN. */
static bool table_long_%d(sl_T%d *m, uint64_t at) {{
  uint64_t mask = (uint64_t)m->index_cap - 1, run = 1;
  for (uint64_t b = (at - 1) & mask; m->index[b] >= 0 && run <= SL_TABLE_RUN; b = (b - 1) & mask) run++;
  for (uint64_t a = (at + 1) & mask; m->index[a] >= 0 && run <= SL_TABLE_RUN; a = (a + 1) & mask) run++;
  return run > SL_TABLE_RUN;
}}

/* After a rebuild: the runs through each block that's full. */
static __attribute__((noinline)) void table_runs_%d(sl_T%d *m) {{
  const uint8_t *fill = table_fill_%d(m);
  for (int64_t b = 0; b < m->index_cap / SL_TABLE_BLOCK; b++) {{
    if (fill[b] == SL_TABLE_BLOCK && table_long_%d(m, (uint64_t)b * SL_TABLE_BLOCK)) {{
      table_rekey_%d(m);
      return;
    }}
  }}
}}

/* A put has filled a block, so the run through it may be long. */
static __attribute__((cold, noinline)) void table_full_%d(sl_T%d *m, uint64_t at) {{
  if (!m->keyed && table_long_%d(m, at)) table_rekey_%d(m);
}}

`, id, id, id, id, id, id, id, id, id, id, id, id, id, id, id)
	}
	sbprintf(&g.funcs, `static __attribute__((cold, noinline)) void table_rekey_%d(sl_T%d *m) {{
  table_turn_%d(m);
  for (int64_t i = 0; i < m->used; i++) {{
    if (!(m->entries[i].hash & SL_ENTRY_DEAD)) m->entries[i].hash = table_khash_%d(m->entries[i].k) & ~SL_ENTRY_DEAD;
  }}
  table_index_%d(m);
}}

`,
		id, id, id, id, id)
	own(id, ct, k, v, counted, .Rekey, &from)
	sbprintf(&g.funcs, `/* A look in a keyed map by the second hash. */
static __attribute__((noinline, pure)) int64_t table_kfind_%d(const sl_T%d *m, %s k, uint64_t h) {{
  uint64_t mask = (uint64_t)m->index_cap - 1;
  for (uint64_t at = h & mask;; at = (at + 1) & mask) {{
    int32_t e = m->index[at];
    if (e < 0) return -1;
    if (m->entries[e].hash == h && eq_%d(m->entries[e].k, k)) return e;
  }}
}}

`,
		id, id, k.name, k.id)
	own(id, ct, k, v, counted, .Kfind, &from)
	sbprintf(&g.funcs, `/* A lookup by the first hash came to an empty place of a keyed map: it looks again by the second. It changes nothing, which the lookup around it is
 * told, so what it has read of the map it needn't read again after each step of its walk. */
static SL_TABLE_SLOW __attribute__((pure)) int64_t table_miss_%d(const int32_t *index, %s k) {{
  const sl_T%d *m = *(sl_T%d *const *)((const char *)index - 16);
  return table_kfind_%d(m, k, khash_%d(k) & ~SL_ENTRY_DEAD);
}}

`,
		id, k.name, id, id, id, k.id)
	own(id, ct, k, v, counted, .Miss, &from)
	sbprintf(&g.funcs, `static sl_T%d *table_new_%d(void) {{
  sl_T%d *m = %s;
  m->used = 0;%s
  m->keyed = 0;
  m->cap = 8;
  m->entries = sl_buf_alloc(sizeof(sl_E%d) * 8);
  m->index_cap = 16;
  m->index = sl_buf_alloc(sizeof(int32_t) * 16);
  if (!m->entries || !m->index) abort();
  memset(m->index, 0xff, sizeof(int32_t) * 16);
  m->fill = NULL;
  return m;
}}

`,
		id, id, id, object_alloc(ct, tprintf("sl_alloc(sizeof(sl_T%d), %s)", id, ct.drop_fn)), counted ? "\n  m->changes = 0;" : "", id)
	own(id, ct, k, v, counted, .New, &from)
	sbprintf(&g.funcs, `static __attribute__((always_inline)) int64_t table_find_%d(sl_T%d *m, %s k, uint64_t h) {{
  h &= ~SL_ENTRY_DEAD;
  uint64_t mask = (uint64_t)m->index_cap - 1;
  for (uint64_t at = h & mask;; at = (at + 1) & mask) {{
    int32_t e = m->index[at];
    if (e < 0) return SL_UNLIKELY(e != -1) ? table_miss_%d(m->index, k) : -1;
    if (m->entries[e].hash == h && eq_%d(m->entries[e].k, k)) return e;
  }}
}}

`,
		id, id, k.name, id, k.id)
	lab_con_cut(from, aprintf("table_find_%d", id), nil)
	from = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `/* A put looks by the hash it'll place the key by. A map that isn't keyed has no SL_TABLE_KEYED in its index, so its look is the one before there were two. */
static void table_put_%d(sl_T%d *m, %s k, %s v) {{
  uint64_t h;
  int64_t found = -1;
  if (SL_UNLIKELY(m->keyed)) {{
    h = table_khash_%d(k) & ~SL_ENTRY_DEAD;
    found = table_kfind_%d(m, k, h);
  }} else {{
    h = table_hash_%d(m, k) & ~SL_ENTRY_DEAD;
    uint64_t mask = (uint64_t)m->index_cap - 1;
    for (uint64_t at = h & mask;; at = (at + 1) & mask) {{
      int32_t e = m->index[at];
      if (e < 0) break;
      if (m->entries[e].hash == h && eq_%d(m->entries[e].k, k)) {{
        found = e;
        break;
      }}
    }}
  }}
  if (found >= 0) {{
    %s
    %s
    m->entries[found].v = v;
    return;
  }}
  if (m->used == m->cap) {{
    if (m->used - m->f_length > m->cap / 4) {{
      int64_t to = 0;
      for (int64_t i = 0; i < m->used; i++) {{
        if (!(m->entries[i].hash & SL_ENTRY_DEAD)) m->entries[to++] = m->entries[i];
      }}
      m->used = to;
      table_index_%d(m);
      if (SL_UNLIKELY(m->keyed)) h = table_khash_%d(k) & ~SL_ENTRY_DEAD; /* it may have turned just now */
    }} else {{
      m->cap *= 2;
      m->entries = sl_buf_grow(m->entries, sizeof(sl_E%d) * (size_t)m->cap);
      if (!m->entries) abort();
    }}
  }}
  if ((m->f_length + 1) * 2 > m->index_cap) {{
    table_index_free_%d(m);
    m->index_cap *= 2;
    m->index = table_index_new_%d(m, m->index_cap);
    if (!m->index) abort();
    if (m->index_cap > SL_TABLE_SMALL) {{
      if (m->fill) sl_buf_free(m->fill);
      m->fill = sl_buf_alloc(SL_TABLE_FILL_BYTES(m->index_cap));
      if (!m->fill) abort();
    }}
    table_index_%d(m);
    if (SL_UNLIKELY(m->keyed)) h = table_khash_%d(k) & ~SL_ENTRY_DEAD;
  }}
  uint64_t mask = (uint64_t)m->index_cap - 1;
  uint64_t at = h & mask;
  while (m->index[at] >= 0) at = (at + 1) & mask;
  m->index[at] = (int32_t)m->used;
  m->entries[m->used++] = (sl_E%d){{k, v, h}};
  m->f_length++;%s
  if (m->index_cap > SL_TABLE_SMALL && SL_UNLIKELY(++table_fill_%d(m)[at / SL_TABLE_BLOCK] == SL_TABLE_BLOCK)) table_full_%d(m, at);
}}

`,
		id, id, k.name, v.name, id, id, id, k.id, release_of(k, "k"), release_of(v, "m->entries[found].v"), id, id, id, id, id, id, id, id, bump, id, id)
	own(id, ct, k, v, counted, .Put, &from)
	from = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `/* Takes an entry out of the index, moving back whatever probed past it so nothing has to step over a gap there, and leaves a hole in the entries. */
static void table_take_%d(sl_T%d *m, int64_t e) {{
  uint64_t mask = (uint64_t)m->index_cap - 1;
  uint64_t hole = m->entries[e].hash & mask;
  while (m->index[hole] != (int32_t)e) hole = (hole + 1) & mask;
  for (uint64_t next = (hole + 1) & mask; m->index[next] >= 0; next = (next + 1) & mask) {{
    uint64_t home = m->entries[m->index[next]].hash & mask;
    if (((next - home) & mask) >= ((next - hole) & mask)) {{
      m->index[hole] = m->index[next];
      hole = next;
    }}
  }}
  m->index[hole] = m->keyed ? SL_TABLE_KEYED : -1;
  if (m->index_cap > SL_TABLE_SMALL) table_fill_%d(m)[hole / SL_TABLE_BLOCK]--;
  m->entries[e].hash |= SL_ENTRY_DEAD;
  m->f_length--;%s
  while (m->used > 0 && (m->entries[m->used - 1].hash & SL_ENTRY_DEAD)) m->used--;
}}

`,
		id, id, id, bump)
	own(id, ct, k, v, counted, .Take, &from)
	from = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `static sl_T%d *table_copy_%d(sl_T%d *from) {{
  sl_T%d *m = table_new_%d();
  if (from->keyed) {{
    table_turn_%d(m);
    memset(m->index, 0xfe, sizeof(int32_t) * (size_t)m->index_cap);
  }}
  for (int64_t i = 0; i < from->used; i++) {{
    sl_E%d e = from->entries[i];
    if (e.hash & SL_ENTRY_DEAD) continue;
    %s
    %s
    table_put_%d(m, e.k, e.v);
  }}
  return m;
}}

`,
		id, id, id, id, id, id, id, retain_of(k, "e.k"), retain_of(v, "e.v"), id)
	own(id, ct, k, v, counted, .Copy, &from)
}

// The prelude's collections that change in place.
@(private = "file")
changing_collection :: proc(info: ^Named_Info) -> bool {
	return info.is_prelude && (info.name == "MutList" || info.name == "MutMap" || info.name == "MutSet")
}

need_eq :: proc(ct: ^C_Type) {
	if ct.eq do return
	ct.eq = true
	id := ct.id
	same: Lab_Mem_Shape // for the IR
	identity := false
	sbprintf(&g.protos, "static bool eq_%d(%s a, %s b);\n", id, ct.name, ct.name)
	b := strings.builder_make(context.temp_allocator)
	t := ct.type
	#partial switch t.kind {
	case .Prim:
		if is_string_ct(ct) {
			strings.write_string(&b, "  return sl_string_eq(a, b);\n")
		} else if t.prim == .Decimal {
			strings.write_string(&b, "  return sl_dec_eq(a, b);\n")
		} else {
			strings.write_string(&b, "  return a == b;\n")
		}
	case .Named:
		switch {
		case is_by_value_union(t.info), t.info.kind == .Union && !is_list(t.info):
			access_a, access_b := "a.", "b."
			if !is_by_value_union(t.info) {
				access_a, access_b = "a->", "b->"
				strings.write_string(&b, "  if (a == b) return true;\n")
			}
			sbprintf(&b, "  if (%stag != %stag) return false;\n  switch (%stag) {{\n", access_a, access_b, access_a)
			if ct.heap do same = {kind = .Union, header = ct.root ? 24 : 16, arms = make([][]Lab_Mem_Slot, len(t.info.variants), context.temp_allocator)}
			for _, i in t.info.variants {
				slots := variant_slots(t, i)
				if len(slots) == 0 do continue
				if ct.heap {
					same.arms[i] = make([]Lab_Mem_Slot, len(slots), context.temp_allocator)
					for slot, j in slots do same.arms[i][j].ct = slot.ct
				}
				sbprintf(&b, "  case %d:\n", i)
				variant := c_variant(t.info.variants[i].name)
				for slot in slots {
					need_eq(slot.ct)
					sbprintf(&b, "    if (!eq_%d(%sas.%s.%s, %sas.%s.%s)) return false;\n", slot.ct.id, access_a, variant, slot.name, access_b, variant, slot.name)
				}
				strings.write_string(&b, "    break;\n")
			}
			strings.write_string(&b, "  default: break;\n  }\n  return true;\n")
		case changing_collection(t.info):
			// A `MutList`, `MutMap` or `MutSet` is the same as another only when it's that one, as any mutable value is: what's in it now
			// may not be what's in it next. `a.freeze() == b.freeze()` compares what they hold.
			strings.write_string(&b, "  return a == b;\n")
			identity = true
		case is_list(t.info):
			item := ctype(t.args[0])
			need_eq(item)
			same = {kind = .Items, header = twin_is_root(t) ? 24 : 16, slots = make([]Lab_Mem_Slot, 1, context.temp_allocator)}
			same.slots[0].ct = item
			sbprintf(&b, "  if (a->f_length != b->f_length) return false;\n  for (int64_t i = 0; i < a->f_length; i++) {{ if (!eq_%d(a->items[i], b->items[i])) return false; }}\n  return true;\n", item.id)
		case is_table(t.info):
			v := ctype(len(t.args) > 1 ? t.args[1] : t_void)
			need_eq(v)
			same = {kind = .Table, slots = make([]Lab_Mem_Slot, 2, context.temp_allocator)}
			same.slots[0].ct, same.slots[1].ct = ctype(t.args[0]), v
			sbprintf(&b, "  if (a->f_length != b->f_length) return false;\n  for (int64_t i = 0; i < a->used; i++) {{\n    if (a->entries[i].hash & SL_ENTRY_DEAD) continue;\n    int64_t at = table_find_%d(b, a->entries[i].k, a->keyed == b->keyed ? a->entries[i].hash : table_hash_%d(b, a->entries[i].k));\n    if (at < 0 || !eq_%d(a->entries[i].v, b->entries[at].v)) return false;\n  }}\n  return true;\n", id, id, v.id)
		case t.info.is_mutable, t.info.is_prelude && (t.info.name == "Channel" || t.info.name == "$Erased" || t.info.name == "TaskLocal"):
			// A mutable value is compared by identity, not by what's in it right now. So are a channel and an `Atom`'s cell, which are no use to compare any other way,
			// and a `TaskLocal`, which is a key told apart from others by being a different object, whatever its name.
			strings.write_string(&b, "  return a == b;\n")
			identity = true
		case t.info.kind == .Interface:
			strings.write_string(&b, "  return a.self == b.self;\n")
			identity = true
		case is_c_whole(t):
			// The checker refuses `==` on one. Where it can't see one, as in a list's `contains`, it's the same only as itself, as what it
			// keeps of C's can't be compared from here.
			strings.write_string(&b, "  return a == b;\n")
			identity = ct.heap
		case:
			strings.write_string(&b, "  if (a == b) return true;\n")
			same = {kind = .Fields, header = ct.root ? 24 : 16, slots = make([]Lab_Mem_Slot, len(t.info.fields), context.temp_allocator)}
			if is_c_whole(t) do same.kind = .Unknown
			for f, i in t.info.fields {
				field := field_ctype(t, f.type)
				need_eq(field)
				same.slots[i].ct = field
				sbprintf(&b, "  if (!eq_%d(a->%s, b->%s)) return false;\n", field.id, c_field(f.name), c_field(f.name))
			}
			strings.write_string(&b, "  return true;\n")
		}
	case .Set:
		strings.write_string(&b, "  if (a.tag != b.tag) return false;\n  switch (a.tag) {\n")
		for m, i in type_members(t) {
			member := ctype(m)
			need_eq(member)
			sbprintf(&b, "  case %d: return eq_%d(a.as.sl_m%d, b.as.sl_m%d);\n", i, member.id, i, i)
		}
		strings.write_string(&b, "  default: return true;\n  }\n")
	case .Fn:
		strings.write_string(&b, "  return a == b;\n")
		identity = true
	case:
		strings.write_string(&b, "  return true;\n")
	}
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static bool eq_%d(%s a, %s b) {{\n%s}}\n\n", id, ct.name, ct.name, strings.to_string(b))
	if !g.no_text do lab_con_cut(start, aprintf("eq_%d", id), lab_con_equality(&g, ct, ctype(t_bool), same, identity))
}

// Whether a value of this type can be unequal to itself, field by field, with no object of its own in the way: a float, or a list, an option, a
// result, a map or a union of types holding one. A record or a union is the same as itself as one object, whatever it holds, so it stops the search.
// It has no other end and needs none: each step is to a part of the type as written, an argument, a member or an option's or result's own argument,
// and a type can hold itself only through a record or a union, as an alias of itself is refused.
holds_nan :: proc(t: ^Type) -> bool {
	if t == nil do return false
	#partial switch t.kind {
	case .Prim:
		return is_float_prim(t.prim)
	case .Set:
		for m in type_members(t) do if holds_nan(m) do return true
	case .Named:
		switch {
		case is_by_value_union(t.info):
			if g.ir_only != nil {
				for a in t.args do if holds_nan(a) do return true
				return false
			}
			for _, i in t.info.variants do for slot in variant_slots(t, i) do if holds_nan(slot.ct.type) do return true
		case changing_collection(t.info):
			return false
		case is_list(t.info), is_table(t.info) && !t.info.is_mutable:
			for a in t.args do if holds_nan(a) do return true
		}
	}
	return false
}

// `hash_N`, what a map places a value by, and `hashOf`'s, the same in every run. Or with `keyed`, `khash_N`, what a map places it by once a run of its
// index has grown long: keyed for each run, for every string and number in it (see `sl_map_hash_bytes`). Only what's in the value is keyed: a tag, a length
// or an address is no key's choice.
need_hash :: proc(ct: ^C_Type, keyed := false) {
	if keyed ? ct.khash : ct.hash do return
	if keyed do ct.khash = true
	else do ct.hash = true
	id := ct.id
	stable := !keyed
	name := keyed ? "khash" : "hash"
	string_hash, int_hash := stable ? "sl_string_hash" : "sl_map_hash_string", stable ? "sl_hash_int" : "sl_map_hash_int"
	sbprintf(&g.protos, "static uint64_t %s_%d(%s a);\n", name, id, ct.name)
	b := strings.builder_make(context.temp_allocator)
	t := ct.type
	shape: Lab_Mem_Shape // for the IR
	identity := false
	#partial switch t.kind {
	case .Prim:
		switch {
		case is_string_ct(ct): sbprintf(&b, "  return %s(a);\n", string_hash)
		case t.prim == .Decimal: sbprintf(&b, "  return %s(a);\n", stable ? "sl_dec_hash" : "sl_dec_map_hash")
		// `-0.0 == 0.0`, so they must hash alike, though their bits differ.
		case is_float_prim(t.prim): sbprintf(&b, "  double d = a == 0 ? 0.0 : a; uint64_t bits; memcpy(&bits, &d, 8); return %s(bits);\n", int_hash)
		case: sbprintf(&b, "  return %s((uint64_t)a);\n", int_hash)
		}
	case .Named:
		switch {
		case is_by_value_union(t.info), t.info.kind == .Union:
			access := is_by_value_union(t.info) ? "a." : "a->"
			sbprintf(&b, "  uint64_t h = sl_hash_int((uint64_t)%stag);\n  switch (%stag) {{\n", access, access)
			if ct.heap do shape = {kind = .Union, header = ct.root ? 24 : 16, arms = make([][]Lab_Mem_Slot, len(t.info.variants), context.temp_allocator)}
			for _, i in t.info.variants {
				slots := variant_slots(t, i)
				if len(slots) == 0 do continue
				if ct.heap {
					shape.arms[i] = make([]Lab_Mem_Slot, len(slots), context.temp_allocator)
					for slot, j in slots do shape.arms[i][j].ct = slot.ct
				}
				sbprintf(&b, "  case %d:\n", i)
				for slot in slots {
					if keyed && !is_by_value_union(t.info) && holds_nan(slot.ct.type) {
						need_eq(slot.ct)
						field := tprintf("a->as.%s.%s", c_variant(t.info.variants[i].name), slot.name)
						sbprintf(&b, "    if (!eq_%d(%s, %s)) return sl_map_hash_int((uint64_t)(uintptr_t)a);\n", slot.ct.id, field, field)
					}
				}
				for slot in slots {
					need_hash(slot.ct, keyed)
					sbprintf(&b, "    h = sl_hash_combine(h, %s_%d(%sas.%s.%s));\n", name, slot.ct.id, access, c_variant(t.info.variants[i].name), slot.name)
				}
				strings.write_string(&b, "    break;\n")
			}
			strings.write_string(&b, "  default: break;\n  }\n  return h;\n")
		case changing_collection(t.info):
			strings.write_string(&b, "  return sl_hash_int((uint64_t)(uintptr_t)a);\n")
			identity = true
		case is_list(t.info):
			item := ctype(t.args[0])
			need_hash(item, keyed)
			shape = {kind = .Items, header = twin_is_root(t) ? 24 : 16, slots = make([]Lab_Mem_Slot, 1, context.temp_allocator)}
			shape.slots[0].ct = item
			sbprintf(&b, "  uint64_t h = sl_hash_int((uint64_t)a->f_length);\n  for (int64_t i = 0; i < a->f_length; i++) h = sl_hash_combine(h, %s_%d(a->items[i]));\n  return h;\n", name, item.id)
		case is_table(t.info) && !t.info.is_mutable:
			// Equal maps and sets hash alike, as `==` finds them equal whatever order their entries went in: each entry's hash is added.
			k := ctype(t.args[0])
			need_hash(k, keyed)
			shape = {kind = .Table, slots = make([]Lab_Mem_Slot, 2, context.temp_allocator)}
			shape.slots[0].ct, shape.slots[1].ct = k, ctype(len(t.args) > 1 ? t.args[1] : t_void)
			sbprintf(&b, "  uint64_t h = sl_hash_int((uint64_t)a->f_length);\n  for (int64_t i = 0; i < a->used; i++) {{\n    if (a->entries[i].hash & SL_ENTRY_DEAD) continue;\n    uint64_t e = %s_%d(a->entries[i].k);\n", name, k.id)
			if len(t.args) > 1 {
				v := ctype(t.args[1])
				need_hash(v, keyed)
				sbprintf(&b, "    e = sl_hash_combine(e, %s_%d(a->entries[i].v));\n", name, v.id)
			}
			strings.write_string(&b, "    h += sl_hash_int(e);\n  }\n  return h;\n")
		case t.info.is_mutable, is_table(t.info):
			strings.write_string(&b, "  return sl_hash_int((uint64_t)(uintptr_t)a);\n")
			identity = true
		case t.info.kind == .Interface:
			strings.write_string(&b, "  return sl_hash_int((uint64_t)(uintptr_t)a.self);\n")
			identity = true
		case is_c_whole(t):
			strings.write_string(&b, "  return sl_hash_int((uint64_t)(uintptr_t)a);\n")
			identity = true
		case:
			// A record that isn't equal to itself field by field, as one holding a NaN isn't, is equal only to itself, as the one object: a keyed map
			// places it by where it is, so such records don't all share one place.
			if keyed {
				for f in t.info.fields {
					field := field_ctype(t, f.type)
					if !holds_nan(field.type) do continue
					need_eq(field)
					sbprintf(&b, "  if (!eq_%d(a->%s, a->%s)) return sl_map_hash_int((uint64_t)(uintptr_t)a);\n", field.id, c_field(f.name), c_field(f.name))
				}
			}
			strings.write_string(&b, "  uint64_t h = 17;\n")
			shape = {kind = is_c_whole(t) ? .Unknown : .Fields, header = ct.root ? 24 : 16, slots = make([]Lab_Mem_Slot, len(t.info.fields), context.temp_allocator)}
			for f, i in t.info.fields {
				field := field_ctype(t, f.type)
				need_hash(field, keyed)
				shape.slots[i].ct = field
				sbprintf(&b, "  h = sl_hash_combine(h, %s_%d(a->%s));\n", name, field.id, c_field(f.name))
			}
			strings.write_string(&b, "  return h;\n")
		}
	case .Set:
		strings.write_string(&b, "  switch (a.tag) {\n")
		for m, i in type_members(t) {
			member := ctype(m)
			need_hash(member, keyed)
			sbprintf(&b, "  case %d: return sl_hash_combine(%d, %s_%d(a.as.sl_m%d));\n", i, i, name, member.id, i)
		}
		strings.write_string(&b, "  default: return 0;\n  }\n")
	case .Fn:
		strings.write_string(&b, "  return sl_hash_int((uint64_t)(uintptr_t)a);\n")
		identity = true
	case:
		strings.write_string(&b, "  return 0;\n")
	}
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static uint64_t %s_%d(%s a) {{\n%s}}\n\n", name, id, ct.name, strings.to_string(b))
	if !g.no_text do lab_con_cut(start, aprintf("%s_%d", name, id), lab_con_hashing(&g, ct, shape, identity, keyed))
}

// A function ordering two values it only reads, for `<` and `sortedBy`, or "" if the type has no order. This goes by type and not by C type,
// as a new type is its base in memory and can have a `compare` of its own.
cmp_fn :: proc(t: ^Type) -> string {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	ct := ctype(t)
	method := order_method(t)
	if t.kind == .Prim {
		if t.prim == .Bool do return ""
		if !ct.cmp {
			ct.cmp = true
			body := is_string_ct(ct) ? "return sl_string_cmp(a, b);" : t.prim == .Decimal ? "return sl_dec_cmp(a, b);" : "return a < b ? -1 : a > b;"
			// A sort needs a total order, so NaN goes after every other float and equals another NaN. `<` on two floats stays IEEE's.
			if t.prim == .Float || t.prim == .F32 do body = "return a < b ? -1 : a > b ? 1 : a == a ? (b == b ? 0 : -1) : (b == b ? 1 : 0);"
			if g.lab_split_size == 0 {
				sbprintf(&g.protos, "static int cmp_%d(%s a, %s b) {{ %s }}\n", ct.id, ct.name, ct.name, body)
			} else {
				sbprintf(&g.protos, "static int cmp_%d(%s a, %s b);\n", ct.id, ct.name, ct.name)
				start := strings.builder_len(g.funcs)
				sbprintf(&g.funcs, "static int cmp_%d(%s a, %s b) {{ %s }}\n\n", ct.id, ct.name, ct.name, body)
				if !g.no_text do lab_con_cut(start, aprintf("cmp_%d", ct.id), lab_con_ordering(&g, ct))
			}
		}
		return aprintf("cmp_%d", ct.id)
	}
	if t.kind != .Named do return ""
	if method == nil && t.info.kind == .Distinct && t.info.base != nil do return cmp_fn(subst(t.info.base, t.info.params, t.args))
	if method == nil && !t.info.is_tuple do return ""
	key := tprintf("%s%s", type_key(t), held_part(t)) // `Box<Kinds.Late>`'s `compare`, or a tuple's of one, can be another instance than `Box<Kinds>`'s
	if name, ok := g.cmps[key]; ok {
		if c.started_lets > 0 do needs(name)
		return name
	}
	name := aprintf("cmp_v%d", stable_id(tprintf("cmp %s", key)))
	g.cmps[strings.clone(key)] = name // before anything inside it, for a type whose `compare` compares another of itself
	if c.started_lets > 0 do needs(name) // as when it's made already, so a let's start that makes it reaches what its `compare` reads
	saved_node := enter_node(name)
	defer gf.node = saved_node
	sbprintf(&g.protos, "static int %s(%s a, %s b);\n", name, ct.name, ct.name)
	b := strings.builder_make(context.temp_allocator)
	memory: ^Lab_Function
	if method != nil {
		// `compare` owns its arguments, like any function. If it panics the answer doesn't matter, but no more of them should run.
		if g.tasks do strings.write_string(&b, "  if (sl_unwinding) return 0;\n")
		compare := instance(method, own_params(method), t.args).name
		sbprintf(&b, "  %s\n  %s\n  int64_t r = %s(a, b);\n  return r < 0 ? -1 : r > 0;\n", retain_of(ct, "a"), retain_of(ct, "b"), compare)
		if !g.no_text do memory = lab_con_order_method(&g, name, ct, compare)
	} else {
		strings.write_string(&b, "  int r;\n")
		slots := make([]Lab_Mem_Slot, len(t.info.fields), context.temp_allocator)
		with := make([]string, len(t.info.fields), context.temp_allocator)
		for f, i in t.info.fields {
			inner := cmp_fn(subst(f.type, t.info.params, t.args))
			if inner == "" do return ""
			slots[i].ct, with[i] = field_ctype(t, f.type), inner
			sbprintf(&b, "  if ((r = %s(a->%s, b->%s)) != 0) return r;\n", inner, c_field(f.name), c_field(f.name))
		}
		strings.write_string(&b, "  return 0;\n")
		if !g.no_text do memory = lab_con_order_parts(&g, name, ct, slots, with)
	}
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static int %s(%s a, %s b) {{\n%s}}\n\n", name, ct.name, ct.name, strings.to_string(b))
	if !g.no_text do lab_con_cut(start, name, memory)
	return name
}

MUTSET_CHANGED :: "this `MutSet` changed while being looped over: loop over `set.toList()` to change it as you go"

mutset_changed :: proc() -> string {return c_string(MUTSET_CHANGED)}

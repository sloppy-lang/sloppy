package codegen

// Copies which must take effect all at once, as for the arguments of a call
// or a block. A place is a register or a stack word. Any number can read
// the same place, but only one can write it.
Moves :: struct {
	copies: [dynamic]Copy,
	writes: [dynamic]u32, // one plus the index of the copy that writes the place
}

Copy :: struct {
	from, to, readers: u32,
}

add :: proc(m: ^Moves, from, to: u32) {
	if from != to do append(&m.copies, Copy{from, to, 0})
}

writer :: proc(m: ^Moves, from: u32) -> ^Copy {
	if int(from) >= len(m.writes) || m.writes[from] == 0 do return nil
	return &m.copies[m.writes[from]-1]
}

// A chain stops at the first copy with readers left. After the chains,
// each destination still has a reader, hence exactly one. Those disjoint
// cycles each need the spare for the duration of the other moves in it.
run :: proc(m: ^Moves, spare: u32, data: ^$T, $move: proc(data: ^T, from, to: u32)) {
	if len(m.copies) == 0 do return
	defer clear(&m.copies)
	if len(m.copies) == 1 {
		move(data, m.copies[0].from, m.copies[0].to)
		return
	}
	for c, i in m.copies {
		if int(c.to) >= len(m.writes) do resize(&m.writes, max(2*len(m.writes), int(c.to)+1))
		assert(m.writes[c.to] == 0 && c.to != spare)
		m.writes[c.to] = u32(i+1)
	}
	for c in m.copies {
		if before := writer(m, c.from); before != nil do before.readers += 1
	}
	for cycle in ([2]bool{false, true}) {
		for &c in m.copies {
			if m.writes[c.to] == 0 || (!cycle && c.readers != 0) do continue
			at := &c
			if cycle {
				at = writer(m, c.from)
				move(data, c.from, spare)
				c.from = spare
			}
			for {
				move(data, at.from, at.to)
				m.writes[at.to] = 0
				at = writer(m, at.from)
				if at == nil do break
				at.readers -= 1
				if at.readers != 0 do break
			}
		}
	}
}

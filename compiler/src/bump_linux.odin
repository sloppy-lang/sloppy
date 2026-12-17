package sloppy

import "core:mem"
import "core:sys/linux"

// Large maps and arrays can leave almost their own size behind as they grow.
// Give back only whole pages inside an abandoned allocation, keeping the
// address range reserved. Small buffers aren't worth a system call.
discard_pages :: proc(p: rawptr, size: int) {
	if size < 64 * mem.Kilobyte do return
	mask := uintptr(mem.PAGE_SIZE - 1)
	first := (uintptr(p) + mask) &~ mask
	end := (uintptr(p) + uintptr(size)) &~ mask
	if end > first do _ = linux.madvise(rawptr(first), uint(end - first), .DONTNEED)
}

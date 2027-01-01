package suite

import "../libc"

// Text that's put together in memory, so that it can be written at once. It can't move between `line_begin` and `line_end`.
@(private)
Line :: struct {
	to:     ^libc.FILE,
	text:   [^]u8,
	length: uint,
}

@(private)
line_begin :: proc "contextless" (line: ^Line) -> ^libc.FILE {
	line.to = libc.open_memstream(&line.text, &line.length)
	if line.to == nil do libc.abort()
	return line.to
}

// Its text, which whoever asked frees.
@(private)
line_end :: proc "contextless" (line: ^Line) -> string {
	if libc.fclose(line.to) != 0 do libc.abort()
	return string(line.text[:line.length])
}

// All of a file, in memory that whoever asked frees.
@(private)
read_file :: proc "contextless" (path: cstring) -> (text: []u8, error: libc.Errno) {
	file := libc.fopen(path, "rb")
	if file == nil do return nil, libc.errno()
	defer libc.fclose(file)
	about: libc.stat_t
	if libc.fstat(libc.fileno(file), &about) != .OK || !libc.S_ISREG(about.st_mode) do return nil, .EISDIR
	room := ([^]u8)(libc.malloc(uint(about.st_size) + 1))
	if room == nil do return nil, .ENOMEM
	text = room[:libc.fread(room, 1, uint(about.st_size), file)]
	if libc.ferror(file) == 0 do return text, .NONE
	libc.free(room)
	return nil, .EIO
}

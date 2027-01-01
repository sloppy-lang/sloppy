package suite

import "../abi"
import "../core"
import "../libc"

// A test's `test.snapshot(name, text)`, which gives whether `text` is what's kept under that name, and says what differs if not.
//
// What's kept is the file `snapshots/SOURCE/NAME.txt` beside the test's source, with `_` for whatever couldn't be in a file's name. One that isn't there yet is
// written, except where `CI` is set, as a snapshot that nobody has looked at doesn't hold anything to anything. `sloppy test --update` sets
// SLOPPY_SNAPSHOT_UPDATE, and then one that differs is written again.
@(export)
sl_snapshot :: proc "c" (name, text: ^abi.String) -> bool {
	room: [4096]u8
	path, folder, fits := snapshot_path(room[:], string(test.source.value) if test != nil else "test", core.text_of(name))
	if !fits {
		libc.fprintf(libc.stderr, "the snapshot `%.*s` would have a path that's too long\n", i32(name.len), name.bytes)
		return false
	}
	if core.sl_test_reads != nil do core.sl_test_reads(path, i64(len(path)))
	updating := libc.getenv("SLOPPY_SNAPSHOT_UPDATE") != nil
	now_text := core.text_of(text)
	kept, error := read_file(path)
	defer libc.free(raw_data(kept))
	#partial switch error {
	case .NONE:
		if string(kept) == now_text do return true
		if !updating {
			say_difference(path, name, string(kept), now_text)
			return false
		}
	case .ENOENT:
		// Only one that isn't there is made. One that can't be read is somebody's, and isn't written over.
		if !updating && libc.getenv("CI") != nil {
			libc.fprintf(libc.stderr, "there's no snapshot `%.*s` yet, and none is made where `CI` is set: %s\n", i32(name.len), name.bytes, path)
			return false
		}
	case:
		libc.fprintf(libc.stderr, "the snapshot `%.*s` can't be read: %s: %s\n", i32(name.len), name.bytes, path, libc.strerror(error))
		return false
	}
	if why := write_snapshot(path, folder, now_text); why != .NONE {
		libc.fprintf(libc.stderr, "the snapshot `%.*s` can't be written: %s: %s\n", i32(name.len), name.bytes, path, libc.strerror(why))
		return false
	}
	libc.printf("%s snapshot %s\n", cstring("new    ") if error == .ENOENT else "updated", path)
	return true
}

// `folder` is how much of it is the folder that the source is in.
@(private)
snapshot_path :: proc "contextless" (into: []u8, source, name: string) -> (path: cstring, folder: int, fits: bool) {
	folder = last_of(source, '/') + 1
	stem := source[folder:]
	if dot := last_of(stem, '.'); dot >= 0 do stem = stem[:dot]
	length := int(libc.snprintf(raw_data(into), len(into), "%.*ssnapshots/%.*s/", i32(folder), raw_data(source), i32(len(stem)), raw_data(stem)))
	if length + len(name) + len(".txt") >= len(into) do return
	for char in transmute([]u8)name {
		switch char {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', 0x80 ..= 0xff: into[length] = char
		case: into[length] = '_'
		}
		length += 1
	}
	copy(into[length:], ".txt\x00")
	return cstring(raw_data(into)), folder, true
}

@(private = "file")
last_of :: proc "contextless" (text: string, char: u8) -> int {
	for at := len(text) - 1; at >= 0; at -= 1 do if text[at] == char do return at
	return -1
}

// It's written beside the old one and moved over it, so a test that runs at the same time reads all of the old or all of the new.
@(private = "file")
write_snapshot :: proc "contextless" (path: cstring, folder: int, text: string) -> libc.Errno {
	for &char in ([^]u8)(path)[folder:len(path)] do if char == '/' {
		char = 0
		libc.mkdir(path, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH})
		char = '/'
	}
	room: [4096 + 16]u8
	libc.snprintf(raw_data(room[:]), len(room), "%s.%d.new", path, i32(libc.getpid()))
	fresh := cstring(raw_data(room[:]))
	file := libc.fopen(fresh, "wb")
	if file == nil do return libc.errno()
	written := libc.fwrite(raw_data(text), 1, len(text), file) == len(text)
	why := libc.errno()
	if libc.fclose(file) != 0 && written do written, why = false, libc.errno()
	if written {
		if libc.rename(fresh, path) == 0 do return .NONE
		why = libc.errno()
	}
	libc.unlink(fresh)
	return why
}

// Says the first line that differs, as each has it.
@(private = "file")
say_difference :: proc "contextless" (path: cstring, name: ^abi.String, kept, now: string) {
	kept, now := kept, now
	line: i32 = 1
	for {
		kept_line, now_line := first_line(kept), first_line(now)
		if kept_line != now_line || kept == "" || now == "" do break
		if len(kept_line) == len(kept) || len(now_line) == len(now) {
			// One has more lines, or ends without the other's line break.
			kept, now = kept[len(kept_line):], now[len(now_line):]
			line += 1
			break
		}
		kept, now = kept[len(kept_line) + 1:], now[len(now_line) + 1:]
		line += 1
	}
	libc.fprintf(libc.stderr, "%s:%d: the snapshot `%.*s` differs\n", path, line, i32(name.len), name.bytes)
	for text, i in ([2]string{kept, now}) {
		shown := first_line(text)
		ends: cstring = "(it ends here)" if text == "" else ""
		libc.fprintf(libc.stderr, "  %s %.*s%s\n", cstring("kept:") if i == 0 else "now: ", i32(len(shown)), raw_data(shown), ends)
	}
	libc.fputs("  help: `sloppy test --update` keeps what it is now.\n", libc.stderr)
}

@(private = "file")
first_line :: proc "contextless" (text: string) -> string {
	rest := text
	line, _ := next_part(&rest, '\n')
	return line
}

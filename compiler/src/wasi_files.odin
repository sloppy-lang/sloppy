#+build wasi
package sloppy

// Three things Odin's `os` gets wrong on WASI, done here with WASI's own calls. The rest of the compiler calls program.odin's `read_directory`,
// `path_exists` and `path_is_dir`.
//
// A program on WASI is given directories, each under a name, and a path is resolved below whichever of them holds it. Odin works that out and keeps it
// to itself. It fails with an index out of range when asked about a path that is exactly one of those names, such as `/`. And it opens a directory
// without asking for the right to list it, so a WASI that enforces rights, as Node's does, refuses the listing.

import "base:intrinsics"
import "core:os"
import "core:strings"
import "core:sys/wasm/wasi"

// Which of the given directories holds a path, and the path below it. The longest name wins, and `.` and `/` both hold everything, as in Odin.
@(private = "file")
wasi_below :: proc(path: string) -> (given: wasi.fd_t, below: string, found: bool) {
	inside := strings.trim_left(path, "/")
	longest := -1
	for fd := wasi.fd_t(3);; fd += 1 {
		stat, stat_err := wasi.fd_prestat_get(fd)
		if stat_err != .SUCCESS do break
		name := make([]u8, stat.dir.pr_name_len, context.temp_allocator)
		if wasi.fd_prestat_dir_name(fd, name) != .SUCCESS do continue
		prefix := strings.trim(string(name), "/")
		if prefix == "." do prefix = ""
		prefix = strings.trim_prefix(prefix, "./")
		holds := prefix == "" || (strings.has_prefix(inside, prefix) && (len(inside) == len(prefix) || inside[len(prefix)] == '/'))
		if !holds || len(prefix) <= longest do continue
		given, longest = fd, len(prefix)
		below = strings.trim_left(inside[len(prefix):], "/")
	}
	if below == "" do below = "."
	return given, below, longest >= 0
}

wasi_path_kind :: proc(path: string) -> (exists, is_dir: bool) {
	given, below, found := wasi_below(path)
	if !found do return false, false
	stat, err := wasi.path_filestat_get(given, {.SYMLINK_FOLLOW}, below)
	return err == .SUCCESS, err == .SUCCESS && stat.filetype == .DIRECTORY
}

// A directory's entries, each with its name, whole path and whether it's a directory.
wasi_read_directory :: proc(path: string, allocator := context.allocator) -> ([]os.File_Info, os.Error) {
	given, below, found := wasi_below(path)
	if !found do return nil, .Not_Exist
	dir, open_err := wasi.path_open(given, {.SYMLINK_FOLLOW}, below, {.DIRECTORY}, {.FD_READDIR}, {}, {})
	if open_err != .SUCCESS do return nil, .Not_Exist
	defer wasi.fd_close(dir)
	// All of it at once: a buffer that comes back full may have been too small for the rest.
	buf := make([]u8, 4096, context.temp_allocator)
	used: wasi.size_t
	for {
		read_err: wasi.errno_t
		used, read_err = wasi.fd_readdir(dir, buf, 0)
		if read_err != .SUCCESS do return nil, .Not_Exist
		if int(used) < len(buf) do break
		buf = make([]u8, len(buf) * 2, context.temp_allocator)
	}
	whole, whole_err := absolute_path(path, allocator)
	if whole_err != nil do whole = path
	entries := make([dynamic]os.File_Info, allocator)
	left := buf[:used]
	for len(left) >= size_of(wasi.dirent_t) {
		entry := intrinsics.unaligned_load((^wasi.dirent_t)(raw_data(left)))
		left = left[size_of(wasi.dirent_t):]
		if len(left) < int(entry.d_namlen) do break
		name := strings.clone(string(left[:entry.d_namlen]), allocator)
		left = left[entry.d_namlen:]
		if name == "." || name == ".." do continue
		info := os.File_Info{name = name, fullpath = strings.concatenate({strings.trim_right(whole, "/"), "/", name}, allocator)}
		#partial switch entry.d_type {
		case .DIRECTORY: info.type = .Directory
		case .REGULAR_FILE: info.type = .Regular
		case .SYMBOLIC_LINK: info.type = .Symlink
		}
		append(&entries, info)
	}
	return entries[:], nil
}

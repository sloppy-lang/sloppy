package sloppy

import "base:runtime"
import "core:strings"

// What std is made of, which the compiler has in it. A package of std's names its C as any package does, `link "sl_random.c"` and
// `extern "sl_random.h" checked`, and those files are here, where a program's package has its own beside it. A kit has them prepared already, by the
// same code that prepares a program's: see backend_kit_std.odin.
//
// A file of std's is named by its path under STD_DIR, `<std>/sl_random.c`, in a preparation and to the C compiler. No package of a program's is there.
STD_DIR :: "<std>"

@(private = "file")
STD_FOLDERS := []struct {
	path:  string, // under STD_DIR
	files: []runtime.Load_Directory_File,
} {
	{"", #load_directory("../lib")},
	{"brotli", #load_directory("../lib/brotli")},
	{"brotli/common", #load_directory("../lib/brotli/common")},
	{"brotli/dec", #load_directory("../lib/brotli/dec")},
	{"zstd", #load_directory("../lib/zstd")},
	{"zstd/common", #load_directory("../lib/zstd/common")},
	{"zstd/compress", #load_directory("../lib/zstd/compress")},
	{"zstd/decompress", #load_directory("../lib/zstd/decompress")},
}

// A file of std's, by its path under STD_DIR.
std_file :: proc(path: string) -> (text: string, ok: bool) {
	folder, name := "", path
	if slash := strings.last_index_byte(path, '/'); slash >= 0 do folder, name = path[:slash], path[slash + 1:]
	for each in STD_FOLDERS {
		if each.path != folder do continue
		for file in each.files do if file.name == name do return string(file.data), true
	}
	return "", false
}

// Each of std's files but its Sloppy source, by its path: what its C is made of.
each_std_file :: proc(data: ^$T, each: proc(data: ^T, path, text: string)) {
	for folder in STD_FOLDERS do for file in folder.files {
		if strings.has_suffix(file.name, ".slop") do continue
		each(data, folder.path == "" ? file.name : strings.concatenate({folder.path, "/", file.name}, context.temp_allocator), string(file.data))
	}
}

// Whether a package has the file it names by this path: std's packages among those above, and any other on disk.
package_file_exists :: proc(path: string) -> bool {
	prefix :: STD_DIR + "/"
	if !strings.has_prefix(path, prefix) do return path_exists(path)
	_, there := std_file(path[len(prefix):])
	return there
}

#+build !wasi
package sloppy

import "core:os"
import "core:testing"

// What kit/prepare.py works the runtime's stamp out from is every folder of rt. If this compiler doesn't have one, it says that every kit is out of date.
@(test)
every_package_of_the_runtime_is_built_in :: proc(t: ^testing.T) {
	found, err := os.read_all_directory_by_path("rt", context.temp_allocator)
	testing.expect(t, err == nil && len(found) > 0, "rt should be there")
	for each in found do if each.type == .Directory {
		built_in := false
		for from in RUNTIME_PACKAGES do built_in ||= from.name == tprintf("rt/%s", each.name)
		testing.expectf(t, built_in, "RUNTIME_PACKAGES doesn't have rt/%s", each.name)
	}
}

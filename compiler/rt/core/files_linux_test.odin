#+build linux
package core

import "base:runtime"
import "core:os"
import "core:sys/linux"
import "core:testing"
import "core:thread"

import "../libc"

// The same where Linux is too old for its newer calls, or a container refuses them, as on a thread with a filter that does.
@(test)
works_without_the_newer_calls :: proc(t: ^testing.T) {
	older := thread.create_and_start_with_poly_data(t, proc(t: ^testing.T) {
		defer runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data) // this thread's own, which it has to do itself as it was given a context
		if !testing.expect(t, refuse_newer_calls(), "can't filter system calls") do return
		_, error := copy_in_kernel(-1, -1, 0, 1)
		testing.expect_value(t, error, libc.Errno.ENOSYS)
		_, can := rename_if_new("", "")
		testing.expect(t, !can)

		reads_back_what_it_writes(t)
		says_why_it_could_not(t)
		lists_by_name_and_makes_what_is_missing(t)
		copies_keep_modes_times_and_links(t)
		a_stopped_copy_leaves_nothing(t)
	}, context)
	thread.destroy(older)
}

// Between file systems a copy can't share blocks, and a move can't be a rename.
@(test)
moves_to_another_file_system :: proc(t: ^testing.T) {
	if !os.is_dir("/dev/shm") do return
	folder, other := test_folder(), test_folder("/dev/shm")
	make_tree(t, folder, "tree")
	unlock_tree(folder, "tree")
	before := shown_tree(t, folder, "tree")
	for on in WAYS {
		there, back := path_in(other, "tree"), path_in(folder, "tree")
		defer release(there)
		defer release(back)
		testing.expect_value(t, done(sl_fs_job_new(i64(Job_Kind.Move), back, there, 0, false), folder, on), "")
		testing.expect_value(t, names_in(t, folder), "")
		testing.expect_value(t, shown_tree(t, other, "tree"), before)
		testing.expect_value(t, done(sl_fs_job_new(i64(Job_Kind.Move), there, back, 0, false), other, on), "")
		testing.expect_value(t, names_in(t, other), "")
		testing.expect_value(t, shown_tree(t, folder, "tree"), before)
	}
}

// Has the four calls that this is written around fail with ENOSYS, on this thread from now on.
@(private = "file")
refuse_newer_calls :: proc() -> bool {
	Code :: enum u16 {
		Load   = 0x20,
		Equal  = 0x15,
		Return = 0x06,
	}
	Instruction :: struct {
		code:    Code,
		yes, no: u8, // how many of those after it to step over
		value:   u32,
	}
	ALLOW, REFUSE :: 0x7fff0000, 0x00050000 | u32(linux.Errno.ENOSYS)
	rules := [?]Instruction {
		{.Load, 0, 0, 0}, // the call's number
		{.Equal, 4, 0, u32(linux.SYS_openat2)},
		{.Equal, 3, 0, u32(linux.SYS_preadv2)},
		{.Equal, 2, 0, u32(linux.SYS_renameat2)},
		{.Equal, 1, 0, u32(linux.SYS_copy_file_range)},
		{.Return, 0, 0, ALLOW},
		{.Return, 0, 0, REFUSE},
	}
	filter := struct {
		length: u16,
		rules:  [^]Instruction,
	}{len(rules), raw_data(rules[:])}
	PR_SET_NO_NEW_PRIVS, PR_SET_SECCOMP, SECCOMP_MODE_FILTER :: 38, 22, 2
	return libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0 && libc.prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, uintptr(&filter), 0, 0) == 0
}

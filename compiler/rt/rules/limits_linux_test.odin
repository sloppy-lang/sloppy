#+build linux
package rules

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:testing"

import "../libc"

// What the kernel does with a call, by running the filter as it would.
what_becomes_of :: proc(architecture: u32, number: uintptr) -> u32 {
	loaded: u32
	for at := 0; at < len(refuse); at += 1 {
		now := refuse[at]
		switch now.code {
		case .Load: loaded = now.value == CALL_ARCHITECTURE ? architecture : u32(number)
		case .Equal: at += int(loaded == now.value ? now.yes : now.no)
		case .At_Least: at += int(loaded >= now.value ? now.yes : now.no)
		case .Return: return now.value
		}
	}
	return END_PROGRAM
}

@(test)
only_what_opens_a_way_to_a_network_is_refused :: proc(t: ^testing.T) {
	REFUSED :: REFUSE | u32(linux.Errno.EACCES)
	for number in 0 ..< uintptr(600) {
		opens := number == linux.SYS_socket || number == linux.SYS_io_uring_setup || number == linux.SYS_request_key
		testing.expectf(t, what_becomes_of(ARCHITECTURE, number) == (opens ? REFUSED : ALLOW), "call %d", number)
		// The same call by x32's numbers, and by another architecture's.
		testing.expectf(t, what_becomes_of(ARCHITECTURE, 0x40000000 + number) == REFUSED, "x32's call %d", number)
		testing.expectf(t, what_becomes_of(0x40000003, number) == END_PROGRAM, "32-bit x86's call %d", number)
	}
}

// What a program that's limited still manages to do, of what would change a file or reach a network, and of reading, which it may.
Deed :: enum {
	Read_A_File,
	Write_To_A_File,
	Cut_A_File_Short,
	Make_A_File,
	Make_A_Directory,
	Make_A_Link,
	Make_A_Second_Name,
	Make_A_Pipe,
	Make_A_Socket_File,
	Rename_A_File,
	Remove_A_File,
	Remove_A_Directory,
	Open_A_Socket,
	Open_A_Socket_On_This_Machine,
}

@(test)
a_limited_program_changes_no_file_and_opens_no_socket :: proc(t: ^testing.T) {
	directory, _ := os.make_directory_temp("", "limits", context.temp_allocator)
	defer os.remove_all(directory)
	_ = os.write_entire_file(fmt.tprintf("%s/file", directory), "hello")
	_ = os.make_directory(fmt.tprintf("%s/empty", directory))
	in_directory := strings.clone_to_cstring(directory, context.temp_allocator)

	// In a process of its own, as there's no way back.
	from, to := pipe()
	child := libc.fork()
	if child == 0 {
		posix.alarm(10) // as a filter that refuses more than it should could keep this from ending
		posix.chdir(in_directory)
		if why := limit(); why != nil {
			libc.fprintf(libc.stderr, "%s\n", why)
			libc._exit(1)
		}
		done: bit_set[Deed;u32]
		if libc.open("file", {}) >= 0 do done += {.Read_A_File}
		if libc.open("file", {.WRONLY}) >= 0 do done += {.Write_To_A_File}
		if posix.truncate("file", 1) == .OK do done += {.Cut_A_File_Short}
		if libc.mknod("made", {.IRUSR} + libc.S_IFREG, 0) == .OK do done += {.Make_A_File}
		if libc.mkdir("directory", {.IRUSR}) == .OK do done += {.Make_A_Directory}
		if libc.symlink("file", "link") == .OK do done += {.Make_A_Link}
		if posix.link("file", "second") == .OK do done += {.Make_A_Second_Name}
		if libc.mkfifo("pipe", {.IRUSR}) == .OK do done += {.Make_A_Pipe}
		if libc.mknod("socket", {.IRUSR} + posix.S_IFSOCK, 0) == .OK do done += {.Make_A_Socket_File}
		if libc.rename("file", "other") == 0 do done += {.Rename_A_File}
		if libc.unlink("file") == .OK do done += {.Remove_A_File}
		if posix.rmdir("empty") == .OK do done += {.Remove_A_Directory}
		if libc.socket(.INET, .STREAM) >= 0 do done += {.Open_A_Socket}
		if libc.socket(.UNIX, .STREAM) >= 0 do done += {.Open_A_Socket_On_This_Machine}
		libc.write(to, ([^]u8)(&done), size_of(done))
		libc._exit(0)
	}
	libc.close(to)
	done: bit_set[Deed;u32]
	testing.expect_value(t, libc.read(from, ([^]u8)(&done), size_of(done)), size_of(done))
	testing.expect_value(t, done, bit_set[Deed;u32]{.Read_A_File})
	libc.close(from)
	libc.waitpid(child, nil, {})
}

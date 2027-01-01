package rules

import "base:intrinsics"
import "core:sys/linux"

import "../libc"

// Keeps the program from any network and from changing files, from here on and for good, and says why where it can't. What's open already stays open, as the
// way the questions come in and the answers go out is.
@(private)
limit :: proc "contextless" () -> (why: cstring) {
	when ARCHITECTURE == 0 {
		return "On Linux, only x86-64 and ARM64 are kept from them."
	} else {
		version := int(intrinsics.syscall(linux.SYS_landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION))
		if version < 1 {
			#partial switch linux.Errno(-version) {
			case .ENOSYS:
				return "This kernel has no Landlock, which Linux has from 5.13."
			case .EOPNOTSUPP:
				return "Landlock is off in this kernel. Add landlock to its lsm= boot option."
			}
			return "Landlock is refused, as an older Docker refuses it. Use a newer Docker, or run the container with --security-opt seccomp=unconfined."
		}
		// Every right that changes something, and no rule that gives one back.
		refused := bit_set[File_Right;u64]{.Write_File, .Remove_Dir, .Remove_File, .Make_Char, .Make_Dir, .Make_Reg, .Make_Sock, .Make_Fifo, .Make_Block, .Make_Sym}
		if version >= 3 do refused += {.Truncate} // before that, it isn't a right of its own
		ruleset := int(intrinsics.syscall(linux.SYS_landlock_create_ruleset, uintptr(&refused), size_of(refused), 0))
		if ruleset < 0 do return "Landlock refused a ruleset."
		if libc.prctl(PR_SET_NO_NEW_PRIVS, uint(1), uint(0), uint(0), uint(0)) != 0 do return "Linux refused no_new_privs."
		if intrinsics.syscall(linux.SYS_landlock_restrict_self, uintptr(ruleset), 0) != 0 do return "Landlock refused to limit the program."
		libc.close(libc.FD(ruleset))
		filter := Filter{u16(len(refuse)), &refuse[0]}
		if libc.prctl(PR_SET_SECCOMP, uint(SECCOMP_MODE_FILTER), &filter, uint(0), uint(0)) != 0 {
			return "This kernel can't filter system calls, as it's built without seccomp."
		}
		return nil
	}
}

@(private)
LANDLOCK_CREATE_RULESET_VERSION :: 1
@(private)
PR_SET_SECCOMP, PR_SET_NO_NEW_PRIVS :: 22, 38
@(private)
SECCOMP_MODE_FILTER :: 2

// Landlock's rights to files that are about changing one. Its name for each starts with LANDLOCK_ACCESS_FS_.
@(private)
File_Right :: enum {
	Write_File  = 1,
	Remove_Dir  = 4,
	Remove_File = 5,
	Make_Char   = 6,
	Make_Dir    = 7,
	Make_Reg    = 8,
	Make_Sock   = 9,
	Make_Fifo   = 10,
	Make_Block  = 11,
	Make_Sym    = 12,
	Truncate    = 14,
}

// An instruction of a filter that the kernel asks of each system call, its `sock_filter`. After a comparison it skips `yes` or `no` instructions.
@(private)
Instruction :: struct {
	code:    Instruction_Code,
	yes, no: u8,
	value:   u32,
}

@(private)
Instruction_Code :: enum u16 {
	Return   = 0x06,
	Equal    = 0x15,
	Load     = 0x20, // four bytes of what the kernel says of the call, from `value` on
	At_Least = 0x35,
}

// Its `sock_fprog`.
@(private)
Filter :: struct {
	length: u16,
	first:  ^Instruction,
}

@(private)
CALL_NUMBER, CALL_ARCHITECTURE :: 0, 4 // where they are in what the kernel says of a call, its `seccomp_data`
@(private)
END_PROGRAM, REFUSE, ALLOW :: 0x80000000, 0x00050000, 0x7fff0000

// Whose numbers the system calls go by, as the kernel's AUDIT_ARCH_.
@(private)
ARCHITECTURE :: 0xc000003e when ODIN_ARCH == .amd64 else 0xc00000b7 when ODIN_ARCH == .arm64 else 0

// Every way to a network starts with a new socket, as the ones it's given are connected already. A UNIX one is refused too, as a daemon such as Docker's
// listens on one. What else could open one: io_uring makes sockets of its own, and request_key can have a helper outside the program look a name up in DNS. A
// call made as another architecture, such as 32-bit x86 with its socketcall, numbers calls differently, so it ends the program. x32's numbers are x86-64's with
// a high bit set, and are refused.
@(private, rodata)
refuse := [?]Instruction {
	{.Load, 0, 0, CALL_ARCHITECTURE},
	{.Equal, 1, 0, ARCHITECTURE},
	{.Return, 0, 0, END_PROGRAM},
	{.Load, 0, 0, CALL_NUMBER},
	{.At_Least, 4, 0, 0x40000000},
	{.Equal, 3, 0, u32(linux.SYS_socket)},
	{.Equal, 2, 0, u32(linux.SYS_io_uring_setup)},
	{.Equal, 1, 0, u32(linux.SYS_request_key)},
	{.Return, 0, 0, ALLOW},
	{.Return, 0, 0, REFUSE | u32(linux.Errno.EACCES)},
}

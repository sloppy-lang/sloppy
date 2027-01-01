#+build linux, darwin
package tasks

import "../core"
import "../libc"

// Has SIGINT and SIGTERM stop the program, each that nobody else has taken, or either of them.
@(private)
stop_on_signals :: proc "contextless" (whoever_has_them: bool) {
	for sig in ([?]libc.Signal{.SIGINT, .SIGTERM}) {
		// One that has the terminal passes them here.
		if core.sl_signal_passer != nil && core.sl_signal_passer(i32(sig), on_stop_signal, whoever_has_them) do continue
		if !whoever_has_them && !free_to_take(sig) do continue
		action := libc.sigaction_t{sa_flags = {.RESTART}}
		action.sa_handler = (proc "c" (libc.Signal))(on_stop_signal)
		libc.sigemptyset(&action.sa_mask)
		libc.sigaction(sig, &action, nil)
	}
}

// A handler that's only there to write out a buffer before dying gives way: stopping properly writes it out too.
@(private = "file")
free_to_take :: proc "contextless" (sig: libc.Signal) -> bool {
	current: libc.sigaction_t
	if libc.sigaction(sig, nil, &current) != .OK do return false
	handler := rawptr(current.sa_handler)
	return handler == rawptr(libc.SIG_DFL) || handler == rawptr(core.sl_flushing_signal_handler)
}

@(private = "file")
on_stop_signal :: proc "c" (sig: i32) {
	before := libc.errno()
	// This one is the first, as it gives the signals back to the system: a second ends the program there and then, in case what's stopping is stuck.
	ordinary: libc.sigaction_t
	ordinary.sa_handler = auto_cast libc.SIG_DFL
	libc.sigemptyset(&ordinary.sa_mask)
	libc.sigaction(.SIGTERM, &ordinary, nil)
	libc.sigaction(.SIGINT, &ordinary, nil)
	sl_program_note_stop(sig)
	libc.errno(before)
}

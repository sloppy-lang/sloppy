package tasks

// There are no signals, so only `program.stop()` stops a program.
@(private)
stop_on_signals :: proc "contextless" (whoever_has_them: bool) {}

package suite

import "../libc"
import "../tasks"

@(private)
ask_broker :: proc "contextless" (key: cstring) -> string {
	room: i32 = 4096
	for {
		answer := ([^]u8)(libc.malloc(uint(room)))
		if answer == nil do libc.abort()
		length := fixture(key, answer, room)
		if length <= room do return string(answer[:length])
		libc.free(answer)
		room = length
	}
}

@(private)
tell_broker :: proc "contextless" (said: string) {
	tell(raw_data(said), i32(len(said)))
}

// There's no descriptor to wait on, so it asks every so often.
@(private)
wait_for_run :: proc "contextless" () {
	for over() == 0 && tasks.sl_unwinding == .None do tasks.sl_sleep_ns(5_000_000)
}

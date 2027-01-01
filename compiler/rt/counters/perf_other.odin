#+build !linux
package counters

@(private)
start :: proc "contextless" (c: ^Counters) {
	c^ = {
		refused = "counting needs Linux's perf_event_open, and this isn't Linux",
	}
}

@(private)
stop :: proc "contextless" (c: ^Counters) {}

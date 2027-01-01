package tasks

// There's no other thread to watch from.

@(private)
watch_waiting :: proc "contextless" (waiting: bool) {}

@(private)
watch_add :: proc "contextless" () {}

@(private)
watch_forget :: proc "contextless" () {}

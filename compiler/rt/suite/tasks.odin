package suite

import "../abi"
import "../core"
import "../tasks"

// What a program with tasks gives the runner. One without has none of this, or of the scheduler, which a test's tasks run on.
@(export, rodata)
sl_test_tasks := abi.Test_Tasks {
	after_fork = after_fork,
	finish     = finish,
	host       = host_fixture,
}

@(private = "file")
after_fork :: proc "c" () {
	tasks.sl_tasks_after_fork()
}

// After each test, and each seed of a `sim test`: its fixtures end, and it has failed if it panicked.
@(private = "file")
finish :: proc "c" (passed: bool) -> bool {
	fine := end_fixtures()
	panicked := tasks.sl_tasks_finish()
	tasks.sl_program_stop_release()
	return passed && fine && !panicked
}

// Runs the test once for each seed.
@(private)
run_seeds :: proc "contextless" (body: proc "c" () -> bool) -> bool {
	when core.SIM do return tasks.sl_sim_test(body)
	else do return body()
}

#+build !wasi
package core

import "core:testing"

@(test)
counts_the_cpus_it_may_use :: proc(t: ^testing.T) {
	testing.expect(t, sl_cpus() >= 1)
	when ODIN_OS == .Linux {
		testing.expect_value(t, cgroup_path("0::/user.slice/one\n"), "/user.slice/one")
		testing.expect_value(t, cgroup_path("12:cpu,cpuacct:/one\n1:name=0::x\n0::/two"), "/two")
		testing.expect_value(t, cgroup_path("12:cpu,cpuacct:/one\n"), "")
		// Less than a whole one still takes one, and what can't be read is no limit.
		testing.expect_value(t, quota_cpus("50000 100000\n"), 1)
		testing.expect_value(t, quota_cpus("150000 100000"), 2)
		testing.expect_value(t, quota_cpus("300000 100000\n"), 3)
		for none in ([?]string{"max 100000\n", "", "100000", "0 100000", "1 0", "1 2 3", "-1 100000"}) do testing.expect_value(t, quota_cpus(none), 0)
	}
}

@(test)
texts_that_do_not_fit_are_cut :: proc(t: ^testing.T) {
	room: [8]u8
	text, whole := fit_into(room[:], "one", "", "four")
	testing.expect(t, text == "onefour" && whole && room[7] == 0)
	text, whole = fit_into(room[:], "one", "three", "x")
	testing.expect(t, text == "onethre" && !whole && room[7] == 0)
	number: Plain_Text
	defer plain_free(plain_c(number))
	plain_add_number(&number, 0)
	plain_add(&number, " ")
	plain_add_number(&number, max(u64))
	testing.expect_value(t, said(string_of(plain_c(number))), "0 18446744073709551615")
}

#+build amd64
package core

import "core:sys/info"
import "core:testing"

// Every text is checked right without SSSE3 too, only slower, so nothing else would notice that it's never used.
@(test)
knows_what_the_cpu_can_do :: proc(t: ^testing.T) {
	for _ in 0 ..< 2 do testing.expect_value(t, can_look_up(), .ssse3 in info.cpu_features())
}

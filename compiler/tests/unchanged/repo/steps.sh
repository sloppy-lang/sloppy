# In place of what test.sh builds and runs, brought in just before it starts: see ../test.sh.
build_compiler() { :; }
build_tests() { echo 0 >build/tests.built; }
SWEEPS=()
SWEEP_SHARDS=()
compiler_lane() {
	step "compiler" compiler_tests
}
other_lane() {
	step "thing" tests/thing/test.sh
	step "formats" tests/formats/test.sh
	step "partly" tests/partly/test.sh
	step "once" tests/counted/test.sh once
	step "always" tests/counted/test.sh always
	step "more" tests/counted/test.sh more
	$alone || step "first" tests/counted/test.sh first # which isn't there to run again
}
LANES=(compiler_lane other_lane)
UNCHANGED="|thing|formats|partly|"

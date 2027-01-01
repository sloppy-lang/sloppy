package rules

// Keeps the program from any network and from changing files, from here on and for good, and says why where it can't. What's open already stays open, as the
// way the questions come in and the answers go out is.
@(private)
limit :: proc "contextless" () -> (why: cstring) {
	said: cstring
	if sandbox_init("(version 1)(allow default)(deny network*)(deny file-write*)", 0, &said) != 0 do return "The system's sandbox refused its profile."
	return nil
}

foreign _ {
	@(private)
	sandbox_init :: proc "c" (profile: cstring, flags: u64, why: ^cstring) -> i32 ---
}

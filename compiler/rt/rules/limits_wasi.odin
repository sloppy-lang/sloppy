package rules

// There's nothing to keep it from: a page gives a program neither files nor a network.
@(private)
limit :: proc "contextless" () -> (why: cstring) {
	return nil
}

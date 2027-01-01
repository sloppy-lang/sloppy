package rules

// In a page nothing reads a file but what makes a package from the one its call names, which the compiler knows of.
@(private)
tell_reads :: proc "contextless" () {}

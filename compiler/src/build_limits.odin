package sloppy

// What a program that a build asks a rule of, or `run --limited`, is kept from, and the C that keeps it. Apart from codegen.odin so it
// outlives the C generator.

RULES_LIMITS := #load("../runtime/sl_rules_limits.h", string)

// `sloppy run --limited`: the program is kept from the network and from changing files, as a rule asked in a build is, and doesn't start
// where it can't be. It's how the compiler runs the function that makes a package from a file.
program_limited: bool

// And where the variable `MAPPER_READS_VARIABLE` names a file, each path the program looks at or reads is added to it, a line each and whole,
// so the compiler can tell when what it made is out of date. It's opened before the program is kept from writing, which leaves alone what's
// open already.
//
// Each line is what `stat` says of the path as it's about to be read, then a tab and the path: its size, modified and changed times to the
// nanosecond, inode and device, `-` where there's nothing, or `?` where it kept changing, as a file changed so lately that a change after
// the read could have the same times is waited for first. The compiler compares that with the path as it is once the program has ended,
// after hashing it, so a file saved while the program ran isn't kept as what it read: see `reads_as_they_are` in mapped.odin. What it
// can't follow is said with `!`: `!path` for a path too long for a line or with a line break in it, and `!start` for a process started,
// with a tab and the program when it's named with a `/`.
LIMITED_READS := #load("../runtime/sl_limited_reads.h", string)

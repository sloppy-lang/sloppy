#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// The C of a program written to `build/left_out/<name>/<side>/main.slop`, so that two sides have the same file name, which C names are made from.
@(private = "file")
left_out_c :: proc(name, side, text: string) -> (code: int, c: string) {
	dir := fmt.aprintf("build/left_out/%s/%s", name, side)
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(fmt.aprintf("%s/main.slop", dir), text)
	return sloppy_in(dir, "emit-c", "main.slop")
}

// A function whose parameter is `None` unless it's given, called only by calls that leave it out, is made without it: a program's C is the C it
// has when the function doesn't take it, with a `let ... else` on it written as its `else`, and an `if let` as what's done otherwise. Each pair
// keeps its lines where they are, as the C says which line a panic is at. A parameter in the middle, with others of its type on both sides;
// a generic function, made for two types; a method; one passed on to another function, and to itself, which is still left out there; and
// `None` written out, which is what leaving it out gives.
// goes with the C path: it reads the C. strict_builds_test.odin has what a parameter no call gives costs a strict build, and that a function called both ways is made once.
@(test)
a_parameter_no_call_gives_is_left_out_of_the_c :: proc(t: ^testing.T) {
	cases := [][3]string{
		{"let_else",
		 "fn f(x: int, p: int? = None): int { let v = p else { let y = x * 10\n  return y + 1 }\n  return v + x\n}\nfn main() { print(\"${f(3)}\") }\n",
		 "fn f(x: int): int {               let y = x * 10\n  return y + 1\n}\n\nfn main() { print(\"${f(3)}\") }\n"},
		{"middle",
		 "fn f(a: string, b: string, p: string? = None, c: string = \"c\", d: string = \"d\"): string { if let s = p { return s }\n  return \"${a}${b}${c}${d}\"\n}\nfn main() { print(f(\"a\", \"b\", d: \"D\")) }\n",
		 "fn f(a: string, b: string, c: string = \"c\", d: string = \"d\"): string {\n  return \"${a}${b}${c}${d}\"\n}\nfn main() { print(f(\"a\", \"b\", d: \"D\")) }\n"},
		{"else_if",
		 "fn f(x: int, p: int? = None): string { if let v = p { return \"${v}\" } else if x > 2 { return \"big\" }\n  return \"small\"\n}\nfn main() { print(f(3)) }\n",
		 "fn f(x: int): string {                                    if x > 2 { return \"big\" }\n  return \"small\"\n}\nfn main() { print(f(3)) }\n"},
		{"generic",
		 "fn f<T>(x: T, p: T? = None): T { if let v = p { return v }\n  return x\n}\nfn main() { print(\"${f(1)} ${f(\"a\")}\") }\n",
		 "fn f<T>(x: T): T {\n  return x\n}\nfn main() { print(\"${f(1)} ${f(\"a\")}\") }\n"},
		{"method",
		 "type Box = { v: int }\nfn Box.get(self, extra: int? = None, k: int = 1): int { let e = extra else { return self.v * k }\n  return e }\nfn main() { print(\"${Box { v: 2 }.get(k: 3)}\") }\n",
		 "type Box = { v: int }\nfn Box.get(self, k: int = 1): int {                                       return self.v * k\n  }\nfn main() { print(\"${Box { v: 2 }.get(k: 3)}\") }\n"},
		{"passed_on",
		 "fn f(x: int, p: int? = None): int { let v = p else { return x }\n  return v }\nfn g(x: int, q: int? = None): int { return f(x + 1, p: q) }\nfn r(n: int, q: int? = None): int { if n == 0 { return f(n, p: q) }\n  return r(n - 1, q: q) }\nfn main() { print(\"${g(1)} ${r(3)} ${f(2, p: None)}\") }\n",
		 "fn f(x: int): int {                return x\n  }\nfn g(x: int): int { return f(x + 1) }\nfn r(n: int): int { if n == 0 { return f(n) }\n  return r(n - 1) }\nfn main() { print(\"${g(1)} ${r(3)} ${f(2)}\") }\n"},
	}
	for case_ in cases {
		code, with := left_out_c(case_[0], "with", case_[1])
		testing.expectf(t, code == 0, "%s didn't compile:\n%s", case_[0], with)
		code_without, without := left_out_c(case_[0], "without", case_[2])
		testing.expectf(t, code_without == 0, "%s without the parameter didn't compile:\n%s", case_[0], without)
		testing.expectf(t, with == without, "%s: a program whose calls leave the parameter out should have the C it has without it:\n%s\nand without:\n%s", case_[0], with, without)
	}
}

// A function called both with the parameter and without it is one C function with it, as a program would have two otherwise, and so is one
// whose value is taken too: the next pass keeps the parameter for every call (`Called_Ways`). One that only ever leaves it out is the C
// it'd be without it.
// goes with the C path: it reads the C. strict_builds_test.odin has what a parameter no call gives costs a strict build, and that a function called both ways is made once.
@(test)
a_function_called_both_ways_is_one_function_with_the_parameter :: proc(t: ^testing.T) {
	// The C of each function called `f`, by its first line.
	functions :: proc(c: string) -> [dynamic]string {
		found := make([dynamic]string, context.temp_allocator)
		for chunk in strings.split(c, "\n\n") {
			first, _, _ := strings.partition(chunk, "\n")
			if strings.has_prefix(first, "static ") && strings.has_suffix(first, "{") && strings.contains(first, "_f_f(") do append(&found, first)
		}
		return found
	}
	cases := [][2]string{
		{"both", "fn f(x: int, p: int? = None): int { let v = p else { return x }\n  return v }\nfn main() { print(\"${f(1)} ${f(1, p: Some(2))}\") }\n"},
		{"value", "fn f(x: int, p: int? = None): int { let v = p else { return x }\n  return v }\nfn main() {\n  let g = f\n  print(\"${g(1, None)} ${[1].map(f).length}\")\n}\n"},
	}
	for case_ in cases {
		code, c := left_out_c(case_[0], "with", case_[1])
		testing.expectf(t, code == 0, "%s didn't compile:\n%s", case_[0], c)
		made := functions(c)
		testing.expectf(t, len(made) == 1 && strings.contains(made[0], ", sl_T"), "%s: `f` should be one function, with `p`:\n%v", case_[0], made)
	}
}

// What can be left out is the same whichever function the program reaches first: `f` folds `p` and hands it to `g`, which only hands it back,
// and each is made without it, called in either order.
// goes with the C path: it reads the C. strict_builds_test.odin has what a parameter no call gives costs a strict build, and that a function called both ways is made once.
@(test)
what_is_left_out_doesnt_depend_on_which_function_comes_first :: proc(t: ^testing.T) {
	functions := "fn f(n: int, p: string? = None): string {\n  if n == 0 {\n    let s = p else { return \"none\" }\n    return s\n  }\n  return g(n - 1, p: p)\n}\nfn g(n: int, p: string? = None): string { return f(n, p: p) }\n"
	prototypes :: proc(c: string) -> string {
		found := make([dynamic]string, context.temp_allocator)
		for line in strings.split_lines(c) do if strings.has_prefix(line, "static ") && strings.has_suffix(line, ");") && (strings.contains(line, "_f_f(") || strings.contains(line, "_f_g(")) do append(&found, line)
		return strings.join(found[:], "\n", context.temp_allocator)
	}
	code, first_f := left_out_c("order", "f_first", strings.concatenate({functions, "fn main(args: List<string>) {\n  print(f(args.length))\n  print(g(args.length))\n}\n"}))
	testing.expectf(t, code == 0, "didn't compile:\n%s", first_f)
	code_g, first_g := left_out_c("order", "g_first", strings.concatenate({functions, "fn main(args: List<string>) {\n  print(g(args.length))\n  print(f(args.length))\n}\n"}))
	testing.expectf(t, code_g == 0, "didn't compile:\n%s", first_g)
	made_f, made_g := prototypes(first_f), prototypes(first_g)
	testing.expectf(t, strings.count(made_f, "\n") == 1 && !strings.contains(made_f, ", "), "`f` and `g` should each be one function, without `p`:\n%s", made_f)
	lines_f, lines_g := strings.split_lines(made_f), strings.split_lines(made_g)
	same := len(lines_f) == len(lines_g)
	if same do for line in lines_f do if !strings.contains(made_g, line) do same = false
	testing.expectf(t, same, "the functions should be the same whichever is called first:\n%s\nand:\n%s", made_f, made_g)
}

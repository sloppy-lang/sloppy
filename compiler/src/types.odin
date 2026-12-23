package sloppy

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

DECIMAL_LIMIT :: u128(10000000000000000000) * 1000000000000000 // 10^34: a `Decimal` holds fewer digits than that without its heap form

// A number written out, as a `Decimal`: its digits as a whole number, and how many of them are after the point. `12.50` is 1250 and 2, `1.5e-3`
// is 15 and 4, and `1e3` is 1000 and 0. `why` says why a `Decimal` can't hold it. `big` is one that's only held in the heap form, past 34 digits
// or at 16383 places, whose digits `decimal_literal_digits` gives; `coef` is then 0.
decimal_literal :: proc(text: string) -> (coef: u128, scale: i64, why: string, big: bool) {
	digits, _ := strings.remove_all(text, "_", context.temp_allocator)
	if strings.has_prefix(digits, "0x") {
		for ch in digits[2:] {
			v: u128
			switch ch {
			case '0' ..= '9': v = u128(ch - '0')
			case 'a' ..= 'f': v = u128(ch - 'a' + 10)
			case 'A' ..= 'F': v = u128(ch - 'A' + 10)
			}
			coef = coef * 16 + v
			if coef >= DECIMAL_LIMIT do return 0, 0, "has more than 34 digits, which a `Decimal` written in hex can't have", false
		}
		return
	}
	mantissa, exponent := digits, i64(0)
	if at := strings.index_any(digits, "eE"); at >= 0 {
		mantissa = digits[:at]
		ok: bool
		exponent, ok = strconv.parse_i64(digits[at + 1:])
		if !ok || exponent > 1000000 || exponent < -1000000 do exponent = digits[at + 1] == '-' ? -1000000 : 1000000
	}
	places, count := i64(0), i64(0) // digits after the point, and digits after any leading zeros
	point := false
	for ch in mantissa {
		if ch == '.' {
			point = true
			continue
		}
		if point do places += 1
		if count == 0 && ch == '0' do continue
		count += 1
		if count <= 34 do coef = coef * 10 + u128(ch - '0')
	}
	scale = places - exponent
	// PostgreSQL's limits, as at run time.
	if count > 0 && count - scale > 131072 do return 0, 0, "has more than 131072 digits before the point, which is as many as a `Decimal` can have", false
	if scale > 16383 do return 0, 0, "has more than 16383 digits after the point, which is as many as a `Decimal` can have", false
	if scale < 0 {
		if count > 0 do count -= scale
		if count <= 34 && coef != 0 do for _ in 0 ..< -scale do coef *= 10
		scale = 0
	}
	if count > 34 || scale > 16382 do return 0, scale, "", true
	return
}

// The digits of a literal that `decimal_literal` says is `big`, most significant first, with no zeros in front and the zeros of a positive
// exponent at the end: `1.5e40` is 15 and 39 zeros.
decimal_literal_digits :: proc(text: string) -> string {
	digits, _ := strings.remove_all(text, "_", context.temp_allocator)
	mantissa, exponent := digits, i64(0)
	if at := strings.index_any(digits, "eE"); at >= 0 {
		mantissa = digits[:at]
		exponent, _ = strconv.parse_i64(digits[at + 1:])
	}
	b := strings.builder_make(context.temp_allocator)
	places := i64(0)
	point := false
	for ch in mantissa {
		if ch == '.' {
			point = true
			continue
		}
		if point do places += 1
		if strings.builder_len(b) == 0 && ch == '0' do continue
		strings.write_rune(&b, ch)
	}
	if strings.builder_len(b) > 0 do for _ in 0 ..< exponent - places do strings.write_byte(&b, '0')
	return strings.to_string(b)
}

// A literal written out without its exponent, as a build's rule is sent it: `1.5e-3` is `0.0015` and `1e3` is `1000`, so it's read as the program's
// own text is, where what's parsed with an exponent is held to the length of its text. One without an exponent is as it's written.
decimal_literal_written :: proc(text: string) -> string {
	if !strings.contains_any(text, "eE") || strings.has_prefix(text, "0x") do return text
	_, scale, why, _ := decimal_literal(text)
	if why != "" do return text
	digits := decimal_literal_digits(text)
	if scale == 0 do return len(digits) == 0 ? "0" : digits
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< int(scale) + 1 - len(digits) do strings.write_byte(&b, '0')
	strings.write_string(&b, digits)
	out := strings.to_string(b)
	return fmt.tprintf("%s.%s", out[:len(out) - int(scale)], out[len(out) - int(scale):])
}

// `1 / x` written out, where `x` is written out and has no prime factors but 2 and 5, so that `/ x` is exact: `/ 4` is `* 0.25`, and `/ 0.5` is `* 2`.
decimal_reciprocal :: proc(text: string) -> (string, bool) {
	coef, scale, why, big := decimal_literal(text)
	if why != "" || big || coef == 0 do return "", false
	m := coef
	twos, fives := i64(0), i64(0)
	for m % 2 == 0 {
		m /= 2
		twos += 1
	}
	for m % 5 == 0 {
		m /= 5
		fives += 1
	}
	if m != 1 do return "", false
	// 1/x is 10^scale / coef, which is r / 10^(k - scale).
	k := max(twos, fives)
	r := u128(1)
	for _ in 0 ..< k - twos do r *= 2
	for _ in 0 ..< k - fives do r *= 5
	if r >= DECIMAL_LIMIT do return "", false
	digits := fmt.tprintf("%d", r)
	places := k - scale
	if places <= 0 do return fmt.tprintf("%s%s", digits, strings.repeat("0", int(-places), context.temp_allocator)), true
	if i64(len(digits)) <= places do digits = fmt.tprintf("%s%s", strings.repeat("0", int(places) - len(digits) + 1, context.temp_allocator), digits)
	at := len(digits) - int(places)
	return fmt.tprintf("%s.%s", digits[:at], digits[at:]), true
}

// What `/ x` multiplies a `Decimal` by, when `x` is a number written out that divides it exactly, as in a `T: Arithmetic` made for one:
// `/ 4` is `* 0.25`, and `/ -2` is `* -0.5`.
exact_divisor :: proc(e: ^Expr) -> (reciprocal: string, negative: bool, ok: bool) {
	x := e
	if neg, is_neg := x.v.(Unary); is_neg && neg.op == .Neg do x, negative = neg.value, true
	lit, is_int := x.v.(Int_Lit)
	if !is_int do return
	reciprocal, ok = decimal_reciprocal(lit.text)
	return
}

Type_Kind :: enum u8 {
	Poison, // already reported: it stays quiet, so one mistake gives one error
	Never,
	Void,
	Prim,
	Named,
	Variant, // `Order.Draft`
	Param, // a generic function's or type's T, while checking its body
	Var, // not worked out yet
	Fn,
	Set, // `A | B`
}

Prim :: enum u8 {
	Int,
	I8,
	I16,
	I32,
	I64,
	U8,
	U16,
	U32,
	U64,
	Float,
	F32,
	Bool,
	String,
	Char,
	Decimal,
}

Literal_Kind :: enum u8 {
	None,
	Int, // `1` can become any integer type, and is `int` by default
	Float,
}

Type_Extra :: struct {
	members:     []^Type, // Set
	captured:    string, // Fn: what it captured that makes it mutable, for error messages
	constraints: []^Type, // Param: its interface bounds, as `Ord` and `Shown` in `T: Ord + Shown`, and `Marshal` for a `T` of a `Marshal` type. `bound` is a Var's
}

Type :: struct {
	info:     ^Named_Info, // Named, Variant and Prim
	args:     []^Type, // Named and Variant
	params:   []^Type, // Fn
	ret:      ^Type, // Fn
	name:     string, // Param
	bound:    ^Type, // Var
	variant:  int, // Variant
	id:       int, // Var
	kind:     Type_Kind,
	prim:     Prim,
	literal:  Literal_Kind, // Var
	canon_id: u32, // the code generator's number for a concrete type, set on its one interned copy: see `intern` in types_canon.odin
	mutable:  bool, // Fn: `mutable fn`, which may capture mutable state
	captured_written: bool, // Fn: `captured` is assigned to, or a field or item of it is, so the error's help is about sharing it
	went_plain: bool, // Fn: passed where a plain `fn` is expected, so its captures are checked again once generics are concrete
	widens:   bool, // Var: a collection's unknown element, which a variant settles as its whole union
	taken_apart: bool, // Variant: matched out or written out, which a call that asks what a type is doesn't widen (see `taken_apart` in comptime.odin)
	is_self:  bool, // Param: the type a default's `self` is, which is whatever type took the default and has no name to write: see `declare_default`
	extra:    ^Type_Extra,
}

#assert(size_of(Type) <= 112 || size_of(int) != 8)

type_extra_mut :: proc(t: ^Type) -> ^Type_Extra {
	if t.extra == nil do t.extra = new(Type_Extra)
	return t.extra
}

// A copied type can replace its own bounds, members or capture note.
// As with args and params, the underlying slices are still shared.
type_clone :: proc(t: Type, allocator := context.allocator) -> ^Type {
	out := new_clone(t, allocator)
	if t.extra != nil do out.extra = new_clone(t.extra^, allocator)
	return out
}

type_members :: #force_inline proc(t: ^Type) -> []^Type {
	return t.extra != nil ? t.extra.members : nil
}

type_captured :: #force_inline proc(t: ^Type) -> string {
	return t.extra != nil ? t.extra.captured : ""
}

type_constraints :: #force_inline proc(t: ^Type) -> []^Type {
	return t.extra != nil ? t.extra.constraints : nil
}

Field :: struct {
	name:    string,
	type:    ^Type,
	is_var:  bool,
	default: ^Expr,
}

Variant :: struct {
	name:    string,
	fields:  []Field,
	payload: []^Type,
}

Named_Kind :: enum u8 {
	Record,
	Union,
	Interface,
	Distinct,
	Prim,
	Foreign, // an opaque C pointer
}

Named_Info :: struct {
	name:       string,
	pos:        Pos,
	end:        int,
	kind:       Named_Kind,
	type_decl:  ^Type_Decl,
	iface_decl: ^Interface_Decl,
	is_mutable: bool,
	is_opaque:  bool,
	is_prelude: bool,
	params:     []^Type,
	defaults:   []^Type,
	fields:     []Field,
	variants:   []Variant,
	base:       ^Type, // Distinct
	database:   ^Named_Info, // the engine's `Db`, for a database named by its `schema`, which is one of those
	conforms:   []^Type,
	listed:     []^Type, // Interface: the types its `for` says are one
	asks_marshal: bool, // Interface: it says `: Marshal`, so each of its types says `Marshal`, and a value held as it is written as what it holds: see `declare_wire_of`
	methods:    map[string]^Fn_Info,
	literal_checker: ^Fn_Info, // static check(build.Literal): Result<build.Plan, build.Problems>
	drops:      ^Fn_Info, // Foreign: closes one on its last release; having one makes it a counted object
	consts:     map[string]^Binding,
	pkg:        ^Package,
	is_pub:     bool,
	self_type:  ^Type, // Prim
	resolving:  bool, // an alias being followed, to catch `type A = A`
	is_tuple:   bool,
	method_defaults: map[string]^Fn_Info, // Interface: each method's default body, as a function of the interface's package: see `declare_default`
}

Param_Info :: struct {
	name:        string,
	type:        ^Type,
	has_default: bool,
	comptime:    bool, // what's passed has to be written out
}

Fn_State :: enum u8 {
	Unchecked,
	Checking,
	Done,
}

Fn_Info :: struct {
	pkg:      ^Package,
	library:  string, // "prelude", the library it came from, or nothing
	name:     string,
	owner:    ^Named_Info,
	decl:     ^Fn_Decl,
	tparams:  []^Type,
	tdefaults: []^Type, // parallel to `tparams`: each one's default when a call doesn't give it, or nil
	// A method's view of its type's parameters: the type's own, except one it names again to ask more of, as `fn List.sorted<T: Ord>`
	// does; that one is the `T` of `tparams`. `own_params` reads it.
	owner_params: []^Type,
	params:   []Param_Info,
	ret:      ^Type, // nil until inferred
	ret_said: bool, // its return is what the interface its type says it is says, which leaves it out: see `declare_fn`
	has_self: bool,
	state:    Fn_State,
	// For the code generator.
	self_binding: ^Binding,
	bindings:     []^Binding,
	analyzed:     bool,
	ahead:        bool, // a pass has asked, ahead of lowering it, what its body asks: see `lab_ir_analyze_ahead`
	check_moves:  bool, // whether deciding which values move can affect what `check` reaches
	borrow_state: Fn_State,
	borrows:      []bool, // by parameter, self first: this one is only read, so a caller keeps its reference and lends it
	specialization: ^Specialization, // set when this is what a template was made into for one set of types: see comptime.odin
	// An interface method's default body is a function of the interface's package, with no owner: `default_of` is the interface, and
	// `default_self` its `self`'s type, the first of `tparams`, before the interface's own and the method's own. See `declare_default`.
	default_of:   ^Named_Info,
	default_self: ^Type,
	default_asks: [dynamic]Default_Ask, // what its body asks of `self`'s type beyond the interface, which each type that takes it is asked
	default_taken: map[^Named_Info]^Fn_Info, // what a type the interface lists calls through the interface, as `int` can't be given a method
	// A method a type took from an interface's default, which is in the type's `methods` as one it wrote would be: `taken` is the default,
	// which is what's generated for it, and `taken_as` the interface as the type says it. See `take_defaults`.
	taken:    ^Fn_Info,
	taken_as: ^Type,
	// Its body calls `panicAtCaller` or `callerPlace`, so each call to it says where it is first, and its panics name that place: see `check_about_caller`.
	about_caller: bool,
	asks_mark:    bool, // its body has a `$marked`, so `walk_concrete` comes to it last: see `walk_asking`
	// Where its body makes an interface's value of what's still a type parameter, which is checked for each instance: see `check_instance`.
	boxes: [dynamic]Box_Use,
	// Every value its body makes one of a type that holds an interface's value, which `walk_concrete` makes the tables of: see `note_made_value`.
	made: [dynamic]Box_Use,
}

// A value given where an interface's value goes, with its type and the interface's as the body has them, and the file it's in.
Box_Use :: struct {
	at:       ^Expr,
	from, to: ^Type,
	file:     ^Source_File,
}

// What a default's body gives its `self`'s type to that asks more of it than the interface does, as `json.Value.of(self)` asks that it's
// `Marshal`, or `self < self` that it has an order. It isn't refused where it's written: each type that takes the default is asked.
Default_Ask :: struct {
	type:   ^Type, // what was given, which is or holds the default's `Self`
	bound:  ^Type,
	label:  string, // what asked, as `json.Value.of`, or the operator
	param:  string, // which of its type parameters, or nothing for an operator
	pos:    Pos, // where in the default
	end:    int,
	file:   ^Source_File,
	callee: ^Fn_Info, // for `Marshal`, which is asked only the ways the function it was given to writes or reads: see `wire_ways_for`
	index:  int,
	tparam: ^Type, // the type parameter it was given to, which a `Decimal` can't be if that's divided: see `check_division_use`
	divides: bool, // the default's own `/` on the interface's `T`, which is asked nothing else
	ways:   Wire_Ways, // for what's asked of `Marshal` with no call: see `Bound_Use`
}

t_poison := &Type{kind = .Poison}
t_never := &Type{kind = .Never}
t_void := &Type{kind = .Void}

// Most types asked about are neither a variable nor a union, and are already what they are.
prune :: #force_inline proc(t: ^Type) -> ^Type {
	if t == nil || t.kind != .Set && (t.kind != .Var || t.bound == nil) do return t
	return prune_further(t)
}

// Keep the recursive set check's call frame off the common path.
@(private = "file")
prune_further :: #force_no_inline proc(t: ^Type) -> ^Type {
	t := t
	for t != nil && t.kind == .Var && t.bound != nil do t = t.bound
	// `E | D` in a generic, where `E` turned out to hold a `D`, or to be `D`, or to never fail: a union stays flat whatever its parts become.
	if t != nil && t.kind == .Set && !set_is_flat(t) do return make_set(type_members(t))
	return t
}

@(private = "file")
set_is_flat :: proc(t: ^Type) -> bool {
	for m, i in type_members(t) {
		member := prune(m)
		if member.kind == .Set || member.kind == .Never do return false
		for other in type_members(t)[:i] {
			if types_equal(member, other) do return false
		}
	}
	return true
}

is_int_prim :: proc(p: Prim) -> bool {return p >= .Int && p <= .U64}
is_float_prim :: proc(p: Prim) -> bool {return p == .Float || p == .F32}
// What a number written with a point, as `1.5`, can become.
takes_float_literal :: proc(p: Prim) -> bool {return is_float_prim(p) || p == .Decimal}
// The `decimal` library, whose functions with no body are built in, as the prelude's are.
is_decimal_pkg :: proc(pkg: ^Package) -> bool {return pkg != nil && pkg.lib != nil && pkg.lib.name == "decimal"}

is_decimal :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Prim && t.prim == .Decimal
}

// Whether every value of `from` is exactly a value of `to`. `sloppy fix` writes only these: `int(half)` would turn a compile error into a wrong answer.
converts_exactly :: proc(from, to: Prim) -> bool {
	unsigned :: proc(p: Prim) -> bool {return p >= .U8 && p <= .U64}
	// How many bits of precision a type has: for a float, its mantissa.
	bits :: proc(p: Prim) -> int {
		#partial switch p {
		case .I8, .U8: return 8
		case .I16, .U16: return 16
		case .I32, .U32: return 32
		case .F32: return 24
		case .Float: return 53
		}
		return 64
	}
	if !is_int_prim(from) && !is_float_prim(from) || !is_int_prim(to) && !is_float_prim(to) do return false
	if is_float_prim(from) && is_int_prim(to) do return false
	if is_float_prim(to) do return bits(from) <= bits(to)
	if unsigned(from) == unsigned(to) do return bits(from) <= bits(to)
	return unsigned(from) && bits(from) < bits(to)
}

add_union_names :: proc(names: ^[dynamic]string, t: ^Type) {
	t := prune(t)
	if t.kind == .Set {
		for m in type_members(t) do add_union_names(names, m)
	} else if name := type_name(t); !slice.contains(names[:], name) {
		// `(fn(): A | B) | int`, as without brackets the union would be what the function returns.
		if t.kind == .Fn && prune(t.ret) != nil && prune(t.ret).kind == .Set do name = fmt.tprintf("(%s)", name)
		append(names, name)
	}
}

// Replaces type parameters with what they stand for.
subst :: proc(t: ^Type, from, to: []^Type) -> ^Type {
	t := prune(t)
	if t == nil || len(from) == 0 do return t
	#partial switch t.kind {
	case .Param:
		for f, i in from {
			if f == t do return to[i]
		}
		return t
	case .Named, .Variant:
		if len(t.args) == 0 do return t
		out := type_clone(t^)
		out.args = make([]^Type, len(t.args))
		for a, i in t.args do out.args[i] = subst(a, from, to)
		return out
	case .Fn:
		out := type_clone(t^)
		out.params = make([]^Type, len(t.params))
		for a, i in t.params do out.params[i] = subst(a, from, to)
		out.ret = subst(t.ret, from, to)
		return out
	case .Set:
		out := type_clone(t^)
		type_extra_mut(out).members = make([]^Type, len(type_members(t)))
		for a, i in type_members(t) do type_extra_mut(out).members[i] = subst(a, from, to)
		return out
	}
	return t
}

type_name :: proc(t: ^Type) -> string {
	t := prune(t)
	if t == nil do return "void"
	switch t.kind {
	case .Poison: return "<error>"
	case .Never: return "never"
	case .Void: return "void"
	case .Prim: return t.info.name
	case .Param: return t.name
	case .Var:
		#partial switch t.literal {
		case .Int: return "int"
		case .Float: return "float"
		}
		return "_"
	case .Variant:
		if len(t.info.variants) > t.variant do return fmt.tprintf("%s.%s", named_text(t), t.info.variants[t.variant].name)
		return t.info.name
	case .Named:
		if t.info == option_info && len(t.args) == 1 {
			// `T??` would read as the `??` operator, so one optional inside another says what it is.
			if inner := prune(t.args[0]); inner != nil && inner.kind == .Named && inner.info == option_info do return fmt.tprintf("Option<%s>", type_name(inner))
			// `fn(): int?` returns an optional, and `A | B?` is a union with one, so an optional of either takes brackets.
			if inner := prune(t.args[0]); inner != nil && (inner.kind == .Fn || inner.kind == .Set) do return fmt.tprintf("(%s)?", type_name(inner))
			return fmt.tprintf("%s?", type_name(t.args[0]))
		}
		return named_text(t)
	case .Set:
		// A generic's `E | DbError` can have one inside it, once it's known what `E` is.
		names := make([dynamic]string, context.temp_allocator)
		add_union_names(&names, t)
		return strings.join(names[:], " | ", context.temp_allocator)
	case .Fn:
		b := strings.builder_make(context.temp_allocator)
		if t.mutable do strings.write_string(&b, "mutable ")
		strings.write_string(&b, "fn(")
		for p, i in t.params {
			if i > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, type_name(p))
		}
		strings.write_string(&b, ")")
		if ret := prune(t.ret); ret != nil && ret.kind != .Void {
			strings.write_string(&b, ": ")
			strings.write_string(&b, type_name(ret))
		}
		return strings.to_string(b)
	}
	return "?"
}

// What a type is called in a message: `time.PlainDate`, unless it's the package being checked that declares it.
qualified_name :: proc(info: ^Named_Info) -> string {
	// Each engine has a `Db`, so in a program with both, the name says which engine too.
	if info.pkg != nil && info.pkg.engine != "" && is_sql_pkg(info.pkg) && len(c.sql_engines) > 1 do return fmt.tprintf("%s (%s)", info.name, info.pkg.engine == "sqlite" ? "SQLite" : "PostgreSQL")
	if library := prelude_qualifier(info); library != "" && !(c.pkg != nil && c.pkg.lib != nil && c.pkg.lib.name == library) {
		if pkg := library_loaded(library); pkg != nil do return fmt.tprintf("%s.%s", package_called(pkg), info.name)
		return fmt.tprintf("%s.%s", last_segment(library), info.name)
	}
	if info.pkg == nil || info.pkg == c.pkg || is_sql_pkg(info.pkg) || info.is_prelude do return info.name
	return fmt.tprintf("%s.%s", package_called(info.pkg), info.name)
}

// A type as `sloppy doc` finds it, for a hint that says to run that: by its library's name, as `http.App` where the file says `web.App` and
// `nest/http.Filter` for `std/nest/http`'s, and by its package's path for a project's, whatever the file calls them.
doc_name :: proc(info: ^Named_Info) -> string {
	if library := prelude_qualifier(info); library != "" do return fmt.tprintf("%s.%s", library, info.name)
	if info.pkg == nil || info.pkg == c.pkg || info.pkg == c.root || is_sql_pkg(info.pkg) || info.is_prelude do return info.name
	if info.pkg.lib != nil do return fmt.tprintf("%s.%s", info.pkg.lib.shown_as != "" ? info.pkg.lib.shown_as : info.pkg.lib.name, info.name)
	return fmt.tprintf("%s.%s", info.pkg.path, info.name)
}

// What a message calls a package a type is from: what the package being checked imports it as, as `jobs` for `import std/queue/http as jobs`, and otherwise
// the last part of its path. Where that would read as another package, it's the whole path, as `std/queue/http`: in a package that calls another by
// that name, or, while the whole program is lowered, where another package in it ends in that name too. Not the program's own: it's named
// for its file, as `csv` for `csv.slop`, which nothing writes, so `import std/csv` there is still `csv.Reader`, as it was before.
package_called :: proc(pkg: ^Package) -> string {
	pkg := pkg
	// `httpstatus.Status` is `http.Status`.
	if pkg.lib != nil && pkg.lib.shown_as != "" {
		shown := library_loaded(pkg.lib.shown_as)
		if shown == nil do return pkg.lib.shown_as
		pkg = shown
	}
	if !c.generating && c.pkg != nil && c.pkg.lib == nil {
		called := ""
		for imports in c.pkg.imports {
			for q in imports.qualified do if q.pkg == pkg {
				// Its files call it two things, and the message isn't about either file.
				if called != "" && called != q.name do return import_path(pkg)
				called = q.name
			}
		}
		if called != "" do return called
		for imports in c.pkg.imports {
			for q in imports.qualified do if q.name == pkg.name do return import_path(pkg)
		}
		return pkg.name
	}
	for other in c.packages do if other != pkg && other != c.root && other.name == pkg.name && !(other.lib != nil && other.lib.shown_as != "") do return import_path(pkg)
	return pkg.name
}

// The package of a standard library the program has loaded, or nil.
library_loaded :: proc(name: string) -> ^Package {
	for pkg in c.packages do if pkg.lib != nil && pkg.lib.name == name do return pkg
	return nil
}

// Whether a type is a query's row, named by the compiler from its columns.
is_query_row :: proc(info: ^Named_Info) -> bool {
	return info != nil && info.type_decl != nil && info.type_decl.is_generated && strings.has_prefix(info.name, "Row")
}

@(private = "file")
named_text :: proc(t: ^Type) -> string {
	// A query's row has a name nobody wrote or can write, so what's in it says more.
	if is_query_row(t.info) && len(t.args) == 0 {
		parts := make([dynamic]string, context.temp_allocator)
		for f in t.info.fields do append(&parts, fmt.tprintf("%s: %s", f.name, type_name(f.type)))
		return fmt.tprintf("{{ %s }}", strings.join(parts[:], ", ", context.temp_allocator))
	}
	if len(t.args) == 0 do return qualified_name(t.info)
	b := strings.builder_make(context.temp_allocator)
	if t.info.is_tuple {
		strings.write_string(&b, "(")
		for a, i in t.args {
			if i > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, type_name(a))
		}
		strings.write_string(&b, ")")
		return strings.to_string(b)
	}
	// Result's error type defaults to `Error`, so it's only noise when it is that.
	args := t.args
	if t.info == result_info && len(args) == 2 {
		e := prune(args[1])
		if e.kind == .Var || (e.kind == .Named && e.info == error_info) do args = args[:1]
	}
	strings.write_string(&b, qualified_name(t.info))
	strings.write_string(&b, "<")
	for a, i in args {
		if i > 0 do strings.write_string(&b, ", ")
		strings.write_string(&b, type_name(a))
	}
	strings.write_string(&b, ">")
	return strings.to_string(b)
}

// Whether a name is one the compiler, the prelude or a standard library keeps to itself, as `$marshal` or `sl_json_new`. A program can't
// name these, so nothing offers them: not `sloppy doc`, completion, or "did you mean".
is_internal_name :: proc(name: string) -> bool {
	return is_made_name(name) || strings.has_prefix(name, "sl_")
}

// A name the compiler made, or the prelude's or a standard library's own, which they write `$x`, as only their text can (see `tokenize`). No
// program can write one, so a program's own `__x` is never one of these.
is_made_name :: proc(name: string) -> bool {
	return len(name) > 0 && name[0] == '$'
}

// Words closest to `name`, for "did you mean". Internal names are never offered.
closest_name :: proc(name: string, candidates: []string) -> string {
	best := ""
	// A short name is close to everything, and suggesting `Set` for `self` helps nobody.
	best_distance := len(name) <= 2 ? 1 : (len(name) <= 4 ? 2 : max(2, len(name) / 3) + 1)
	for candidate in candidates {
		if is_internal_name(candidate) do continue
		d := strings.levenshtein_distance(strings.to_lower(name, context.temp_allocator), strings.to_lower(candidate, context.temp_allocator), context.temp_allocator)
		// Candidates can come from a map, in a different order each run, and an editor would see the suggestion change on every check.
		if d < best_distance || (d == best_distance && best != "" && candidate < best) {
			best_distance = d
			best = candidate
		}
	}
	return best
}

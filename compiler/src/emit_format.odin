package sloppy

import "base:runtime"
import "core:fmt"
import "core:strings"

// The code generator writes most of a build's output in thousands of small pieces, and `fmt` does far more for each than needed. These
// handle `%s` and `%d` of strings and integers, `%%`, `{{` and `}}`, and hand anything else to `fmt`, so the output is the same.

sbprintf :: proc(b: ^strings.Builder, format: string, args: ..any) -> string {
	if !write_format(&b.buf, format, args) {
		// Something it doesn't handle: redo all of it the general way.
		fmt.sbprintf(b, format, ..args)
	}
	return strings.to_string(b^)
}

aprintf :: proc(format: string, args: ..any) -> string {
	return formatted(format, args, context.allocator)
}

tprintf :: proc(format: string, args: ..any) -> string {
	return formatted(format, args, context.temp_allocator)
}

// Most calls format short strings in the batch arena. Reserve those bytes
// directly, keeping the builder growable in case fmt needs more.
@(private = "file")
formatted :: proc(format: string, args: []any, allocator: runtime.Allocator) -> string {
	n := length_of(format, args)
	if allocator.procedure == bump_allocator(nil).procedure && n > 0 {
		if bytes, err := bump_alloc((^Bump)(allocator.data), n, 1, false); err == nil {
			b := strings.builder_from_bytes(bytes)
			(^runtime.Raw_Dynamic_Array)(&b.buf).allocator = allocator
			result := sbprintf(&b, format, ..args)
			bump_trim_last((^Bump)(allocator.data), raw_data(result), len(result))
			return result
		}
	}
	b := strings.builder_make(0, n, allocator)
	return sbprintf(&b, format, ..args)
}

// About how long the text will be, so its builder is made once at that size rather than grown from nothing: a number counts as 20.
@(private = "file")
length_of :: proc(format: string, args: []any) -> int {
	n := len(format)
	for arg in args {
		if s, ok := arg.(string); ok do n += len(s)
		else do n += 20
	}
	return n
}

// False, with nothing written, for anything `fmt` must handle.
@(private = "file")
write_format :: proc(buf: ^[dynamic]u8, format: string, args: []any) -> bool #no_bounds_check {
	start := len(buf)
	next := 0
	i := 0
	for i < len(format) {
		from := i
		for i < len(format) && format[i] != '%' && format[i] != '{' && format[i] != '}' do i += 1
		if i != from do put(buf, format[from:i])
		if i == len(format) do break
		if i + 1 == len(format) do return give_up(buf, start)
		ch, verb := format[i], format[i + 1]
		i += 2
		switch {
		case ch != '%':
			if verb != ch do return give_up(buf, start)
			put(buf, format[i - 1:i])
		case verb == '%':
			put(buf, "%")
		case (verb == 's' || verb == 'd') && next < len(args):
			if verb == 's' {
				s, ok := args[next].(string)
				if !ok do return give_up(buf, start)
				put(buf, s)
			} else if !write_number(buf, args[next]) do return give_up(buf, start)
			next += 1
		case:
			return give_up(buf, start)
		}
	}
	// Arguments left over: `fmt` reports those.
	return next == len(args) || give_up(buf, start)
}

// Appends without the extra work `append` does in a debug build. What it reserves isn't zeroed, as it's written before it's read: nothing
// reads a builder past its length, and `resize` zeroes what it uncovers.
@(private = "file")
put :: proc(buf: ^[dynamic]u8, s: string) #no_bounds_check {
	n := len(buf)
	if n + len(s) > cap(buf) do non_zero_reserve(buf, max(2 * cap(buf), n + len(s), 64))
	(^runtime.Raw_Dynamic_Array)(buf).len = n + len(s)
	copy(buf[n:], s)
}

@(private = "file")
give_up :: proc(buf: ^[dynamic]u8, start: int) -> bool {
	resize(buf, start)
	return false
}

@(private = "file")
write_number :: proc(buf: ^[dynamic]u8, arg: any) -> bool {
	signed: i64
	n: u64
	switch v in arg {
	case int: signed = i64(v)
	case i64: signed = v
	case i32: signed = i64(v)
	case i16: signed = i64(v)
	case i8: signed = i64(v)
	case uint: n = u64(v)
	case u64: n = v
	case u32: n = u64(v)
	case u16: n = u64(v)
	case u8: n = u64(v)
	case: return false
	}
	negative := signed < 0
	// Two's complement, so the most negative number comes out right too.
	if signed != 0 do n = negative ? ~u64(signed) + 1 : u64(signed)
	digits: [24]u8
	at := len(digits)
	for {
		at -= 1
		digits[at] = '0' + u8(n % 10)
		n /= 10
		if n == 0 do break
	}
	if negative {
		at -= 1
		digits[at] = '-'
	}
	put(buf, string(digits[at:]))
	return true
}

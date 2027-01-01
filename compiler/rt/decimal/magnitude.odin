package decimal

import "core:slice"

import "../core"

// Whole numbers without a sign, of any length, for a `Decimal` past 34 digits: limbs of base 10^9, the least first, where a length leaves out zeros at the top.
//
// What works one out writes it at the start of `r`, which has to have the room that's said, and gives that much of it back.

@(private)
LIMB :: 1_000_000_000

@(private = "file", rodata)
pow10 := [10]u32{1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000}

@(private)
trimmed :: proc "contextless" (a: []u32) -> []u32 {
	n := len(a)
	for n > 0 && a[n - 1] == 0 do n -= 1
	return a[:n]
}

// A 128-bit division is a call, so it's only used to get under 64 bits, and takes two limbs at a time. `r` has room for 5.
@(private)
magnitude :: proc "contextless" (r: []u32, c: u128) -> []u32 {
	c, n := c, 0
	for c >> 64 != 0 {
		q := c / (LIMB * LIMB)
		two := u64(c - q * (LIMB * LIMB))
		r[n], r[n + 1] = u32(two % LIMB), u32(two / LIMB)
		c, n = q, n + 2
	}
	for small := u64(c); small != 0; small /= LIMB {
		r[n] = u32(small % LIMB)
		n += 1
	}
	return r[:n]
}

// Of at most 34 digits.
@(private)
small_number :: proc "contextless" (a: []u32) -> (c: u128) {
	#reverse for limb in a do c = c * LIMB + u128(limb)
	return
}

@(private)
digit_count :: proc "contextless" (a: []u32) -> int {
	if len(a) == 0 do return 0
	k := 1
	for k < 9 && a[len(a) - 1] >= pow10[k] do k += 1
	return (len(a) - 1) * 9 + k
}

@(private)
compared :: proc "contextless" (a, b: []u32) -> int {
	if len(a) != len(b) do return len(a) < len(b) ? -1 : 1
	#reverse for limb, i in a do if limb != b[i] do return limb < b[i] ? -1 : 1
	return 0
}

// a + b, with room for one more limb than the longer has.
@(private)
sum_of :: proc "contextless" (r, a, b: []u32) -> []u32 {
	a, b := a, b
	if len(a) < len(b) do a, b = b, a
	carry := u32(0)
	for limb, i in a {
		s := limb + (i < len(b) ? b[i] : 0) + carry
		carry = u32(s >= LIMB)
		r[i] = carry != 0 ? s - LIMB : s
	}
	r[len(a)] = carry
	return trimmed(r[:len(a) + 1])
}

// a - b, where a >= b. `r` can be `a`.
@(private)
difference_of :: proc "contextless" (r, a, b: []u32) -> []u32 {
	borrow := i64(0)
	for limb, i in a {
		t := i64(limb) - (i < len(b) ? i64(b[i]) : 0) - borrow
		borrow = i64(t < 0)
		r[i] = u32(t < 0 ? t + LIMB : t)
	}
	return trimmed(r[:len(a)])
}

// The first `n` limbs of `q` and 1, with room for one more.
@(private)
one_more :: proc "contextless" (q: []u32, n: int) -> []u32 {
	for &limb in q[:n] {
		limb += 1
		if limb < LIMB do return q[:n]
		limb = 0
	}
	q[n] = 1
	return q[:n + 1]
}

@(private)
scaled_room :: #force_inline proc "contextless" (a: []u32, k: int) -> int {return len(a) + k / 9 + 2}

// a * 10^k, with the room `scaled_room` says.
@(private)
scaled_up :: proc "contextless" (r, a: []u32, k: int) -> []u32 {
	if len(a) == 0 do return nil
	whole, by, carry := k / 9, u64(pow10[k % 9]), u64(0)
	slice.zero(r[:whole])
	above := r[whole:]
	for limb, i in a {
		p := u64(limb) * by + carry
		above[i] = u32(p % LIMB)
		carry = p / LIMB
	}
	above[len(a)] = u32(carry)
	return trimmed(r[:whole + len(a) + 1])
}

// r += x, from r's start, where the sum fits.
@(private = "file")
add_into :: proc "contextless" (r, x: []u32) {
	carry := u32(0)
	for limb, i in x {
		s := r[i] + limb + carry
		carry = u32(s >= LIMB)
		r[i] = carry != 0 ? s - LIMB : s
	}
	for i := len(x); carry != 0 && i < len(r); i += 1 {
		r[i] += 1
		carry = u32(r[i] == LIMB)
		if carry != 0 do r[i] = 0
	}
}

// Past this many limbs on the shorter side, which is 360 digits, a product is split in Karatsuba's way. Below it, schoolbook's fewer steps win.
@(private = "file")
KARATSUBA :: 40

// a * b, all len(a) + len(b) limbs of it, where neither is empty and `r` isn't either. Schoolbook for short ones: each step stays under 2^64, as a limb's product is
// under 10^18. Past KARATSUBA, three products of halves in place of four, so 73727 digits squared takes about a tenth as long.
@(private)
product_of :: proc "contextless" (r, a, b: []u32) {
	a, b := a, b
	if len(a) < len(b) do a, b = b, a
	if len(b) == 1 { // as by a quantity: one pass, with nothing to clear first
		add_row(r, a, b[0], false)
		return
	}
	if len(b) < KARATSUBA {
		slice.zero(r[:len(a) + len(b)])
		for by, j in b do if by != 0 do add_row(r[j:], a, by, true)
		return
	}
	if len(a) >= 2 * len(b) { // `a` a piece as long as `b` at a time
		slice.zero(r[:len(a) + len(b)])
		piece := core.space(u32, 2 * len(b))
		defer core.give_back(piece)
		for at := 0; at < len(a); at += len(b) {
			n := min(len(a) - at, len(b))
			product_of(piece, a[at:][:n], b)
			add_into(r[at:len(a) + len(b)], piece[:n + len(b)])
		}
		return
	}
	// a = a1 * B^m + a0 and b = b1 * B^m + b0, where b1 has at least one limb, as b is longer than half of a. Then a * b is z2 * B^2m + z1 * B^m + z0, with
	// z0 = a0 * b0, z2 = a1 * b1, and z1 = (a0 + a1)(b0 + b1) - z0 - z2.
	m := len(a) / 2
	z0, z2 := r[:2 * m], r[2 * m:len(a) + len(b)]
	product_of(z0, a[:m], b[:m])
	product_of(z2, a[m:], b[m:])
	room_a, room_b := core.space(u32, len(a) - m + 1), core.space(u32, max(len(b) - m, m) + 1)
	defer core.give_back(room_a)
	defer core.give_back(room_b)
	sa, sb := sum_of(room_a, a[:m], a[m:]), sum_of(room_b, b[:m], b[m:])
	if len(sa) == 0 || len(sb) == 0 do return
	room := core.space(u32, len(sa) + len(sb))
	defer core.give_back(room)
	product_of(room, sa, sb)
	z1 := difference_of(room, trimmed(room), trimmed(z0))
	z1 = difference_of(room, z1, trimmed(z2))
	add_into(r[m:len(a) + len(b)], z1)
}

// a * by, and what's in `r` if that's to be added. The limb after a's last is only written.
@(private = "file")
add_row :: #force_inline proc "contextless" (r, a: []u32, by: u32, $ADD: bool) {
	row, carry := r[:len(a) + 1], u64(0)
	#no_bounds_check for limb, i in a {
		t := u64(by) * u64(limb) + carry
		when ADD do t += u64(row[i])
		carry = t / LIMB
		row[i] = u32(t - carry * LIMB)
	}
	row[len(a)] = u32(carry)
}

// a / b and a % b, by Knuth's algorithm D in base 10^9. `b` isn't zero. `q` has room for len(a) - len(b) + 1 limbs, and `r` for as many as the longer has.
@(private)
divided_by :: proc "contextless" (q, r, a, b: []u32) -> (quotient, rest: []u32) {
	if compared(a, b) < 0 {
		copy(r, a)
		return nil, r[:len(a)]
	}
	if len(b) == 1 {
		by, left := u64(b[0]), u64(0)
		#reverse for limb, i in a {
			now := left * LIMB + u64(limb)
			q[i] = u32(now / by)
			left = now % by
		}
		r[0] = u32(left)
		return trimmed(q[:len(a)]), trimmed(r[:1])
	}
	// Both times f, so the divisor's top limb is at least half the base, which keeps each guess at most two too big.
	n := len(b)
	f := u32(LIMB / (u64(b[n - 1]) + 1))
	u, v := core.space(u32, len(a) + 1), core.space(u32, n + 1)
	defer core.give_back(u)
	defer core.give_back(v)
	add_row(u, a, f, false)
	add_row(v, b, f, false) // which leaves nothing for its last limb
	top, next := u64(v[n - 1]), u64(v[n - 2])
	for j := len(a) - n; j >= 0; j -= 1 {
		at := u[j:][:n + 1]
		now := u64(at[n]) * LIMB + u64(at[n - 1])
		guess, left := now / top, now % top
		for guess >= LIMB || guess * next > left * LIMB + u64(at[n - 2]) {
			guess -= 1
			left += top
			if left >= LIMB do break
		}
		// at -= guess * v
		carry, borrow := u64(0), i64(0)
		for limb, i in v[:n] {
			p := guess * u64(limb) + carry
			carry = p / LIMB
			t := i64(at[i]) - i64(p - carry * LIMB) - borrow
			borrow = i64(t < 0)
			at[i] = u32(t < 0 ? t + LIMB : t)
		}
		last := i64(at[n]) - i64(carry) - borrow
		if last < 0 { // one too many, so `v` is added back
			guess -= 1
			c := u32(0)
			for limb, i in v[:n] {
				s := at[i] + limb + c
				c = u32(s >= LIMB)
				at[i] = c != 0 ? s - LIMB : s
			}
			last += i64(c)
		}
		at[n] = u32(last)
		q[j] = u32(guess)
	}
	// The remainder is what's left of u, divided by f again, which is exact.
	left := u64(0)
	#reverse for limb, i in u[:n] {
		now := left * LIMB + u64(limb)
		r[i] = u32(now / u64(f))
		left = now % u64(f)
	}
	return trimmed(q[:len(a) - n + 1]), trimmed(r[:n])
}

// a / 10^k, with how the k digits that are cut off compare with half of 10^k (-1, 0 or 1), and whether any of them wasn't 0. `q` has as much room as a has limbs,
// and isn't `a`.
@(private)
cut_down :: proc "contextless" (q, a: []u32, k: int) -> (left: []u32, half: int, cut: bool) {
	if k == 0 do return q[:copy(q, a)], -1, false
	// The first digit that's cut off, and whether any after it isn't 0.
	at, place := (k - 1) / 9, pow10[(k - 1) % 9]
	first, more := u32(0), false
	if at < len(a) do first, more = a[at] / place % 10, a[at] % place != 0
	for limb in a[:min(at, len(a))] do more ||= limb != 0
	half = first > 5 || first == 5 && more ? 1 : first == 5 ? 0 : -1
	cut = first != 0 || more
	whole := k / 9
	if whole >= len(a) do return nil, half, cut
	by, rest := u64(pow10[k % 9]), u64(0)
	#reverse for limb, i in a[whole:] {
		now := rest * LIMB + u64(limb)
		q[i] = u32(now / by)
		rest = now % by
	}
	return trimmed(q[:len(a) - whole]), half, cut
}

// How many of the lowest digits are 0, of one that isn't.
@(private)
zeros_at_end :: proc "contextless" (a: []u32) -> (zeros: int) {
	for limb in a {
		if limb == 0 {
			zeros += 9
			continue
		}
		for x := limb; x % 10 == 0; x /= 10 do zeros += 1
		break
	}
	return
}

// The digits, most significant first, with room for 9 for each limb: "0" for zero, which takes 1.
@(private)
text_of :: proc "contextless" (r: []u8, a: []u32) -> []u8 {
	if len(a) == 0 {
		r[0] = '0'
		return r[:1]
	}
	n := digit_count(a)
	end := n
	for limb in a {
		x := limb
		for i := end - 1; i >= max(end - 9, 0); i -= 1 {
			r[i] = '0' + u8(x % 10)
			x /= 10
		}
		end -= 9
	}
	return r[:n]
}

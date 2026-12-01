#+vet unused shadowing style explicit-allocators
package arbiter

import "base:intrinsics"
import "core:math/fixed"

/*
The single numeric type of the simulation: Q48.16 fixed point.

- Arithmetic saturates instead of wrapping.
- `number_mul` and `number_div` round toward −∞ (pinned by tests).
- Division by zero returns 0.

Rounding is `core:math/fixed`'s `floor`, `ceil` and `round` (half rounds up, toward +∞).
`fixed.floor` was once wrong for negative whole numbers; `test_core_fixed_floor_negative`
guards it.
*/
NUMBER_FRACTION_BITS :: 16
Number :: distinct fixed.Fixed(i64, NUMBER_FRACTION_BITS)

@(private="file") ONE       :: i64(1) << NUMBER_FRACTION_BITS
@(private="file") INT_LIMIT :: max(i64) >> NUMBER_FRACTION_BITS

Storage_Kind :: enum u8 {
	Integral,   // plain i32, rounded on store
	Fractional, // Q16.16 in an i32
}

Rounding :: enum u8 {
	Floor,
	Ceil,
	Nearest, // ties toward +∞
}

// MARK: construction and conversion

num :: proc "contextless" (#any_int value: i64) -> Number {
	return Number{i = clamp(value, -INT_LIMIT - 1, INT_LIMIT) << NUMBER_FRACTION_BITS}
}

// Exact rational, rounded toward −∞. Used for literals such as `1.5` (3/2) and `50%` (50/100).
num_ratio :: proc "contextless" (numerator, denominator: i64) -> Number {
	n, _ := number_from_ratio(i128(numerator), i128(denominator))
	return n
}

// Exact rational rounded toward −∞; `ok` is false on division by zero or if the
// result does not fit (it is then saturated).
@(private="package")
number_from_ratio :: proc "contextless" (numerator, denominator: i128) -> (n: Number, ok: bool) {
	if denominator == 0 {
		return {}, false
	}
	scaled := numerator << NUMBER_FRACTION_BITS
	q := scaled / denominator
	if scaled % denominator != 0 && (scaled < 0) != (denominator < 0) {
		q -= 1
	}
	if q > i128(max(i64)) {
		return Number{i = max(i64)}, false
	}
	if q < i128(min(i64)) {
		return Number{i = min(i64)}, false
	}
	return Number{i = i64(q)}, true
}

// Tooling and display only. Never use floats in simulation code.
num_from_f64 :: proc "contextless" (value: f64) -> (n: Number) {
	fixed.init_from_f64(&n, value)
	return
}

to_f64 :: proc "contextless" (n: Number) -> f64 {
	return fixed.to_f64(n)
}

to_f32 :: proc "contextless" (n: Number) -> f32 {
	return f32(fixed.to_f64(n))
}

to_int :: proc "contextless" (n: Number) -> i64 {
	return number_floor(n)
}

number_floor :: proc "contextless" (n: Number) -> i64 {
	return fixed.floor(n)
}

number_ceil :: proc "contextless" (n: Number) -> i64 {
	return fixed.ceil(n)
}

number_round :: proc "contextless" (n: Number, rounding: Rounding) -> i64 {
	switch rounding {
	case .Floor:
		return number_floor(n)
	case .Ceil:
		return number_ceil(n)
	case .Nearest:
		return fixed.round(n)
	}
	return number_floor(n)
}

// MARK: arithmetic

number_add :: proc "contextless" (a, b: Number) -> Number {
	r, overflow := intrinsics.overflow_add(a.i, b.i)
	if overflow {
		return Number{i = b.i > 0 ? max(i64) : min(i64)}
	}
	return Number{i = r}
}

number_sub :: proc "contextless" (a, b: Number) -> Number {
	r, overflow := intrinsics.overflow_sub(a.i, b.i)
	if overflow {
		return Number{i = b.i < 0 ? max(i64) : min(i64)}
	}
	return Number{i = r}
}

number_neg :: proc "contextless" (a: Number) -> Number {
	if a.i == min(i64) {
		return Number{i = max(i64)}
	}
	return Number{i = -a.i}
}

number_mul :: proc "contextless" (a, b: Number) -> Number {
	return fixed.mul_sat(a, b)
}

// Floor division (toward −∞), saturating; x / 0 = 0. Both paths compute the same exact floor
// quotient: 64-bit when the scaled numerator fits (every realistic game value), 128-bit otherwise.
number_div :: proc "contextless" (a, b: Number) -> Number {
	if b.i == 0 {
		return {}
	}
	FAST_LIMIT :: i64(1) << (62 - NUMBER_FRACTION_BITS) // a.i << 16 stays within i64
	if a.i > -FAST_LIMIT && a.i < FAST_LIMIT {
		n := a.i << NUMBER_FRACTION_BITS
		q := n / b.i
		if n % b.i != 0 && (n < 0) != (b.i < 0) {
			q -= 1
		}
		return Number{i = q} // |q| <= |n| < 2^62: no overflow
	}
	n, _ := number_from_ratio(i128(a.i), i128(b.i))
	return n
}

// MARK: storage

// Converts a VM number to its 4-byte storage form. `clamped` reports an i32 overflow.
to_storage :: proc "contextless" (n: Number, kind: Storage_Kind, rounding: Rounding) -> (stored: i32, clamped: bool) {
	v: i64
	switch kind {
	case .Integral:
		v = number_round(n, rounding)
	case .Fractional:
		v = n.i // Q48.16 → Q16.16: same fraction bits, only the range shrinks
	}
	if v > i64(max(i32)) {
		return max(i32), true
	}
	if v < i64(min(i32)) {
		return min(i32), true
	}
	return i32(v), false
}

from_storage :: proc "contextless" (stored: i32, kind: Storage_Kind) -> Number {
	switch kind {
	case .Integral:
		return num(stored)
	case .Fractional:
		return Number{i = i64(stored)}
	}
	return {}
}

/*
Division by a constant (P12c, lever f): a multiply-high and a shift instead of a 64-bit `idiv`,
exactly `number_div`'s floor quotient. For the divisor's magnitude d < 2^62, with
l = ceil(log2 d) and m = ceil(2^(63+l) / d) (it fits 64 bits), Granlund and Montgomery (1994,
theorem 4.2) give floor(x·m / 2^(63+l)) = floor(x / d) for every 0 <= x < 2^63, since
m·d - 2^(63+l) < d <= 2^l. The scaled numerator n = a << 16 is below 2^62 in magnitude on
`number_div`'s fast path, so a negative n uses floor(n / d) = -floor((-n + d - 1) / d), still
below 2^63; a negative divisor flips the numerator's sign. Outside that range, and for a zero
divisor, `number_div` itself runs. `test_div_magic_matches_number_div` checks it against
`number_div` on edges and millions of random pairs.
*/
Div_Magic :: struct {
	m:     u64,
	d:     u64, // |divisor|
	shift: u8,  // 63 + l
	neg:   bool, // the divisor is negative
}

DIV_MAGIC_LIMIT :: i64(1) << 62

// The magic of divisor `b`; false when it has none (0, or |b| >= 2^62).
div_magic :: proc "contextless" (b: Number) -> (mg: Div_Magic, ok: bool) {
	if b.i == 0 || b.i <= -DIV_MAGIC_LIMIT || b.i >= DIV_MAGIC_LIMIT {
		return
	}
	d := u64(b.i < 0 ? -b.i : b.i)
	l := u64(0)
	for (u64(1) << l) < d {
		l += 1
	}
	shift := 63 + l
	m := (u128(1) << shift + u128(d) - 1) / u128(d) // ceil(2^shift / d)
	return Div_Magic{m = u64(m), d = d, shift = u8(shift), neg = b.i < 0}, true
}

number_div_magic :: #force_inline proc "contextless" (a: Number, b: Number, mg: Div_Magic) -> Number {
	FAST_LIMIT :: i64(1) << (62 - NUMBER_FRACTION_BITS)
	if a.i <= -FAST_LIMIT || a.i >= FAST_LIMIT {
		return number_div(a, b)
	}
	n := a.i << NUMBER_FRACTION_BITS
	if mg.neg {
		n = -n
	}
	if n >= 0 {
		return Number{i = i64((u128(u64(n)) * u128(mg.m)) >> mg.shift)}
	}
	x := u64(-n) + mg.d - 1
	return Number{i = -i64((u128(x) * u128(mg.m)) >> mg.shift)}
}

// The magic as three VM constants: the divisor, m, and the shift with the sign (Divm's operands).
@(private="package")
div_magic_consts :: proc "contextless" (b: Number, mg: Div_Magic) -> [3]Value {
	return {Value{num = b}, Value{raw = mg.m}, Value{raw = u64(mg.shift) | (mg.neg ? 1 << 8 : 0)}}
}

@(private="package")
div_magic_from_consts :: #force_inline proc "contextless" (k: [^]Value) -> Div_Magic {
	b := k[0].num.i
	return Div_Magic{m = k[1].raw, d = u64(b < 0 ? -b : b), shift = u8(k[2].raw), neg = k[2].raw & (1 << 8) != 0}
}

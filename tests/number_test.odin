package arbiter_tests

import "core:math/fixed"
import "core:testing"
import arb "../arbiter"

ULP :: arb.Number{i = 1}

@(private="file")
n :: proc(x: f64) -> arb.Number {
	return arb.num_from_f64(x)
}

@(test)
test_num_roundtrip :: proc(t: ^testing.T) {
	for v in ([]i64{0, 1, -1, 7, -7, 1 << 40, -(1 << 40)}) {
		testing.expect_value(t, arb.to_int(arb.num(v)), v)
	}
	// Saturates instead of overflowing the Q48.16 range.
	testing.expect_value(t, arb.num(max(i64)).i, max(i64) >> 16 << 16)
	testing.expect_value(t, arb.num(min(i64)).i, min(i64))
}

@(test)
test_num_ratio :: proc(t: ^testing.T) {
	testing.expect_value(t, arb.num_ratio(3, 2), n(1.5))
	testing.expect_value(t, arb.num_ratio(50, 100), n(0.5))
	testing.expect_value(t, arb.num_ratio(-3, 2), n(-1.5))
	// Inexact ratios round toward −∞.
	testing.expect_value(t, arb.num_ratio(1, 3).i, 21845)
	testing.expect_value(t, arb.num_ratio(-1, 3).i, -21846)
	testing.expect_value(t, arb.num_ratio(1, -3).i, -21846)
	testing.expect_value(t, arb.num_ratio(5, 0).i, 0)
}

@(test)
test_rounding :: proc(t: ^testing.T) {
	Case :: struct { x: f64, floor, ceil, nearest: i64 }
	cases := []Case{
		{ 0,     0,  0,  0},
		{ 1,     1,  1,  1},
		{-1,    -1, -1, -1},
		{-2,    -2, -2, -2},
		{ 1.25,  1,  2,  1},
		{ 1.5,   1,  2,  2},
		{ 2.5,   2,  3,  3},
		{-0.5,  -1,  0,  0},
		{-1.25, -2, -1, -1},
		{-1.5,  -2, -1, -1},
		{-1.75, -2, -1, -2},
	}
	for c in cases {
		x := n(c.x)
		testing.expectf(t, arb.number_round(x, .Floor)   == c.floor,   "floor(%v)", c.x)
		testing.expectf(t, arb.number_round(x, .Ceil)    == c.ceil,    "ceil(%v)", c.x)
		testing.expectf(t, arb.number_round(x, .Nearest) == c.nearest, "nearest(%v)", c.x)
	}
}

// Rounding uses `core:math/fixed`, whose `floor` once returned -2 for -1.0. Guards against a
// regression upstream.
@(test)
test_core_fixed_floor_negative :: proc(t: ^testing.T) {
	minus_one: fixed.Fixed16_16
	fixed.init_from_f64(&minus_one, -1)
	testing.expect_value(t, fixed.floor(minus_one), -1)
	minus_half: fixed.Fixed16_16
	fixed.init_from_f64(&minus_half, -0.5)
	testing.expect_value(t, fixed.floor(minus_half), -1)
	testing.expect_value(t, fixed.ceil(minus_one), -1)
	testing.expect_value(t, fixed.ceil(minus_half), 0)
	testing.expect_value(t, fixed.round(minus_half), 0) // half rounds up
	minus_one_half: fixed.Fixed16_16
	fixed.init_from_f64(&minus_one_half, -1.5)
	testing.expect_value(t, fixed.round(minus_one_half), -1)
}

@(test)
test_mul_div_round_toward_negative_infinity :: proc(t: ^testing.T) {
	half := n(0.5)
	testing.expect_value(t, arb.number_mul(ULP, half).i, 0)
	testing.expect_value(t, arb.number_mul(arb.Number{i = -1}, half).i, -1)
	testing.expect_value(t, arb.number_mul(arb.Number{i = -3}, half).i, -2)

	three := arb.num(3)
	testing.expect_value(t, arb.number_div(ULP, three).i, 0)
	testing.expect_value(t, arb.number_div(arb.Number{i = -1}, three).i, -1)
	testing.expect_value(t, arb.number_div(arb.Number{i = -2}, three).i, -1)

	testing.expect_value(t, arb.number_mul(n(2.5), n(-4)), arb.num(-10))
	testing.expect_value(t, arb.number_div(arb.num(7), arb.num(2)), n(3.5))
}

@(test)
test_saturation :: proc(t: ^testing.T) {
	big := arb.Number{i = max(i64) - 10}
	small := arb.Number{i = min(i64) + 10}
	testing.expect_value(t, arb.number_add(big, arb.num(1)).i, max(i64))
	testing.expect_value(t, arb.number_add(small, arb.num(-1)).i, min(i64))
	testing.expect_value(t, arb.number_sub(small, arb.num(1)).i, min(i64))
	testing.expect_value(t, arb.number_sub(big, arb.num(-1)).i, max(i64))
	testing.expect_value(t, arb.number_neg(arb.Number{i = min(i64)}).i, max(i64))
	testing.expect_value(t, arb.number_mul(big, arb.num(4)).i, max(i64))
	testing.expect_value(t, arb.number_mul(big, arb.num(-4)).i, min(i64))
	testing.expect_value(t, arb.number_div(arb.num(5), arb.Number{}).i, 0)
}

@(test)
test_storage :: proc(t: ^testing.T) {
	stored, clamped := arb.to_storage(n(2.5), .Integral, .Floor)
	testing.expect_value(t, stored, 2)
	testing.expect(t, !clamped)
	stored, _ = arb.to_storage(n(2.5), .Integral, .Ceil)
	testing.expect_value(t, stored, 3)
	stored, _ = arb.to_storage(n(-2.5), .Integral, .Nearest)
	testing.expect_value(t, stored, -2)
	testing.expect_value(t, arb.from_storage(42, .Integral), arb.num(42))

	for x in ([]f64{0, 1.5, -1.5, 0.25, 32767.5, -32768}) {
		s, c := arb.to_storage(n(x), .Fractional, .Floor)
		testing.expectf(t, !c, "fractional %v should fit", x)
		testing.expect_value(t, arb.from_storage(s, .Fractional), n(x))
	}

	stored, clamped = arb.to_storage(arb.num(1 << 40), .Integral, .Floor)
	testing.expect_value(t, stored, max(i32))
	testing.expect(t, clamped)
	stored, clamped = arb.to_storage(arb.num(40000), .Fractional, .Floor)
	testing.expect_value(t, stored, max(i32))
	testing.expect(t, clamped)
	stored, clamped = arb.to_storage(arb.num(-40000), .Fractional, .Floor)
	testing.expect_value(t, stored, min(i32))
	testing.expect(t, clamped)
}

// number_div has a 64-bit fast path: it must give exactly what fixed.div_sat gave before
// (floor division) for every input, including around the fast-path boundary.
@(test)
test_div_fast_path_matches_reference :: proc(t: ^testing.T) {
	r: arb.Rng
	arb.rng_seed(&r, 4242)
	LIMIT :: i64(1) << 46
	edges := []i64{0, 1, -1, 2, -2, 65536, -65536, LIMIT - 1, LIMIT, LIMIT + 1, -LIMIT + 1, -LIMIT, -LIMIT - 1,
		max(i64) >> 8, min(i64) >> 8, 3, -3, 7, -7, 100 << 16, -(100 << 16)}
	mismatches := 0
	check :: proc(t: ^testing.T, a, b: i64, mismatches: ^int) {
		if b == 0 {
			return
		}
		got := arb.number_div(arb.Number{i = a}, arb.Number{i = b})
		want := fixed.div_sat(arb.Number{i = a}, arb.Number{i = b})
		if got != want && mismatches^ < 5 {
			testing.expectf(t, false, "%d / %d: got %d, want %d", a, b, got.i, want.i)
			mismatches^ += 1
		}
	}
	for a in edges {
		for b in edges {
			check(t, a, b, &mismatches)
		}
	}
	for _ in 0 ..< 1_000_000 {
		bits := arb.rng_range(&r, 0, 62)
		a := arb.rng_range(&r, -(i64(1) << u64(bits)), i64(1) << u64(bits))
		bbits := arb.rng_range(&r, 0, 40)
		b := arb.rng_range(&r, -(i64(1) << u64(bbits)), i64(1) << u64(bbits))
		check(t, a, b, &mismatches)
	}
	// Saturation at the extremes still holds (slow path).
	testing.expect_value(t, arb.number_div(arb.Number{i = max(i64)}, arb.Number{i = 1}).i, max(i64))
	testing.expect_value(t, arb.number_div(arb.Number{i = min(i64)}, arb.Number{i = 1}).i, min(i64))
}

// Lever f: Divm's multiply-high gives exactly number_div's quotient, for every divisor with a
// magic and every dividend (out of the fast range it falls back to number_div itself).
@(test)
test_div_magic_matches_number_div :: proc(t: ^testing.T) {
	r: arb.Rng
	arb.rng_seed(&r, 777)
	LIMIT :: i64(1) << 46 // number_div's fast path: |a| < 2^46
	mismatches := 0
	check :: proc(t: ^testing.T, a, b: i64, mismatches: ^int) {
		mg, ok := arb.div_magic(arb.Number{i = b})
		if !ok {
			return
		}
		got := arb.number_div_magic(arb.Number{i = a}, arb.Number{i = b}, mg)
		want := arb.number_div(arb.Number{i = a}, arb.Number{i = b})
		if got != want {
			if mismatches^ < 5 {
				testing.expectf(t, false, "%d / %d: magic %d, number_div %d", a, b, got.i, want.i)
			}
			mismatches^ += 1
		}
	}
	divisors := make([dynamic]i64, context.temp_allocator)
	for d in i64(1) ..= 2000 {
		append(&divisors, d, -d, d << 16, -(d << 16))
	}
	for k in u64(0) ..< 62 {
		p := i64(1) << k
		append(&divisors, p, p - 1, p + 1, -p, -(p - 1), -(p + 1))
	}
	append(&divisors, (i64(1) << 62) - 1, -((i64(1) << 62) - 1), 100 << 16, 3 << 15, 6553, 655360000)
	dividends := []i64{0, 1, -1, 2, -2, 65535, 65536, -65536, LIMIT - 1, -(LIMIT - 1), LIMIT, -LIMIT, LIMIT + 1,
		max(i64), min(i64), max(i64) >> 8, min(i64) >> 8, 100 << 16, -(100 << 16), 7 << 16 + 3}
	for b in divisors {
		for a in dividends {
			check(t, a, b, &mismatches)
		}
		// Around multiples of the divisor, where floor and rounding differ.
		for k in i64(-3) ..= 3 {
			for off in i64(-1) ..= 1 {
				n := (k * b + off) // the scaled numerator; a = n >> 16 only reaches exact multiples when b's low bits are 0
				check(t, n >> 16, b, &mismatches)
				check(t, (k * (b >> 16 if b >> 16 != 0 else 1)) + off, b, &mismatches)
			}
		}
	}
	for _ in 0 ..< 1_000_000 {
		bits := arb.rng_range(&r, 0, 47)
		a := arb.rng_range(&r, -(i64(1) << u64(bits)), i64(1) << u64(bits))
		bbits := arb.rng_range(&r, 0, 61)
		b := arb.rng_range(&r, -(i64(1) << u64(bbits)), i64(1) << u64(bbits))
		check(t, a, b, &mismatches)
	}
	testing.expectf(t, mismatches == 0, "%d mismatches", mismatches)
}

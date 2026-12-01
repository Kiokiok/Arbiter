package arbiter_tests

import "core:testing"
import arb "../arbiter"

@(private="file")
DICE_SOURCE :: `
TwoD6     :: formula roll(2d6)
D20       :: formula d20 + 0
Advantage :: formula max(d20, d20)
Variable  :: formula roll(dice(Count, 4))
Count     :: const 3
Hit_Die   :: const 1d8
Hit       :: formula Hit_Die + 0
Clamped   :: formula roll(dice(5000, 2))
NoRollAnd :: formula false && d20 > 0
NoRollOr  :: formula true || d20 > 0
NoRollIf  :: formula true ? 1 : d20
Twice     :: formula d6 + d6
`

@(private="file")
expect_range :: proc(t: ^testing.T, sys: ^arb.System, name: string, lo, hi: i64, samples := 2000, loc := #caller_location) {
	for _ in 0 ..< samples {
		v := arb.to_int(eval(t, sys, name, loc).num)
		if v < lo || v > hi {
			testing.expectf(t, false, "%s = %d, outside [%d, %d]", name, v, lo, hi, loc = loc)
			return
		}
	}
}

@(test)
test_dice_ranges :: proc(t: ^testing.T) {
	sys := new_system(seed = 42)
	defer free_system(sys)
	if !load_source(t, sys, DICE_SOURCE) {
		return
	}
	expect_range(t, sys, "test::TwoD6", 2, 12)
	expect_range(t, sys, "test::D20", 1, 20)
	expect_range(t, sys, "test::Advantage", 1, 20)
	expect_range(t, sys, "test::Variable", 3, 12)
	expect_range(t, sys, "test::Hit", 1, 8)
	expect_range(t, sys, "test::Twice", 2, 12)
	expect_range(t, sys, "test::Clamped", arb.MAX_DICE_COUNT, 2 * arb.MAX_DICE_COUNT, samples = 20)
}

// 2d6 sums follow the triangular distribution: chi-square, 10 degrees of freedom.
@(test)
test_dice_distribution :: proc(t: ^testing.T) {
	sys := new_system(seed = 7)
	defer free_system(sys)
	if !load_source(t, sys, DICE_SOURCE) {
		return
	}
	N :: 36_000
	counts: [13]int
	for _ in 0 ..< N {
		counts[arb.to_int(eval(t, sys, "test::TwoD6").num)] += 1
	}
	chi2: f64
	for sum in 2 ..= 12 {
		expected := f64(6 - abs(sum - 7)) / 36 * N
		d := f64(counts[sum]) - expected
		chi2 += d * d / expected
	}
	// p = 0.001 critical value for 10 degrees of freedom; the seed is fixed, so this is stable.
	testing.expectf(t, chi2 < 29.59, "chi-square %v too large: %v", chi2, counts)

	// Advantage (max of two d20) has mean 13.825 vs 10.5 for one die.
	total := 0
	for _ in 0 ..< N {
		total += int(arb.to_int(eval(t, sys, "test::Advantage").num))
	}
	mean := f64(total) / N
	testing.expectf(t, mean > 13.6 && mean < 14.05, "advantage mean %v", mean)
}

@(test)
test_dice_determinism :: proc(t: ^testing.T) {
	a, b := new_system(seed = 99), new_system(seed = 99)
	defer free_system(a)
	defer free_system(b)
	if !load_source(t, a, DICE_SOURCE) || !load_source(t, b, DICE_SOURCE) {
		return
	}
	for _ in 0 ..< 500 {
		testing.expect_value(t, eval(t, a, "test::TwoD6"), eval(t, b, "test::TwoD6"))
		testing.expect_value(t, eval(t, a, "test::Advantage"), eval(t, b, "test::Advantage"))
	}
}

// Short-circuit operators and ternaries only evaluate (and roll) what they need.
@(test)
test_dice_not_rolled_when_skipped :: proc(t: ^testing.T) {
	sys := new_system(seed = 3)
	defer free_system(sys)
	if !load_source(t, sys, DICE_SOURCE) {
		return
	}
	for name in ([]string{"test::NoRollAnd", "test::NoRollOr", "test::NoRollIf"}) {
		before := sys.rng
		_ = eval(t, sys, name)
		testing.expectf(t, sys.rng == before, "%s consumed random numbers", name)
	}
	before := sys.rng
	_ = eval(t, sys, "test::D20")
	testing.expect(t, sys.rng != before)
}

@(private="file")
RANGE_SOURCE :: `
Small     :: formula range(1, 6)
Swapped   :: formula range(6, 1)
Negative  :: formula range(-3, 2)
Fraction  :: formula range(1.5, 3.9)
Computed  :: formula range(Low, Low * 4)
Low       :: const 2
Sum       :: formula range(1, 4) + range(1, 4)
LeftFirst :: formula range(1, 1000) * 10000 + range(1, 1000)
ArgsOrder :: formula max(range(1, 1000) * 10000, range(1, 1000))
`

// range(lo, hi) is uniform over whole numbers, both ends inclusive.
@(test)
test_range :: proc(t: ^testing.T) {
	sys := new_system(seed = 21)
	defer free_system(sys)
	if !load_source(t, sys, RANGE_SOURCE) {
		return
	}

	Expect :: struct { name: string, lo, hi: i64 }
	for c in ([]Expect{
		{"test::Small", 1, 6},
		{"test::Swapped", 1, 6},    // bounds in either order
		{"test::Negative", -3, 2},
		{"test::Fraction", 1, 3},   // bounds are rounded down
		{"test::Computed", 2, 8},
		{"test::Sum", 2, 8},
	}) {
		seen: [32]int
		for _ in 0 ..< 6000 {
			v := eval(t, sys, c.name).num
			testing.expectf(t, v.i & 0xFFFF == 0, "%s returned a fraction", c.name)
			n := arb.to_int(v)
			if n < c.lo || n > c.hi {
				testing.expectf(t, false, "%s = %d, outside [%d, %d]", c.name, n, c.lo, c.hi)
				break
			}
			seen[n - c.lo] += 1
		}
		// Both ends are reachable: the range is inclusive.
		for k in 0 ..= c.hi - c.lo {
			testing.expectf(t, seen[k] > 0, "%s never returned %d", c.name, c.lo + k)
		}
	}

	// Uniformity of range(1, 6): each value about 1000 times in 6000.
	counts: [7]int
	for _ in 0 ..< 6000 {
		counts[arb.to_int(eval(t, sys, "test::Small").num)] += 1
	}
	for v in 1 ..= 6 {
		testing.expectf(t, counts[v] > 850 && counts[v] < 1150, "range(1, 6) returned %d %d times", v, counts[v])
	}
}

// Operands and arguments are evaluated left to right: with a known seed, the first random value
// drawn is the left operand. This makes every roll order part of the language, so replays match.
@(test)
test_evaluation_order_is_left_to_right :: proc(t: ^testing.T) {
	SEED :: 77
	sys := new_system(seed = SEED)
	defer free_system(sys)
	if !load_source(t, sys, RANGE_SOURCE) {
		return
	}
	reference: arb.Rng
	arb.rng_seed(&reference, SEED)
	// load_source does not consume random numbers: consts never roll.
	for name in ([]string{"test::LeftFirst", "test::ArgsOrder"}) {
		v := arb.to_int(eval(t, sys, name).num)
		first := arb.rng_range(&reference, 1, 1000)
		second := arb.rng_range(&reference, 1, 1000)
		if name == "test::LeftFirst" {
			testing.expect_value(t, v, first * 10000 + second)
		} else {
			testing.expect_value(t, v, max(first * 10000, second))
		}
	}
}

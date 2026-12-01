package arbiter_tests

import "core:testing"
import arb "../arbiter"

// Output for seed 1234, computed by an independent reference implementation of
// splitmix64 seeding + xoshiro256**. Saves and replays depend on this sequence:
// if core:math/rand ever changes either algorithm, this fails.
@(private="file")
SEED_1234 := [4]u64{0x0BAB45D9A0E3AE53, 0xD7C640660C19433E, 0xB0DEDAA0D09A6691, 0xDEC9F41B58EC86EB}

@(test)
test_rng_known_sequence :: proc(t: ^testing.T) {
	r: arb.Rng
	arb.rng_seed(&r, 1234)
	for want, i in SEED_1234 {
		testing.expectf(t, arb.rng_u64(&r) == want, "value %d", i)
	}
}

// The value mapping is pinned too (RNG_VERSION 1). All values were computed by an independent
// Python implementation of the specification in rng.odin, drawing in this exact order from
// seed 1234. If this fails, rolls changed: existing saves and replays would diverge.
@(test)
test_rng_mapping_is_pinned :: proc(t: ^testing.T) {
	testing.expect_value(t, arb.RNG_VERSION, 1)

	r: arb.Rng
	arb.rng_seed(&r, 1234)
	expect_draws :: proc(t: ^testing.T, r: ^arb.Rng, lo, hi: i64, want: []i64, loc := #caller_location) {
		for w, i in want {
			got := arb.rng_range(r, lo, hi)
			testing.expectf(t, got == w, "range(%d, %d) draw %d = %d, want %d", lo, hi, i, got, w, loc = loc)
		}
	}
	expect_draws(t, &r, 1, 6, {1, 6, 5, 6, 1, 6, 3, 2, 4, 4, 4, 2, 1, 4, 3, 6})
	expect_draws(t, &r, 1, 20, {13, 20, 20, 17, 16, 6, 8, 1})
	expect_draws(t, &r, -1000, 1000, {240, -837, -316, 851})
	// n = 2^63 + 1 rejects about half of all raw values: the reference needed 14 raw draws
	// for these 4 results, so this also pins the rejection loop.
	expect_draws(t, &r, -(1 << 62), 1 << 62, {-4544974482289323601, -636304599015130233, -740821981569256324, 2967206588556871579})

	// Dice are rolled die by die, in order: 3d6 draws exactly like three range(1, 6).
	for want, i in ([]i64{13, 6, 11, 17, 8, 8}) {
		got := arb.rng_sum_dice(&r, 3, 6)
		testing.expectf(t, got == want, "3d6 roll %d = %d, want %d", i, got, want)
	}
}

// The same specification reached through the DSL: `range` and dice in formulas consume the
// gameplay RNG exactly as the pinned procedures do.
@(test)
test_dsl_rolls_are_pinned :: proc(t: ^testing.T) {
	sys := new_system(seed = 1234)
	defer free_system(sys)
	if !load_source(t, sys, "D6 :: formula range(1, 6)\nD20 :: formula roll(d20)\n") {
		return
	}
	for want in ([]i64{1, 6, 5, 6, 1, 6, 3, 2, 4, 4, 4, 2, 1, 4, 3, 6}) {
		testing.expect_value(t, arb.to_int(eval(t, sys, "test::D6").num), want)
	}
	for want in ([]i64{13, 20, 20, 17, 16, 6, 8, 1}) {
		testing.expect_value(t, arb.to_int(eval(t, sys, "test::D20").num), want)
	}
}

@(test)
test_rng_determinism :: proc(t: ^testing.T) {
	a, b, c: arb.Rng
	arb.rng_seed(&a, 99)
	arb.rng_seed(&b, 99)
	arb.rng_seed(&c, 100)
	same, different := true, false
	for _ in 0 ..< 1000 {
		va, vb, vc := arb.rng_u64(&a), arb.rng_u64(&b), arb.rng_u64(&c)
		same &&= va == vb
		different ||= va != vc
	}
	testing.expect(t, same)
	testing.expect(t, different)
}

@(test)
test_rng_seed_zero_is_deterministic :: proc(t: ^testing.T) {
	a, b: arb.Rng
	arb.rng_seed(&a, 0)
	arb.rng_seed(&b, 0)
	testing.expect(t, arb.rng_is_seeded(a))
	testing.expect_value(t, arb.rng_u64(&a), arb.rng_u64(&b))
}

@(test)
test_rng_range :: proc(t: ^testing.T) {
	r: arb.Rng
	arb.rng_seed(&r, 7)
	seen: [7]int
	for _ in 0 ..< 6000 {
		v := arb.rng_range(&r, 1, 6)
		testing.expect(t, v >= 1 && v <= 6)
		seen[v] += 1
	}
	// Each face should appear roughly 1000 times; a loose bound only catches gross bias.
	for face in 1 ..= 6 {
		testing.expectf(t, seen[face] > 850 && seen[face] < 1150, "face %d seen %d times", face, seen[face])
	}
	testing.expect_value(t, arb.rng_range(&r, 5, 5), 5)
	v := arb.rng_range(&r, -3, -1)
	testing.expect(t, v >= -3 && v <= -1)
}

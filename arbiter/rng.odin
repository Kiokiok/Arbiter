#+vet unused shadowing style explicit-allocators
package arbiter

import "core:math/rand"

/*
Deterministic RNG. The sequence of values is part of the save/replay contract: for a given
seed and the same calls, every build and platform produces exactly the same values, forever.

Specification (RNG_VERSION 1):
1. Seeding: the 64-bit seed is expanded into the 256-bit state with 4 steps of splitmix64.
2. Raw values: xoshiro256** (core:math/rand, always passed explicitly as a `Generator`,
   never `context.random_generator`).
3. `rng_range(lo, hi)`, uniform in [lo, hi]: with n = hi - lo + 1 and x the next raw value,
   m = x * n as a 128-bit product. If low64(m) < n, let t = (2^64 - n) mod n, and redraw
   x while low64(m) < t (Lemire's unbiased method). The result is lo + high64(m).
4. Dice `NdS`: N calls of `rng_range(1, S)`, in order, summed. (Inside a check each die is
   drawn on its own, which is the same sequence.)
5. `chance(p)`: x = `rng_range(0, 65535)`; true when x < p in 1/65536 units, p clamped to
   [0, 1] (`draw_chance_value` in checks.odin).
6. `pick(w1, ..., wn)`: weights below 0 count as 0; with W the sum of the raw Q16.16 weights,
   x = `rng_range(0, W - 1)` and the result is the first i with w1 + ... + wi > x (1..n). All
   weights 0: 0, and nothing is drawn (`draw_pick_value`).

Only integer arithmetic is used, so results are identical on every platform.
`rng_test.odin` pins outputs of each step against an independent reference implementation.
Changing any step changes the rolls of existing saves and replays: bump RNG_VERSION and keep
the old behaviour available for old saves.

Notes: PCG is not used, because core documents it as flawed and it seeds itself from the
cycle counter when given seed 0. An all-zero xoshiro256** state would also self-seed from the
cycle counter, so every roll asserts the state was seeded first.
*/
RNG_VERSION :: 1
Rng :: struct {
	state: rand.Xoshiro256_Random_State,
}

rng_seed :: proc(r: ^Rng, seed: u64) {
	rand.reset_u64(seed, rng_generator(r))
}

rng_generator :: proc "contextless" (r: ^Rng) -> rand.Generator {
	return rand.xoshiro256_random_generator(&r.state)
}

rng_is_seeded :: proc "contextless" (r: Rng) -> bool {
	s := r.state.s
	return s[0] | s[1] | s[2] | s[3] != 0
}

rng_u64 :: proc(r: ^Rng) -> u64 {
	assert(rng_is_seeded(r^), "arbiter: rng used before rng_seed")
	return rand.uint64(rng_generator(r))
}

// Uniform integer in [lo, hi], both inclusive.
rng_range :: proc(r: ^Rng, lo, hi: i64) -> i64 {
	assert(rng_is_seeded(r^), "arbiter: rng used before rng_seed")
	assert(lo <= hi && hi < max(i64))
	return lo + i64(uniform_below(rng_generator(r), u64(hi - lo) + 1))
}

// Sum of `count` uniform integers in [1, sides]: a dice roll. count >= 1, sides >= 1.
rng_sum_dice :: proc(r: ^Rng, count, sides: i64) -> i64 {
	assert(rng_is_seeded(r^), "arbiter: rng used before rng_seed")
	gen := rng_generator(r)
	n := u64(sides)
	total := count
	for _ in 0 ..< count {
		total += i64(uniform_below(gen, n))
	}
	return total
}

// Uniform integer in [0, n), unbiased: Lemire's multiply-shift method with rejection.
// Avoids the 64-bit modulo of `rand.int64_range` on all but a vanishing fraction of draws.
@(private="file")
uniform_below :: #force_inline proc(gen: rand.Generator, n: u64) -> u64 {
	m := u128(rand.uint64(gen)) * u128(n)
	low := u64(m)
	if low < n {
		threshold := -n % n // 2^64 mod n
		for low < threshold {
			m = u128(rand.uint64(gen)) * u128(n)
			low = u64(m)
		}
	}
	return u64(m >> 64)
}

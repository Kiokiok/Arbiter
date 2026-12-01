package arbiter_tests

import "core:testing"
import arb "../arbiter"

@(test)
test_bit_pool_find_set_clear :: proc(t: ^testing.T) {
	pool := new(arb.Static_Bit_Pool(8192), context.allocator)
	defer free(pool, context.allocator)

	idx, ok := arb.bit_pool_find_0(pool^)
	testing.expect(t, ok && idx == 0)

	// Fill across word (64) and L1 (4096) boundaries.
	for i in 0 ..< 4097 {
		arb.bit_pool_set_1(pool, i)
	}
	idx, ok = arb.bit_pool_find_0(pool^)
	testing.expect(t, ok)
	testing.expect_value(t, idx, 4097)

	for i in ([]int{63, 64, 4095, 4096}) {
		arb.bit_pool_set_0(pool, i)
		idx, ok = arb.bit_pool_find_0(pool^)
		testing.expect(t, ok)
		testing.expect_value(t, idx, i)
		testing.expect(t, !arb.bit_pool_is_1(pool^, i))
		arb.bit_pool_set_1(pool, i)
	}

	for i in 0 ..< 8192 {
		arb.bit_pool_set_1(pool, i)
	}
	_, ok = arb.bit_pool_find_0(pool^)
	testing.expect(t, !ok)

	arb.bit_pool_clear(pool)
	idx, ok = arb.bit_pool_find_0(pool^)
	testing.expect(t, ok && idx == 0)
}

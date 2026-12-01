package arbiter_tests

import "core:log"
import "core:testing"
import hm "core:container/handle_map"
import arb "../arbiter"

// Measured size at the default budgets (24.6 MiB since P2: per-attribute modifier lists and
// own tag counts), with headroom.
// Raising the default is a reviewed change: it means the memory layout grew.
// Override when testing non-default budgets: -define:ARBITER_TEST_SYSTEM_SIZE_LIMIT=<bytes>
SYSTEM_SIZE_LIMIT :: #config(ARBITER_TEST_SYSTEM_SIZE_LIMIT, 16 << 20)

@(private="file")
make_system :: proc() -> ^arb.System {
	sys := new(arb.System, context.allocator)
	arb.init(sys)
	return sys
}

@(test)
test_system_size :: proc(t: ^testing.T) {
	entries: [64]arb.Size_Entry
	total := 0
	for e in arb.size_report(entries[:]) {
		log.infof("%-14s %9.1f KiB", e.name, f64(e.bytes) / 1024)
		total += e.bytes
	}
	log.infof("%-14s %9.1f MiB (size_of: %d bytes)", "total", f64(total) / (1 << 20), size_of(arb.System))
	testing.expect(t, total <= size_of(arb.System))
	testing.expectf(t, size_of(arb.System) <= SYSTEM_SIZE_LIMIT, "System is %d bytes", size_of(arb.System))
}

@(test)
test_init :: proc(t: ^testing.T) {
	sys := make_system()
	defer free(sys, context.allocator)

	testing.expect(t, arb.rng_is_seeded(sys.rng))
	testing.expect_value(t, sys.budgets.policy, arb.BUDGET_ASSERT ? arb.Budget_Policy.Assert : .Return)

	testing.expect_value(t, arb.preview_depth(sys), 0)
}

@(test)
test_init_seed_is_deterministic :: proc(t: ^testing.T) {
	a, b := make_system(), make_system()
	defer free(a, context.allocator)
	defer free(b, context.allocator)
	arb.init(a, seed = 5)
	arb.init(b, seed = 5)
	testing.expect_value(t, arb.rng_u64(&a.rng), arb.rng_u64(&b.rng))
}

@(test)
test_budget_tracking :: proc(t: ^testing.T) {
	tracker: arb.Budget_Tracker
	tracker.policy = .Return

	arb.budget_note(&tracker, .Entities, 10)
	arb.budget_note(&tracker, .Entities, 4)
	testing.expect_value(t, tracker.high_water[.Entities], 10)

	testing.expect_value(t, arb.budget_fail(&tracker, .Entities), arb.Error.Budget_Exceeded)
	testing.expect_value(t, arb.budget_fail(&tracker, .Entities), arb.Error.Budget_Exceeded)
	testing.expect_value(t, tracker.overflows[.Entities], 2)
	testing.expect_value(t, tracker.overflows[.Status_Inst], 0)
}

// Pins the handle_map behaviour streaming relies on (architecture §12):
// LIFO slot reuse with a bumped generation, and stale handles rejected.
@(test)
test_entity_handle_reuse :: proc(t: ^testing.T) {
	sys := make_system()
	defer free(sys, context.allocator)

	a, ok_a := hm.add(&sys.entities, arb.Entity_Data{})
	b, ok_b := hm.add(&sys.entities, arb.Entity_Data{})
	testing.expect(t, ok_a && ok_b)
	testing.expect_value(t, a.idx, 1) // index 0 is the sentinel
	testing.expect_value(t, b.idx, 2)

	testing.expect(t, hm.remove(&sys.entities, a))
	c, _ := hm.add(&sys.entities, arb.Entity_Data{})
	testing.expect_value(t, c.idx, a.idx)
	testing.expect_value(t, c.gen, a.gen + 1)
	testing.expect(t, !hm.is_valid(sys.entities, a))
	testing.expect(t, hm.is_valid(sys.entities, c))
	testing.expect_value(t, size_of(arb.Entity), 8)
}

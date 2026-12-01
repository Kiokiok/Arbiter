package arbiter_tests

import "core:strings"
import "core:testing"
import arb "../arbiter"

/*
P13: time is content. Listener order between entities (order keys), durations counted on the
content's events, clocks.
*/

@(private="file")
ORDER_SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
mark :: attribute { pipeline = Stat, base = 0 }
last :: resource { max = 100 }
Ping :: event(hub: Entity)
// Each writes its owner's mark: the value left is the last listener's.
Writer :: passive {
    on after Ping {
        set(ev.hub.last, owner.mark)
    }
}
`

// Equal-priority listeners of different entities run by order key, then by application order.
@(test)
test_order_keys :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, ORDER_SOURCE) {
		return
	}
	mark, last := attr(t, sys, "test::mark"), res(t, sys, "test::last")
	writer := status(t, sys, "test::Writer")
	ping, _ := arb.lookup_event(sys, "test::Ping")
	hub := spawn_ok(t, sys)
	a, b := spawn_ok(t, sys), spawn_ok(t, sys)
	arb.set_base(sys, a, mark, arb.num(1))
	arb.set_base(sys, b, mark, arb.num(2))
	arb.apply_status(sys, a, writer)
	arb.apply_status(sys, b, writer)
	last_writer :: proc(sys: ^arb.System, ping: arb.Event_Id, hub: arb.Entity, last: arb.Resource_Id) -> i64 {
		arb.emit_event(sys, ping, arb.arg(hub))
		return arb.to_int(arb.resource_get(sys, hub, last))
	}

	// Unset keys: application order, b last.
	testing.expect_value(t, last_writer(sys, ping, hub, last), 2)
	// a's key after b's: a last.
	testing.expect_value(t, arb.set_order(sys, a, 5), arb.Error.None)
	testing.expect_value(t, arb.order_of(sys, a), 5)
	testing.expect_value(t, last_writer(sys, ping, hub, last), 1)
	// Equal keys: application order again.
	arb.set_order(sys, b, 5)
	testing.expect_value(t, last_writer(sys, ping, hub, last), 2)
	// Negative keys go first.
	arb.set_order(sys, b, -1)
	testing.expect_value(t, last_writer(sys, ping, hub, last), 1)

	// Kept by a save, and by a serialized entity.
	buf := make([]byte, arb.save_size(sys), context.temp_allocator)
	n, _ := arb.save_world(sys, buf)
	arb.set_order(sys, a, 0)
	testing.expect_value(t, arb.load_world(sys, buf[:n]), arb.Error.None)
	testing.expect_value(t, arb.order_of(sys, a), 5)
	record := make([]byte, arb.serialized_size(sys, b), context.temp_allocator)
	m, _ := arb.serialize_entity(sys, b, record)
	arb.unload_entity(sys, b)
	b2, _ := arb.deserialize_entity(sys, record[:m])
	testing.expect_value(t, arb.order_of(sys, b2), -1)

	testing.expect_value(t, arb.set_order(sys, arb.Entity{}, 1), arb.Error.Invalid_Handle)
	testing.expect_value(t, arb.order_of(sys, arb.Entity{}), 0)
}

@(private="file")
COUNTED_SOURCE :: `
Turn_Begin :: event(entity: Entity)
Turn_Done  :: event(entity: Entity)
Round_Done :: event()
Hit          :: event(attacker: Entity, target: Entity)
hp :: resource { max = 100 }

// Two of its owner's turn ends; 1 damage at each of its turns' starts.
Burning :: status {
    duration = 2 per Turn_Done(owner)
    on after Turn_Done when [ev.entity == owner] {
        modify(owner.hp, -1)
    }
}
Haste   :: status { duration = 3 per Round_Done }
Marked  :: status { duration = 2 per Hit(target = owner) }
Lasting :: status { duration = 2 per Turn_Done(owner), stacking = .Extend }
`

// `N per Event[(owner)]`: occurrences counted after the event's other listeners.
@(test)
test_counted_durations :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, COUNTED_SOURCE) {
		return
	}
	ended, _ := arb.lookup_event(sys, "test::Turn_Done")
	round, _ := arb.lookup_event(sys, "test::Round_Done")
	hit, _ := arb.lookup_event(sys, "test::Hit")
	hp := res(t, sys, "test::hp")
	burning, haste := status(t, sys, "test::Burning"), status(t, sys, "test::Haste")
	marked, lasting := status(t, sys, "test::Marked"), status(t, sys, "test::Lasting")
	a, b := spawn_ok(t, sys), spawn_ok(t, sys)

	// Only the owner's turn ends count; the status's own listener runs on the last one too.
	arb.apply_status(sys, a, burning, b)
	arb.emit_event(sys, ended, arb.arg(b))
	testing.expect_value(t, arb.status_remaining(sys, a, burning), 2)
	arb.emit_event(sys, ended, arb.arg(a))
	testing.expect_value(t, arb.status_remaining(sys, a, burning), 1)
	// Acting twice in a row: the game emits the owner's turn twice.
	arb.emit_event(sys, ended, arb.arg(a))
	testing.expect(t, !arb.has_status(sys, a, burning))
	testing.expect_value(t, arb.to_int(arb.resource_get(sys, a, hp)), 98) // its damage landed both times

	// Refresh restores the count.
	arb.apply_status(sys, a, burning, b)
	arb.emit_event(sys, ended, arb.arg(a))
	arb.apply_status(sys, a, burning, b)
	testing.expect_value(t, arb.status_remaining(sys, a, burning), 2)
	// Extend adds to it.
	arb.apply_status(sys, a, lasting, b)
	arb.apply_status(sys, a, lasting, b)
	testing.expect_value(t, arb.status_remaining(sys, a, lasting), 4)

	// Every occurrence of an event without a filter counts.
	arb.apply_status(sys, b, haste)
	for _ in 0 ..< 2 {
		arb.emit_event(sys, round)
	}
	testing.expect_value(t, arb.status_remaining(sys, b, haste), 1)
	arb.emit_event(sys, round)
	testing.expect(t, !arb.has_status(sys, b, haste))

	// A named field: only hits whose target is the owner.
	arb.apply_status(sys, a, marked)
	arb.emit_event(sys, hit, arb.arg(a), arb.arg(b))
	testing.expect_value(t, arb.status_remaining(sys, a, marked), 2)
	arb.emit_event(sys, hit, arb.arg(b), arb.arg(a))
	arb.emit_event(sys, hit, arb.arg(b), arb.arg(a))
	testing.expect(t, !arb.has_status(sys, a, marked))

	// In a preview: counted, and undone.
	arb.apply_status(sys, a, burning, b)
	before := arb.world_hash(sys)
	if arb.preview_begin(sys) == .None {
		arb.emit_event(sys, ended, arb.arg(a))
		arb.emit_event(sys, ended, arb.arg(a))
		testing.expect(t, !arb.has_status(sys, a, burning))
		arb.preview_end(sys)
	}
	testing.expect_value(t, arb.world_hash(sys), before)
	testing.expect_value(t, arb.status_remaining(sys, a, burning), 2)
}

@(test)
test_counted_duration_errors :: proc(t: ^testing.T) {
	cases := [][2]string{
		{"Nope :: status { duration = 2 per Missing }", "unknown"},
		{"E :: event(n: Number)\nS :: status { duration = 2 per E(owner) }", "no Entity field"},
		{"E :: event(a: Entity)\nS :: status { duration = 2 per E(b = owner) }", "no Entity field 'b'"},
		{"E :: event(a: Entity)\nS :: status { duration = 2 per E(source) }", "'(owner)'"},
	}
	for c in cases {
		sys := new_system()
		defer free_system(sys)
		m := make(map[string]string, context.temp_allocator)
		m["test/module.writ"] = "module test\n"
		m["test/main.writ"] = c[0]
		r := compile_files(sys, m, {"test"})
		defer arb.compile_result_destroy(r, context.allocator)
		text := diagnostics_text(r.diagnostics, context.temp_allocator)
		testing.expectf(t, !r.ok && strings.contains(text, c[1]), "%q: %s", c[0], text)
	}
}

@(private="file")
CLOCK_SOURCE :: `
Game_Time :: clock
Slow_Time :: clock
hp :: resource { max = 100 }

Stunned  :: status { duration = 1.5 of Game_Time }
Hastened :: status { duration = 2 of Game_Time, stacking = .Extend }
Slowed   :: status { duration = 2 of Slow_Time }
// Three seconds, one damage a second: ticks at 1, 2 and 3 (before it ends at 3).
Burn :: status {
    duration = 3 of Game_Time
    every 1 of Game_Time {
        modify(owner.hp, -1)
    }
}
// Forever: one health back every half second.
Regen :: passive {
    every 0.5 of Game_Time {
        modify(owner.hp, 1)
    }
}
`

@(private="file")
Clock_Scene :: struct {
	sys:                                   ^arb.System,
	game, slow:                            arb.Clock_Id,
	hp:                                    arb.Resource_Id,
	stunned, hastened, slowed, burn, regen: arb.Status_Id,
}

@(private="file")
clock_scene :: proc(t: ^testing.T) -> (s: Clock_Scene, ok: bool) {
	s.sys = new_system()
	if !load_source(t, s.sys, CLOCK_SOURCE) {
		free_system(s.sys)
		return
	}
	s.game, _ = arb.lookup_clock(s.sys, "test::Game_Time")
	s.slow, _ = arb.lookup_clock(s.sys, "test::Slow_Time")
	s.hp = res(t, s.sys, "test::hp")
	s.stunned, s.hastened = status(t, s.sys, "test::Stunned"), status(t, s.sys, "test::Hastened")
	s.slowed, s.burn, s.regen = status(t, s.sys, "test::Slowed"), status(t, s.sys, "test::Burn"), status(t, s.sys, "test::Regen")
	return s, true
}

@(private="file")
secs :: proc(n, d: i64) -> arb.Number { return arb.num_ratio(n, d) }

@(test)
test_clocks :: proc(t: ^testing.T) {
	s, ok := clock_scene(t)
	if !ok {
		return
	}
	sys := s.sys
	defer free_system(sys)
	e := spawn_ok(t, sys)
	hp := proc(s: ^Clock_Scene, e: arb.Entity) -> i64 { return arb.to_int(arb.resource_get(s.sys, e, s.hp)) }

	// Exact expiry, whatever the steps.
	arb.apply_status(sys, e, s.stunned)
	testing.expect_value(t, arb.advance_clock(sys, s.game, secs(5, 4)), arb.Error.None)
	testing.expect(t, arb.has_status(sys, e, s.stunned))
	testing.expect_value(t, arb.status_time_left(sys, e, s.stunned), secs(1, 4))
	arb.advance_clock(sys, s.game, secs(1, 4))
	testing.expect(t, !arb.has_status(sys, e, s.stunned))
	testing.expect_value(t, arb.clock_now(sys, s.game), secs(3, 2))

	// Refresh restarts it from now; extend adds.
	arb.apply_status(sys, e, s.stunned)
	arb.advance_clock(sys, s.game, arb.num(1))
	arb.apply_status(sys, e, s.stunned)
	arb.advance_clock(sys, s.game, arb.num(1))
	testing.expect(t, arb.has_status(sys, e, s.stunned)) // would have ended at 1.5 without the refresh
	arb.advance_clock(sys, s.game, secs(5, 10))
	testing.expect(t, !arb.has_status(sys, e, s.stunned))
	arb.apply_status(sys, e, s.hastened)
	arb.apply_status(sys, e, s.hastened)
	testing.expect_value(t, arb.status_time_left(sys, e, s.hastened), arb.num(4))

	// Every: three ticks, the last at the moment it ends.
	arb.apply_status(sys, e, s.burn)
	arb.advance_clock(sys, s.game, arb.num(10))
	testing.expect_value(t, hp(&s, e), 97)
	testing.expect(t, !arb.has_status(sys, e, s.burn))

	// Removed mid-way: its timers do nothing.
	arb.resource_set(sys, e, s.hp, arb.num(100))
	arb.apply_status(sys, e, s.burn)
	arb.advance_clock(sys, s.game, secs(15, 10))
	arb.remove_status(sys, e, s.burn)
	arb.advance_clock(sys, s.game, arb.num(5))
	testing.expect_value(t, hp(&s, e), 99)

	// Clocks are independent.
	arb.apply_status(sys, e, s.slowed)
	arb.advance_clock(sys, s.game, arb.num(5))
	testing.expect(t, arb.has_status(sys, e, s.slowed))
	arb.advance_clock(sys, s.slow, arb.num(2))
	testing.expect(t, !arb.has_status(sys, e, s.slowed))

	// A passive's every runs as long as it lasts.
	arb.resource_set(sys, e, s.hp, arb.num(50))
	arb.apply_status(sys, e, s.regen)
	arb.advance_clock(sys, s.game, arb.num(3))
	testing.expect_value(t, hp(&s, e), 56)

	testing.expect_value(t, arb.advance_clock(sys, s.game, arb.num(-1)), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.advance_clock(sys, 0, arb.num(1)), arb.Error.Invalid_Argument)
}

// One big step and many small ones reach the same world (steps the fixed point holds exactly:
// 7/8 and 7/64 are binary fractions); a save mid-period continues the same.
@(test)
test_clock_steps_and_saves :: proc(t: ^testing.T) {
	run :: proc(t: ^testing.T, steps: int) -> u64 {
		s, ok := clock_scene(t)
		if !ok {
			return 0
		}
		defer free_system(s.sys)
		a, b := spawn_ok(t, s.sys), spawn_ok(t, s.sys)
		arb.apply_status(s.sys, a, s.burn)
		arb.apply_status(s.sys, b, s.regen)
		arb.apply_status(s.sys, b, s.stunned)
		for _ in 0 ..< steps {
			arb.advance_clock(s.sys, s.game, secs(7, i64(steps)))
		}
		return arb.world_hash(s.sys)
	}
	one := run(t, 1)
	testing.expect_value(t, run(t, 8), one)
	testing.expect_value(t, run(t, 64), one)

	s, ok := clock_scene(t)
	if !ok {
		return
	}
	sys := s.sys
	defer free_system(sys)
	e := spawn_ok(t, sys)
	arb.apply_status(sys, e, s.burn)
	arb.apply_status(sys, e, s.regen)
	arb.advance_clock(sys, s.game, secs(13, 10))
	buf := make([]byte, arb.save_size(sys), context.temp_allocator)
	n, _ := arb.save_world(sys, buf)
	at_save := arb.world_hash(sys)
	testing.expect_value(t, arb.load_world(sys, buf[:n]), arb.Error.None)
	testing.expect_value(t, arb.world_hash(sys), at_save)
	arb.advance_clock(sys, s.game, arb.num(4))
	after := arb.world_hash(sys)
	testing.expect_value(t, arb.load_world(sys, buf[:n]), arb.Error.None)
	testing.expect_value(t, arb.clock_now(sys, s.game), secs(13, 10))
	arb.advance_clock(sys, s.game, arb.num(4))
	testing.expect_value(t, arb.world_hash(sys), after)

	// A preview that advances the clock is undone.
	before := arb.world_hash(sys)
	arb.apply_status(sys, e, s.burn)
	before = arb.world_hash(sys)
	if arb.preview_begin(sys) == .None {
		arb.advance_clock(sys, s.game, arb.num(10))
		testing.expect(t, !arb.has_status(sys, e, s.burn))
		arb.preview_end(sys)
	}
	testing.expect_value(t, arb.world_hash(sys), before)
	testing.expect(t, arb.has_status(sys, e, s.burn))
}

@(test)
test_clock_errors :: proc(t: ^testing.T) {
	cases := [][2]string{
		{"S :: status { duration = 2 of Missing }", "needs a clock"},
		{"T :: clock\nS :: status { every 1 { } }", "every N of Clock"},
		{"E :: event()\nS :: status { duration = 2 of E }", "needs a clock"},
	}
	for c in cases {
		sys := new_system()
		defer free_system(sys)
		m := make(map[string]string, context.temp_allocator)
		m["test/module.writ"] = "module test\n"
		m["test/main.writ"] = c[0]
		r := compile_files(sys, m, {"test"})
		defer arb.compile_result_destroy(r, context.allocator)
		text := diagnostics_text(r.diagnostics, context.temp_allocator)
		testing.expectf(t, !r.ok && strings.contains(text, c[1]), "%q: %s", c[0], text)
	}
}

// `every ... when [cond]`: the body runs only while the condition holds; the period goes on.
@(test)
test_every_when :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	src := "Game_Time :: clock\nhp :: resource { max = 10 }\nmark :: tag { wet }\n" +
		"Burn :: status {\n    every 1 of Game_Time when [$hp > 7 && !has_tag(owner, mark.wet) || $hp == 10] {\n        modify($hp, -1)\n    }\n}\n"
	if !load_source(t, sys, src) {
		return
	}
	clock, _ := arb.lookup_clock(sys, "test::Game_Time")
	hp := res(t, sys, "test::hp")
	wet := tag(t, sys, "test::mark.wet")
	e := spawn_ok(t, sys)
	arb.apply_status(sys, e, status(t, sys, "test::Burn"))
	arb.advance_clock(sys, clock, arb.num(5)) // 10 -> 9 -> 8 -> 7, then the condition fails
	testing.expect_value(t, arb.resource_get(sys, e, hp), arb.num(7))
	arb.resource_set(sys, e, hp, arb.num(10))
	arb.add_tag(sys, e, wet)
	arb.advance_clock(sys, clock, arb.num(3)) // wet: only `$hp == 10` holds, once
	testing.expect_value(t, arb.resource_get(sys, e, hp), arb.num(9))

	bad := new_system()
	defer free_system(bad)
	m := make(map[string]string, context.temp_allocator)
	m["test/module.writ"] = "module test\n"
	m["test/main.writ"] = "T :: clock\nS :: status {\n    every 1 of T when [3] {\n    }\n}\n"
	r := compile_files(bad, m, {"test"})
	defer arb.compile_result_destroy(r, context.allocator)
	testing.expect(t, !r.ok && strings.contains(diagnostics_text(r.diagnostics, context.temp_allocator), "bool"))
}

@(test)
test_resource_min :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, "debt :: resource { min = -50, max = 10 }\nhp :: resource { max = 5 }\n") {
		return
	}
	e := spawn_ok(t, sys)
	debt, hp := res(t, sys, "test::debt"), res(t, sys, "test::hp")
	testing.expect_value(t, arb.resource_min(sys, e, debt), arb.num(-50))
	testing.expect_value(t, arb.resource_min(sys, e, hp), arb.num(0))
	testing.expect_value(t, arb.resource_min(sys, {}, debt), arb.Number{})
	entries: [4]arb.Resource_Entry
	n, _ := arb.query_resources(sys, e, entries[:])
	testing.expect_value(t, n, 2)
	testing.expect_value(t, entries[0].min, arb.num(-50))
	testing.expect_value(t, entries[0].max, arb.num(10))
}

@(test)
test_resource_max_below_min :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	src := "Stat :: pipeline { flat: sum, result = base + flat }\ncap :: attribute { pipeline = Stat, base = 3 }\nr :: resource { min = 5, max = self.cap }\n"
	if !load_source(t, sys, src) {
		return
	}
	e := spawn_ok(t, sys)
	r := res(t, sys, "test::r")
	testing.expect_value(t, arb.resource_max(sys, e, r), arb.num(5))
	entries: [2]arb.Resource_Entry
	arb.query_resources(sys, e, entries[:])
	testing.expect_value(t, entries[0].max, arb.num(5))
	testing.expect_value(t, arb.resource_get(sys, e, r), arb.num(5))
}

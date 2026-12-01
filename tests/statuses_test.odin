package arbiter_tests

import "core:slice"
import "core:strings"
import "core:testing"
import arb "../arbiter"

status :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Status_Id {
	id, ok := arb.lookup_status(sys, name)
	testing.expectf(t, ok, "status %s not found", name, loc = loc)
	return id
}

apply_ok :: proc(t: ^testing.T, sys: ^arb.System, target: arb.Entity, s: arb.Status_Id, source: arb.Entity = {}, loc := #caller_location) -> arb.Status_Inst {
	h, err := arb.apply_status(sys, target, s, source)
	testing.expect_value(t, err, arb.Error.None, loc = loc)
	return h
}

@(test)
test_stacking_policies :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	e := spawn_ok(t, sys)
	src := spawn_ok(t, sys)
	str := attr(t, sys, "testbed_d20::strength")
	poisoned := status(t, sys, "testbed_d20::Poisoned")

	// Stack: -1 strength per stack, at most 3 stacks; tags while present.
	for want in ([]i64{9, 8, 7, 7}) {
		apply_ok(t, sys, e, poisoned, src)
		testing.expect_value(t, arb.get_int(sys, e, str), want)
	}
	testing.expect_value(t, arb.status_stacks(sys, e, poisoned), 3)
	testing.expect_value(t, arb.status_remaining(sys, e, poisoned), 4)
	testing.expect(t, arb.has_tag(sys, e, tag(t, sys, "testbed_d20::state.poisoned")))
	testing.expect(t, arb.remove_status(sys, e, poisoned))
	testing.expect_value(t, arb.get_int(sys, e, str), 10)
	testing.expect(t, !arb.has_tag(sys, e, tag(t, sys, "testbed_d20::state.poisoned")))
	testing.expect(t, !arb.remove_status(sys, e, poisoned))

	// Extend: durations add up.
	bleeding := status(t, sys, "testbed_bands::Bleeding")
	apply_ok(t, sys, e, bleeding)
	apply_ok(t, sys, e, bleeding)
	testing.expect_value(t, arb.status_remaining(sys, e, bleeding), 6)

	// Replace: a new instance every time.
	conc := status(t, sys, "testbed_d20::Concentrating")
	h1 := apply_ok(t, sys, e, conc, e)
	h2 := apply_ok(t, sys, e, conc, e)
	testing.expect(t, h1 != h2)
	testing.expect(t, arb.has_status(sys, e, conc))

	// Replace_If_Stronger: power = source.level.
	haste := status(t, sys, "testbed_d20::Haste")
	level := attr(t, sys, "testbed_d20::level")
	strong, weak, equal := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	arb.set_base(sys, strong, level, arb.num(5))
	arb.set_base(sys, equal, level, arb.num(5))
	first := apply_ok(t, sys, e, haste, strong)
	testing.expect_value(t, apply_ok(t, sys, e, haste, weak), first) // weaker: ignored
	replaced := apply_ok(t, sys, e, haste, equal)
	testing.expect(t, replaced != first) // at least as strong: replaced

	// Ignore (passives): applying again keeps the instance.
	regen := status(t, sys, "testbed_d20::Regeneration")
	r1 := apply_ok(t, sys, e, regen)
	testing.expect_value(t, apply_ok(t, sys, e, regen), r1)

	// Invalid arguments.
	_, err := arb.apply_status(sys, e, 0)
	testing.expect_value(t, err, arb.Error.Invalid_Argument)
	_, err = arb.apply_status(sys, arb.Entity{}, poisoned)
	testing.expect_value(t, err, arb.Error.Invalid_Handle)
}

@(test)
test_live_modifiers_and_breakdown :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	e := spawn_ok(t, sys)
	speed, level := attr(t, sys, "testbed_d20::speed"), attr(t, sys, "testbed_d20::level")
	haste := status(t, sys, "testbed_d20::Haste")
	apply_ok(t, sys, e, haste, e)
	expect_num(t, arb.get(sys, e, speed), 9.9, "speed with haste at level 1") // 9 * 110%
	// The live modifier reads level: changing level recomputes speed (a static dependency).
	arb.set_base(sys, e, level, arb.num(3))
	expect_num(t, arb.get(sys, e, speed), 11.7, "speed with haste at level 3")

	out: [4]arb.Contribution
	n, total := arb.breakdown(sys, e, speed, out[:])
	testing.expect_value(t, n, 1)
	testing.expect_value(t, total, 1)
	testing.expect_value(t, out[0].status, haste)
	testing.expect_value(t, out[0].value, arb.num(30))
	pct, _ := arb.lookup_bucket(sys, speed, "percent")
	testing.expect_value(t, out[0].bucket, pct)

	// API modifiers appear too, with no status, in the order they fold.
	arb.add_modifier(sys, e, speed, 0, arb.num(1))
	n, total = arb.breakdown(sys, e, speed, out[:])
	testing.expect_value(t, total, 2)
	testing.expect_value(t, out[1].status, arb.Status_Id(0))
	n, total = arb.breakdown(sys, e, speed, out[:1]) // a short buffer still reports the total
	testing.expect_value(t, n, 1)
	testing.expect_value(t, total, 2)

	arb.remove_status(sys, e, haste)
	expect_num(t, arb.get(sys, e, speed), 10, "speed after haste") // 9 + 1 flat
}

// Concentration: linked statuses end with their anchor.
@(test)
test_linked_statuses :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	caster, t1, t2 := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	armor := attr(t, sys, "testbed_d20::armor")
	sys.callbacks = near_world()
	shield := status(t, sys, "testbed_d20::Shielded_By_Faith")
	conc := status(t, sys, "testbed_d20::Concentrating")

	use(t, sys, caster, "testbed_d20::Shield_Of_Faith", t1)
	testing.expect_value(t, arb.get_int(sys, t1, armor), 12)
	// Concentrating again (stacking = Replace) ends the previous concentration and its shield.
	use(t, sys, caster, "testbed_d20::Shield_Of_Faith", t2)
	testing.expect(t, !arb.has_status(sys, t1, shield))
	testing.expect_value(t, arb.get_int(sys, t1, armor), 10)
	testing.expect(t, arb.has_status(sys, t2, shield))

	arb.remove_status(sys, caster, conc)
	testing.expect(t, !arb.has_status(sys, t2, shield))
	testing.expect_value(t, arb.get_int(sys, t2, armor), 10)

	// Destroying the caster ends its concentration everywhere.
	use(t, sys, caster, "testbed_d20::Shield_Of_Faith", t1)
	statuses_before := sys.status_count
	arb.destroy_entity(sys, caster)
	testing.expect(t, !arb.has_status(sys, t1, shield))
	testing.expect_value(t, sys.status_count, statuses_before - 2)

	// Without its anchor, a dependent status is refused: nothing changes, and it is logged.
	start := arb.log_cursor(sys)
	_, err := arb.apply_status(sys, t2, shield, t1)
	testing.expect_value(t, err, arb.Error.Missing_Anchor)
	testing.expect(t, !arb.has_status(sys, t2, shield))
	_, err = arb.apply_status(sys, t2, shield) // no source at all
	testing.expect_value(t, err, arb.Error.Missing_Anchor)
	testing.expect(t, strings.contains(log_text(sys, start), "status refused e3.1 testbed_d20::Shielded_By_Faith: needs source.testbed_d20::Concentrating"))
}

@(private="file")
ANCHOR_SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
armor :: attribute { pipeline = Stat }
Focus :: status { stacking = .Replace }
// Shared: whoever refreshes it takes it over, and it follows their Focus from then on.
Ward :: status { instances = .Shared, ends_with = source.Focus, modifiers { armor.flat = 1 } }
// Owner-held: a stance and what it grants to the same entity.
Stance :: status { }
Riposte :: status { ends_with = $Stance }
`

@(test)
test_anchor_holders_and_takeover :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, ANCHOR_SOURCE) {
		return
	}
	focus, ward := status(t, sys, "test::Focus"), status(t, sys, "test::Ward")
	a, b, target := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	apply_ok(t, sys, a, focus, a)
	apply_ok(t, sys, b, focus, b)
	w := apply_ok(t, sys, target, ward, a)
	// b takes the shared Ward over: it now follows b's Focus, not a's.
	testing.expect_value(t, apply_ok(t, sys, target, ward, b), w)
	arb.remove_status(sys, a, focus)
	testing.expect(t, arb.has_status(sys, target, ward))
	arb.remove_status(sys, b, focus)
	testing.expect(t, !arb.has_status(sys, target, ward))

	// A refused takeover leaves the instance as it was.
	apply_ok(t, sys, a, focus, a)
	w = apply_ok(t, sys, target, ward, a)
	_, err := arb.apply_status(sys, target, ward, b) // b is not focusing
	testing.expect_value(t, err, arb.Error.Missing_Anchor)
	arb.remove_status(sys, a, focus)
	testing.expect(t, !arb.has_status(sys, target, ward))

	// Anchors held by the owner.
	stance, riposte := status(t, sys, "test::Stance"), status(t, sys, "test::Riposte")
	_, err = arb.apply_status(sys, a, riposte)
	testing.expect_value(t, err, arb.Error.Missing_Anchor)
	apply_ok(t, sys, a, stance)
	apply_ok(t, sys, a, riposte, b) // the source does not matter: the owner holds the anchor
	arb.remove_status(sys, a, stance)
	testing.expect(t, !arb.has_status(sys, a, riposte))
}

@(test)
test_template_statuses_and_destroy :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	troll := spawn_ok(t, sys, templ(t, sys, "testbed_d20::troll"))
	testing.expect(t, arb.has_status(sys, troll, status(t, sys, "testbed_d20::Regeneration")))
	testing.expect(t, arb.has_tag(sys, troll, tag(t, sys, "testbed_d20::senses.darkvision")))
	testing.expect_value(t, arb.resource_get(sys, troll, res(t, sys, "testbed_d20::hp")), arb.num(30))

	// Destroying an entity frees its statuses and their modifiers; statuses it applied to
	// others keep running with a stale source.
	victim := spawn_ok(t, sys)
	poisoned := status(t, sys, "testbed_d20::Poisoned")
	apply_ok(t, sys, troll, poisoned, victim)
	apply_ok(t, sys, victim, poisoned, troll)
	mods, statuses := sys.modifier_count, sys.status_count
	arb.destroy_entity(sys, victim)
	testing.expect_value(t, sys.status_count, statuses - 1)
	testing.expect_value(t, sys.modifier_count, mods - 1)
	testing.expect(t, arb.has_status(sys, troll, poisoned))
	testing.expect(t, arb.remove_status(sys, troll, poisoned)) // its source is gone: still removable
	testing.expect_value(t, arb.get_int(sys, troll, attr(t, sys, "testbed_d20::strength")), 18)
}

@(private="file")
TURNS_SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
speed :: attribute { pipeline = Stat }
hp :: resource { max = 100 }
Turn_Started :: event(entity: Entity)
Turn_Ended   :: event(entity: Entity)
Round_Ended  :: event()
Fast :: check<who>() -> (total) {
    total := who.speed
    #Rolled
}
Ticker :: status {
    duration = 2 per Turn_Ended(owner)
    on after Turn_Started when [ev.entity == owner] {
        modify(owner.hp, -1)
    }
}
Start_Tick :: status {
    duration = 1 per Turn_Started(owner)
    on after Turn_Started when [ev.entity == owner] {
        modify(owner.hp, -10)
    }
}
Lasting :: status { duration = 2 per Round_Ended }
`

// The old scheduler's behaviour, from the game's turn loop: turn counts, round counts, and a
// count that runs out on the turn start whose hook it follows.
@(test)
test_turn_loop_durations :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, TURNS_SOURCE) {
		return
	}
	speed := attr(t, sys, "test::speed")
	hp := res(t, sys, "test::hp")
	a, b, c := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	arb.set_base(sys, a, speed, arb.num(5))
	arb.set_base(sys, b, speed, arb.num(9))
	arb.set_base(sys, c, speed, arb.num(5))
	apply_ok(t, sys, a, status(t, sys, "test::Ticker"))
	apply_ok(t, sys, a, status(t, sys, "test::Start_Tick"))
	lasting := status(t, sys, "test::Lasting")
	apply_ok(t, sys, c, lasting)

	// Highest initiative first; a and c tie: the order given.
	loop, ok := turn_loop_begin(sys, "test", {a, b, c}, "test::Fast")
	if !testing.expect(t, ok) {
		return
	}
	testing.expect(t, slice.equal(loop.order[:3], []arb.Entity{b, a, c}))
	testing.expect_value(t, arb.order_of(sys, b), arb.order_of(sys, a) - 1)
	testing.expect_value(t, turn_loop_current(&loop), b)

	turn_loop_next(&loop) // a's first turn: Ticker -1, Start_Tick -10 and expires at once
	testing.expect_value(t, turn_loop_current(&loop), a)
	testing.expect_value(t, arb.resource_get(sys, a, hp), arb.num(89))
	testing.expect(t, !arb.has_status(sys, a, status(t, sys, "test::Start_Tick")))
	turn_loop_next(&loop) // c
	turn_loop_next(&loop) // round 2: b; Lasting on c counted down once at the end of round 1
	testing.expect_value(t, loop.round, 2)
	testing.expect_value(t, arb.status_remaining(sys, c, lasting), 1)
	turn_loop_next(&loop) // a's second turn: Ticker -1 (its last)
	testing.expect_value(t, arb.resource_get(sys, a, hp), arb.num(88))
	turn_loop_next(&loop) // c
	turn_loop_next(&loop) // round 3: Ticker expired at the end of a's 2nd turn, Lasting at the end of round 2
	testing.expect(t, !arb.has_status(sys, a, status(t, sys, "test::Ticker")))
	testing.expect(t, !arb.has_status(sys, c, lasting))
	turn_loop_next(&loop) // a: no more ticks
	testing.expect_value(t, arb.resource_get(sys, a, hp), arb.num(88))
	turn_loop_end(&loop)
	testing.expect_value(t, arb.order_of(sys, a), 0)
}

// An entity acting twice in a row, and a side-based order: the game decides, the counts follow.
@(test)
test_turns_the_game_decides :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, TURNS_SOURCE) {
		return
	}
	started, _ := arb.lookup_event(sys, "test::Turn_Started")
	ended, _ := arb.lookup_event(sys, "test::Turn_Ended")
	round_end, _ := arb.lookup_event(sys, "test::Round_Ended")
	hp := res(t, sys, "test::hp")
	turn :: proc(sys: ^arb.System, started, ended: arb.Event_Id, e: arb.Entity) {
		arb.emit_event(sys, started, arb.arg_entity(e))
		arb.emit_event(sys, ended, arb.arg_entity(e))
	}
	hasty, x, y := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	ticker := status(t, sys, "test::Ticker")
	apply_ok(t, sys, hasty, ticker)
	turn(sys, started, ended, hasty)
	turn(sys, started, ended, hasty) // twice in a row: both turns count
	testing.expect(t, !arb.has_status(sys, hasty, ticker))
	testing.expect_value(t, arb.resource_get(sys, hasty, hp), arb.num(98))

	// Side A (x) acts, then side B (y): one round each, whatever the sizes.
	lasting := status(t, sys, "test::Lasting")
	apply_ok(t, sys, x, lasting)
	apply_ok(t, sys, y, ticker)
	turn(sys, started, ended, x)
	turn(sys, started, ended, y)
	arb.emit_event(sys, round_end)
	testing.expect_value(t, arb.status_remaining(sys, x, lasting), 1)
	testing.expect_value(t, arb.status_remaining(sys, y, ticker), 1)
}

@(test)
test_destroy_during_turns :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, TURNS_SOURCE) {
		return
	}
	speed := attr(t, sys, "test::speed")
	e: [4]arb.Entity
	for &x, i in e {
		x = spawn_ok(t, sys)
		arb.set_base(sys, x, speed, arb.num(i64(10 - i))) // order: e0, e1, e2, e3
		apply_ok(t, sys, x, status(t, sys, "test::Ticker"))
	}
	loop, _ := turn_loop_begin(sys, "test", e[:], "test::Fast")
	turn_loop_next(&loop) // e1
	arb.destroy_entity(sys, e[3]) // a later combatant
	arb.destroy_entity(sys, e[1]) // the current one: its turn ends without a turn end
	turn_loop_next(&loop)
	testing.expect_value(t, turn_loop_current(&loop), e[2])
	turn_loop_next(&loop) // round 2
	testing.expect_value(t, turn_loop_current(&loop), e[0])
	testing.expect_value(t, loop.round, 2)
}

// Ten rounds driven only by statuses, in both rule sets, against golden logs.
@(test)
test_status_fights_golden :: proc(t: ^testing.T) {
	logs: [2]string
	for run_index in 0 ..< 2 {
		sys := new_system(seed = 77)
		defer free_system(sys)
		if !load_testbeds(t, sys) {
			return
		}
		start := arb.log_cursor(sys)

		troll := spawn_ok(t, sys, templ(t, sys, "testbed_d20::troll"))
		goblin := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
		fighter := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
		apply_ok(t, sys, troll, status(t, sys, "testbed_d20::Burning"), fighter)
		apply_ok(t, sys, goblin, status(t, sys, "testbed_d20::Poisoned"), troll)
		apply_ok(t, sys, goblin, status(t, sys, "testbed_d20::Poisoned"), troll)
		sys.callbacks = near_world()
		arb.use_ability(sys, fighter, ability(t, sys, "testbed_d20::Shield_Of_Faith"), {entities = {goblin}})
		loop, _ := turn_loop_begin(sys, "testbed_d20", {troll, goblin, fighter}, "testbed_d20::Initiative")
		for _ in 0 ..< 10 * 3 {
			turn_loop_next(&loop)
		}
		turn_loop_end(&loop)

		scout := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout"))
		warden := spawn_ok(t, sys, templ(t, sys, "testbed_bands::warden"))
		apply_ok(t, sys, scout, status(t, sys, "testbed_bands::Bleeding"))
		apply_ok(t, sys, warden, status(t, sys, "testbed_bands::Rattled"))
		loop, _ = turn_loop_begin(sys, "testbed_bands", {scout, warden}, "testbed_bands::Order")
		for _ in 0 ..< 10 * 2 {
			turn_loop_next(&loop)
		}
		turn_loop_end(&loop)

		b := strings.builder_make(context.temp_allocator)
		records: [512]arb.Log_Record
		cursor := start
		n, lost := arb.log_read(sys, &cursor, records[:])
		testing.expect_value(t, lost, 0)
		arb.write_log(sys, strings.to_writer(&b), records[:n])
		logs[run_index] = strings.to_string(b)
	}
	testing.expect(t, logs[0] == logs[1], "the same script must produce the same log")
	expect_golden(t, "log/statuses_p3b.txt", logs[0])
}

// Per-source instances (the default): different sources coexist; stacking applies within one.
@(test)
test_per_source_instances :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	e, c1, c2 := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	str := attr(t, sys, "testbed_d20::strength")
	bless := status(t, sys, "testbed_d20::Bless")

	b1 := apply_ok(t, sys, e, bless, c1)
	b2 := apply_ok(t, sys, e, bless, c2)
	testing.expect(t, b1 != b2)
	testing.expect_value(t, arb.get_int(sys, e, str), 12)
	testing.expect_value(t, arb.status_instance_count(sys, e, bless), 2)
	testing.expect_value(t, arb.status_stacks(sys, e, bless), 2)
	testing.expect_value(t, apply_ok(t, sys, e, bless, c1), b1) // same source: refreshed in place
	testing.expect_value(t, arb.status_instance_count(sys, e, bless), 2)

	testing.expect(t, arb.remove_status_from(sys, e, bless, c1))
	testing.expect(t, !arb.remove_status_from(sys, e, bless, c1))
	testing.expect_value(t, arb.get_int(sys, e, str), 11)
	apply_ok(t, sys, e, bless, c1)
	testing.expect(t, arb.remove_status(sys, e, bless)) // every instance
	testing.expect_value(t, arb.status_instance_count(sys, e, bless), 0)
	testing.expect_value(t, arb.get_int(sys, e, str), 10)

	// Stack per source: each source has its own count.
	poisoned := status(t, sys, "testbed_d20::Poisoned")
	apply_ok(t, sys, e, poisoned, c1)
	apply_ok(t, sys, e, poisoned, c1)
	apply_ok(t, sys, e, poisoned, c2)
	testing.expect_value(t, arb.status_stacks(sys, e, poisoned), 3)
	testing.expect_value(t, arb.get_int(sys, e, str), 7)

	// .Shared: one instance whoever applies it.
	haste := status(t, sys, "testbed_d20::Haste")
	apply_ok(t, sys, e, haste, c1)
	apply_ok(t, sys, e, haste, c2)
	testing.expect_value(t, arb.status_instance_count(sys, e, haste), 1)
	testing.expect(t, !arb.remove_status_from(sys, e, haste, c1)) // c2 took it over
	testing.expect(t, arb.remove_status_from(sys, e, haste, c2))
}

@(private="file")
PER_SOURCE_DSL :: `
Stat :: pipeline { flat: sum, result = base + flat }
might :: attribute { pipeline = Stat }
Mark :: status { modifiers { might.flat = 1 } }
Mark_All :: effect(t: Entity, a: Entity, b: Entity) {
    apply_status(t, Mark, a)
    apply_status(t, Mark, b)
}
Unmark :: effect(t: Entity, a: Entity) {
    remove_status(t, Mark, a)
}
`

@(test)
test_remove_status_from_dsl :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, PER_SOURCE_DSL) {
		return
	}
	e, a, b := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	might := attr(t, sys, "test::might")
	arb.run_effect(sys, effect(t, sys, "test::Mark_All"), arb.arg(e), arb.arg(a), arb.arg(b))
	testing.expect_value(t, arb.get_int(sys, e, might), 2)
	arb.run_effect(sys, effect(t, sys, "test::Unmark"), arb.arg(e), arb.arg(a))
	testing.expect_value(t, arb.get_int(sys, e, might), 1)
}

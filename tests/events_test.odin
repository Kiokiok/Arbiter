package arbiter_tests

import "core:strings"
import "core:testing"
import arb "../arbiter"

event_id :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Event_Id {
	id, ok := arb.lookup_event(sys, name)
	testing.expectf(t, ok, "event %s not found", name, loc = loc)
	return id
}

log_text :: proc(sys: ^arb.System, from: arb.Log_Cursor) -> string {
	b := strings.builder_make(context.temp_allocator)
	records: [1024]arb.Log_Record
	cursor := from
	depth := 0
	for {
		n, _ := arb.log_read(sys, &cursor, records[:])
		if n == 0 {
			break
		}
		depth = arb.write_log(sys, strings.to_writer(&b), records[:n], depth)
	}
	return strings.to_string(b)
}

@(test)
test_concentration_breaks_on_damage :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	sys.callbacks = near_world()
	caster, ally := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter")), spawn_ok(t, sys)
	conc := status(t, sys, "testbed_d20::Concentrating")
	shield := status(t, sys, "testbed_d20::Shielded_By_Faith")
	hit := effect(t, sys, "testbed_d20::deal_damage")
	max_hp := attr(t, sys, "testbed_d20::max_hp")

	// Damage that cannot be saved against (DC 24 > d20 + 0) breaks it, and the shield with it.
	arb.set_base(sys, caster, max_hp, arb.num(200))
	arb.resource_set(sys, caster, res(t, sys, "testbed_d20::hp"), arb.num(200))
	use(t, sys, caster, "testbed_d20::Shield_Of_Faith", ally)
	testing.expect(t, arb.has_status(sys, ally, shield))
	arb.run_effect(sys, hit, arb.arg(caster), arb.arg(arb.Entity{}), arb.arg(arb.num(50)))
	testing.expect(t, !arb.has_status(sys, caster, conc))
	testing.expect(t, !arb.has_status(sys, ally, shield))

	// Damage to someone else does not.
	use(t, sys, caster, "testbed_d20::Shield_Of_Faith", ally)
	arb.run_effect(sys, hit, arb.arg(ally), arb.arg(arb.Entity{}), arb.arg(arb.num(50)))
	testing.expect(t, arb.has_status(sys, caster, conc))

	// Dropping to 0 hp always breaks it.
	arb.run_effect(sys, hit, arb.arg(caster), arb.arg(arb.Entity{}), arb.arg(arb.num(500)))
	testing.expect(t, !arb.has_status(sys, caster, conc))
}

// Thorns answers physical damage with 2 piercing damage to the attacker (Damaged's `attacker`).
@(test)
test_thorns :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	hp := res(t, sys, "testbed_d20::hp")
	hit := effect(t, sys, "testbed_d20::deal_damage")
	typed := effect(t, sys, "testbed_d20::deal_typed_damage")
	thorns := status(t, sys, "testbed_d20::Thorns")
	fire := tag(t, sys, "testbed_d20::damage.fire")
	attacker, bush := spawn_ok(t, sys), spawn_ok(t, sys)
	apply_ok(t, sys, bush, thorns, bush)
	expect_hp := proc(t: ^testing.T, sys: ^arb.System, e: arb.Entity, hp: arb.Resource_Id, want: i64, loc := #caller_location) {
		testing.expect_value(t, arb.to_int(arb.resource_get(sys, e, hp)), want, loc = loc)
	}
	// Blank entities: 10 hp, armor 10, so 2 less damage lands (at least 1).

	// Physical damage: 4 hits the bush for 2; its thorns' 2 piercing hit the attacker for 1.
	arb.run_effect(sys, hit, arb.arg(bush), arb.arg(attacker), arb.arg(arb.num(4)))
	expect_hp(t, sys, bush, hp, 8)
	expect_hp(t, sys, attacker, hp, 9)
	// Not for fire, not without an attacker, not for its own damage (1 lands each time).
	arb.run_effect(sys, typed, arb.arg(bush), arb.arg(attacker), arb.arg(arb.num(1)), arb.arg(fire))
	arb.run_effect(sys, hit, arb.arg(bush), arb.arg(arb.Entity{}), arb.arg(arb.num(1)))
	arb.run_effect(sys, hit, arb.arg(bush), arb.arg(bush), arb.arg(arb.num(1)))
	expect_hp(t, sys, bush, hp, 5)
	expect_hp(t, sys, attacker, hp, 9)

	// Two thorny creatures: one prick back, no loop (piercing is not physical).
	apply_ok(t, sys, attacker, thorns, attacker)
	arb.run_effect(sys, hit, arb.arg(bush), arb.arg(attacker), arb.arg(arb.num(1)))
	expect_hp(t, sys, bush, hp, 4)
	expect_hp(t, sys, attacker, hp, 8)
}

@(test)
test_fire_resistance :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	s := spawn_ok(t, sys, templ(t, sys, "testbed_d20::salamander"))
	hp := res(t, sys, "testbed_d20::hp")
	typed := effect(t, sys, "testbed_d20::deal_typed_damage")
	fire, cold := tag(t, sys, "testbed_d20::damage.fire"), tag(t, sys, "testbed_d20::damage.cold")
	// 10 - armor 10 / 5 = 8; fire is halved to 4.
	arb.run_effect(sys, typed, arb.arg(s), arb.arg(arb.Entity{}), arb.arg(arb.num(10)), arb.arg(fire))
	testing.expect_value(t, arb.resource_get(sys, s, hp), arb.num(16))
	arb.run_effect(sys, typed, arb.arg(s), arb.arg(arb.Entity{}), arb.arg(arb.num(10)), arb.arg(cold))
	testing.expect_value(t, arb.resource_get(sys, s, hp), arb.num(8))
	// Burning goes through the same event.
	f := spawn_ok(t, sys)
	arb.apply_status(sys, s, status(t, sys, "testbed_d20::Burning"), f)
	turn_loop_begin(sys, "testbed_d20", {s}, "testbed_d20::Initiative")
	// 1d4 + 2, minus armor 2, halved: 0 to 2.
	hp_after := arb.resource_get(sys, s, hp)
	testing.expect(t, hp_after.i >= arb.num(6).i && hp_after.i <= arb.num(8).i, "burning is halved")
}

@(test)
test_bands_reacting_passives :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	v := spawn_ok(t, sys, templ(t, sys, "testbed_bands::veteran"))
	harm := effect(t, sys, "testbed_bands::take_harm")
	stress, momentum := res(t, sys, "testbed_bands::stress"), res(t, sys, "testbed_bands::momentum")
	arb.run_effect(sys, harm, arb.arg(v), arb.arg(arb.num(3))) // Iron_Will: 3 -> 2
	testing.expect_value(t, arb.resource_get(sys, v, stress), arb.num(2))
	testing.expect_value(t, arb.resource_get(sys, v, momentum), arb.num(1)) // Vengeful
	arb.run_effect(sys, harm, arb.arg(v), arb.arg(arb.num(1))) // below 2: unchanged
	testing.expect_value(t, arb.resource_get(sys, v, stress), arb.num(3))
	testing.expect_value(t, arb.resource_get(sys, v, momentum), arb.num(2))
}

@(private="file")
ORDER_SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
level :: attribute { pipeline = Stat }
hits :: resource { max = 1000 }
Ping :: event [trace, count]
Late  :: passive { on before Ping[5] { ev.trace = ev.trace * 10 + 3 } }
Early :: passive { on before Ping[-5] { ev.trace = ev.trace * 10 + 1 } }
Mid   :: passive { on before Ping { ev.trace = ev.trace * 10 + 2 } }
Count :: passive {
    on before Ping {
        ev.count += 1
        ev.trace = ev.trace * 10 + owner.level
    }
}
Stop  :: passive { on before Ping[10] when [ev.trace > 100] { ev.cancelled = true } }
After :: passive { on after Ping { modify(owner.hits, 1) } }
`

@(test)
test_listener_order_and_cancel :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, ORDER_SOURCE) {
		return
	}
	ping := event_id(t, sys, "test::Ping")
	e := spawn_ok(t, sys)
	hits := res(t, sys, "test::hits")
	arb.resource_set(sys, e, hits, {}) // counters start full: empty them
	for name in ([]string{"Late", "Mid", "Early", "After"}) {
		arb.apply_status(sys, e, status(t, sys, strings.concatenate({"test::", name}, context.temp_allocator)))
	}
	// Bands by priority, whatever the application order.
	r, err := arb.emit_event(sys, ping, arb.arg(arb.num(0)), arb.arg(arb.num(0)))
	testing.expect_value(t, err, arb.Error.None)
	testing.expect_value(t, r.fields[0].num, arb.num(123))
	testing.expect(t, !r.cancelled)
	testing.expect_value(t, arb.resource_get(sys, e, hits), arb.num(1))

	// Cancelled: no after-listeners.
	arb.apply_status(sys, e, status(t, sys, "test::Stop"))
	r, _ = arb.emit_event(sys, ping, arb.arg(arb.num(0)), arb.arg(arb.num(0)))
	testing.expect(t, r.cancelled)
	testing.expect_value(t, arb.resource_get(sys, e, hits), arb.num(1))

	// Within a priority: ascending order keys, then grant order (keys 0 by default).
	a, b, c := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	level := attr(t, sys, "test::level")
	for x, i in ([]arb.Entity{a, b, c}) {
		arb.set_base(sys, x, level, arb.num(i64(1 + 4 * i))) // traces 1, 5, 9
	}
	count := status(t, sys, "test::Count")
	for x in ([]arb.Entity{c, a, b}) {
		arb.apply_status(sys, x, count)
	}
	arb.remove_status(sys, e, status(t, sys, "test::Stop"))
	r, _ = arb.emit_event(sys, ping, arb.arg(arb.num(0)), arb.arg(arb.num(0)))
	testing.expect_value(t, r.fields[0].num, arb.num(129153)) // Early, e's Mid, then c, a, b, Late
	testing.expect_value(t, r.fields[1].num, arb.num(3))
	arb.set_order(sys, b, -2)
	arb.set_order(sys, a, -1)
	r, _ = arb.emit_event(sys, ping, arb.arg(arb.num(0)), arb.arg(arb.num(0)))
	testing.expect_value(t, r.fields[0].num, arb.num(151293)) // b, a before the key-0 listeners
	arb.set_order(sys, a, -2) // equal keys: grant order
	r, _ = arb.emit_event(sys, ping, arb.arg(arb.num(0)), arb.arg(arb.num(0)))
	testing.expect_value(t, r.fields[0].num, arb.num(115293))

	// Wrong arguments.
	_, err = arb.emit_event(sys, ping, arb.arg(arb.num(0)))
	testing.expect_value(t, err, arb.Error.Invalid_Argument)
	_, err = arb.emit_event(sys, ping, arb.arg(e), arb.arg(arb.num(0)))
	testing.expect_value(t, err, arb.Error.Invalid_Argument)
}

@(private="file")
CHANGES_SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
level :: attribute { pipeline = Stat }
hp :: resource { max = 100 }
marks :: resource { min = -1000, max = 1000 }
Hit :: event(target: Entity, source: Entity) [amount]
Mark :: status { }
Echo :: status { on after Hit when [ev.target == owner] { modify($marks, 1) } }

// Ends itself on the first hit; the other listeners of the same dispatch still run.
Fragile :: status {
    on after Hit when [ev.target == owner] {
        end_self()
        modify(owner.marks, 10)
    }
}
// Adds Echo on the first hit: Echo hears the next hit, not this one.
Spreader :: passive {
    on after Hit when [ev.target == owner && !has_status(owner, Echo)] {
        apply_status(owner, Echo)
    }
}
Thorns :: passive {
    on after Hit when [ev.target == owner && ev.amount > 0] {
        emit Hit(ev.source, owner) [ev.amount]
    }
}
// Wide, not deep: the listener cap stops it.
Noise :: event
Ear :: passive { on Noise { } }
shout :: effect(times: Number) {
    for i in 1 ..= times {
        emit Noise()
    }
}
Doomed :: passive { on after Hit when [ev.target == owner] { destroy(owner) } }
Greeter :: passive {
    on Entity_Spawned { modify(owner.marks, 1) }
    on Status_Applied when [ev.target == owner] { modify(owner.marks, 10) }
}
greeter :: template { resources { marks = 0 }, statuses { Greeter } }
Witness :: passive {
    on after Entity_Destroyed { modify(owner.marks, 1) }
    on Status_Applied when [ev.target == owner && ev.status == Mark] { modify(owner.marks, 100) }
    on Resource_Changed when [ev.entity == owner && ev.resource == hp] { modify(owner.marks, ev.old - ev.new) }
}
strike :: effect(target: Entity, source: Entity, amount: Number) {
    emit Hit(target, source) [amount = amount] {
        modify(target.hp, -ev.amount)
    }
}
`

@(test)
test_changes_during_dispatch :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, CHANGES_SOURCE) {
		return
	}
	strike := effect(t, sys, "test::strike")
	marks := res(t, sys, "test::marks")
	e, other := spawn_ok(t, sys), spawn_ok(t, sys)
	arb.resource_set(sys, e, marks, {})
	arb.apply_status(sys, e, status(t, sys, "test::Fragile"))
	arb.apply_status(sys, e, status(t, sys, "test::Spreader"))
	echo := status(t, sys, "test::Echo")

	arb.run_effect(sys, strike, arb.arg(e), arb.arg(other), arb.arg(arb.num(1)))
	testing.expect(t, !arb.has_status(sys, e, status(t, sys, "test::Fragile")))
	testing.expect(t, arb.has_status(sys, e, echo))
	testing.expect_value(t, arb.resource_get(sys, e, marks), arb.num(10)) // Echo did not hear it
	arb.run_effect(sys, strike, arb.arg(e), arb.arg(other), arb.arg(arb.num(1)))
	testing.expect_value(t, arb.resource_get(sys, e, marks), arb.num(11))
}

@(test)
test_lifecycle_events :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, CHANGES_SOURCE) {
		return
	}
	marks, hp := res(t, sys, "test::marks"), res(t, sys, "test::hp")
	w := spawn_ok(t, sys)
	arb.resource_set(sys, w, marks, {})
	arb.apply_status(sys, w, status(t, sys, "test::Witness"))
	arb.apply_status(sys, w, status(t, sys, "test::Mark")) // Status_Applied: +100
	testing.expect_value(t, arb.resource_get(sys, w, marks), arb.num(100))
	arb.resource_add(sys, w, hp, arb.num(-7)) // Resource_Changed (hp only): +7
	testing.expect_value(t, arb.resource_get(sys, w, marks), arb.num(107))
	x := spawn_ok(t, sys)
	arb.destroy_entity(sys, x) // Entity_Destroyed: +1
	testing.expect_value(t, arb.resource_get(sys, w, marks), arb.num(108))

	// Listeners do not hear the event of the operation that granted them: the greeter's passive
	// misses its own spawn and its own application, then hears the next ones.
	g := spawn_ok(t, sys, templ(t, sys, "test::greeter"))
	testing.expect_value(t, arb.resource_get(sys, g, marks), arb.num(0))
	spawn_ok(t, sys)
	testing.expect_value(t, arb.resource_get(sys, g, marks), arb.num(1))
	arb.apply_status(sys, g, status(t, sys, "test::Mark"))
	testing.expect_value(t, arb.resource_get(sys, g, marks), arb.num(11))
}

@(test)
test_destroy_during_dispatch :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, CHANGES_SOURCE) {
		return
	}
	strike := effect(t, sys, "test::strike")
	marks := res(t, sys, "test::marks")
	w, doomed, other := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	arb.resource_set(sys, w, marks, {})
	arb.apply_status(sys, w, status(t, sys, "test::Witness"))
	arb.apply_status(sys, doomed, status(t, sys, "test::Doomed"))
	arb.apply_status(sys, doomed, status(t, sys, "test::Echo"))
	arb.run_effect(sys, strike, arb.arg(doomed), arb.arg(other), arb.arg(arb.num(1)))
	// Destroyed when the action ended; Echo (after Doomed in the same dispatch) did not run.
	testing.expect(t, !arb.is_alive(sys, doomed))
	testing.expect_value(t, arb.resource_get(sys, w, marks), arb.num(1))
	testing.expect_value(t, arb.listener_count(sys), 3) // Witness's three
}

@(test)
test_runaway_events_abort :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, CHANGES_SOURCE) {
		return
	}
	strike := effect(t, sys, "test::strike")
	hp := res(t, sys, "test::hp")
	a, b := spawn_ok(t, sys), spawn_ok(t, sys)
	thorns := status(t, sys, "test::Thorns")
	arb.apply_status(sys, a, thorns)
	arb.apply_status(sys, b, thorns)

	// Thorns against thorns: the depth limit stops it; what was applied stays.
	start := arb.log_cursor(sys)
	err := arb.run_effect(sys, strike, arb.arg(a), arb.arg(b), arb.arg(arb.num(1)))
	testing.expect_value(t, err, arb.Error.Budget_Exceeded)
	testing.expect(t, sys.budgets.overflows[.Event_Depth] == 1)
	text := log_text(sys, start)
	testing.expect_value(t, strings.count(text, "action aborted"), 1)
	testing.expect(t, strings.contains(text, "budget Event_Depth exceeded"))
	testing.expect(t, arb.resource_get(sys, a, hp).i < arb.num(100).i)

	// The next action starts fresh.
	arb.remove_status(sys, b, thorns)
	err = arb.run_effect(sys, strike, arb.arg(a), arb.arg(b), arb.arg(arb.num(1)))
	testing.expect_value(t, err, arb.Error.None)

	// Wide: 20,000 listener runs in one action; the cap (10,000) stops it.
	c := spawn_ok(t, sys)
	arb.apply_status(sys, c, status(t, sys, "test::Ear"))
	shout := effect(t, sys, "test::shout")
	err = arb.run_effect(sys, shout, arb.arg(arb.num(9_000)))
	testing.expect_value(t, err, arb.Error.None)
	err = arb.run_effect(sys, shout, arb.arg(arb.num(20_000)))
	testing.expect_value(t, err, arb.Error.Budget_Exceeded)
	testing.expectf(t, sys.budgets.overflows[.Listener_Calls] == 1, "%v", sys.budgets.overflows)

	// The instruction budget is shared by every run of the action: thorns against thorns, now
	// stopped by instructions before the depth limit.
	sys.instruction_budget = 300
	arb.apply_status(sys, b, thorns)
	err = arb.run_effect(sys, strike, arb.arg(a), arb.arg(b), arb.arg(arb.num(1)))
	testing.expect_value(t, err, arb.Error.Budget_Exceeded)
	testing.expect(t, sys.budgets.overflows[.Instructions] >= 1)
}

// Subject listeners (`ev.target == owner`) and the same filter written so the compiler cannot
// see it give the same log.
@(test)
test_subject_index_matches_global :: proc(t: ^testing.T) {
	SUBJECT :: `
Stat :: pipeline { flat: sum, result = base + flat }
hp :: resource { max = 1000 }
Hit :: event(target: Entity) [amount]
Guard :: passive { on before Hit when [ev.target == owner] { ev.amount -= 1 } }
Sting :: passive { on after Hit when [ev.target == owner && ev.amount > 2] { modify(owner.hp, 1) } }
strike :: effect(target: Entity, amount: Number) {
    emit Hit(target) [amount] {
        modify(target.hp, -ev.amount)
    }
}
Fight :: effect(a: Entity, b: Entity, c: Entity) {
    for i in 1 ..= 30 {
        strike(a, range(0, 6))
        strike(b, range(0, 6))
        strike(c, range(0, 6))
    }
}
`
	logs: [2]string
	for variant in 0 ..< 2 {
		source := SUBJECT
		if variant == 1 {
			s, _ := strings.replace_all(SUBJECT, "ev.target == owner", "!(ev.target != owner)", context.temp_allocator)
			source = s
		}
		sys := new_system(seed = 5)
		defer free_system(sys)
		if !load_source(t, sys, source) {
			return
		}
		hit, _ := arb.lookup_event(sys, "test::Hit")
		subjects := sys.defs.events[hit].subjects
		testing.expect_value(t, card(subjects), variant == 0 ? 1 : 0)
		start := arb.log_cursor(sys)
		e: [3]arb.Entity
		for &x, i in e {
			x = spawn_ok(t, sys)
			if i != 1 {
				arb.apply_status(sys, x, status(t, sys, "test::Guard"))
			}
			arb.apply_status(sys, x, status(t, sys, "test::Sting"))
		}
		arb.run_effect(sys, effect(t, sys, "test::Fight"), arb.arg(e[0]), arb.arg(e[1]), arb.arg(e[2]))
		logs[variant] = log_text(sys, start)
	}
	testing.expect(t, logs[0] == logs[1], "subject dispatch must match a full scan")
	testing.expect(t, strings.count(logs[0], "resource") > 60)
}

// Statuses, concentration, resistance and reacting passives over ten rounds of both testbeds.
@(test)
test_event_fights_golden :: proc(t: ^testing.T) {
	logs: [2]string
	for run_index in 0 ..< 2 {
		sys := new_system(seed = 4242)
		defer free_system(sys)
		sys.callbacks = near_world()
		if !load_testbeds(t, sys) {
			return
		}
		start := arb.log_cursor(sys)
		cleric := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
		salamander := spawn_ok(t, sys, templ(t, sys, "testbed_d20::salamander"))
		goblin := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
		shield_of_faith := ability(t, sys, "testbed_d20::Shield_Of_Faith")
		arb.use_ability(sys, cleric, shield_of_faith, {entities = {goblin}})
		arb.apply_status(sys, salamander, status(t, sys, "testbed_d20::Burning"), cleric)
		loop, _ := turn_loop_begin(sys, "testbed_d20", {cleric, salamander, goblin}, "testbed_d20::Initiative")
		attack := ability(t, sys, "testbed_d20::Attack")
		for _ in 0 ..< 10 * 3 {
			// Everyone attacks the cleric (who parries once per round) twice per turn: the second
			// attack has no action left. Actions come back with Action_Economy.
			if who := turn_loop_current(&loop); who != cleric && who != {} {
				arb.use_ability(sys, who, attack, {entities = {cleric}})
				arb.use_ability(sys, who, attack, {entities = {cleric}})
			}
			turn_loop_next(&loop)
		}
		turn_loop_end(&loop)

		vet := spawn_ok(t, sys, templ(t, sys, "testbed_bands::veteran"))
		danger := effect(t, sys, "testbed_bands::face_danger")
		for _ in 0 ..< 10 {
			arb.run_effect(sys, danger, arb.arg(vet))
		}
		logs[run_index] = log_text(sys, start)
	}
	testing.expect(t, logs[0] == logs[1], "the same script must produce the same log")
	expect_golden(t, "log/events_p4a.txt", logs[0])
}

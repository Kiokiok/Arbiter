package arbiter_tests

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import arb "../arbiter"

effect :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Effect_Id {
	id, ok := arb.lookup_effect(sys, name)
	testing.expectf(t, ok, "effect %s not found", name, loc = loc)
	return id
}

run :: proc(t: ^testing.T, sys: ^arb.System, name: string, args: ..arb.Arg, loc := #caller_location) {
	testing.expect_value(t, arb.run_effect(sys, effect(t, sys, name, loc), ..args), arb.Error.None, loc = loc)
}

@(test)
test_deal_damage_testbed :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	g := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	hp := res(t, sys, "testbed_d20::hp")
	prone := tag(t, sys, "testbed_d20::state.prone")

	// armor 12 → reduction 12 / 5 = 2.4; 5 - 2.4 = 2.6; 7 - 2.6 = 4.4 → 4 (whole numbers, down).
	run(t, sys, "testbed_d20::deal_damage", arb.arg(g), arb.arg(arb.Entity{}), arb.arg(arb.num(5)))
	testing.expect_value(t, arb.resource_get(sys, g, hp), arb.num(4))
	testing.expect(t, !arb.has_tag(sys, g, prone))
	// At least 1 damage, and 0 damage does nothing.
	run(t, sys, "testbed_d20::deal_damage", arb.arg(g), arb.arg(arb.Entity{}), arb.arg(arb.num(1)))
	testing.expect_value(t, arb.resource_get(sys, g, hp), arb.num(3))
	run(t, sys, "testbed_d20::deal_damage", arb.arg(g), arb.arg(arb.Entity{}), arb.arg(arb.num(0)))
	testing.expect_value(t, arb.resource_get(sys, g, hp), arb.num(3))
	// Down to 0: prone; healing back up removes it.
	run(t, sys, "testbed_d20::deal_damage", arb.arg(g), arb.arg(arb.Entity{}), arb.arg(arb.num(50)))
	testing.expect_value(t, arb.resource_get(sys, g, hp), arb.num(0))
	testing.expect(t, arb.has_tag(sys, g, prone))
	run(t, sys, "testbed_d20::heal", arb.arg(g), arb.arg(arb.num(3)))
	testing.expect_value(t, arb.resource_get(sys, g, hp), arb.num(3))
	testing.expect(t, !arb.has_tag(sys, g, prone))

	// Loops (Flurry_Of_Blows, 3 hits of 3, 4, 5 after a 2.4 reduction). Each hit is applied and
	// rounded separately: 7 - 1 (min 1) → 6, - 1.6 → 4, - 2.6 → 1.
	sys.callbacks = near_world()
	f := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	flurry := ability(t, sys, "testbed_d20::Flurry_Of_Blows")
	r := arb.use_ability(sys, g, flurry, {entities = {f}}, arb.arg(arb.num(3)))
	testing.expect(t, r.used)
	testing.expect_value(t, arb.resource_get(sys, f, hp), arb.num(1))

	// Costs on a resource family member with a fixed index: two level 1 slots, then none.
	slot1 := res(t, sys, "testbed_d20::spell_slot[1]")
	missile := ability(t, sys, "testbed_d20::Magic_Missile")
	action := res(t, sys, "testbed_d20::action")
	for _ in 0 ..< 2 {
		arb.resource_set(sys, g, action, arb.num(1))
		testing.expect(t, arb.use_ability(sys, g, missile, {entities = {f}}).used)
	}
	arb.resource_set(sys, g, action, arb.num(1))
	r = arb.use_ability(sys, g, missile, {entities = {f}})
	testing.expect(t, !r.used && r.fail.reason == .Not_Enough && r.fail.resource == slot1)
	testing.expect_value(t, arb.resource_get(sys, g, slot1), arb.num(0))
}

@(test)
test_band_effects :: proc(t: ^testing.T) {
	sys := new_system(seed = 8)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	w := spawn_ok(t, sys, templ(t, sys, "testbed_bands::warden"))
	stress := res(t, sys, "testbed_bands::stress")
	momentum := res(t, sys, "testbed_bands::momentum")
	shaken := tag(t, sys, "testbed_bands::condition.shaken")

	// stress_factor 0.5: 4 harm → 2 stress.
	run(t, sys, "testbed_bands::take_harm", arb.arg(w), arb.arg(arb.num(4)))
	testing.expect_value(t, arb.resource_get(sys, w, stress), arb.num(2))
	run(t, sys, "testbed_bands::take_harm", arb.arg(w), arb.arg(arb.num(20)))
	testing.expect_value(t, arb.resource_get(sys, w, stress), arb.num(8)) // max 6 + iron 2
	testing.expect(t, arb.has_tag(sys, w, shaken))

	arb.resource_set(sys, w, momentum, arb.num(3))
	run(t, sys, "testbed_bands::recover", arb.arg(w), arb.arg(arb.num(5)))
	testing.expect_value(t, arb.resource_get(sys, w, momentum), arb.num(0))
	testing.expect_value(t, arb.resource_get(sys, w, stress), arb.num(5))
	testing.expect(t, !arb.has_tag(sys, w, shaken))
}

// Control flow semantics, from a dedicated module.
@(private="file")
FLOW_SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
a :: attribute { pipeline = Stat }
b :: attribute { pipeline = Stat }
dex :: attribute { pipeline = Stat, base = 10 }
dex_mod :: attribute { pipeline = Stat, derived = (self.dex - 10) / 2 }
hp :: resource { max = 100 }
kind :: tag { fire, ice }

Twice :: formula Base_Value * 2
Base_Value :: const 21
Inner :: formula {
    x := 3
    return x * Twice
}
Outer :: formula {
    y := Inner + 1
    return y
}

classify :: effect(e: Entity, n: Number) {
    if n < 0 {
        set_base(e.a, -1)
    } else if n == 0 {
        set_base(e.a, 0)
    } else if n < 10 {
        set_base(e.a, 1)
    } else {
        set_base(e.a, 2)
    }
}

pick :: effect(e: Entity, t: Tag) {
    switch t {
    case kind.fire:
        set_base(e.b, 1)
    case kind.ice:
        set_base(e.b, 2)
    case:
        set_base(e.b, 3)
    }
}

sum_range :: effect(e: Entity, lo: Number, hi: Number, inclusive: Bool) {
    total := 0
    if inclusive {
        for i in lo ..= hi {
            total += i
        }
    } else {
        for i in lo ..< hi {
            total += i
        }
    }
    set_base(e.a, total)
}

early :: effect(e: Entity) {
    set_base(e.a, 1)
    return
}

assign_ops :: effect(e: Entity) {
    x := 10
    x -= 3
    x += 5
    x = 1 + x
    set_base(e.a, x)
}

// Reads after writes see current values: dex changes, dex_mod is recomputed mid-effect.
reread :: effect(e: Entity) {
    set_base(e.dex, 18)
    set_base(e.b, e.dex_mod)
}

dice_param :: effect(e: Entity, d: Dice) {
    set_base(e.a, roll(d))
}

spin :: effect(e: Entity, n: Number) {
    for i in 1 ..= n {
        modify(e.hp, -1)
    }
}
`

@(test)
test_control_flow :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, FLOW_SOURCE) {
		return
	}
	e := spawn_ok(t, sys)
	a, b := attr(t, sys, "test::a"), attr(t, sys, "test::b")
	get_a :: proc(sys: ^arb.System, e: arb.Entity, a: arb.Attribute_Id) -> i64 { return arb.get_int(sys, e, a) }

	for c in ([][2]i64{{-5, -1}, {0, 0}, {3, 1}, {9, 1}, {10, 2}, {500, 2}}) {
		run(t, sys, "test::classify", arb.arg(e), arb.arg(arb.num(c[0])))
		testing.expectf(t, get_a(sys, e, a) == c[1], "classify(%d) = %d, want %d", c[0], get_a(sys, e, a), c[1])
	}

	fire, ice := tag(t, sys, "test::kind.fire"), tag(t, sys, "test::kind.ice")
	run(t, sys, "test::pick", arb.arg(e), arb.arg(fire))
	testing.expect_value(t, arb.get_int(sys, e, b), 1)
	run(t, sys, "test::pick", arb.arg(e), arb.arg(ice))
	testing.expect_value(t, arb.get_int(sys, e, b), 2)
	run(t, sys, "test::pick", arb.arg(e), arb.arg(tag(t, sys, "test::kind")))
	testing.expect_value(t, arb.get_int(sys, e, b), 3)

	Range_Case :: struct { lo, hi: i64, inclusive: bool, want: i64 }
	for c in ([]Range_Case{{1, 4, true, 10}, {1, 4, false, 6}, {5, 5, true, 5}, {5, 5, false, 0}, {5, 1, true, 0}, {-2, 2, true, 0}}) {
		run(t, sys, "test::sum_range", arb.arg(e), arb.arg(arb.num(c.lo)), arb.arg(arb.num(c.hi)), arb.arg(c.inclusive))
		testing.expectf(t, get_a(sys, e, a) == c.want, "sum %d..%d (%v) = %d, want %d", c.lo, c.hi, c.inclusive, get_a(sys, e, a), c.want)
	}

	run(t, sys, "test::early", arb.arg(e))
	testing.expect_value(t, arb.get_int(sys, e, a), 1)
	run(t, sys, "test::assign_ops", arb.arg(e))
	testing.expect_value(t, arb.get_int(sys, e, a), 13)
	run(t, sys, "test::reread", arb.arg(e))
	testing.expect_value(t, arb.get_int(sys, e, b), 4)
	run(t, sys, "test::dice_param", arb.arg(e), arb.arg(arb.Dice{3, 1}))
	testing.expect_value(t, arb.get_int(sys, e, a), 3)

	// Block formulas call each other and inline expression formulas: 3 * 42 + 1.
	outer, _ := arb.lookup_formula(sys, "test::Outer")
	v, err := arb.eval_formula(sys, outer)
	testing.expect_value(t, err, arb.Error.None)
	testing.expect_value(t, v.num, arb.num(127))
}

@(test)
test_run_effect_arguments :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	testing.expect_value(t, arb.run_effect(sys, 1), arb.Error.Not_Loaded)
	if !load_source(t, sys, FLOW_SOURCE) {
		return
	}
	e := spawn_ok(t, sys)
	classify := effect(t, sys, "test::classify")
	testing.expect_value(t, arb.effect_param_count(sys, classify), 2)
	testing.expect_value(t, arb.run_effect(sys, classify, arb.arg(e)), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.run_effect(sys, classify, arb.arg(arb.num(1)), arb.arg(e)), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.run_effect(sys, 0, arb.arg(e)), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.run_effect(sys, 999, arb.arg(e)), arb.Error.Invalid_Argument)

	// A stale entity: the effect runs, its changes are no-ops.
	gone := spawn_ok(t, sys)
	arb.destroy_entity(sys, gone)
	before := sys.log.next
	testing.expect_value(t, arb.run_effect(sys, classify, arb.arg(gone), arb.arg(arb.num(5))), arb.Error.None)
	testing.expect_value(t, sys.log.next, before)
}

// Running out of instructions stops the effect: what it already changed stays.
@(test)
test_effect_budget_abort :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, FLOW_SOURCE) {
		return
	}
	e := spawn_ok(t, sys)
	hp := res(t, sys, "test::hp")
	sys.instruction_budget = 200
	err := arb.run_effect(sys, effect(t, sys, "test::spin"), arb.arg(e), arb.arg(arb.num(1000)))
	testing.expect_value(t, err, arb.Error.Budget_Exceeded)
	left := arb.to_int(arb.resource_get(sys, e, hp))
	testing.expectf(t, left < 100 && left > 0, "partial: %d hp left", left)
	sys.instruction_budget = arb.INSTRUCTION_BUDGET
	testing.expect_value(t, arb.run_effect(sys, effect(t, sys, "test::spin"), arb.arg(e), arb.arg(arb.num(5))), arb.Error.None)
	testing.expect_value(t, arb.to_int(arb.resource_get(sys, e, hp)), left - 5)
}

// Effects can call effects up to MAX_FRAMES deep.
@(test)
test_deep_effect_calls :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "Stat :: pipeline { flat: sum, result = base + flat }\nlevel :: attribute { pipeline = Stat }\n")
	strings.write_string(&b, "E0 :: effect(t: Entity, n: Number) {\n    set_base(t.level, n)\n}\n")
	DEPTH :: arb.MAX_FRAMES - 1
	for i in 1 ..< DEPTH {
		fmt.sbprintf(&b, "E%d :: effect(t: Entity, n: Number) {{\n    E%d(t, n + 1)\n}}\n", i, i - 1)
	}
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, strings.to_string(b)) {
		return
	}
	e := spawn_ok(t, sys)
	top, _ := arb.lookup_effect(sys, fmt.tprintf("test::E%d", DEPTH - 1))
	testing.expect_value(t, arb.run_effect(sys, top, arb.arg(e), arb.arg(arb.num(0))), arb.Error.None)
	testing.expect_value(t, arb.get_int(sys, e, attr(t, sys, "test::level")), DEPTH - 1)
}

@(test)
test_effects_do_not_allocate :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	sys.callbacks = near_world()
	a := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	g := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	attack := ability(t, sys, "testbed_d20::Attack")
	action := res(t, sys, "testbed_d20::action")
	heal := effect(t, sys, "testbed_d20::heal")
	saved, saved_temp := context.allocator, context.temp_allocator
	context.allocator = mem.panic_allocator()
	context.temp_allocator = mem.panic_allocator()
	for _ in 0 ..< 200 {
		arb.resource_set(sys, a, action, arb.num(1))
		arb.use_ability(sys, a, attack, {entities = {g}})
		arb.run_effect(sys, heal, arb.arg(g), arb.arg(arb.num(5)))
	}
	context.allocator, context.temp_allocator = saved, saved_temp
}

// A scripted fight in both rule sets, compared with a golden log; run twice: identical.
@(test)
test_effects_log_golden :: proc(t: ^testing.T) {
	logs: [2]string
	for run_index in 0 ..< 2 {
		sys := new_system(seed = 2024)
		defer free_system(sys)
		sys.callbacks = near_world()
		if !load_testbeds(t, sys) {
			return
		}
		start := arb.log_cursor(sys)
		fighter := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
		goblin := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
		action := res(t, sys, "testbed_d20::action")
		attack, wind := ability(t, sys, "testbed_d20::Attack"), ability(t, sys, "testbed_d20::Second_Wind")
		for _ in 0 ..< 3 {
			arb.resource_set(sys, fighter, action, arb.num(1))
			arb.use_ability(sys, fighter, attack, {entities = {goblin}})
		}
		arb.resource_set(sys, fighter, res(t, sys, "testbed_d20::hp"), arb.num(20))
		arb.use_ability(sys, fighter, wind, {})
		arb.use_ability(sys, fighter, wind, {}) // no bonus action left: refused, nothing logged

		scout := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout"))
		for _ in 0 ..< 4 {
			run(t, sys, "testbed_bands::face_danger", arb.arg(scout))
		}
		run(t, sys, "testbed_bands::recover", arb.arg(scout), arb.arg(arb.num(2)))

		b := strings.builder_make(context.temp_allocator)
		records: [128]arb.Log_Record
		cursor := start
		n, _ := arb.log_read(sys, &cursor, records[:])
		arb.write_log(sys, strings.to_writer(&b), records[:n])
		logs[run_index] = strings.to_string(b)
	}
	testing.expect(t, logs[0] == logs[1], "the same script must produce the same log")
	expect_golden(t, "log/effects_p3a.txt", logs[0])
}

#+feature dynamic-literals
package arbiter_tests

import "core:strings"
import "core:testing"
import arb "../arbiter"

// What the natives saw, per test thread (natives here run on the test's own thread).
Native_Seen :: struct {
	number:     arb.Number,
	flag:       bool,
	entity:     arb.Entity,
	tag:        arb.Tag_Id,
	status:     arb.Status_Id,
	ability:    arb.Ability_Id,
	resource:   arb.Resource_Id,
	cue:        arb.Cue_Id,
	dice:       arb.Dice,
	list:       [8]arb.Entity,
	n_list:     int,
	eight:      [8]arb.Number,
	zero_calls: int,
	errors:     [dynamic]arb.Error, // calls a native tried that must be refused
	polymorphed: arb.Status_Id,
	hp:         arb.Resource_Id,
	pure_write: arb.Error,
	pure_roll:  arb.Number,
}

@(thread_local)
seen: Native_Seen

echo_number   :: proc(x: arb.Number) -> arb.Number       { seen.number = x; return arb.number_add(x, arb.num(1)) }
echo_bool     :: proc(b: bool) -> bool                    { seen.flag = b; return !b }
echo_entity   :: proc(e: arb.Entity) -> arb.Entity        { seen.entity = e; return e }
echo_tag      :: proc(t: arb.Tag_Id) -> arb.Tag_Id        { seen.tag = t; return t }
echo_status   :: proc(s: arb.Status_Id) -> arb.Status_Id  { seen.status = s; return s }
echo_ability  :: proc(a: arb.Ability_Id) -> arb.Ability_Id { seen.ability = a; return a }
echo_resource :: proc(r: arb.Resource_Id) -> arb.Resource_Id { seen.resource = r; return r }
echo_cue      :: proc(c: arb.Cue_Id) -> arb.Cue_Id        { seen.cue = c; return c }
echo_dice     :: proc(d: arb.Dice) -> arb.Dice            { seen.dice = d; return {d.count + 1, d.sides} }
count_list    :: proc(l: []arb.Entity) -> arb.Number {
	seen.n_list = copy(seen.list[:], l)
	return arb.num(len(l))
}
record0 :: proc() { seen.zero_calls += 1 }
sum8 :: proc(a, b, c, d, e, f, g, h: arb.Number) -> arb.Number {
	seen.eight = {a, b, c, d, e, f, g, h}
	total: arb.Number
	for x in seen.eight {
		total = arb.number_add(total, x)
	}
	return total
}
sum3_sys :: proc(sys: ^arb.System, a, b, c: arb.Number) -> arb.Number {
	return arb.number_add(arb.number_add(a, b), c)
}

// The plan's example: a wild surge polymorphs on 1..5 of the d100.
wild_surge :: proc(sys: ^arb.System, caster: arb.Entity, roll: arb.Number) {
	if arb.to_int(roll) <= 5 {
		arb.apply_status(sys, caster, seen.polymorphed, caster)
	}
}

// The same, rolling itself.
surge :: proc(sys: ^arb.System, caster: arb.Entity) {
	if arb.to_int(arb.roll(sys, {1, 100})) <= 5 {
		arb.apply_status(sys, caster, seen.polymorphed, caster)
	}
}

// Changes through the API: journaled in previews, logged.
drain :: proc(sys: ^arb.System, e: arb.Entity, amount: arb.Number) -> arb.Number {
	arb.resource_add(sys, e, seen.hp, arb.number_neg(amount))
	return arb.resource_get(sys, e, seen.hp)
}

// Registered .Pure, but tries to write and to roll: both refused.
sneaky :: proc(sys: ^arb.System, e: arb.Entity) -> bool {
	seen.pure_write = arb.resource_set(sys, e, seen.hp, arb.num(1))
	seen.pure_roll = arb.roll(sys, {1, 6})
	return arb.resource_get(sys, e, seen.hp).i > arb.num(50).i
}

is_healthy :: proc(sys: ^arb.System, e: arb.Entity) -> bool {
	return arb.resource_get(sys, e, seen.hp).i > arb.num(50).i
}

// Tries everything that must be refused while a native runs.
meddle :: proc(sys: ^arb.System) {
	append(&seen.errors, arb.init(sys))
	append(&seen.errors, arb.begin_interactive(sys))
	append(&seen.errors, arb.run_async(sys, proc(sys: ^arb.System, user: rawptr) {}))
	files := map[string]string{"x/module.writ" = "module x\n"}
	defer delete(files)
	r := compile_files(sys, files, {"x"})
	append(&seen.errors, r.ok ? arb.Error.None : arb.Error.Invalid_State)
	arb.compile_result_destroy(r, context.allocator)
	arb.destroy(sys) // does nothing
	arb.end_interactive(sys)
}

NATIVE_SOURCE :: `
Plain :: pipeline { flat: sum, result = base + flat }
level :: attribute { pipeline = Plain, base = 1 }
hp    :: resource { max = 100 }
mark  :: tag { a, b }
fx    :: cue { boom }

Tick :: event()
Polymorphed :: status { duration = 1 per Tick }

Zap :: ability { target = single(range = 0), resolve { modify(target.hp, -1) } }

Kinds :: ability {
    target = multi(count = 3, range = 0)
    resolve {
        x := @echo_number(3.5)
        b := @echo_bool(true)
        e := @echo_entity(target)
        t := @echo_tag(mark.b)
        s := @echo_status(Polymorphed)
        z := @echo_ability(Zap)
        r := @echo_resource(hp)
        c := @echo_cue(fx.boom)
        d := @echo_dice(2d6)
        n := @count_list(targets)
        @record0()
        @echo_number(1)
        if !b && e == target && t == mark.b && s == Polymorphed && z == Zap && r == hp && c == fx.boom {
            modify(e.hp, -(x + n + @sum8(1, 2, 3, 4, 5, 6, 7, 8) + @sum3_sys(1, 1, 1) + roll(d) * 0))
        }
    }
}

Wild_Surge :: ability {
    target = self
    resolve { @wild_surge(caster, roll(1d100)) }
}

Surge :: ability {
    target = self
    resolve { @surge(caster) }
}

Drain :: ability {
    target   = single(range = 0)
    requires = @is_healthy(caster)
    filter   = @is_healthy(target)
    resolve {
        left := @drain(target, 10)
        if left < 85 {
            add_tag(target, mark.a)
        }
    }
}

Sneak :: ability {
    target = single(range = 0)
    filter = @sneaky(target)
    resolve { }
}

Meddle :: ability {
    target = self
    resolve { @meddle() }
}

Guard :: check<actor> [bonus] -> (total) {
    total := d20 + bonus
    #Hit [total >= 10 && @is_healthy(actor)]
    #Miss
}

Lucky :: status {
    on before Guard when [ev.actor == owner] {
        ev.bonus += @lucky_bonus()
    }
}

Guarded :: ability {
    target = self
    resolve {
        r := Guard<caster>()
    }
}

dummy :: template { }
`

lucky_bonus :: proc(sys: ^arb.System) -> arb.Number {
	return arb.roll(sys, {1, 4})
}

register_test_natives :: proc(t: ^testing.T, sys: ^arb.System) {
	ok :: proc(t: ^testing.T, err: arb.Error, loc := #caller_location) {
		testing.expect_value(t, err, arb.Error.None, loc = loc)
	}
	ok(t, arb.register_native(sys, "echo_number", echo_number))
	ok(t, arb.register_native(sys, "echo_bool", echo_bool))
	ok(t, arb.register_native(sys, "echo_entity", echo_entity))
	ok(t, arb.register_native(sys, "echo_tag", echo_tag))
	ok(t, arb.register_native(sys, "echo_status", echo_status))
	ok(t, arb.register_native(sys, "echo_ability", echo_ability))
	ok(t, arb.register_native(sys, "echo_resource", echo_resource))
	ok(t, arb.register_native(sys, "echo_cue", echo_cue))
	ok(t, arb.register_native(sys, "echo_dice", echo_dice))
	ok(t, arb.register_native(sys, "count_list", count_list))
	ok(t, arb.register_native(sys, "record0", record0))
	ok(t, arb.register_native(sys, "sum8", sum8))
	ok(t, arb.register_native(sys, "sum3_sys", sum3_sys))
	ok(t, arb.register_native(sys, "wild_surge", wild_surge))
	ok(t, arb.register_native(sys, "surge", surge))
	ok(t, arb.register_native(sys, "drain", drain))
	ok(t, arb.register_native(sys, "is_healthy", is_healthy, {.Pure}))
	ok(t, arb.register_native(sys, "sneaky", sneaky, {.Pure}))
	ok(t, arb.register_native(sys, "meddle", meddle))
	ok(t, arb.register_native(sys, "lucky_bonus", lucky_bonus))
	// Unsupported types do not compile, e.g.:
	//     arb.register_native(sys, "bad", proc(f: f32) {})
	//     -> "arbiter: register_native: unsupported parameter or result type (...)"
}

native_system :: proc(t: ^testing.T) -> (^arb.System, bool) {
	sys := new_system()
	seen = {}
	register_test_natives(t, sys)
	if !load_source(t, sys, NATIVE_SOURCE) {
		return sys, false
	}
	seen.polymorphed = status(t, sys, "test::Polymorphed")
	seen.hp = res(t, sys, "test::hp")
	return sys, true
}

@(test)
test_native_registration :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	testing.expect_value(t, arb.register_native(sys, "echo_number", echo_number), arb.Error.None)
	testing.expect_value(t, arb.register_native(sys, "echo_number", echo_bool), arb.Error.Invalid_Argument) // taken
	testing.expect_value(t, arb.register_native(sys, "9lives", echo_bool), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.register_native(sys, "has space", echo_bool), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.register_native(sys, "", echo_bool), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.native_count(sys), 1)
	id, found := arb.lookup_native(sys, "echo_number")
	testing.expect(t, found && id == 0)
	_, missing := arb.lookup_native(sys, "nope")
	testing.expect(t, !missing)
}

@(test)
test_native_types_and_arities :: proc(t: ^testing.T) {
	sys, ok := native_system(t)
	defer free_system(sys)
	if !ok {
		return
	}
	a := spawn_ok(t, sys)
	b := spawn_ok(t, sys)
	c := spawn_ok(t, sys)
	hp := seen.hp
	r := arb.use_ability(sys, a, ability(t, sys, "test::Kinds"), {entities = {b, c}})
	testing.expect(t, r.used)
	expect_num(t, seen.number, 1, "the last echo_number") // the statement call, its result dropped
	testing.expect(t, seen.flag && seen.entity == b)
	testing.expect_value(t, seen.tag, tag(t, sys, "test::mark.b"))
	testing.expect_value(t, seen.status, seen.polymorphed)
	testing.expect_value(t, seen.ability, ability(t, sys, "test::Zap"))
	testing.expect_value(t, seen.resource, hp)
	testing.expect_value(t, seen.cue, cue_id(t, sys, "test::fx.boom"))
	testing.expect_value(t, seen.dice, arb.Dice{2, 6})
	testing.expect(t, seen.n_list == 2 && seen.list[0] == b && seen.list[1] == c)
	testing.expect_value(t, seen.zero_calls, 1)
	for x, i in seen.eight {
		expect_num(t, x, f64(i + 1), "sum8 argument")
	}
	// x 4.5 (3.5 + 1), n 2, sum8 36, sum3 3: 45.5 off, rounded down to 54.
	expect_num(t, arb.resource_get(sys, b, hp), 54, "hp")
}

@(test)
test_native_compile_errors :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	seen = {}
	register_test_natives(t, sys)
	Case :: struct {
		source: string,
		code:   string,
		text:   string,
	}
	cases := []Case{
		{"A :: ability { target = self, resolve { @nobody(caster) } }", "E0301", "unknown native procedure '@nobody'"},
		{"A :: ability { target = self, resolve { @echo_bool(caster) } }", "E0303", ""},
		{"A :: ability { target = self, resolve { @sum8(1, 2) } }", "E0304", "'@sum8' takes 8 arguments, found 2"},
		{"A :: ability { target = single(range = 0), filter = @drain(target, 1) > 0, resolve { } }", "E0311", "not registered as .Pure"},
		{"Plain :: pipeline { flat: sum, result = base + flat }\nx :: attribute { pipeline = Plain, derived = @echo_number(1) }", "E0311", "attribute, resource or pipeline"},
		{"K :: formula @echo_number(1)", "E0311", "consts and formulas"},
		{"A :: ability { target = self, resolve { @ echo_bool(true) } }", "E0101", "'@' is followed by the name"},
		{"A :: ability { target = self, resolve { @record0 } }", "E0101", "called with parentheses"},
	}
	for c in cases {
		files := map[string]string{"test/module.writ" = "module test\n", "test/main.writ" = c.source}
		defer delete(files)
		r := compile_files(sys, files, {"test"})
		defer arb.compile_result_destroy(r, context.allocator)
		text := diagnostics_text(r.diagnostics, context.temp_allocator)
		testing.expectf(t, !r.ok && strings.contains(text, c.code) && strings.contains(text, c.text), "%s:\n%s", c.source, text)
	}
}

@(test)
test_native_purity :: proc(t: ^testing.T) {
	sys, ok := native_system(t)
	defer free_system(sys)
	if !ok {
		return
	}
	a := spawn_ok(t, sys)
	b := spawn_ok(t, sys)
	drain := ability(t, sys, "test::Drain")
	// A pure native in requires and filter.
	can, _ := arb.can_use(sys, a, drain, {entities = {b}})
	testing.expect(t, can)
	arb.resource_set(sys, b, seen.hp, arb.num(40))
	_, fail := arb.can_use(sys, a, drain, {entities = {b}})
	testing.expect_value(t, fail.reason, arb.Fail_Reason.Filtered)
	arb.resource_set(sys, b, seen.hp, arb.num(100))
	arb.resource_set(sys, a, seen.hp, arb.num(40))
	_, fail = arb.can_use(sys, a, drain, {entities = {b}})
	testing.expect_value(t, fail.reason, arb.Fail_Reason.Requirements)

	// Registered pure but writing and rolling: both refused, nothing changed.
	arb.resource_set(sys, b, seen.hp, arb.num(100))
	arb.can_use(sys, a, ability(t, sys, "test::Sneak"), {entities = {b}})
	testing.expect_value(t, seen.pure_write, arb.Error.Invalid_State)
	testing.expect_value(t, seen.pure_roll, arb.Number{})
	expect_num(t, arb.resource_get(sys, b, seen.hp), 100, "hp")

	// A native's changes go through the API: logged.
	arb.resource_set(sys, a, seen.hp, arb.num(100))
	cursor := arb.log_cursor(sys)
	testing.expect(t, arb.use_ability(sys, a, drain, {entities = {b}}).used)
	text := log_text(sys, cursor)
	testing.expect(t, strings.contains(text, "resource e2.1 test::hp 100 -> 90"), text)
}

// The exit: Wild_Surge works, and its probability preview says 5% exactly.
@(test)
test_native_wild_surge :: proc(t: ^testing.T) {
	sys, ok := native_system(t)
	defer free_system(sys)
	if !ok {
		return
	}
	a := spawn_ok(t, sys)
	r := new_result()
	defer free(r)
	for name in ([]string{"test::Wild_Surge", "test::Surge"}) {
		ab := ability(t, sys, name)
		before := arb.world_hash(sys)
		arb.preview_probabilities(sys, r, {}, a, ab, {})
		testing.expect(t, !r.sampled && r.leaves == 100)
		testing.expect_value(t, r.n_statuses, 1)
		expect_near(t, arb.preview_status_chance(sys, r, a, seen.polymorphed), 0.05, 1e-12, "P(polymorph)")
		testing.expect_value(t, arb.world_hash(sys), before)

		// Mean dice: 50.5, no polymorph; min dice: 1, polymorph.
		p := arb.preview_ability_with(sys, {dice = .Min}, a, ab, {})
		testing.expect_value(t, p.n_statuses, 1)
		testing.expect(t, p.statuses[0].status == seen.polymorphed && p.statuses[0].after_stacks == 1)
		p = arb.preview_ability(sys, a, ab, {})
		testing.expect_value(t, p.n_statuses, 0)
		testing.expect(t, !arb.has_status(sys, a, seen.polymorphed))
	}

	// For real: over many seeds, about 5% polymorph.
	n := 0
	for seed in u64(1) ..= 2000 {
		arb.rng_seed(&sys.rng, seed)
		arb.use_ability(sys, a, ability(t, sys, "test::Surge"), {})
		if arb.has_status(sys, a, seen.polymorphed) {
			n += 1
			arb.remove_status(sys, a, seen.polymorphed)
		}
	}
	expect_near(t, f64(n) / 2000, 0.05, 0.015, "real polymorph rate")
}

// A native's draws in a check's before-listener are logged like the DSL's, and enumerated.
@(test)
test_native_draws_in_checks :: proc(t: ^testing.T) {
	sys, ok := native_system(t)
	defer free_system(sys)
	if !ok {
		return
	}
	a := spawn_ok(t, sys)
	apply_ok(t, sys, a, status(t, sys, "test::Lucky"))
	guarded := ability(t, sys, "test::Guarded")
	guard, _ := arb.lookup_check(sys, "test::Guard")
	hit, _ := arb.lookup_outcome(sys, guard, "Hit")

	cursor := arb.log_cursor(sys)
	arb.use_ability(sys, a, guarded, {})
	text := log_text(sys, cursor)
	testing.expect(t, strings.contains(text, "d4 "), text)

	// d20 + d4 >= 10 (and healthy): 1 - P(sum <= 9) = 1 - (8 + 7 + 6 + 5)/80.
	r := new_result()
	defer free(r)
	arb.preview_probabilities(sys, r, {}, a, guarded, {})
	testing.expect(t, !r.sampled && r.leaves == 80)
	expect_near(t, arb.preview_outcome_chance(r, guard, hit), 1 - 26.0 / 80, 1e-12, "P(hit)")
}

@(test)
test_native_previews_and_refusals :: proc(t: ^testing.T) {
	sys, ok := native_system(t)
	defer free_system(sys)
	if !ok {
		return
	}
	a := spawn_ok(t, sys)
	b := spawn_ok(t, sys)
	drain := ability(t, sys, "test::Drain")
	before := arb.world_hash(sys)
	for _ in 0 ..< 3 {
		p := arb.preview_ability(sys, a, drain, {entities = {b}})
		testing.expect(t, p.use.used && p.n_deltas == 1)
		expect_num(t, p.deltas[0].after, 90, "previewed hp")
	}
	testing.expect_value(t, arb.world_hash(sys), before)

	defer delete(seen.errors)
	testing.expect(t, arb.use_ability(sys, a, ability(t, sys, "test::Meddle"), {}).used)
	testing.expect_value(t, len(seen.errors), 4)
	for err in seen.errors {
		testing.expect_value(t, err, arb.Error.Invalid_State)
	}
	testing.expect(t, sys.defs != nil && arb.is_alive(sys, a)) // destroy and init did nothing
	testing.expect(t, !arb.is_interactive(sys))
}

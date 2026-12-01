package arbiter_tests

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import arb "../arbiter"

// MARK: helpers

load_testbeds :: proc(t: ^testing.T, sys: ^arb.System, loc := #caller_location) -> bool {
	disk := Disk_Files{root = CONTENT_DIR}
	result := arb.load_content(sys, disk_provider(&disk), {"testbed_d20", "testbed_bands"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	testing.expect(t, result.ok, diagnostics_text(result.diagnostics, context.temp_allocator), loc = loc)
	return result.ok
}

attr :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Attribute_Id {
	id, ok := arb.lookup_attribute(sys, name)
	testing.expectf(t, ok, "attribute %s not found", name, loc = loc)
	return id
}

res :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Resource_Id {
	id, ok := arb.lookup_resource(sys, name)
	testing.expectf(t, ok, "resource %s not found", name, loc = loc)
	return id
}

tag :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Tag_Id {
	id, ok := arb.lookup_tag(sys, name)
	testing.expectf(t, ok, "tag %s not found", name, loc = loc)
	return id
}

templ :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Template_Id {
	id, ok := arb.lookup_template(sys, name)
	testing.expectf(t, ok, "template %s not found", name, loc = loc)
	return id
}

bucket :: proc(t: ^testing.T, sys: ^arb.System, a: arb.Attribute_Id, name: string, loc := #caller_location) -> u8 {
	b, ok := arb.lookup_bucket(sys, a, name)
	testing.expectf(t, ok, "bucket %s not found", name, loc = loc)
	return b
}

spawn_ok :: proc(t: ^testing.T, sys: ^arb.System, template: arb.Template_Id = 0, loc := #caller_location) -> arb.Entity {
	e, err := arb.spawn(sys, template)
	testing.expect_value(t, err, arb.Error.None, loc = loc)
	return e
}

expect_num :: proc(t: ^testing.T, got: arb.Number, want: f64, what: string, loc := #caller_location) {
	testing.expectf(t, got == arb.num_from_f64(want), "%s = %v, want %v", what, arb.to_f64(got), want, loc = loc)
}

// MARK: templates

@(test)
test_template_spawn :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	g := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	get :: proc(t: ^testing.T, sys: ^arb.System, e: arb.Entity, name: string) -> f64 {
		return arb.to_f64(arb.get(sys, e, attr(t, sys, name)))
	}
	testing.expect_value(t, get(t, sys, g, "testbed_d20::strength"), 8)
	testing.expect_value(t, get(t, sys, g, "testbed_d20::dexterity"), 14)
	testing.expect_value(t, get(t, sys, g, "testbed_d20::dex_mod"), 2)
	testing.expect_value(t, get(t, sys, g, "testbed_d20::armor"), 12)
	testing.expect_value(t, get(t, sys, g, "testbed_d20::max_hp"), 7)
	testing.expect_value(t, get(t, sys, g, "testbed_d20::level"), 1)  // default base
	testing.expect_value(t, get(t, sys, g, "testbed_d20::speed"), 9)

	// Resources start at their max unless the template says otherwise.
	testing.expect_value(t, arb.resource_get(sys, g, res(t, sys, "testbed_d20::hp")), arb.num(7))
	testing.expect_value(t, arb.resource_get(sys, g, res(t, sys, "testbed_d20::action")), arb.num(1))
	testing.expect_value(t, arb.resource_get(sys, g, res(t, sys, "testbed_d20::spell_slot[1]")), arb.num(2))
	testing.expect_value(t, arb.resource_get(sys, g, res(t, sys, "testbed_d20::spell_slot[2]")), arb.num(0))

	// Tags, including ancestors.
	testing.expect(t, arb.has_tag(sys, g, tag(t, sys, "testbed_d20::creature.goblinoid")))
	testing.expect(t, arb.has_tag(sys, g, tag(t, sys, "testbed_d20::creature")))
	testing.expect(t, arb.has_tag(sys, g, tag(t, sys, "testbed_d20::size.small")))
	testing.expect(t, !arb.has_tag(sys, g, tag(t, sys, "testbed_d20::creature.humanoid")))

	// A fighter: level 3 unlocks spell levels 1 and 2; the template sets level 2 to 1 slot.
	f := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	testing.expect_value(t, arb.resource_get(sys, f, res(t, sys, "testbed_d20::spell_slot[1]")), arb.num(2))
	testing.expect_value(t, arb.resource_get(sys, f, res(t, sys, "testbed_d20::spell_slot[2]")), arb.num(1))
	testing.expect_value(t, arb.resource_get(sys, f, res(t, sys, "testbed_d20::spell_slot[3]")), arb.num(0))
	testing.expect_value(t, arb.entity_template(sys, f), templ(t, sys, "testbed_d20::fighter"))

	// The other rule set: no hit points, stress with extra boxes from iron.
	w := spawn_ok(t, sys, templ(t, sys, "testbed_bands::warden"))
	stress := res(t, sys, "testbed_bands::stress")
	testing.expect_value(t, arb.resource_get(sys, w, stress), arb.num(0))
	testing.expect_value(t, arb.resource_max(sys, w, stress), arb.num(8))
	expect_num(t, arb.get(sys, w, attr(t, sys, "testbed_bands::stress_factor")), 0.5, "stress_factor")
	testing.expect(t, arb.has_tag(sys, w, tag(t, sys, "testbed_bands::condition.wounded")))
	testing.expect(t, arb.has_tag(sys, w, tag(t, sys, "testbed_bands::condition")))

	// The blank template: every attribute at its default base, no tags.
	b := spawn_ok(t, sys)
	testing.expect_value(t, arb.get_int(sys, b, attr(t, sys, "testbed_d20::strength")), 10)
	testing.expect(t, !arb.has_tag(sys, b, tag(t, sys, "testbed_d20::creature")))
}

// MARK: pipelines

@(test)
test_pipeline_math :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	e := spawn_ok(t, sys)
	str := attr(t, sys, "testbed_d20::strength")
	flat, percent, set := bucket(t, sys, str, "flat"), bucket(t, sys, str, "percent"), bucket(t, sys, str, "set")

	// Stat: (base + flat) * (100 + percent) / 100, rounded down for whole-number storage.
	arb.add_modifier(sys, e, str, flat, arb.num(2))
	arb.add_modifier(sys, e, str, flat, arb.num(1))
	arb.add_modifier(sys, e, str, percent, arb.num(10))
	testing.expect_value(t, arb.get_int(sys, e, str), 14) // 13 * 1.1 = 14.3

	// An override wins (then min 1 / max 30 clamp it).
	override, _ := arb.add_modifier(sys, e, str, set, arb.num(5))
	testing.expect_value(t, arb.get_int(sys, e, str), 5)
	big, _ := arb.add_modifier(sys, e, str, set, arb.num(99)) // `last`: the newest wins
	testing.expect_value(t, arb.get_int(sys, e, str), 30)
	arb.remove_modifier(sys, big)
	testing.expect_value(t, arb.get_int(sys, e, str), 5)
	arb.remove_modifier(sys, override)
	testing.expect_value(t, arb.get_int(sys, e, str), 14)

	// Best_Bonus: only the best bonus and the worst penalty count.
	armor := attr(t, sys, "testbed_d20::armor")
	bonus, penalty := bucket(t, sys, armor, "bonus"), bucket(t, sys, armor, "penalty")
	arb.add_modifier(sys, e, armor, bonus, arb.num(2))
	arb.add_modifier(sys, e, armor, bonus, arb.num(1))
	testing.expect_value(t, arb.get_int(sys, e, armor), 12)
	arb.add_modifier(sys, e, armor, penalty, arb.num(-1))
	arb.add_modifier(sys, e, armor, penalty, arb.num(-3))
	testing.expect_value(t, arb.get_int(sys, e, armor), 9)

	// Protection: factors multiply, stored with fractions.
	w := spawn_ok(t, sys)
	factor := attr(t, sys, "testbed_bands::stress_factor")
	f := bucket(t, sys, factor, "factor")
	arb.add_modifier(sys, w, factor, f, arb.num_from_f64(0.5))
	arb.add_modifier(sys, w, factor, f, arb.num_from_f64(0.5))
	expect_num(t, arb.get(sys, w, factor), 0.25, "stress_factor")

	// Rating (the other rule set): bonuses add, harm subtracts, then min -1 / max 3 clamp.
	s := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout"))
	edge := attr(t, sys, "testbed_bands::edge")
	arb.add_modifier(sys, s, edge, bucket(t, sys, edge, "bonus"), arb.num(1))
	testing.expect_value(t, arb.get_int(sys, s, edge), 3)
	arb.add_modifier(sys, s, edge, bucket(t, sys, edge, "harm"), arb.num(2))
	testing.expect_value(t, arb.get_int(sys, s, edge), 1)
	arb.add_modifier(sys, s, edge, bucket(t, sys, edge, "harm"), arb.num(5))
	testing.expect_value(t, arb.get_int(sys, s, edge), -1)

	// Invalid buckets and attributes are rejected.
	_, err := arb.add_modifier(sys, e, str, 7, arb.num(1))
	testing.expect_value(t, err, arb.Error.Invalid_Argument)
	_, err = arb.add_modifier(sys, e, 0, 0, arb.num(1))
	testing.expect_value(t, err, arb.Error.Invalid_Argument)
}

@(test)
test_derived_attributes_follow_changes :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	g := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	dex, dex_mod, armor := attr(t, sys, "testbed_d20::dexterity"), attr(t, sys, "testbed_d20::dex_mod"), attr(t, sys, "testbed_d20::armor")

	testing.expect_value(t, arb.get_int(sys, g, armor), 12)
	arb.set_base(sys, g, dex, arb.num(18))
	testing.expect_value(t, arb.get_int(sys, g, dex_mod), 4)
	testing.expect_value(t, arb.get_int(sys, g, armor), 14)

	// A modifier on dexterity reaches armor through dex_mod (two levels of derivation).
	m, _ := arb.add_modifier(sys, g, dex, bucket(t, sys, dex, "flat"), arb.num(2))
	testing.expect_value(t, arb.get_int(sys, g, armor), 15)
	arb.remove_modifier(sys, m)
	testing.expect_value(t, arb.get_int(sys, g, armor), 14)

	// Rounding down for negative modifiers: dexterity 9 → (9 - 10) / 2 = -0.5 → -1.
	arb.set_base(sys, g, dex, arb.num(9))
	testing.expect_value(t, arb.get_int(sys, g, dex_mod), -1)
	testing.expect_value(t, arb.get_int(sys, g, armor), 9)

	// Derived attributes have no base.
	testing.expect_value(t, arb.set_base(sys, g, dex_mod, arb.num(3)), arb.Error.Invalid_Argument)
	// min / max clamp the final value, not the stored base.
	arb.set_base(sys, g, dex, arb.num(50))
	testing.expect_value(t, arb.get_int(sys, g, dex), 30)
	testing.expect_value(t, arb.get_base(sys, g, dex), arb.num(50))
}

// Storage kinds and rounding modes, from a dedicated module.
@(test)
test_attribute_storage :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	src := `
P :: pipeline { mult: product, result = base * mult }
floor_attr   :: attribute { pipeline = P, base = 10 }
ceil_attr    :: attribute { pipeline = P, base = 10, rounding = .Ceil }
nearest_attr :: attribute { pipeline = P, base = 10, rounding = .Nearest }
frac_attr    :: attribute { pipeline = P, base = 10, precision = .Fractional }
inferred     :: attribute { pipeline = P, base = 2.5 }
whole        :: attribute { pipeline = P, base = 2.5, precision = .Integral }
`
	if !load_source(t, sys, src) {
		return
	}
	e := spawn_ok(t, sys)
	names := []string{"floor_attr", "ceil_attr", "nearest_attr", "frac_attr"}
	want := []f64{12, 13, 13, 12.5}
	for name, i in names {
		a := attr(t, sys, fmt.tprintf("test::%s", name))
		arb.add_modifier(sys, e, a, 0, arb.num_from_f64(1.25)) // 10 * 1.25 = 12.5
		expect_num(t, arb.get(sys, e, a), want[i], name)
	}
	expect_num(t, arb.get(sys, e, attr(t, sys, "test::inferred")), 2.5, "inferred fractional")
	expect_num(t, arb.get(sys, e, attr(t, sys, "test::whole")), 2, "explicitly integral")
	// set_base rounds to the attribute's storage too.
	a := attr(t, sys, "test::floor_attr")
	arb.set_base(sys, e, a, arb.num_from_f64(7.9))
	testing.expect_value(t, arb.get_base(sys, e, a), arb.num(7))
}

// MARK: resources

@(test)
test_resources :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	f := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	hp, max_hp := res(t, sys, "testbed_d20::hp"), attr(t, sys, "testbed_d20::max_hp")
	testing.expect_value(t, arb.resource_get(sys, f, hp), arb.num(28))

	v, _ := arb.resource_add(sys, f, hp, arb.num(-30))
	testing.expect_value(t, v, arb.num(0)) // min 0
	arb.resource_set(sys, f, hp, arb.num(100))
	testing.expect_value(t, arb.resource_get(sys, f, hp), arb.num(28)) // max = max_hp
	arb.resource_set(sys, f, hp, arb.num_from_f64(12.9))
	testing.expect_value(t, arb.resource_get(sys, f, hp), arb.num(12)) // whole numbers, rounded down
	arb.resource_set(sys, f, hp, arb.num(28))

	// Lowering the max clamps the current value right away...
	m, _ := arb.add_modifier(sys, f, max_hp, bucket(t, sys, max_hp, "flat"), arb.num(-10))
	testing.expect_value(t, arb.resource_get(sys, f, hp), arb.num(18))
	// ...and raising it again does not refill.
	arb.remove_modifier(sys, m)
	testing.expect_value(t, arb.resource_max(sys, f, hp), arb.num(28))
	testing.expect_value(t, arb.resource_get(sys, f, hp), arb.num(18))

	// Family maxima read `index` and attributes.
	level := attr(t, sys, "testbed_d20::level")
	slot3 := res(t, sys, "testbed_d20::spell_slot[3]")
	testing.expect_value(t, arb.resource_max(sys, f, slot3), arb.num(0))
	arb.set_base(sys, f, level, arb.num(5))
	testing.expect_value(t, arb.resource_max(sys, f, slot3), arb.num(2))
	testing.expect_value(t, arb.resource_get(sys, f, slot3), arb.num(0)) // a new max does not refill

	// Negative minimums and unbounded maxima.
	s := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout"))
	momentum := res(t, sys, "testbed_bands::momentum")
	testing.expect_value(t, arb.resource_get(sys, s, momentum), arb.num(2))
	v, _ = arb.resource_add(sys, s, momentum, arb.num(-20))
	testing.expect_value(t, v, arb.num(-6))

	// Invalid ids.
	testing.expect_value(t, arb.resource_set(sys, f, 0, arb.num(1)), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.resource_set(sys, f, 999, arb.num(1)), arb.Error.Invalid_Argument)
}

// MARK: tags

@(test)
test_tags :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	e := spawn_ok(t, sys)
	burning, prone, state := tag(t, sys, "testbed_d20::state.burning"), tag(t, sys, "testbed_d20::state.prone"), tag(t, sys, "testbed_d20::state")

	testing.expect_value(t, arb.add_tag(sys, e, burning), arb.Error.None)
	testing.expect_value(t, arb.add_tag(sys, e, burning), arb.Error.None)
	testing.expect(t, arb.has_tag(sys, e, burning) && arb.has_tag(sys, e, state))
	arb.remove_tag(sys, e, burning)
	testing.expect(t, arb.has_tag(sys, e, burning)) // counted: one add left
	arb.add_tag(sys, e, prone)
	arb.remove_tag(sys, e, burning)
	testing.expect(t, !arb.has_tag(sys, e, burning))
	testing.expect(t, arb.has_tag(sys, e, state)) // still held by state.prone
	arb.remove_tag(sys, e, prone)
	testing.expect(t, !arb.has_tag(sys, e, state))
	testing.expect_value(t, arb.remove_tag(sys, e, prone), arb.Error.Invalid_Argument)

	// An ancestor present only through a descendant cannot be removed, and nothing changes.
	arb.add_tag(sys, e, burning)
	testing.expect_value(t, arb.remove_tag(sys, e, state), arb.Error.Invalid_Argument)
	testing.expect(t, arb.has_tag(sys, e, state) && arb.has_tag(sys, e, burning))
	// Adding the ancestor itself makes it removable, independently of the descendant.
	arb.add_tag(sys, e, state)
	testing.expect_value(t, arb.remove_tag(sys, e, state), arb.Error.None)
	testing.expect(t, arb.has_tag(sys, e, state)) // still held by state.burning
	arb.remove_tag(sys, e, burning)
	testing.expect(t, !arb.has_tag(sys, e, state))

	arb.add_tag(sys, e, prone)
	testing.expect(t, arb.has_any(sys, e, arb.tag_set(burning, prone)))
	testing.expect(t, !arb.has_all(sys, e, arb.tag_set(burning, prone)))
	testing.expect(t, arb.has_all(sys, e, arb.tag_set(state, prone)))
	testing.expect(t, !arb.has_any(sys, e, arb.tag_set(burning)))

	// Counts are 8-bit: the 256th simultaneous add fails and changes nothing.
	for _ in 0 ..< 254 {
		arb.add_tag(sys, e, prone)
	}
	testing.expect_value(t, arb.add_tag(sys, e, prone), arb.Error.Budget_Exceeded)
	testing.expect_value(t, arb.add_tag(sys, e, 0), arb.Error.Invalid_Argument)
}

// The per-entity table holds MAX_ENTITY_TAGS distinct tags, ancestors included; a full table
// fails the add and changes nothing. Its bytes depend only on the tags held. Two families: one
// parent's count (8 bits) would run out before the table.
@(test)
test_entity_tag_table :: proc(t: ^testing.T) {
	HALF :: arb.MAX_ENTITY_TAGS / 2 - 1 // children per family: both, with their parents, fill the table
	sys := new_system()
	defer free_system(sys)
	b := strings.builder_make(context.temp_allocator)
	for family in ([]string{"a", "b"}) {
		strings.write_string(&b, family)
		strings.write_string(&b, " :: tag { ")
		for i in 0 ..= HALF {
			fmt.sbprintf(&b, "c%d, ", i)
		}
		strings.write_string(&b, "}\n")
	}
	if !load_source(t, sys, strings.to_string(b)) {
		return
	}
	child :: proc(t: ^testing.T, sys: ^arb.System, family: string, i: int) -> arb.Tag_Id {
		return tag(t, sys, fmt.tprintf("test::%s.c%d", family, i))
	}
	e, other := spawn_ok(t, sys), spawn_ok(t, sys)

	for i in 0 ..< HALF {
		testing.expect_value(t, arb.add_tag(sys, e, child(t, sys, "a", i)), arb.Error.None)
		testing.expect_value(t, arb.add_tag(sys, e, child(t, sys, "b", i)), arb.Error.None)
	}
	testing.expect_value(t, len(sys.tag_table[e.idx]), arb.MAX_ENTITY_TAGS)
	before := sys.tag_table[e.idx]
	last := child(t, sys, "a", HALF)
	testing.expect_value(t, arb.add_tag(sys, e, last), arb.Error.Budget_Exceeded)
	testing.expect_value(t, sys.budgets.overflows[.Entity_Tags], 1)
	testing.expect(t, !arb.has_tag(sys, e, last))
	testing.expect(t, mem.compare_ptrs(&before, &sys.tag_table[e.idx], size_of(before)) == 0)
	testing.expect_value(t, arb.add_tag(sys, e, child(t, sys, "a", 0)), arb.Error.None) // a count, not an entry

	// The same tags added in another order: the same bytes.
	arb.add_tag(sys, other, child(t, sys, "a", 0))
	for i := HALF - 1; i >= 0; i -= 1 {
		arb.add_tag(sys, other, child(t, sys, "b", i))
		arb.add_tag(sys, other, child(t, sys, "a", i))
	}
	testing.expect(t, mem.compare_ptrs(&sys.tag_table[e.idx], &sys.tag_table[other.idx], size_of(arb.Tag_Table)) == 0)

	// Everything removed: an empty table, all zero.
	arb.remove_tag(sys, e, child(t, sys, "a", 0))
	for i in 0 ..< HALF {
		testing.expect_value(t, arb.remove_tag(sys, e, child(t, sys, "a", i)), arb.Error.None)
		testing.expect_value(t, arb.remove_tag(sys, e, child(t, sys, "b", i)), arb.Error.None)
	}
	empty: arb.Tag_Table
	testing.expect(t, !arb.has_tag(sys, e, tag(t, sys, "test::a")))
	testing.expect(t, mem.compare_ptrs(&empty, &sys.tag_table[e.idx], size_of(empty)) == 0)
}

// MARK: lifecycle

@(test)
test_stale_handles_do_nothing :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	e := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	str := attr(t, sys, "testbed_d20::strength")
	hp := res(t, sys, "testbed_d20::hp")
	small := tag(t, sys, "testbed_d20::size.small")
	m, _ := arb.add_modifier(sys, e, str, 0, arb.num(1))
	testing.expect(t, arb.destroy_entity(sys, e))
	before := sys.log.next

	testing.expect(t, !arb.is_alive(sys, e))
	testing.expect(t, !arb.destroy_entity(sys, e))
	testing.expect_value(t, arb.get(sys, e, str), arb.Number{})
	testing.expect_value(t, arb.set_base(sys, e, str, arb.num(5)), arb.Error.Invalid_Handle)
	_, err := arb.add_modifier(sys, e, str, 0, arb.num(1))
	testing.expect_value(t, err, arb.Error.Invalid_Handle)
	testing.expect(t, !arb.remove_modifier(sys, m)) // freed with its entity
	testing.expect_value(t, arb.resource_get(sys, e, hp), arb.Number{})
	testing.expect_value(t, arb.resource_set(sys, e, hp, arb.num(1)), arb.Error.Invalid_Handle)
	testing.expect(t, !arb.has_tag(sys, e, small))
	testing.expect_value(t, arb.add_tag(sys, e, small), arb.Error.Invalid_Handle)
	testing.expect_value(t, sys.log.next, before) // nothing logged

	// The zero handle is never valid.
	testing.expect(t, !arb.is_alive(sys, arb.Entity{}))
	testing.expect_value(t, arb.get(sys, arb.Entity{}, str), arb.Number{})

	// A new entity in the same slot does not answer to the old handle.
	n := spawn_ok(t, sys)
	testing.expect_value(t, n.idx, e.idx)
	testing.expect(t, arb.is_alive(sys, n) && !arb.is_alive(sys, e))
}

@(test)
test_spawn_destroy_churn :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	goblin := templ(t, sys, "testbed_d20::goblin")
	str := attr(t, sys, "testbed_d20::strength")
	max_hp := attr(t, sys, "testbed_d20::max_hp")
	keep := spawn_ok(t, sys, goblin)

	first: arb.Entity
	for i in 0 ..< 10_000 {
		e := spawn_ok(t, sys, goblin)
		if i == 0 {
			first = e
		}
		arb.add_modifier(sys, e, str, 0, arb.num(2))
		arb.add_modifier(sys, e, str, 0, arb.num(3))
		arb.add_modifier(sys, e, max_hp, 0, arb.num(4)) // a second attribute's list
		testing.expect_value(t, arb.get_int(sys, e, str), 13)
		testing.expect_value(t, arb.get_int(sys, e, max_hp), 11)
		arb.destroy_entity(sys, e)
	}
	testing.expect_value(t, arb.entity_count(sys), 1)
	testing.expect_value(t, sys.modifier_count, 0)
	// The same slot was reused every time, each with a new generation.
	last, _ := arb.spawn(sys)
	testing.expect_value(t, last.idx, first.idx)
	testing.expect_value(t, last.gen, first.gen + 10_000)
	testing.expect(t, arb.is_alive(sys, keep))
	testing.expect_value(t, arb.get_int(sys, keep, str), 8)

	// Filling every slot with spawn_batch: it stops at the budget and says how many it made.
	batch := make([]arb.Entity, arb.MAX_ENTITIES, context.allocator)
	defer delete(batch, context.allocator)
	room := arb.MAX_ENTITIES - arb.entity_count(sys)
	made, err := arb.spawn_batch(sys, goblin, batch)
	testing.expect_value(t, made, room)
	testing.expect_value(t, err, arb.Error.Budget_Exceeded)
	testing.expect_value(t, arb.get_int(sys, batch[0], str), 8)
	_, err = arb.spawn(sys)
	testing.expect_value(t, err, arb.Error.Budget_Exceeded)
	testing.expect_value(t, sys.budgets.high_water[.Entities], arb.MAX_ENTITIES)
}

// After settle, reading changes nothing: no recompute happens.
@(test)
test_settle :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	e := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	arb.set_base(sys, e, attr(t, sys, "testbed_d20::dexterity"), arb.num(16))
	arb.settle(sys)
	for word in sys.attr_dirty[e.idx] {
		testing.expect_value(t, word, 0)
	}
	runs := sys.vm.stats.runs
	testing.expect_value(t, arb.get_int(sys, e, attr(t, sys, "testbed_d20::armor")), 13)
	testing.expect_value(t, sys.vm.stats.runs, runs)
}

@(test)
test_spawn_needs_content :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	_, err := arb.spawn(sys)
	testing.expect_value(t, err, arb.Error.Not_Loaded)
	if !load_testbeds(t, sys) {
		return
	}
	_, err = arb.spawn(sys, 9999)
	testing.expect_value(t, err, arb.Error.Invalid_Argument)
}

// MARK: log

// A scripted scenario, compared with a golden log. Run twice: the logs must be identical.
@(test)
test_world_log_golden :: proc(t: ^testing.T) {
	logs: [2]string
	for run in 0 ..< 2 {
		sys := new_system(seed = 5)
		defer free_system(sys)
		if !load_testbeds(t, sys) {
			return
		}
		start := arb.log_cursor(sys)

		fighter := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
		goblin := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
		dex := attr(t, sys, "testbed_d20::dexterity")
		max_hp := attr(t, sys, "testbed_d20::max_hp")
		hp := res(t, sys, "testbed_d20::hp")
		arb.set_base(sys, fighter, dex, arb.num(14))
		arb.add_modifier(sys, fighter, max_hp, bucket(t, sys, max_hp, "percent"), arb.num(50))
		arb.resource_add(sys, fighter, hp, arb.num(-9))
		blessing, _ := arb.add_modifier(sys, goblin, dex, bucket(t, sys, dex, "flat"), arb.num_from_f64(1.5))
		arb.add_tag(sys, goblin, tag(t, sys, "testbed_d20::state.prone"))
		arb.resource_add(sys, goblin, hp, arb.num(-100))
		arb.remove_modifier(sys, blessing)
		arb.remove_tag(sys, goblin, tag(t, sys, "testbed_d20::state.prone"))
		arb.destroy_entity(sys, goblin)
		scout := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout"))
		arb.resource_add(sys, scout, res(t, sys, "testbed_bands::momentum"), arb.num(-3))

		b := strings.builder_make(context.temp_allocator)
		records: [64]arb.Log_Record
		cursor := start
		n, lost := arb.log_read(sys, &cursor, records[:])
		testing.expect_value(t, lost, 0)
		arb.write_log(sys, strings.to_writer(&b), records[:n])
		logs[run] = strings.to_string(b)
	}
	testing.expect(t, logs[0] == logs[1], "the same script must produce the same log")
	expect_golden(t, "log/world_p2.txt", logs[0])
}

@(test)
test_log_ring_overflow :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	e := spawn_ok(t, sys)
	str := attr(t, sys, "testbed_d20::strength")
	cursor := arb.log_cursor(sys)
	for i in 0 ..< arb.LOG_CAPACITY + 10 {
		arb.set_base(sys, e, str, arb.num(i64(i % 2 + 11))) // always a change from the previous value
	}
	records: [8]arb.Log_Record
	n, lost := arb.log_read(sys, &cursor, records[:])
	testing.expect_value(t, lost, 10)
	testing.expect_value(t, n, 8)
	testing.expect_value(t, records[0].seq, u64(11)) // spawn was #0; ten records were overwritten
}

// Modifiers belong to their attribute: a recompute only sees its own, and removing one in the
// middle of a list keeps the others in order (`last` buckets depend on that order).
@(test)
test_modifier_lists :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	e := spawn_ok(t, sys)
	str, dex := attr(t, sys, "testbed_d20::strength"), attr(t, sys, "testbed_d20::dexterity")
	set := bucket(t, sys, str, "set")
	a, _ := arb.add_modifier(sys, e, str, set, arb.num(11))
	arb.add_modifier(sys, e, dex, set, arb.num(25))
	b, _ := arb.add_modifier(sys, e, str, set, arb.num(12))
	c, _ := arb.add_modifier(sys, e, str, set, arb.num(13))
	testing.expect_value(t, arb.get_int(sys, e, str), 13)
	testing.expect_value(t, arb.get_int(sys, e, dex), 25)
	arb.remove_modifier(sys, b)
	testing.expect_value(t, arb.get_int(sys, e, str), 13)
	arb.remove_modifier(sys, c)
	testing.expect_value(t, arb.get_int(sys, e, str), 11)
	arb.remove_modifier(sys, a)
	testing.expect_value(t, arb.get_int(sys, e, str), 10)
	testing.expect_value(t, arb.get_int(sys, e, dex), 25)
}

// Declaration order does not matter: everything is declared after its first use here
// (template, then resource, attributes, pipeline, tags, consts), and the result is the same as
// in source order. Only the dense ids follow declaration order; names and stable ids do not.
@(test)
test_world_declaration_order_independent :: proc(t: ^testing.T) {
	forward := `
Bonus :: const 2
Stat :: pipeline { flat: sum, result = base + flat + Bonus }
kind :: tag { beast { wolf } }
might :: attribute { pipeline = Stat, base = 3 }
power :: attribute { pipeline = Stat, derived = self.might * 2 }
energy :: resource { max = self.power + Extra }
Extra :: formula 1
wolf :: template { tags { kind.beast.wolf }, attributes { might = 5 }, resources { energy = 4 } }
`
	reversed := `
wolf :: template { tags { kind.beast.wolf }, attributes { might = 5 }, resources { energy = 4 } }
Extra :: formula 1
energy :: resource { max = self.power + Extra }
power :: attribute { pipeline = Stat, derived = self.might * 2 }
might :: attribute { pipeline = Stat, base = 3 }
kind :: tag { beast { wolf } }
Stat :: pipeline { flat: sum, result = base + flat + Bonus }
Bonus :: const 2
`
	results: [2][4]i64
	for src, i in ([]string{forward, reversed}) {
		sys := new_system()
		defer free_system(sys)
		if !load_source(t, sys, src) {
			return
		}
		e := spawn_ok(t, sys, templ(t, sys, "test::wolf"))
		results[i] = {
			arb.get_int(sys, e, attr(t, sys, "test::might")),
			arb.get_int(sys, e, attr(t, sys, "test::power")),
			arb.to_int(arb.resource_max(sys, e, res(t, sys, "test::energy"))),
			i64(arb.has_tag(sys, e, tag(t, sys, "test::kind.beast"))),
		}
	}
	testing.expect_value(t, results[0], [4]i64{7, 16, 17, 1}) // might 5+2, power 7*2+2, energy 16+1
	testing.expect_value(t, results[1], results[0])
}

// Lever g: get_many reads what get reads (clean, dirty, invalid ids), and nothing for a stale entity.
@(test)
test_get_many :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	e := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	str, dex, ac := attr(t, sys, "testbed_d20::strength"), attr(t, sys, "testbed_d20::dexterity"), attr(t, sys, "testbed_d20::dex_mod")
	arb.add_modifier(sys, e, dex, 0, arb.num(2)) // dirty: get_many recomputes it
	attrs := []arb.Attribute_Id{str, dex, ac, 0, 999}
	out: [5]arb.Number
	testing.expect(t, arb.get_many(sys, e, attrs, out[:]))
	for a, i in attrs {
		testing.expect_value(t, out[i], arb.get(sys, e, a))
	}
	short: [2]arb.Number
	testing.expect(t, arb.get_many(sys, e, attrs, short[:])) // reads min(len(attrs), len(out))
	testing.expect_value(t, short[1], arb.get(sys, e, dex))
	arb.destroy_entity(sys, e)
	testing.expect(t, !arb.get_many(sys, e, attrs, out[:]))
	testing.expect_value(t, out, [5]arb.Number{})
}

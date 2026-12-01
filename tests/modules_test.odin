package arbiter_tests

import "core:slice"
import "core:testing"
import arb "../arbiter"

// Modules (P11): the mock mod `testbed_mod` overrides and extends the d20 testbed.

@(private="file")
load_modded :: proc(t: ^testing.T, sys: ^arb.System, loc := #caller_location) -> bool {
	disk := Disk_Files{root = CONTENT_DIR}
	result := arb.load_content(sys, disk_provider(&disk), {"testbed_d20", "testbed_bands", "testbed_mod"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	// Shipped content, a mod included, must be clean.
	testing.expect(t, len(result.diagnostics) == 0, diagnostics_text(result.diagnostics, context.temp_allocator), loc = loc)
	return result.ok
}

@(private="file")
ability_id :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Ability_Id {
	id, ok := arb.lookup_ability(sys, name)
	testing.expectf(t, ok, "ability %s not found", name, loc = loc)
	return id
}

@(test)
test_mod_extends_base_content :: proc(t: ^testing.T) {
	sys := new_system(seed = 4)
	defer free_system(sys)
	if !load_modded(t, sys) {
		return
	}
	armor := attr(t, sys, "testbed_d20::armor")
	// The goblin, extended: max_hp 9 instead of 7, and Goblin_Cunning (+1 armor, +2 dexterity).
	g := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	testing.expect_value(t, arb.get_int(sys, g, attr(t, sys, "testbed_d20::max_hp")), 9)
	testing.expect(t, arb.has_status(sys, g, status(t, sys, "testbed_mod::Goblin_Cunning")))
	testing.expect_value(t, arb.get_int(sys, g, attr(t, sys, "testbed_d20::dexterity")), 16)
	testing.expect_value(t, arb.get_int(sys, g, armor), 14) // 10 + dex_mod 3 + best bonus 1

	// Burning, extended: four turns, the mod's tag, -1 armor while it lasts.
	burning := status(t, sys, "testbed_d20::Burning")
	apply_ok(t, sys, g, burning, g)
	testing.expect_value(t, arb.status_remaining(sys, g, burning), 4)
	testing.expect(t, arb.has_tag(sys, g, tag(t, sys, "testbed_mod::mod_state.scorched")))
	testing.expect(t, arb.has_tag(sys, g, tag(t, sys, "testbed_d20::state.burning")))
	testing.expect_value(t, arb.get_int(sys, g, armor), 13)

	// Extended trees: the new tag is a child of the base game's, named like its own.
	radiant := tag(t, sys, "testbed_d20::damage.radiant")
	troll_tagged := spawn_ok(t, sys)
	testing.expect_value(t, arb.add_tag(sys, troll_tagged, radiant), arb.Error.None)
	testing.expect(t, arb.has_tag(sys, troll_tagged, tag(t, sys, "testbed_d20::damage")))
	_, cue_found := arb.lookup_cue(sys, "testbed_d20::fx.radiant")
	testing.expect(t, cue_found)
	_, smite_found := arb.lookup_ability(sys, "testbed_mod::Smite")
	testing.expect(t, smite_found)

	// Other templates are untouched.
	troll := spawn_ok(t, sys, templ(t, sys, "testbed_d20::troll"))
	testing.expect(t, !arb.has_status(sys, troll, status(t, sys, "testbed_mod::Goblin_Cunning")))
}

// The overridden Fire Bolt keeps its name and stable id, and every hit now sets the target on fire.
@(test)
test_mod_overrides_fire_bolt :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 9)
	defer free_system(sys)
	if !load_modded(t, sys) {
		return
	}
	bolt := ability_id(t, sys, "testbed_d20::Fire_Bolt")
	_, renamed := arb.lookup_ability(sys, "testbed_mod::Fire_Bolt")
	testing.expect(t, !renamed)

	wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	troll := spawn_ok(t, sys, templ(t, sys, "testbed_d20::troll"))
	place(&w, wizard, 0, 0)
	place(&w, troll, 3, 0)
	hp, action := res(t, sys, "testbed_d20::hp"), res(t, sys, "testbed_d20::action")
	arb.set_base(sys, troll, attr(t, sys, "testbed_d20::max_hp"), arb.num(500))
	arb.resource_set(sys, troll, hp, arb.num(500))
	burning := status(t, sys, "testbed_d20::Burning")
	hits := 0
	for _ in 0 ..< 40 {
		arb.resource_set(sys, wizard, action, arb.num(1))
		before := arb.resource_get(sys, troll, hp)
		arb.remove_status(sys, troll, burning)
		r := arb.use_ability(sys, wizard, bolt, {entities = {troll}})
		testing.expect(t, r.used)
		lost := arb.to_int(before) - arb.to_int(arb.resource_get(sys, troll, hp))
		if lost > 0 {
			hits += 1
			testing.expect(t, arb.has_status(sys, troll, burning), "a hit sets the target on fire")
			testing.expectf(t, lost <= 25, "2d12 + tier at most: lost %d", lost)
		} else {
			testing.expect(t, !arb.has_status(sys, troll, burning))
		}
	}
	testing.expect(t, hits > 5 && hits < 40, "some hits, some misses")
}

// A save made with the base content alone loads with the mod: the same stable ids.
@(test)
test_save_without_mod_loads_with_it :: proc(t: ^testing.T) {
	a := new_system(seed = 2)
	defer free_system(a)
	if !load_testbeds(t, a) {
		return
	}
	g := spawn_ok(t, a, templ(t, a, "testbed_d20::goblin"))
	apply_ok(t, a, g, status(t, a, "testbed_d20::Burning"), g)
	buf := make([]byte, arb.save_size(a), context.temp_allocator)
	n, err := arb.save_world(a, buf)
	testing.expect_value(t, err, arb.Error.None)
	data := slice.clone(buf[:n], context.temp_allocator)

	b := new_system()
	defer free_system(b)
	if !load_modded(t, b) {
		return
	}
	testing.expect(t, !arb.save_content_matches(b, data))
	testing.expect_value(t, arb.load_world(b, data), arb.Error.None)
	testing.expect(t, arb.is_alive(b, g))
	testing.expect_value(t, arb.entity_template(b, g), templ(t, b, "testbed_d20::goblin"))
	testing.expect(t, arb.has_status(b, g, status(t, b, "testbed_d20::Burning")))
	// What was saved stays (the goblin's 7 max hp is its base); the mod applies from now on.
	g2 := spawn_ok(t, b, templ(t, b, "testbed_d20::goblin"))
	testing.expect_value(t, arb.get_int(b, g2, attr(t, b, "testbed_d20::max_hp")), 9)
}

// A fight with the mod loaded plays out.
@(test)
test_mod_plays :: proc(t: ^testing.T) {
	sys := new_system(seed = 17)
	defer free_system(sys)
	sys.callbacks = near_world()
	if !load_modded(t, sys) {
		return
	}
	party := []arb.Entity{
		spawn_ok(t, sys, templ(t, sys, "testbed_d20::salamander")),
		spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin")),
		spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin")),
	}
	loop, ok := turn_loop_begin(sys, "testbed_d20", party, "testbed_d20::Initiative")
	testing.expect(t, ok)
	start := arb.log_cursor(sys)
	bolt := ability_id(t, sys, "testbed_d20::Fire_Bolt")
	bolts := 0
	for _ in 0 ..< 12 {
		actor := turn_loop_current(&loop)
		target := actor == party[0] ? party[1] : party[0]
		if arb.use_ability(sys, actor, bolt, {entities = {target}}).used {
			bolts += 1
		} else {
			arb.use_ability(sys, actor, ability_id(t, sys, "testbed_d20::Attack"), {entities = {target}})
		}
		turn_loop_next(&loop)
	}
	text := log_text(sys, start)
	testing.expect(t, bolts > 0)
	testing.expectf(t, len(text) > 200, "log: %s", text)
}

// load_content needs an empty world, and leaves interactive mode on.
@(test)
test_load_content_live_world :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	testing.expect_value(t, arb.begin_interactive(sys), arb.Error.None)
	e := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))

	disk := Disk_Files{root = CONTENT_DIR}
	refused := arb.load_content(sys, disk_provider(&disk), {"testbed_d20"}, context.allocator)
	testing.expect(t, !refused.ok)
	testing.expect(t, len(refused.diagnostics) == 1 && refused.diagnostics[0].code == .Not_Now)
	arb.compile_result_destroy(refused, context.allocator)
	testing.expect(t, arb.is_alive(sys, e))
	testing.expect_value(t, arb.get_int(sys, e, attr(t, sys, "testbed_d20::max_hp")), 7) // definitions unchanged

	testing.expect(t, arb.destroy_entity(sys, e))
	testing.expect(t, load_modded(t, sys))
	testing.expect(t, arb.is_interactive(sys))
	g := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	testing.expect_value(t, arb.get_int(sys, g, attr(t, sys, "testbed_d20::max_hp")), 9)
}

package arbiter_tests

import "core:strings"
import "core:testing"
import arb "../arbiter"

// The elemental-reactions testbed (`content/testbed_elements`, the designer guide's Example #4).
@(test)
test_elemental_reactions :: proc(t: ^testing.T) {
	sys := new_system(seed = 9)
	defer free_system(sys)
	disk := Disk_Files{root = CONTENT_DIR}
	result := arb.load_content(sys, disk_provider(&disk), {"testbed_elements"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	if !testing.expect(t, result.ok, diagnostics_text(result.diagnostics, context.temp_allocator)) {
		return
	}
	sys.callbacks = near_world()
	clock, _ := arb.lookup_clock(sys, "testbed_elements::Game_Time")
	health := res(t, sys, "testbed_elements::health")
	caster := spawn_ok(t, sys, templ(t, sys, "testbed_elements::adept"))
	dummy_t := templ(t, sys, "testbed_elements::target_dummy")

	// Each case: a fresh dummy, the hits in order, the damage taken in all.
	Case :: struct {
		name:   string,
		hits:   []string,
		damage: i64,
	}
	cases := []Case{
		{"no reaction", {"Ember_Bolt"}, 20},
		{"the same element twice: refreshed, no reaction", {"Ember_Bolt", "Ember_Bolt"}, 40},
		{"scald, ember on water: double", {"Tide_Wave", "Ember_Bolt"}, 20 + 40},
		{"scald, water on embers: the same", {"Ember_Bolt", "Tide_Wave"}, 20 + 40},
		{"overcharge", {"Ember_Bolt", "Surge_Arc"}, 20 + 60},
		{"overcharge, the other way", {"Surge_Arc", "Ember_Bolt"}, 20 + 60},
		{"freeze, then shatter", {"Rime_Shard", "Tide_Wave", "Hammer"}, 20 + 20 + 80},
		{"a hammer on nothing frozen", {"Hammer", "Hammer"}, 40},
		{"brittle: the next hits a quarter more", {"Surge_Arc", "Rime_Shard", "Hammer"}, 20 + 20 + 25},
		{"brittle over a reaction: scald, then a quarter more", {"Surge_Arc", "Rime_Shard", "Tide_Wave", "Ember_Bolt"}, 20 + 20 + 25 + 50},
		{"an aura is consumed by its reaction", {"Tide_Wave", "Ember_Bolt", "Ember_Bolt"}, 20 + 40 + 20},
	}
	for c in cases {
		dummy := spawn_ok(t, sys, dummy_t)
		for name in c.hits {
			r := arb.use_ability(sys, caster, ability(t, sys, strings.concatenate({"testbed_elements::", name}, context.temp_allocator)), {entities = {dummy}})
			testing.expectf(t, r.used, "%s: %s not used", c.name, name)
		}
		taken := 1000 - arb.to_int(arb.resource_get(sys, dummy, health))
		testing.expectf(t, taken == c.damage, "%s: %d damage, want %d", c.name, taken, c.damage)
		arb.destroy_entity(sys, dummy)
	}

	// Auras fade: water 9 s ago no longer scalds.
	dummy := spawn_ok(t, sys, dummy_t)
	arb.use_ability(sys, caster, ability(t, sys, "testbed_elements::Tide_Wave"), {entities = {dummy}})
	arb.advance_clock(sys, clock, arb.num(9))
	arb.use_ability(sys, caster, ability(t, sys, "testbed_elements::Ember_Bolt"), {entities = {dummy}})
	testing.expect_value(t, 1000 - arb.to_int(arb.resource_get(sys, dummy, health)), 40)
	testing.expect(t, arb.has_status(sys, dummy, status(t, sys, "testbed_elements::Ember_Aura")))
}

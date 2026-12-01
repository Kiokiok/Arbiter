package arbiter_tests

import "core:testing"
import arb "../arbiter"

// The real-time testbed (`content/testbed_souls`, the designer guide's Part 3): stamina and its
// regeneration delay, a roll's invulnerability, a parry, poise and stagger, bleed buildup,
// healing over time, resting at a checkpoint.
@(private="file")
Souls :: struct {
	sys:                                  ^arb.System,
	clock:                                arb.Clock_Id,
	health, stamina, poise, bleed, flasks: arb.Resource_Id,
	player, hollow:                       arb.Entity,
}

@(private="file")
souls :: proc(t: ^testing.T) -> (s: Souls, ok: bool) {
	s.sys = new_system(seed = 5)
	disk := Disk_Files{root = CONTENT_DIR}
	result := arb.load_content(s.sys, disk_provider(&disk), {"testbed_souls"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	if !testing.expect(t, result.ok, diagnostics_text(result.diagnostics, context.temp_allocator)) {
		free_system(s.sys)
		return
	}
	s.sys.callbacks = near_world()
	s.clock, _ = arb.lookup_clock(s.sys, "testbed_souls::Game_Time")
	s.health, s.stamina = res(t, s.sys, "testbed_souls::health"), res(t, s.sys, "testbed_souls::stamina")
	s.poise, s.bleed = res(t, s.sys, "testbed_souls::poise"), res(t, s.sys, "testbed_souls::bleed")
	s.flasks = res(t, s.sys, "testbed_souls::flasks")
	s.player = spawn_ok(t, s.sys, templ(t, s.sys, "testbed_souls::player"))
	s.hollow = spawn_ok(t, s.sys, templ(t, s.sys, "testbed_souls::hollow"))
	return s, true
}

@(private="file")
value :: proc(s: ^Souls, e: arb.Entity, r: arb.Resource_Id) -> i64 {
	return arb.to_int(arb.resource_get(s.sys, e, r))
}

@(private="file")
act :: proc(t: ^testing.T, s: ^Souls, who: arb.Entity, name: string, target: arb.Entity = {}, loc := #caller_location) {
	targets := arb.Targets{}
	one := [1]arb.Entity{target}
	if target != {} {
		targets.entities = one[:]
	}
	r := arb.use_ability(s.sys, who, ability(t, s.sys, name), targets)
	testing.expectf(t, r.used, "%s: %v", name, r, loc = loc)
}

@(test)
test_souls_stamina_and_defense :: proc(t: ^testing.T) {
	s, ok := souls(t)
	if !ok {
		return
	}
	defer free_system(s.sys)

	// A light attack: 15 stamina, 15 damage, 8 poise; regeneration waits 0.6 s, then 30 a second.
	act(t, &s, s.player, "testbed_souls::Light_Attack", s.hollow)
	testing.expect_value(t, value(&s, s.player, s.stamina), 85)
	testing.expect_value(t, value(&s, s.hollow, s.health), 65)
	testing.expect_value(t, value(&s, s.hollow, s.poise), 12)
	arb.advance_clock(s.sys, s.clock, arb.num_ratio(1, 2))
	testing.expect_value(t, value(&s, s.player, s.stamina), 85) // still winded
	arb.advance_clock(s.sys, s.clock, arb.num_ratio(1, 2))
	testing.expect_value(t, value(&s, s.player, s.stamina), 97) // 0.7, 0.8, 0.9 and 1.0: +3 each

	// A roll: the hit in its window does not land.
	act(t, &s, s.player, "testbed_souls::Dodge_Roll")
	act(t, &s, s.hollow, "testbed_souls::Light_Attack", s.player)
	testing.expect_value(t, value(&s, s.player, s.health), 100)
	arb.advance_clock(s.sys, s.clock, arb.num(1)) // the roll is over
	act(t, &s, s.hollow, "testbed_souls::Light_Attack", s.player)
	testing.expect_value(t, value(&s, s.player, s.health), 85)

	// A parry: the blow is deflected and the attacker staggered; a riposte hits twice as hard.
	arb.advance_clock(s.sys, s.clock, arb.num(2))
	act(t, &s, s.player, "testbed_souls::Parry")
	act(t, &s, s.hollow, "testbed_souls::Light_Attack", s.player)
	testing.expect_value(t, value(&s, s.player, s.health), 85)
	staggered := status(t, s.sys, "testbed_souls::Staggered")
	testing.expect(t, arb.has_status(s.sys, s.hollow, staggered))
	hollow_hp := value(&s, s.hollow, s.health)
	act(t, &s, s.player, "testbed_souls::Heavy_Attack", s.hollow)
	testing.expect_value(t, value(&s, s.hollow, s.health), hollow_hp - 2 * 28)
	// The stagger wears off after 1.5 s, and poise comes back full.
	arb.advance_clock(s.sys, s.clock, arb.num(2))
	testing.expect(t, !arb.has_status(s.sys, s.hollow, staggered))
	testing.expect_value(t, value(&s, s.hollow, s.poise), 20)
}

@(test)
test_souls_bleed_heal_rest :: proc(t: ^testing.T) {
	s, ok := souls(t)
	if !ok {
		return
	}
	defer free_system(s.sys)

	// Three serrated cuts: 6 each, bleed 35, 70, then 105 bursts for 15% of max health (15).
	for _ in 0 ..< 3 {
		act(t, &s, s.hollow, "testbed_souls::Bleeding_Slash", s.player)
	}
	testing.expect_value(t, value(&s, s.player, s.health), 100 - 3 * 6 - 15)
	testing.expect_value(t, value(&s, s.player, s.bleed), 0)
	// A meter left unfilled drains: 5 every half second.
	act(t, &s, s.hollow, "testbed_souls::Bleeding_Slash", s.player)
	arb.advance_clock(s.sys, s.clock, arb.num(2))
	testing.expect_value(t, value(&s, s.player, s.bleed), 35 - 4 * 5)

	// A flask heals over 1.5 s: 6 ticks of 7, up to max health.
	hp := value(&s, s.player, s.health)
	act(t, &s, s.player, "testbed_souls::Drink_Flask")
	testing.expect_value(t, value(&s, s.player, s.flasks), 2)
	arb.advance_clock(s.sys, s.clock, arb.num(5))
	testing.expect_value(t, value(&s, s.player, s.health), min(hp + 6 * 7, 100))
	testing.expect(t, hp + 6 * 7 > 100 && hp < 100)

	// Resting at a checkpoint: flasks and health back.
	rested, _ := arb.lookup_event(s.sys, "testbed_souls::Rested")
	arb.emit_event(s.sys, rested, arb.arg(s.player))
	testing.expect_value(t, value(&s, s.player, s.flasks), 3)
	testing.expect_value(t, value(&s, s.player, s.health), 100)
}

// The designer guide's worked example: cuts at 0 s, 2 s and 2.5 s never fill the meter.
@(test)
test_souls_bleed_decay_example :: proc(t: ^testing.T) {
	s, ok := souls(t)
	if !ok {
		return
	}
	defer free_system(s.sys)
	act(t, &s, s.hollow, "testbed_souls::Bleeding_Slash", s.player)
	testing.expect_value(t, value(&s, s.player, s.bleed), 35)
	arb.advance_clock(s.sys, s.clock, arb.num(2))
	act(t, &s, s.hollow, "testbed_souls::Bleeding_Slash", s.player)
	testing.expect_value(t, value(&s, s.player, s.bleed), 50)
	arb.advance_clock(s.sys, s.clock, arb.num_ratio(1, 2))
	act(t, &s, s.hollow, "testbed_souls::Bleeding_Slash", s.player)
	testing.expect_value(t, value(&s, s.player, s.bleed), 80)
	testing.expect_value(t, value(&s, s.player, s.health), 100 - 3 * 6)
}

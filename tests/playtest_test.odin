package arbiter_tests

import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"
import arb "../arbiter"

PLAYTEST :: #config(ARBITER_PLAYTEST, false)

/*
P12c: a playtest-sized session, to record what the budgets are used for (perf-notes,
experiment 26). Both testbeds; 2,000 entities (most of them a background population with
statuses, never targeted); a d20 battle of 64 combatants for 20 rounds and a bands battle of 16
for 10, the dummy AI choosing every turn (previews and exact probabilities); a save every 5
rounds and a load at the end. It logs each budget's high-water mark against its capacity, and
fails on any overflow. Slow (seconds): only with -define:ARBITER_PLAYTEST=true.
*/
@(test)
test_playtest_budgets :: proc(t: ^testing.T) {
	when !PLAYTEST {
		return
	}
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 2026)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	party, goblins := tag(t, sys, "testbed_d20::faction.party"), tag(t, sys, "testbed_d20::faction.goblins")
	ours, theirs := tag(t, sys, "testbed_bands::band.ours"), tag(t, sys, "testbed_bands::band.theirs")
	d20 := []string{"testbed_d20::wizard", "testbed_d20::fighter", "testbed_d20::goblin", "testbed_d20::troll", "testbed_d20::salamander"}
	bands := []string{"testbed_bands::scout", "testbed_bands::veteran", "testbed_bands::warden"}
	statuses := []string{"testbed_d20::Bless", "testbed_d20::Haste", "testbed_d20::Burning"}

	// The d20 battle: 32 a side, in two blocks four squares apart.
	fight := make([dynamic]arb.Entity, context.temp_allocator)
	for i in 0 ..< 64 {
		side := i % 2
		name := d20[i % 2] if side == 0 else d20[2 + (i / 2) % 3]
		e := spawn_ok(t, sys, templ(t, sys, name))
		arb.add_tag(sys, e, party if side == 0 else goblins)
		k := i / 2
		place(&w, e, f32(k % 8) + (12 if side == 1 else 0), f32(k / 8))
		append(&fight, e)
	}
	// The bands battle.
	skirmish := make([dynamic]arb.Entity, context.temp_allocator)
	momentum := res(t, sys, "testbed_bands::momentum")
	for i in 0 ..< 16 {
		e := spawn_ok(t, sys, templ(t, sys, bands[i % 3]))
		arb.add_tag(sys, e, ours if i % 2 == 0 else theirs)
		arb.resource_set(sys, e, momentum, arb.num(6))
		place(&w, e, 100 + f32(i % 4), 100 + f32(i / 4))
		append(&skirmish, e)
	}
	// The background population, with statuses.
	for i in 0 ..< 2000 - 64 - 16 {
		name := d20[i % 5] if i % 2 == 0 else bands[i % 3]
		e := spawn_ok(t, sys, templ(t, sys, name))
		if i % 2 == 0 {
			arb.apply_status(sys, e, status(t, sys, statuses[i % 3]))
		}
	}

	save_buf := make([]byte, 64 << 20)
	defer delete(save_buf)
	saved := 0
	battle :: proc(t: ^testing.T, sys: ^arb.System, ai: ^Dummy_AI, combatants: []arb.Entity, module, initiative: string, rounds: int, save_buf: []byte, saved: ^int) -> (actions: int) {
		loop, ok := turn_loop_begin(sys, module, combatants, initiative)
		testing.expect(t, ok)
		for turn in 0 ..< rounds * len(combatants) {
			actor := turn_loop_current(&loop)
			if actor != {} && !ai_down(sys, ai, actor) {
				ai.actor = actor
				ai_choose(sys, ai)
				if c := &ai.choice; c.ok {
					r := arb.use_ability(sys, actor, c.ability, ai_targets(c), ..c.args[:c.n_args])
					if r.err == .Awaiting_Decision {
						arb.decide(sys, false)
					}
					actions += 1
				}
			}
			if (turn + 1) % (5 * len(combatants)) == 0 {
				n, err := arb.save_world(sys, save_buf)
				testing.expect_value(t, err, arb.Error.None)
				saved^ = max(saved^, n)
			}
			turn_loop_next(&loop)
		}
		turn_loop_end(&loop)
		return
	}
	testing.expect_value(t, arb.begin_interactive(sys), arb.Error.None)
	ai := Dummy_AI{health = res(t, sys, "testbed_d20::hp"), down_at = arb.num(0), sides = {party, goblins}, world = &w, result = new_result()}
	defer free(ai.result)
	d20_actions := battle(t, sys, &ai, fight[:], "testbed_d20", "testbed_d20::Initiative", 20, save_buf, &saved)
	ai = Dummy_AI{health = res(t, sys, "testbed_bands::stress"), rising = true, down_at = arb.num(6), sides = {ours, theirs}, world = &w, result = ai.result}
	bands_actions := battle(t, sys, &ai, skirmish[:], "testbed_bands", "testbed_bands::Order", 10, save_buf, &saved)
	n, err := arb.save_world(sys, save_buf)
	testing.expect_value(t, err, arb.Error.None)
	arb.end_interactive(sys)
	budgets := sys.budgets // load_world starts a fresh tracker
	testing.expect_value(t, arb.load_world(sys, save_buf[:n]), arb.Error.None)

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "playtest: %d d20 actions, %d bands actions, %d probability previews, largest save %d KiB",
		d20_actions, bands_actions, ai.exact, saved / 1024)
	fmt.sbprintfln(&b, "%-18s %12s %12s %7s", "budget", "high water", "capacity", "used")
	for budget in arb.Budget {
		hw, capacity := budgets.high_water[budget], arb.BUDGET_CAPACITY[budget]
		fmt.sbprintfln(&b, "%-18v %12d %12d %6.1f%%", budget, hw, capacity, 100 * f64(hw) / f64(max(capacity, 1)))
		testing.expectf(t, budgets.overflows[budget] == 0, "%v overflowed %d time(s)", budget, budgets.overflows[budget])
	}
	log.info(strings.to_string(b))
}

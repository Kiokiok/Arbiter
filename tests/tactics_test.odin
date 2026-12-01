package arbiter_tests

import "core:testing"
import arb "../arbiter"

// The squad-tactics testbed (`content/testbed_tactics`, the designer guide's Example #2).
@(test)
test_squad_tactics :: proc(t: ^testing.T) {
	sys := new_system(seed = 13)
	defer free_system(sys)
	disk := Disk_Files{root = CONTENT_DIR}
	result := arb.load_content(sys, disk_provider(&disk), {"testbed_tactics"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	if !testing.expect(t, result.ok, diagnostics_text(result.diagnostics, context.temp_allocator)) {
		return
	}
	sys.callbacks = near_world()
	n :: "testbed_tactics::"
	soldier := spawn_ok(t, sys, templ(t, sys, n + "soldier"))
	trooper := spawn_ok(t, sys, templ(t, sys, n + "trooper"))
	shot, _ := arb.lookup_check(sys, n + "Shot")
	aim, crit := attr(t, sys, n + "aim"), attr(t, sys, n + "crit")
	health, ap := res(t, sys, n + "health"), res(t, sys, n + "ap")
	team_turn, _ := arb.lookup_event(sys, n + "Team_Turn")
	moved, _ := arb.lookup_event(sys, n + "Moved")
	squad := tag(t, sys, n + "team.squad")
	hostiles := tag(t, sys, n + "team.hostiles")
	chance :: proc(sys: ^arb.System, shot: arb.Check_Id, a, b: arb.Entity, cover: i64) -> i64 {
		r, _ := arb.roll_check(sys, shot, a, b, arb.arg(arb.num(cover)))
		return arb.to_int(r.results[0])
	}

	// The chance: aim 65, half cover 20: 45. Flanked (no cover): 65. Full cover on a poor aim: 0.
	testing.expect_value(t, chance(sys, shot, soldier, trooper, 20), 45)
	testing.expect_value(t, chance(sys, shot, soldier, trooper, 0), 65)
	arb.set_base(sys, soldier, aim, arb.num(30))
	testing.expect_value(t, chance(sys, shot, soldier, trooper, 40), 0)
	// Marked: +15 for every shooter.
	arb.set_base(sys, soldier, aim, arb.num(65))
	use := proc(t: ^testing.T, sys: ^arb.System, who: arb.Entity, name: string, target: arb.Entity, args: ..arb.Arg) -> arb.Use_Result {
		targets := arb.Targets{}
		one := [1]arb.Entity{target}
		if target != {} {
			targets.entities = one[:]
		}
		return arb.use_ability(sys, who, ability(t, sys, name), targets, ..args)
	}
	arb.emit_event(sys, team_turn, arb.arg(squad))
	testing.expect(t, use(t, sys, soldier, n + "Mark", trooper).used)
	testing.expect_value(t, arb.to_int(arb.resource_get(sys, soldier, ap)), 1) // Mark costs one point only
	testing.expect_value(t, chance(sys, shot, soldier, trooper, 20), 60)

	// Firing: a sure hit (aim 200, no crits): 3 to 5, minus 1 armor; it ends the soldier's turn.
	arb.set_base(sys, soldier, aim, arb.num(200))
	arb.set_base(sys, soldier, crit, arb.num(0))
	testing.expect(t, use(t, sys, soldier, n + "Fire", trooper, arb.arg(arb.num(20))).used)
	lost := 5 - arb.to_int(arb.resource_get(sys, trooper, health))
	testing.expectf(t, lost >= 2 && lost <= 4, "lost %d", lost)
	testing.expect_value(t, arb.to_int(arb.resource_get(sys, soldier, ap)), 0)
	testing.expect(t, !use(t, sys, soldier, n + "Fire", trooper, arb.arg(arb.num(20))).used)
	// The team's next turn gives the points back.
	arb.emit_event(sys, team_turn, arb.arg(hostiles))
	testing.expect_value(t, arb.to_int(arb.resource_get(sys, soldier, ap)), 0)
	arb.emit_event(sys, team_turn, arb.arg(squad))
	testing.expect_value(t, arb.to_int(arb.resource_get(sys, soldier, ap)), 2)

	// Shred: armor down a point (the trooper's 1 goes to 0).
	armor := attr(t, sys, n + "armor")
	testing.expect(t, use(t, sys, soldier, n + "Shred_Shot", trooper, arb.arg(arb.num(0))).used)
	testing.expect_value(t, arb.get_int(sys, trooper, armor), 0)

	// Overwatch: a friend moving draws nothing; the first enemy to move draws one shot.
	arb.emit_event(sys, team_turn, arb.arg(squad))
	ally := spawn_ok(t, sys, templ(t, sys, n + "soldier"))
	watching := status(t, sys, n + "Overwatching")
	testing.expect(t, use(t, sys, soldier, n + "Overwatch", {}).used)
	arb.emit_event(sys, moved, arb.arg(ally))
	testing.expect(t, arb.has_status(sys, soldier, watching))
	arb.resource_set(sys, trooper, health, arb.num(5)) // back on its feet after the shots above
	before := arb.resource_get(sys, trooper, health)
	arb.emit_event(sys, moved, arb.arg(trooper))
	testing.expect(t, arb.resource_get(sys, trooper, health).i < before.i) // aim 200 - 15: still a hit
	testing.expect(t, !arb.has_status(sys, soldier, watching))
	// Unused, it lasts until the team's next turn: the enemy's turn, then its own.
	arb.emit_event(sys, team_turn, arb.arg(squad)) // a new turn: points to spend
	testing.expect(t, use(t, sys, soldier, n + "Overwatch", {}).used)
	arb.emit_event(sys, team_turn, arb.arg(hostiles))
	testing.expect(t, arb.has_status(sys, soldier, watching))
	arb.emit_event(sys, team_turn, arb.arg(squad))
	testing.expect(t, !arb.has_status(sys, soldier, watching))
}

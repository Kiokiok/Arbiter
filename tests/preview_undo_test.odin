package arbiter_tests

import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:testing"
import arb "../arbiter"

/*
P7c: statuses (and everything they bring) happen for real inside previews, and `preview_end`
puts every byte of the System back. The check compares the whole System before and after,
except fields that are scratch or derived:
*/
@(private="file", rodata)
NOT_COMPARED := [?]string{
	"attr_cached",     // caches: marked dirty again, the values read are the same (world_hash reads them)
	"attr_dirty",
	"vm",              // registers and stack of the last run
	"preview",         // the previews' own buffers
	"action_buf",      // per-action scratch
	"action_arena",
	"event_queue",     // past queue_len: delivered events
	"dispatch_buf",    // listener snapshots of finished dispatches
	"target_buf",      // target lists of finished uses
	"tape",            // draws of finished checks
	"status_buf",      // past status_top: snapshots of finished ticks
	"pending_destroy", // past pending_count
	"budgets",         // high-water marks: they record the previews too
}

@(private="file")
snapshot :: proc(sys: ^arb.System) -> []u8 {
	return slice.clone(mem.byte_slice(sys, size_of(arb.System)), context.temp_allocator)
}

// The System is as it was in `before`, field by field.
@(private="file")
expect_restored :: proc(t: ^testing.T, sys: ^arb.System, before: []u8, hash: u64, what: string, loc := #caller_location) -> bool {
	now := mem.byte_slice(sys, size_of(arb.System))
	diffs := strings.builder_make(context.temp_allocator)
	for f in reflect.struct_fields_zipped(arb.System) {
		if slice.contains(NOT_COMPARED[:], f.name) {
			continue
		}
		lo, hi := int(f.offset), int(f.offset) + f.type.size
		if !slice.equal(before[lo:hi], now[lo:hi]) {
			at := lo
			for at < hi && before[at] == now[at] {
				at += 1
			}
			fmt.sbprintf(&diffs, " %s(+%d)", f.name, at - lo)
		}
	}
	ok := strings.builder_len(diffs) == 0
	testing.expectf(t, ok, "%s: the System differs after the preview in:%s", what, strings.to_string(diffs), loc = loc)
	testing.expectf(t, arb.world_hash(sys) == hash, "%s: world_hash differs", what, loc = loc)
	return ok
}

@(private="file")
Undo_Scene :: struct {
	using fight: Fight,
	poisoned, bless, burning, haste, concentrating, shielded, thorns, shield, smouldering: arb.Status_Id,
	ring:      arb.Modifier_Inst,
	loop:      Turn_Loop, // the game's: a preview moves a copy of it on
	game_time: arb.Clock_Id,
}

// The d20 fight in combat, with stacks, a concentration link, a shared status, an API modifier
// and a timed status half-way through.
@(private="file")
undo_scene :: proc(t: ^testing.T, sys: ^arb.System, w: ^Mock_World) -> (s: Undo_Scene) {
	s.fight = fight_scene(t, sys, w)
	s.poisoned = status(t, sys, "testbed_d20::Poisoned")
	s.bless = status(t, sys, "testbed_d20::Bless")
	s.burning = status(t, sys, "testbed_d20::Burning")
	s.haste = status(t, sys, "testbed_d20::Haste")
	s.concentrating = status(t, sys, "testbed_d20::Concentrating")
	s.shielded = status(t, sys, "testbed_d20::Shielded_By_Faith")
	s.thorns = status(t, sys, "testbed_d20::Thorns")
	s.shield = status(t, sys, "testbed_d20::Shield")
	s.smouldering = status(t, sys, "testbed_d20::Smouldering")
	s.game_time, _ = arb.lookup_clock(sys, "testbed_d20::Game_Time")
	apply_ok(t, sys, s.goblins[0], s.poisoned, s.fighter)
	apply_ok(t, sys, s.goblins[0], s.poisoned, s.fighter)
	refill(t, sys, s.wizard)
	testing.expect(t, arb.use_ability(sys, s.wizard, ability(t, sys, "testbed_d20::Shield_Of_Faith"), {entities = {s.fighter}}).used)
	armor := attr(t, sys, "testbed_d20::armor")
	s.ring, _ = arb.add_modifier(sys, s.troll, armor, bucket(t, sys, armor, "bonus"), arb.num(1))
	arb.set_reaction_policy(sys, s.goblins[2], .Always)
	order := []arb.Entity{s.wizard, s.fighter, s.goblins[0], s.goblins[1], s.goblins[2], s.troll}
	ok: bool
	s.loop, ok = turn_loop_begin(sys, "testbed_d20", order, "testbed_d20::Initiative")
	testing.expect(t, ok)
	apply_ok(t, sys, s.goblins[1], s.smouldering, s.wizard)
	arb.advance_clock(sys, s.game_time, arb.num_ratio(3, 2)) // mid-way, between two ticks
	for e in order {
		refill(t, sys, e)
	}
	return
}

@(private="file")
Undo_Case :: struct {
	name: string,
	run:  proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene),
}

@(private="file")
UNDO_CASES := [?]Undo_Case{
	{"apply, stack, refresh", proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene) {
		apply_ok(t, sys, s.goblins[1], s.poisoned, s.fighter)      // new
		apply_ok(t, sys, s.goblins[0], s.poisoned, s.fighter)      // third stack
		apply_ok(t, sys, s.goblins[0], s.poisoned, s.fighter)      // at max: refreshed
		apply_ok(t, sys, s.wizard, s.bless, s.fighter)             // refresh
		apply_ok(t, sys, s.troll, s.bless, s.wizard)               // another source
		testing.expect_value(t, arb.status_stacks(sys, s.goblins[0], s.poisoned), 3)
	}},
	{"replace: concentration and what it holds", proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene) {
		testing.expect(t, arb.has_status(sys, s.fighter, s.shielded))
		apply_ok(t, sys, s.wizard, s.concentrating, s.wizard) // .Replace: ends the old one and its link
		testing.expect(t, !arb.has_status(sys, s.fighter, s.shielded))
		apply_ok(t, sys, s.fighter, s.shielded, s.wizard) // linked again
	}},
	{"shared status taken over", proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene) {
		apply_ok(t, sys, s.fighter, s.haste, s.troll) // the troll is stronger: takes it over
		apply_ok(t, sys, s.goblins[1], s.haste, s.wizard)
	}},
	{"remove", proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene) {
		testing.expect(t, arb.remove_status(sys, s.wizard, s.bless))
		testing.expect(t, arb.remove_status_from(sys, s.goblins[0], s.poisoned, s.fighter))
		testing.expect(t, arb.remove_status(sys, s.wizard, s.concentrating)) // and Shielded_By_Faith
		testing.expect(t, !arb.has_status(sys, s.fighter, s.shielded))
		testing.expect(t, arb.remove_status(sys, s.goblins[1], s.burning))
	}},
	{"API modifiers", proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene) {
		armor := attr(t, sys, "testbed_d20::armor")
		testing.expect(t, arb.remove_modifier(sys, s.ring))
		_, err := arb.add_modifier(sys, s.goblins[1], armor, bucket(t, sys, armor, "penalty"), arb.num(-3))
		testing.expect_value(t, err, arb.Error.None)
	}},
	{"turns over two rounds", proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene) {
		loop := s.loop
		for _ in 0 ..< 13 {
			testing.expect(t, turn_loop_next(&loop))
		}
		testing.expect(t, loop.round >= s.loop.round + 2)
		testing.expect(t, !arb.has_status(sys, s.goblins[1], s.burning)) // 3 turns: expired
	}},
	{"a clock: every blocks and expiries", proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene) {
		apply_ok(t, sys, s.troll, s.smouldering, s.wizard)
		testing.expect_value(t, arb.advance_clock(sys, s.game_time, arb.num(2)), arb.Error.None)
		arb.remove_status(sys, s.troll, s.smouldering)
		testing.expect_value(t, arb.advance_clock(sys, s.game_time, arb.num(10)), arb.Error.None)
		testing.expect(t, !arb.has_status(sys, s.goblins[1], s.smouldering))
	}},
	{"abilities: statuses, listeners and reactions granted then run", proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene) {
		apply_ok(t, sys, s.goblins[2], s.thorns, s.goblins[2])
		apply_ok(t, sys, s.goblins[2], s.shield, s.goblins[2])
		attack := ability(t, sys, "testbed_d20::Attack")
		for _ in 0 ..< 3 {
			arb.resource_set(sys, s.fighter, res(t, sys, "testbed_d20::action"), arb.num(1))
			arb.use_ability(sys, s.fighter, attack, {entities = {s.goblins[2]}})
		}
		refill(t, sys, s.wizard)
		arb.use_ability(sys, s.wizard, ability(t, sys, "testbed_d20::Fire_Bolt"), {entities = {s.goblins[2]}})
		refill(t, sys, s.wizard)
		arb.use_ability(sys, s.wizard, ability(t, sys, "testbed_d20::Shield_Of_Faith"), {entities = {s.goblins[0]}})
	}},
	{"nested previews", proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene) {
		apply_ok(t, sys, s.goblins[1], s.poisoned, s.wizard)
		stacks := arb.status_stacks(sys, s.goblins[1], s.poisoned)
		inner_hash := arb.world_hash(sys)
		inner := snapshot(sys)
		testing.expect_value(t, arb.preview_begin(sys), arb.Error.None)
		apply_ok(t, sys, s.goblins[1], s.poisoned, s.wizard)
		testing.expect(t, arb.remove_status(sys, s.wizard, s.concentrating))
		loop := s.loop
		turn_loop_next(&loop)
		arb.advance_clock(sys, s.game_time, arb.num(1))
		arb.preview_end(sys)
		expect_restored(t, sys, inner, inner_hash, "the inner preview")
		testing.expect_value(t, arb.status_stacks(sys, s.goblins[1], s.poisoned), stacks)
		apply_ok(t, sys, s.troll, s.burning, s.wizard)
	}},
	{"probabilities: every leaf", proc(t: ^testing.T, sys: ^arb.System, s: ^Undo_Scene) {
		r := new_result()
		defer free(r)
		refill(t, sys, s.wizard)
		testing.expect_value(t, arb.preview_probabilities(sys, r, {}, s.wizard, ability(t, sys, "testbed_d20::Fire_Bolt"), {entities = {s.troll}}), arb.Error.None)
		testing.expect(t, arb.preview_status_chance(sys, r, s.troll, s.burning) > 0)
		arb.preview_probabilities(sys, r, {accept_reactions = true}, s.fighter, ability(t, sys, "testbed_d20::Attack"), {entities = {s.goblins[2]}})
	}},
}

@(test)
test_preview_undo_is_exact :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 7)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	s := undo_scene(t, sys, &w)
	for c in UNDO_CASES {
		hash := arb.world_hash(sys) // reads recompute caches: before the snapshot
		before := snapshot(sys)
		cursor := arb.log_cursor(sys)
		testing.expect_value(t, arb.preview_begin(sys, {seed = 3}), arb.Error.None)
		c.run(t, sys, &s)
		testing.expectf(t, !arb.preview_truncated(sys), "%s: truncated", c.name)
		arb.preview_end(sys)
		expect_restored(t, sys, before, hash, c.name)
		testing.expect_value(t, arb.log_cursor(sys), cursor)
		free_all(context.temp_allocator)
	}
	// The same cases one after the other in one preview.
	hash := arb.world_hash(sys) // reads recompute caches: before the snapshot
	before := snapshot(sys)
	arb.preview_begin(sys, {seed = 4})
	for c in UNDO_CASES {
		c.run(t, sys, &s)
	}
	arb.preview_end(sys)
	expect_restored(t, sys, before, hash, "all cases in one preview")
}

// Running out of image room ends the operation that would not fit; nothing survives the preview.
@(test)
test_preview_images_exhausted :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 7)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	s := undo_scene(t, sys, &w)
	hash := arb.world_hash(sys) // reads recompute caches: before the snapshot
	before := snapshot(sys)
	arb.preview_begin(sys)
	refused := false
	for i in 0 ..< 100_000 {
		if _, err := arb.apply_status(sys, s.goblins[i % 3], s.poisoned, s.fighter); err != .None {
			testing.expect_value(t, err, arb.Error.Budget_Exceeded)
			refused = true
			break
		}
	}
	testing.expect(t, refused)
	testing.expect(t, arb.preview_truncated(sys))
	arb.preview_end(sys)
	expect_restored(t, sys, before, hash, "exhausted")
	testing.expect(t, sys.budgets.overflows[.Preview_Images] + sys.budgets.overflows[.Preview_Journal] > 0)
}

// After previews, the world hands out the same handles as one that never previewed.
@(test)
test_preview_keeps_next_handles :: proc(t: ^testing.T) {
	wa, wb: Mock_World
	defer free_world(&wa)
	defer free_world(&wb)
	a := new_world_system(&wa, seed = 7)
	defer free_system(a)
	b := new_world_system(&wb, seed = 7)
	defer free_system(b)
	if !load_testbeds(t, a) || !load_testbeds(t, b) {
		return
	}
	sa := undo_scene(t, a, &wa)
	sb := undo_scene(t, b, &wb)
	for c in UNDO_CASES {
		arb.preview_begin(a)
		c.run(t, a, &sa)
		arb.preview_end(a)
	}
	ha := apply_ok(t, a, sa.goblins[1], sa.bless, sa.wizard)
	hb := apply_ok(t, b, sb.goblins[1], sb.bless, sb.wizard)
	testing.expect_value(t, ha, hb)
	armor := attr(t, a, "testbed_d20::armor")
	ma, _ := arb.add_modifier(a, sa.troll, armor, 0, arb.num(1))
	mb, _ := arb.add_modifier(b, sb.troll, armor, 0, arb.num(1))
	testing.expect_value(t, ma, mb)
	ea, _ := arb.spawn(a)
	eb, _ := arb.spawn(b)
	testing.expect_value(t, ea, eb)
	testing.expect_value(t, arb.world_hash(a), arb.world_hash(b))
}

// Lookahead sees statuses: with Bless applied first, the attack hits more often.
@(test)
test_lookahead_sees_statuses :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 7)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	f := fight_scene(t, sys, &w)
	attack := ability(t, sys, "testbed_d20::Attack")
	bless := status(t, sys, "testbed_d20::Bless")
	attack_roll, _ := arb.lookup_check(sys, "testbed_d20::Attack_Roll")
	hit, _ := arb.lookup_outcome(sys, attack_roll, "Hit")
	r := new_result()
	defer free(r)
	testing.expect(t, !arb.has_status(sys, f.fighter, bless))
	arb.preview_probabilities(sys, r, {}, f.fighter, attack, {entities = {f.goblins[0]}})
	plain := arb.preview_outcome_chance(r, attack_roll, hit)

	hash := arb.world_hash(sys) // reads recompute caches: before the snapshot
	before := snapshot(sys)
	arb.preview_begin(sys)
	apply_ok(t, sys, f.fighter, bless, f.wizard)
	arb.preview_probabilities(sys, r, {}, f.fighter, attack, {entities = {f.goblins[0]}})
	blessed := arb.preview_outcome_chance(r, attack_roll, hit)
	arb.preview_end(sys)
	expect_restored(t, sys, before, hash, "lookahead")
	// +1d4 to the roll: 2.5 points on average, 12.5% more hits (some become crits: not counted).
	testing.expectf(t, blessed > plain + 0.05, "hit chance %v without Bless, %v with", plain, blessed)
}

// Previews from inside a reaction decision and from an async job are undone the same way.
@(test)
test_preview_undo_in_callbacks_and_jobs :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 7)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	s := undo_scene(t, sys, &w)

	Probe :: struct {
		world:  ^Mock_World,
		s:      ^Undo_Scene,
		t:      ^testing.T,
		ran:    int,
		intact: bool,
	}
	probe := Probe{world = &w, s = &s, t = t, intact = true}
	// The hash is read inside a preview of its own: reads outside actions leave a trace in the
	// action counters, which the byte comparison would see.
	hash_now :: proc(sys: ^arb.System) -> u64 {
		arb.preview_begin(sys)
		defer arb.preview_end(sys)
		return arb.world_hash(sys)
	}
	look :: proc(sys: ^arb.System, user: rawptr) {
		p := (^Probe)(user)
		hash := hash_now(sys)
		for c in UNDO_CASES[:6] {
			if arb.preview_begin(sys) != .None {
				p.intact = false
				return
			}
			c.run(p.t, sys, p.s)
			arb.preview_end(sys)
		}
		p.intact &&= hash_now(sys) == hash
		p.ran += 1
	}

	// A decision: the goblin mage's Counterspell, answered after previews.
	sys.callbacks.user = &probe
	sys.callbacks.distance = proc(user: rawptr, x, y: arb.Spot, measure: arb.Tag_Id) -> arb.Number {
		p := (^Probe)(user)
		return arb.num(grid_distance(spot_pos(p.world, x), spot_pos(p.world, y)))
	}
	sys.callbacks.line_of_sight = proc(user: rawptr, x, y: arb.Spot, kind: arb.Tag_Id) -> bool { return true }
	sys.callbacks.decide = proc(user: rawptr, d: ^arb.Decision) -> bool {
		p := (^Probe)(user)
		look(p.world.sys, p)
		return false
	}
	refill(t, sys, s.wizard)
	arb.use_ability(sys, s.wizard, ability(t, sys, "testbed_d20::Fire_Bolt"), {entities = {s.troll}})
	testing.expect_value(t, probe.ran, 1)
	testing.expect(t, probe.intact)

	// An async job.
	hash := arb.world_hash(sys) // reads recompute caches: before the snapshot
	before := snapshot(sys)
	testing.expect_value(t, arb.begin_interactive(sys), arb.Error.None)
	testing.expect_value(t, arb.run_async(sys, look, &probe), arb.Error.None)
	arb.async_wait(sys)
	testing.expect_value(t, probe.ran, 2)
	testing.expect(t, probe.intact)
	arb.end_interactive(sys)
	expect_restored(t, sys, before, hash, "async job")
}

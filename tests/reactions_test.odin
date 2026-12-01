package arbiter_tests

import "core:strings"
import "core:testing"
import arb "../arbiter"

// Answers for the `decide` callback, and what was asked.
Answers :: struct {
	world:   ^Mock_World, // its callbacks, kept for the world queries
	yes:     bool,
	asked:   [dynamic]arb.Decision,
	sys:     ^arb.System,
	reentry: arb.Error, // a change tried from inside the callback
}

answer_with :: proc(sys: ^arb.System, a: ^Answers, yes: bool) {
	a.yes = yes
	a.sys = sys
	sys.callbacks.user = a
	sys.callbacks.distance = proc(user: rawptr, x, y: arb.Spot, measure: arb.Tag_Id) -> arb.Number {
		a := (^Answers)(user)
		return arb.num(grid_distance(spot_pos(a.world, x), spot_pos(a.world, y)))
	}
	sys.callbacks.line_of_sight = proc(user: rawptr, x, y: arb.Spot, kind: arb.Tag_Id) -> bool {
		a := (^Answers)(user)
		for pair in a.world.blocked {
			if (pair[0] == x.entity && pair[1] == y.entity) || (pair[0] == y.entity && pair[1] == x.entity) {
				return false
			}
		}
		return true
	}
	sys.callbacks.place_of = nil
	sys.callbacks.query_area = nil
	sys.callbacks.candidate_entities = nil
	sys.callbacks.candidate_places = nil
	sys.callbacks.decide = proc(user: rawptr, d: ^arb.Decision) -> bool {
		a := (^Answers)(user)
		append(&a.asked, d^)
		_, a.reentry = arb.apply_status(a.sys, d.reactor, 1)
		return a.yes
	}
}

// A wizard (a fighter), a troll target 5 away, and a goblin mage with Counterspell 10 away.
Counter_Scene :: struct {
	wizard, target, mage: arb.Entity,
	bolt:                 arb.Ability_Id,
}

counter_scene :: proc(t: ^testing.T, sys: ^arb.System, w: ^Mock_World) -> (s: Counter_Scene) {
	s.wizard = spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	s.target = spawn_ok(t, sys, templ(t, sys, "testbed_d20::troll"))
	s.mage = spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	arb.apply_status(sys, s.mage, status(t, sys, "testbed_d20::Counterspell"))
	give_counterspell_slot(t, sys, s.mage)
	place(w, s.wizard, 0, 0)
	place(w, s.target, 5, 0)
	place(w, s.mage, 0, 10)
	s.bolt = ability(t, sys, "testbed_d20::Fire_Bolt")
	return
}

@(test)
test_counterspell_other_target :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	a := Answers{world = &w}
	defer delete(a.asked)
	s := counter_scene(t, sys, &w)
	answer_with(sys, &a, true)
	hp := res(t, sys, "testbed_d20::hp")
	before := arb.resource_get(sys, s.target, hp)

	r := arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}})
	testing.expect(t, r.cancelled && !r.used)
	testing.expect_value(t, arb.resource_get(sys, s.target, hp), before)
	testing.expect_value(t, len(a.asked), 1)
	if len(a.asked) == 1 {
		d := a.asked[0]
		testing.expect_value(t, d.reactor, s.mage)
		testing.expect_value(t, d.status, status(t, sys, "testbed_d20::Counterspell"))
		testing.expect_value(t, d.event, arb.Event_Id(arb.Lifecycle_Event.Ability_Used))
		testing.expect_value(t, d.n_fields, 5)
		testing.expect_value(t, d.fields[0].ent, s.wizard)
		testing.expect_value(t, arb.Ability_Id(d.fields[1].id), s.bolt)
		testing.expect_value(t, d.fields[2].ent, s.target)
		testing.expect_value(t, d.n_costs, 2)
		testing.expect_value(t, d.costs[0].resource, res(t, sys, "testbed_d20::reaction"))
		testing.expect_value(t, d.costs[1].resource, res(t, sys, "testbed_d20::spell_slot[3]"))
		testing.expect_value(t, d.costs[1].amount, arb.num(1))
	}
	// The callback runs locked.
	testing.expect_value(t, a.reentry, arb.Error.Invalid_State)
	testing.expect_value(t, arb.resource_get(sys, s.mage, res(t, sys, "testbed_d20::spell_slot[3]")), arb.num(0))
}

@(test)
test_counterspell_range_sight_and_spells :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	a := Answers{world = &w}
	defer delete(a.asked)
	s := counter_scene(t, sys, &w)
	answer_with(sys, &a, true)
	action := res(t, sys, "testbed_d20::action")

	w.pos[s.mage] = {0, 19, 0} // out of range: not asked
	testing.expect(t, arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}}).used)
	w.pos[s.mage] = {0, 18, 0}
	append(&w.blocked, [2]arb.Entity{s.mage, s.wizard}) // in range, out of sight
	arb.resource_set(sys, s.wizard, action, arb.num(1))
	testing.expect(t, arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}}).used)
	clear(&w.blocked)
	// Not a spell.
	w.pos[s.target] = {1, 0, 0}
	arb.resource_set(sys, s.wizard, action, arb.num(1))
	testing.expect(t, arb.use_ability(sys, s.wizard, ability(t, sys, "testbed_d20::Attack"), {entities = {s.target}}).used)
	testing.expect_value(t, len(a.asked), 0)
	// A spell, in range and sight.
	arb.resource_set(sys, s.wizard, action, arb.num(1))
	testing.expect(t, arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}}).cancelled)
	testing.expect_value(t, len(a.asked), 1)
	// Spent: cannot pay again, so not asked.
	arb.resource_set(sys, s.wizard, action, arb.num(1))
	arb.resource_set(sys, s.mage, res(t, sys, "testbed_d20::reaction"), arb.num(1))
	testing.expect(t, arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}}).used)
	testing.expect_value(t, len(a.asked), 1)
}

// Without world callbacks everyone is next to everyone, and seen.
@(test)
test_reaction_without_world :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	w: Mock_World
	defer free_world(&w)
	s := counter_scene(t, sys, &w)
	arb.set_reaction_policy(sys, s.mage, .Always)
	// Fire_Bolt's range check needs the world, so emit its Ability_Used directly.
	id, _ := arb.lookup_event(sys, "arbiter::Ability_Used")
	result, err := arb.emit_event(sys, id, arb.arg_entity(s.wizard), arb.Arg{.Ability, {id = u32(s.bolt)}}, arb.arg_entity(s.target), arb.arg_number(arb.num(1)), arb.arg_number(arb.num(0)))
	testing.expect_value(t, err, arb.Error.None)
	testing.expect(t, result.cancelled)
}

// Spells above level 3 need an ability check: DC 10 + level. The slot is spent either way.
@(test)
test_counterspell_high_level :: proc(t: ^testing.T) {
	countered, landed := 0, 0
	for seed in u64(1) ..= 40 {
		w: Mock_World
		sys := new_world_system(&w, seed)
		if !load_testbeds(t, sys) {
			free_world(&w)
			free_system(sys)
			return
		}
		s := counter_scene(t, sys, &w)
		arb.set_reaction_policy(sys, s.mage, .Always)
		arb.set_base(sys, s.wizard, attr(t, sys, "testbed_d20::level"), arb.num(11))
		arb.resource_set(sys, s.wizard, res(t, sys, "testbed_d20::spell_slot[6]"), arb.num(1))
		start := arb.log_cursor(sys)
		r := arb.use_ability(sys, s.wizard, ability(t, sys, "testbed_d20::Disintegrate"), {entities = {s.target}})
		text := log_text(sys, start)
		testing.expect(t, strings.contains(text, "check testbed_d20::Ability_Check e3.1"))
		testing.expect_value(t, r.cancelled, strings.contains(text, "outcome Success"))
		testing.expect_value(t, arb.resource_get(sys, s.mage, res(t, sys, "testbed_d20::spell_slot[3]")), arb.num(0))
		if r.cancelled {
			countered += 1
		} else {
			landed += 1
		}
		free_world(&w)
		free_system(sys)
	}
	testing.expect(t, countered > 0 && landed > 0)
}

// A goblin with Shield attacked by a fighter: the policy decides, and an accepted Shield can
// turn a hit into a miss (the same d20, 5 more armor).
Shield_Run :: struct {
	asked: bool,
	hit:   bool,
	log:   string,
}

shield_run :: proc(t: ^testing.T, seed: u64, yes: bool, interactive := false) -> (run: Shield_Run) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	a := Answers{world = &w}
	defer delete(a.asked)
	fighter := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	goblin := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	arb.apply_status(sys, goblin, status(t, sys, "testbed_d20::Shield"))
	place(&w, fighter, 0, 0)
	place(&w, goblin, 1, 0)
	hp := res(t, sys, "testbed_d20::hp")
	before := arb.resource_get(sys, goblin, hp)
	start := arb.log_cursor(sys)
	attack := ability(t, sys, "testbed_d20::Attack")
	if interactive {
		testing.expect_value(t, arb.begin_interactive(sys), arb.Error.None)
		r := arb.use_ability(sys, fighter, attack, {entities = {goblin}})
		for r.err == .Awaiting_Decision {
			run.asked = true
			d := arb.pending_decision(sys)
			testing.expect(t, d != nil && d.reactor == goblin)
			// Parked inside the check: reads work, changes are refused.
			testing.expect_value(t, arb.resource_get(sys, goblin, hp), before)
			_, err := arb.apply_status(sys, goblin, 1)
			testing.expect_value(t, err, arb.Error.Invalid_State)
			r = arb.decide(sys, yes).use
		}
		testing.expect_value(t, r.err, arb.Error.None)
		arb.end_interactive(sys)
	} else {
		answer_with(sys, &a, yes)
		arb.use_ability(sys, fighter, attack, {entities = {goblin}})
		run.asked = len(a.asked) > 0
	}
	run.hit = arb.resource_get(sys, goblin, hp) != before
	run.log = strings.clone(log_text(sys, start), context.temp_allocator)
	return
}

@(test)
test_shield_turns_hits :: proc(t: ^testing.T) {
	saved, still_hit := u64(0), 0
	for seed in u64(1) ..= 60 {
		yes := shield_run(t, seed, true)
		no := shield_run(t, seed, false)
		testing.expect_value(t, yes.asked, no.asked)
		if !yes.asked {
			testing.expect_value(t, yes.hit, no.hit) // nothing to react to: same attack
			continue
		}
		testing.expect(t, no.hit) // asked only when it hits
		testing.expect(t, strings.contains(yes.log, "reaction accepted e2.1 testbed_d20::Shield"))
		testing.expect(t, strings.contains(no.log, "reaction declined e2.1 testbed_d20::Shield"))
		if yes.hit {
			still_hit += 1
		} else if saved == 0 {
			saved = seed
		}
	}
	testing.expect(t, saved != 0 && still_hit > 0)
	if saved != 0 {
		expect_golden(t, "log/reaction_shield_accept.txt", shield_run(t, saved, true).log)
		expect_golden(t, "log/reaction_shield_decline.txt", shield_run(t, saved, false).log)
	}
}

// The same answers give the same combat, answered by the callback or by suspending.
@(test)
test_suspend_matches_callback :: proc(t: ^testing.T) {
	for seed in u64(1) ..= 30 {
		for yes in ([]bool{true, false}) {
			inline := shield_run(t, seed, yes)
			suspended := shield_run(t, seed, yes, interactive = true)
			testing.expect_value(t, suspended.asked, inline.asked)
			testing.expectf(t, suspended.log == inline.log, "seed %d (%v): logs differ:\n%s---\n%s", seed, yes, inline.log, suspended.log)
		}
	}
}

@(test)
test_interactive_counterspell :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	s := counter_scene(t, sys, &w)
	fresh := spawn_ok(t, sys, templ(t, sys, "testbed_d20::troll"))
	testing.expect_value(t, arb.begin_interactive(sys), arb.Error.None)
	testing.expect(t, arb.is_interactive(sys))
	testing.expect(t, arb.pending_decision(sys) == nil)
	testing.expect_value(t, arb.decide(sys, true).err, arb.Error.Invalid_State) // nothing pending

	start := arb.log_cursor(sys)
	cues_before: [64]arb.Cue
	arb.poll_cues(sys, cues_before[:])
	r := arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}})
	testing.expect_value(t, r.err, arb.Error.Awaiting_Decision)
	d := arb.pending_decision(sys)
	testing.expect(t, d != nil)
	if d != nil {
		testing.expect_value(t, d.reactor, s.mage)
	}

	// Locked while waiting; reading works, including a first (recomputing) read.
	testing.expect_value(t, arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}}).err, arb.Error.Invalid_State)
	testing.expect_value(t, arb.advance_clock(sys, 1, arb.num(1)), arb.Error.Invalid_State)
	testing.expect_value(t, arb.set_base(sys, s.wizard, attr(t, sys, "testbed_d20::level"), arb.num(2)), arb.Error.Invalid_State)
	testing.expect_value(t, arb.set_reaction_policy(sys, s.mage, .Never), arb.Error.Invalid_State)
	_, spawn_err := arb.spawn(sys)
	testing.expect_value(t, spawn_err, arb.Error.Invalid_State)
	expect_num(t, arb.get(sys, fresh, attr(t, sys, "testbed_d20::armor")), 10, "troll armor")
	cues: [64]arb.Cue
	n, _ := arb.poll_cues(sys, cues[:])
	testing.expect(t, n >= 1 && cues[0].kind == .Ability_Started) // the cast can be shown before the answer
	ok, _ := arb.can_use(sys, s.wizard, s.bolt, {entities = {s.target}})
	testing.expect(t, !ok) // the action is paid already
	partial := strings.clone(log_text(sys, start), context.temp_allocator)
	testing.expect(t, strings.contains(partial, "ability e1.1 testbed_d20::Fire_Bolt"))

	answer := arb.decide(sys, true)
	testing.expect_value(t, answer.err, arb.Error.None)
	testing.expect(t, answer.use.cancelled)
	testing.expect(t, arb.pending_decision(sys) == nil)
	testing.expect(t, strings.contains(log_text(sys, start), "reaction accepted e3.1 testbed_d20::Counterspell"))

	// Nothing to decide: the call returns at once, through the worker.
	arb.resource_set(sys, s.wizard, res(t, sys, "testbed_d20::action"), arb.num(1))
	r = arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}}) // the mage cannot pay again
	testing.expect(t, r.used && r.err == .None)
	effect_err := arb.run_effect(sys, effect(t, sys, "testbed_d20::heal"), arb.arg_entity(s.target), arb.arg_number(arb.num(1)))
	testing.expect_value(t, effect_err, arb.Error.None)
	arb.end_interactive(sys)
	testing.expect(t, !arb.is_interactive(sys))
}

// abort_pending declines this decision and every later one of the action.
@(test)
test_abort_pending :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	s := counter_scene(t, sys, &w)
	second := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	arb.apply_status(sys, second, status(t, sys, "testbed_d20::Counterspell"))
	give_counterspell_slot(t, sys, second)
	place(&w, second, 0, -10)
	arb.begin_interactive(sys)
	start := arb.log_cursor(sys)
	r := arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}})
	testing.expect_value(t, r.err, arb.Error.Awaiting_Decision)
	aborted := arb.abort_pending(sys)
	testing.expect_value(t, aborted.err, arb.Error.None)
	testing.expect(t, aborted.use.used)
	text := log_text(sys, start)
	testing.expect_value(t, strings.count(text, "reaction declined"), 2)

	// Ending interactive mode while a decision waits declines it.
	arb.resource_set(sys, s.wizard, res(t, sys, "testbed_d20::action"), arb.num(1))
	r = arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}})
	testing.expect_value(t, r.err, arb.Error.Awaiting_Decision)
	arb.end_interactive(sys)
	testing.expect(t, arb.pending_decision(sys) == nil)
	testing.expect_value(t, arb.resource_get(sys, s.wizard, res(t, sys, "testbed_d20::action")), arb.num(0))
}

@(test)
test_reaction_policies :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	a := Answers{world = &w}
	defer delete(a.asked)
	s := counter_scene(t, sys, &w)
	answer_with(sys, &a, true)
	counter := status(t, sys, "testbed_d20::Counterspell")
	action := res(t, sys, "testbed_d20::action")

	// Never for this reaction, even though the default is Always.
	arb.set_reaction_policy(sys, s.mage, .Always)
	arb.set_reaction_policy(sys, s.mage, .Never, counter)
	testing.expect_value(t, arb.reaction_policy(sys, s.mage, counter), arb.Reaction_Policy.Never)
	testing.expect_value(t, arb.reaction_policy(sys, s.mage), arb.Reaction_Policy.Always)
	testing.expect(t, arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}}).used)
	testing.expect_value(t, len(a.asked), 0)
	// Ask removes the reaction's own policy: the default (Always) answers.
	arb.set_reaction_policy(sys, s.mage, .Ask, counter)
	testing.expect_value(t, arb.reaction_policy(sys, s.mage, counter), arb.Reaction_Policy.Always)
	arb.resource_set(sys, s.wizard, action, arb.num(1))
	testing.expect(t, arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}}).cancelled)
	testing.expect_value(t, len(a.asked), 0)

	// Ask without a callback, outside interactive mode: no.
	sys.callbacks.decide = nil
	arb.set_reaction_policy(sys, s.mage, .Ask)
	give_counterspell_slot(t, sys, s.mage)
	arb.resource_set(sys, s.mage, res(t, sys, "testbed_d20::reaction"), arb.num(1))
	arb.resource_set(sys, s.wizard, action, arb.num(1))
	start := arb.log_cursor(sys)
	testing.expect(t, arb.use_ability(sys, s.wizard, s.bolt, {entities = {s.target}}).used)
	testing.expect(t, strings.contains(log_text(sys, start), "reaction declined e3.1 testbed_d20::Counterspell"))

	// Errors and the per-entity limit.
	testing.expect_value(t, arb.set_reaction_policy(sys, {}, .Never), arb.Error.Invalid_Handle)
	testing.expect_value(t, arb.set_reaction_policy(sys, s.mage, .Never, arb.Status_Id(60000)), arb.Error.Invalid_Argument)
	n_statuses := len(sys.defs.statuses)
	set := 0
	for i in 1 ..< n_statuses {
		if arb.set_reaction_policy(sys, s.target, .Never, arb.Status_Id(i)) == .None {
			set += 1
		}
	}
	testing.expect(t, n_statuses - 1 > arb.MAX_POLICIES)
	testing.expect_value(t, set, arb.MAX_POLICIES)
}

// A reaction to a reaction: the warlock's Hellish Rebuke uses Rebuke_Strike on the wizard, and
// the wizard counterspells the rebuke.
@(test)
test_reaction_chain :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	warlock := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	arb.apply_status(sys, wizard, status(t, sys, "testbed_d20::Counterspell"))
	give_counterspell_slot(t, sys, wizard)
	arb.apply_status(sys, warlock, status(t, sys, "testbed_d20::Hellish_Rebuke"))
	place(&w, wizard, 0, 0)
	place(&w, warlock, 4, 0)
	arb.set_reaction_policy(sys, wizard, .Always)
	arb.set_reaction_policy(sys, warlock, .Always)
	hp := res(t, sys, "testbed_d20::hp")
	before := arb.resource_get(sys, wizard, hp)

	start := arb.log_cursor(sys)
	r := arb.use_ability(sys, wizard, ability(t, sys, "testbed_d20::Magic_Missile"), {entities = {warlock}})
	testing.expect(t, r.used)
	testing.expect_value(t, arb.resource_get(sys, wizard, hp), before) // the rebuke was countered
	text := log_text(sys, start)
	testing.expect(t, strings.contains(text, "reaction accepted e2.1 testbed_d20::Hellish_Rebuke"))
	testing.expect(t, strings.contains(text, "ability cancelled e2.1 testbed_d20::Rebuke_Strike"))
	expect_golden(t, "log/reaction_chain.txt", text)

	// Again, the wizard out of the rebuke's range: the reaction is paid, the strike fails.
	arb.resource_set(sys, wizard, res(t, sys, "testbed_d20::action"), arb.num(1))
	arb.resource_set(sys, wizard, res(t, sys, "testbed_d20::spell_slot[1]"), arb.num(1))
	arb.resource_set(sys, warlock, res(t, sys, "testbed_d20::reaction"), arb.num(1))
	w.pos[wizard] = {30, 0, 0}
	start = arb.log_cursor(sys)
	testing.expect(t, arb.use_ability(sys, wizard, ability(t, sys, "testbed_d20::Magic_Missile"), {entities = {warlock}}).used)
	testing.expect(t, strings.contains(log_text(sys, start), "ability failed e2.1 testbed_d20::Rebuke_Strike: Out_Of_Range"))
}

@(test)
test_ability_tags_and_level :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	tag :: proc(t: ^testing.T, sys: ^arb.System, name: string) -> arb.Tag_Id {
		id, ok := arb.lookup_tag(sys, name)
		testing.expect(t, ok, name)
		return id
	}
	bolt := ability(t, sys, "testbed_d20::Fire_Bolt")
	testing.expect(t, arb.ability_has_tag(sys, bolt, tag(t, sys, "testbed_d20::spell")))
	testing.expect(t, arb.ability_has_tag(sys, bolt, tag(t, sys, "testbed_d20::spell.evocation")))
	testing.expect(t, !arb.ability_has_tag(sys, bolt, tag(t, sys, "testbed_d20::spell.abjuration")))
	testing.expect(t, !arb.ability_has_tag(sys, ability(t, sys, "testbed_d20::Attack"), tag(t, sys, "testbed_d20::spell")))
	testing.expect(t, !arb.ability_has_tag(sys, 0, tag(t, sys, "testbed_d20::spell")))

	// Ability_Used carries the level: Counterspell checks only above level 3.
	sys.callbacks = near_world()
	caster := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	other := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	arb.set_reaction_policy(sys, other, .Always)
	arb.apply_status(sys, other, status(t, sys, "testbed_d20::Counterspell"))
	give_counterspell_slot(t, sys, other)
	start := arb.log_cursor(sys)
	arb.use_ability(sys, caster, ability(t, sys, "testbed_d20::Magic_Missile"), {entities = {other}})
	text := log_text(sys, start)
	testing.expect(t, strings.contains(text, "ability cancelled"))
	testing.expect(t, !strings.contains(text, "Ability_Check")) // level 1: no check
}

// testbed_bands: Brace spends momentum to lessen harm, if the hero wants to.
@(test)
test_bands_brace :: proc(t: ^testing.T) {
	for yes in ([]bool{true, false}) {
		for interactive in ([]bool{false, true}) {
			sys := new_system()
			defer free_system(sys)
			if !load_testbeds(t, sys) {
				return
			}
			scout := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout"))
			arb.apply_status(sys, scout, status(t, sys, "testbed_bands::Brace"))
			momentum, stress := res(t, sys, "testbed_bands::momentum"), res(t, sys, "testbed_bands::stress")
			harm := effect(t, sys, "testbed_bands::take_harm")
			if interactive {
				arb.begin_interactive(sys)
				err := arb.run_effect(sys, harm, arb.arg_entity(scout), arb.arg_number(arb.num(3)))
				testing.expect_value(t, err, arb.Error.Awaiting_Decision)
				d := arb.pending_decision(sys)
				testing.expect(t, d != nil && d.n_costs == 1 && d.costs[0].resource == momentum)
				testing.expect_value(t, arb.decide(sys, yes).err, arb.Error.None)
				arb.end_interactive(sys)
			} else {
				a: Answers
				defer delete(a.asked)
				a.yes = yes
				sys.callbacks.user = &a
				sys.callbacks.decide = proc(user: rawptr, d: ^arb.Decision) -> bool {
					a := (^Answers)(user)
					append(&a.asked, d^)
					return a.yes
				}
				arb.run_effect(sys, harm, arb.arg_entity(scout), arb.arg_number(arb.num(3)))
				testing.expect_value(t, len(a.asked), 1)
			}
			expect_num(t, arb.resource_get(sys, scout, stress), yes ? 1 : 3, "stress")
			expect_num(t, arb.resource_get(sys, scout, momentum), yes ? 1 : 2, "momentum")
		}
	}
}

@(test)
test_definition_and_field_names :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	testing.expect_value(t, arb.status_name(sys, status(t, sys, "testbed_d20::Shield")), "testbed_d20::Shield")
	testing.expect_value(t, arb.ability_name(sys, ability(t, sys, "testbed_d20::Fire_Bolt")), "testbed_d20::Fire_Bolt")
	testing.expect_value(t, arb.resource_name(sys, res(t, sys, "testbed_d20::spell_slot[3]")), "testbed_d20::spell_slot[3]")
	testing.expect_value(t, arb.attribute_name(sys, attr(t, sys, "testbed_d20::armor")), "testbed_d20::armor")
	testing.expect_value(t, arb.template_name(sys, templ(t, sys, "testbed_d20::goblin")), "testbed_d20::goblin")
	testing.expect_value(t, arb.effect_name(sys, effect(t, sys, "testbed_bands::take_harm")), "testbed_bands::take_harm")
	fire, _ := arb.lookup_tag(sys, "testbed_d20::damage.fire")
	testing.expect_value(t, arb.tag_name(sys, fire), "testbed_d20::damage.fire")
	roll, _ := arb.lookup_check(sys, "testbed_d20::Attack_Roll")
	testing.expect_value(t, arb.check_name(sys, roll), "testbed_d20::Attack_Roll")
	testing.expect_value(t, arb.definition_name(sys, .Status, int(status(t, sys, "testbed_d20::Shield"))), "testbed_d20::Shield")
	// Unknown ids: empty.
	testing.expect_value(t, arb.status_name(sys, 0), "")
	testing.expect_value(t, arb.ability_name(sys, arb.Ability_Id(60000)), "")
	testing.expect_value(t, arb.definition_name(sys, .Tag, -1), "")

	used, _ := arb.lookup_event(sys, "arbiter::Ability_Used")
	testing.expect_value(t, arb.event_name(sys, used), "arbiter::Ability_Used")
	testing.expect_value(t, arb.event_field_count(sys, used), 5)
	names := [?]string{"caster", "ability", "target", "targets", "level"}
	types := [?]arb.Value_Type{.Entity, .Ability, .Entity, .Number, .Number}
	for name, i in names {
		testing.expect_value(t, arb.event_field_name(sys, used, i), name)
		testing.expect_value(t, arb.event_field_type(sys, used, i), types[i])
		testing.expect_value(t, arb.event_field_index(sys, used, name), i)
	}
	testing.expect_value(t, arb.event_field_name(sys, used, 5), "") // `cancelled` is not a field
	testing.expect_value(t, arb.event_field_type(sys, used, -1), arb.Value_Type.Invalid)
	testing.expect_value(t, arb.event_field_index(sys, used, "cancelled"), -1)
	testing.expect_value(t, arb.event_field_count(sys, 0), 0)
	// A check's event: participants by their names, then the values, results and outcome.
	attack, _ := arb.lookup_event(sys, "testbed_d20::Attack_Roll")
	testing.expect_value(t, arb.event_field_name(sys, attack, 0), "attacker")
	testing.expect_value(t, arb.event_field_name(sys, attack, 1), "defender")
	testing.expect(t, arb.event_field_index(sys, attack, "armor_bonus") > 0)
	testing.expect_value(t, arb.event_field_name(sys, attack, arb.event_field_count(sys, attack) - 1), "outcome")
}

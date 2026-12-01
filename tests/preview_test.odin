package arbiter_tests

import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import arb "../arbiter"

// MARK: helpers

// The d20 fight: a wizard and a fighter against three goblins, a troll and a salamander, with a
// goblin mage holding Counterspell (no policy: previews assume, real uses decline).
Fight :: struct {
	wizard, fighter, troll, salamander, mage: arb.Entity,
	goblins:                                  [3]arb.Entity,
}

fight_scene :: proc(t: ^testing.T, sys: ^arb.System, w: ^Mock_World) -> (f: Fight) {
	f.wizard = spawn_ok(t, sys, templ(t, sys, "testbed_d20::wizard"))
	f.fighter = spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	for &g in f.goblins {
		g = spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	}
	f.troll = spawn_ok(t, sys, templ(t, sys, "testbed_d20::troll"))
	f.salamander = spawn_ok(t, sys, templ(t, sys, "testbed_d20::salamander"))
	f.mage = spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	arb.apply_status(sys, f.mage, status(t, sys, "testbed_d20::Counterspell"))
	give_counterspell_slot(t, sys, f.mage)
	place(w, f.wizard, 0, 0)
	place(w, f.fighter, 1, 0)
	place(w, f.goblins[0], 2, 0)
	place(w, f.goblins[1], 2, 1)
	place(w, f.goblins[2], 3, 1)
	place(w, f.troll, 6, 0)
	place(w, f.salamander, 3, 3)
	place(w, f.mage, 0, 10)
	arb.apply_status(sys, f.wizard, status(t, sys, "testbed_d20::Bless"), f.fighter)
	arb.apply_status(sys, f.fighter, status(t, sys, "testbed_d20::Haste"), f.wizard)
	arb.apply_status(sys, f.goblins[1], status(t, sys, "testbed_d20::Burning"), f.wizard)
	return
}

fight_entities :: proc(f: ^Fight) -> [8]arb.Entity {
	return {f.wizard, f.fighter, f.goblins[0], f.goblins[1], f.goblins[2], f.troll, f.salamander, f.mage}
}

// Previews every ability every entity has, on every candidate target (areas: at each entity's
// position), in every dice mode, some of them nested; the world hash never moves.
preview_sweep :: proc(t: ^testing.T, sys: ^arb.System, w: ^Mock_World, f: ^Fight, loc := #caller_location) -> (previews: int) {
	before := arb.world_hash(sys)
	cursor := arb.log_cursor(sys)
	everyone := fight_entities(f)
	for caster in everyone {
		usable: [16]arb.Usable_Ability
		n, _ := arb.query_abilities(sys, caster, usable[:])
		for u in usable[:n] {
			def := sys.defs.abilities[u.ability]
			args: [1]arb.Arg
			n_args := int(def.params.count)
			if n_args > 0 {
				args[0] = arb.arg(arb.num(2)) // Flurry_Of_Blows: two hits
			}
			targets := make([dynamic]arb.Targets, 0, 16, context.temp_allocator)
			#partial switch def.target {
			case .Self:
				append(&targets, arb.Targets{})
			case .Single, .Multi:
				options: [16]arb.Target_Option
				m, _, _ := arb.query_targets(sys, caster, u.ability, options[:], ..args[:n_args])
				for o in options[:m] {
					if o.fail.reason == .None {
						append(&targets, arb.Targets{entities = []arb.Entity{o.entity}})
					}
				}
			case:
				for e in everyone {
					append(&targets, arb.Targets{place = place_at(w, w.pos[e])})
				}
			}
			for target in targets {
				for mode in arb.Dice_Mode {
					r := arb.preview_ability_with(sys, {dice = mode}, caster, u.ability, target, ..args[:n_args])
					testing.expect_value(t, r.err, arb.Error.None, loc = loc)
					previews += 1
					if previews % 7 == 0 {
						// Nested: the fighter attacks, then (inside) the wizard bolts the troll.
						arb.preview_begin(sys, {dice = mode})
						arb.use_ability(sys, f.fighter, ability(t, sys, "testbed_d20::Attack"), {entities = {f.goblins[0]}})
						arb.preview_begin(sys)
						arb.use_ability(sys, caster, u.ability, target, ..args[:n_args])
						arb.preview_end(sys)
						arb.preview_end(sys)
					}
					if h := arb.world_hash(sys); h != before {
						testing.expectf(t, false, "%s by %v (%v) changed the world", arb.ability_name(sys, u.ability), caster, mode, loc = loc)
						return
					}
				}
			}
		}
	}
	testing.expect_value(t, arb.log_cursor(sys), cursor, loc = loc) // the game's log saw nothing
	return
}

// MARK: world unchanged

@(test)
test_preview_leaves_world_unchanged :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 11)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	f := fight_scene(t, sys, &w)
	everyone := fight_entities(&f)
	loop, _ := turn_loop_begin(sys, "testbed_d20", everyone[:], "testbed_d20::Initiative")

	total := 0
	attack := ability(t, sys, "testbed_d20::Attack")
	for round in 0 ..< 3 {
		total += preview_sweep(t, sys, &w, &f)
		// The real fight moves on: whoever's turn it is attacks the nearest enemy it can reach.
		for _ in everyone {
			e := turn_loop_current(&loop)
			options: [16]arb.Target_Option
			m, _, _ := arb.query_targets(sys, e, attack, options[:])
			for o in options[:m] {
				if o.fail.reason == .None {
					arb.use_ability(sys, e, attack, {entities = {o.entity}})
					break
				}
			}
			turn_loop_next(&loop)
		}
		_ = round
	}
	testing.expect(t, total > 300)
}

// MARK: dice modes

PREVIEW_DICE_SOURCE :: `
Plain :: pipeline { flat: sum, result = base + flat }
level :: attribute { pipeline = Plain, base = 1 }
hp    :: resource { max = 100 }
mark  :: tag { hit }

Tick :: event()
Wound :: status { duration = 2 per Tick }

Volley :: ability {
    target = single(range = 0)
    resolve {
        modify(target.hp, -roll(2d6))
        modify(target.hp, -range(1, 4))
        if chance(0.6) {
            add_tag(target, mark.hit)
        }
        if pick(1, 3) == 2 {
            apply_status(target, Wound, caster)
        }
    }
}

Doom :: ability {
    target = single(range = 0)
    resolve {
        destroy(target)
        set_base(target.level, 5)
    }
}

Learn :: ability {
    target = single(range = 0)
    resolve {
        grant_ability(target, Doom)
        if has_ability(target, Doom) {
            revoke_ability(target, Volley)
        }
    }
}

// More journaled writes than ARBITER_PREVIEW_JOURNAL holds.
Flood :: ability {
    target = single(range = 0)
    resolve {
        for i in 1 ..= 20000 {
            set_base(target.level, i)
        }
    }
}

dummy :: template { abilities { Volley } }
`

@(test)
test_preview_dice_modes :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, PREVIEW_DICE_SOURCE) {
		return
	}
	a := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	b := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	volley := ability(t, sys, "test::Volley")
	hp := res(t, sys, "test::hp")
	wound := status(t, sys, "test::Wound")

	// 2d6 + range(1, 4): min 2 + 1, mean 7 + 2.5 (resources round down), max 12 + 4.
	Case :: struct {
		mode:   arb.Dice_Mode,
		hp:     f64,
		tagged: bool,
	}
	cases := []Case{{.Min, 97, false}, {.Mean, 90, true}, {.Max, 84, true}}
	for c in cases {
		r := arb.preview_ability_with(sys, {dice = c.mode}, a, volley, {entities = {b}})
		testing.expect(t, r.use.used)
		testing.expect_value(t, r.n_deltas, 1)
		d := r.deltas[0]
		testing.expect(t, d.entity == b && d.kind == .Resource && d.id == u16(hp))
		expect_num(t, d.before, 100, "hp before")
		expect_num(t, d.after, c.hp, "hp after")
		// pick(1, 3) takes the heaviest option: 2, so Wound is applied in every fixed mode.
		testing.expect_value(t, r.n_intents, 0)
		testing.expect_value(t, r.n_statuses, 1)
		s := r.statuses[0]
		testing.expect(t, s.entity == b && s.status == wound && s.before_stacks == 0 && s.after_stacks == 1)
	}
	testing.expect(t, !arb.has_status(sys, b, wound))
	expect_num(t, arb.resource_get(sys, b, hp), 100, "hp after previews")
	testing.expect(t, !arb.has_tag(sys, b, tag(t, sys, "test::mark.hit")))
}

// A .Random preview with seed s gives exactly what a real use gives on an RNG seeded with s.
@(test)
test_preview_random_matches_real_use :: proc(t: ^testing.T) {
	SEEDS :: 20
	for seed in u64(1) ..= SEEDS {
		wa, wb: Mock_World
		a := new_world_system(&wa, seed = 3)
		b := new_world_system(&wb, seed = 3)
		defer free_world(&wa)
		defer free_world(&wb)
		defer free_system(a)
		defer free_system(b)
		if !load_testbeds(t, a) || !load_testbeds(t, b) {
			return
		}
		fa := fight_scene(t, a, &wa)
		fb := fight_scene(t, b, &wb)
		Use :: struct {
			name:    string,
			targets: []int, // indices in fight_entities
		}
		uses := []Use{{"testbed_d20::Fire_Bolt", {5}}, {"testbed_d20::Magic_Missile", {2, 3, 4}}, {"testbed_d20::Attack", {1}}}
		for u in uses {
			ea, eb := fight_entities(&fa), fight_entities(&fb)
			ta := make([dynamic]arb.Entity, context.temp_allocator)
			tb := make([dynamic]arb.Entity, context.temp_allocator)
			for i in u.targets {
				append(&ta, ea[i])
				append(&tb, eb[i])
			}
			ab := ability(t, a, u.name)
			p := arb.preview_ability_with(a, {dice = .Random, seed = seed * 7919}, fa.wizard, ab, {entities = ta[:]})
			arb.rng_seed(&b.rng, seed * 7919)
			real := arb.use_ability(b, fb.wizard, ab, {entities = tb[:]})
			testing.expect_value(t, p.use, real)
			for d in p.deltas[:p.n_deltas] {
				// Same spawn order: the same handles in both systems.
				got := d.kind == .Resource ? arb.resource_get(b, d.entity, arb.Resource_Id(d.id)) : arb.get(b, d.entity, arb.Attribute_Id(d.id))
				testing.expectf(t, got == d.after, "%s seed %d: %v %d is %v, preview said %v", u.name, seed, d.entity, d.id, got, d.after)
			}
			// And nothing the preview did not report moved in b, beyond the spent slot.
			for e in eb {
				for r in 1 ..< len(b.defs.resources) {
					if arb.resource_get(b, e, arb.Resource_Id(r)) != arb.resource_get(a, e, arb.Resource_Id(r)) {
						found := false
						for d in p.deltas[:p.n_deltas] {
							found ||= d.entity == e && d.kind == .Resource && int(d.id) == r
						}
						testing.expectf(t, found, "%s seed %d: resource %d of %v changed unreported", u.name, seed, r, e)
					}
				}
			}
			// Keep the two worlds in step for the next use.
			arb.rng_seed(&a.rng, seed * 7919)
			arb.use_ability(a, fa.wizard, ab, {entities = ta[:]})
			refill(t, a, fa.wizard)
			refill(t, b, fb.wizard)
		}
	}
}

// MARK: intents

@(test)
test_preview_intents :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, PREVIEW_DICE_SOURCE) {
		return
	}
	a := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	b := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	doom := ability(t, sys, "test::Doom")
	level := attr(t, sys, "test::level")

	// destroy() is an intent: the target stays alive and keeps being previewed.
	r := arb.preview_ability(sys, a, doom, {entities = {b}})
	testing.expect(t, r.use.used)
	testing.expect_value(t, r.n_intents, 1)
	testing.expect(t, r.intents[0] == arb.Preview_Intent{kind = .Destroy, entity = b})
	testing.expect_value(t, r.n_deltas, 1)
	expect_num(t, r.deltas[0].after, 5, "level after")
	testing.expect(t, arb.is_alive(sys, b))
	expect_num(t, arb.get(sys, b, level), 1, "level")

	// Odin calls inside a preview: statuses are applied for real (and undone); destroys and
	// spawns are intents; changes to what is not undone are refused.
	wound := status(t, sys, "test::Wound")
	dummy := templ(t, sys, "test::dummy")
	before := arb.world_hash(sys)
	testing.expect_value(t, arb.preview_begin(sys), arb.Error.None)
	inst, err := arb.apply_status(sys, b, wound, a)
	testing.expect(t, inst != {} && err == .None)
	testing.expect(t, arb.has_status(sys, b, wound))
	testing.expect(t, arb.destroy_entity(sys, a))
	summon, serr := arb.spawn(sys, dummy)
	testing.expect(t, summon == {} && serr == .None)
	testing.expect_value(t, arb.set_order(sys, a, 1), arb.Error.Invalid_State)
	testing.expect_value(t, arb.set_reaction_policy(sys, a, .Always), arb.Error.Invalid_State)
	intents := arb.preview_intents(sys)
	testing.expect_value(t, len(intents), 2)
	if len(intents) == 2 {
		testing.expect(t, intents[0] == arb.Preview_Intent{kind = .Destroy, entity = a})
		testing.expect(t, intents[1] == arb.Preview_Intent{kind = .Spawn, template = dummy})
	}
	arb.preview_end(sys)
	testing.expect_value(t, arb.world_hash(sys), before)
	testing.expect(t, !arb.has_status(sys, b, wound))
	testing.expect(t, arb.preview_intents(sys) == nil)

	// A status present before the preview: removed for real, back afterwards.
	apply_ok(t, sys, b, wound, a)
	before = arb.world_hash(sys)
	arb.preview_begin(sys)
	testing.expect(t, arb.remove_status(sys, b, wound))
	testing.expect(t, !arb.has_status(sys, b, wound))
	testing.expect(t, !arb.remove_status(sys, a, wound)) // nothing to remove
	testing.expect_value(t, len(arb.preview_intents(sys)), 0)
	arb.preview_end(sys)
	testing.expect(t, arb.has_status(sys, b, wound))
	testing.expect_value(t, arb.world_hash(sys), before)
}

// A full journal aborts the previewed action; nothing it did survives the rollback.
@(test)
test_preview_journal_overflow :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	sys.budgets.policy = .Return
	if !load_source(t, sys, PREVIEW_DICE_SOURCE) {
		return
	}
	a := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	b := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	before := arb.world_hash(sys)
	r := arb.preview_ability(sys, a, ability(t, sys, "test::Flood"), {entities = {b}})
	testing.expect_value(t, r.use.err, arb.Error.Budget_Exceeded)
	testing.expect(t, r.truncated)
	testing.expect_value(t, arb.world_hash(sys), before)
	expect_num(t, arb.get(sys, b, attr(t, sys, "test::level")), 1, "level")
	testing.expect(t, sys.budgets.overflows[.Preview_Journal] > 0)
}

// A previewed Fire_Bolt crit reports Burning; the troll is not burning afterwards.
@(test)
test_preview_fire_bolt_crit :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	f := fight_scene(t, sys, &w)
	bolt := ability(t, sys, "testbed_d20::Fire_Bolt")
	burning := status(t, sys, "testbed_d20::Burning")
	cues: [64]arb.Cue
	arb.poll_cues(sys, cues[:]) // the scene's own cues
	r := arb.preview_ability_with(sys, {dice = .Max}, f.wizard, bolt, {entities = {f.troll}})
	testing.expect(t, r.use.used && !r.use.cancelled)
	found := false
	for s in r.statuses[:r.n_statuses] {
		found ||= s.status == burning && s.entity == f.troll && s.before_stacks == 0 && s.after_stacks == 1 && s.after_remaining == 3
	}
	testing.expect(t, found)
	testing.expect(t, !arb.has_status(sys, f.troll, burning))

	// The breakdown of the previewed check, from the preview's log.
	arb.preview_begin(sys, {seed = 5})
	cursor := arb.log_cursor(sys)
	arb.use_ability(sys, f.wizard, bolt, {entities = {f.troll}})
	b := strings.builder_make(context.temp_allocator)
	testing.expect(t, arb.write_check_breakdown(sys, strings.to_writer(&b), arb.preview_log(sys)))
	testing.expect(t, strings.contains(strings.to_string(b), "Attack_Roll"))
	testing.expect(t, len(arb.preview_cues(sys)) > 0)
	testing.expect_value(t, arb.log_cursor(sys), cursor)
	arb.preview_end(sys)
	n, _ := arb.poll_cues(sys, cues[:])
	testing.expect_value(t, n, 0) // the game saw no cues
}

// MARK: reactions

@(test)
test_preview_reactions :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	f := fight_scene(t, sys, &w)
	bolt := ability(t, sys, "testbed_d20::Fire_Bolt")
	counter := status(t, sys, "testbed_d20::Counterspell")

	// The decide callback is never asked in a preview.
	a := Answers{world = &w}
	defer delete(a.asked)
	answer_with(sys, &a, true)

	// Default assumption: declined, listed.
	r := arb.preview_ability(sys, f.wizard, bolt, {entities = {f.troll}})
	testing.expect(t, r.use.used && !r.use.cancelled)
	testing.expect_value(t, r.n_reactions, 1)
	testing.expect(t, r.reactions[0].reactor == f.mage && r.reactions[0].status == counter && !r.reactions[0].accepted && !r.reactions[0].by_policy)

	// Assumed accepted: the bolt is counterspelled, and the mage's costs show in the deltas.
	r = arb.preview_ability_with(sys, {dice = .Mean, accept_reactions = true}, f.wizard, bolt, {entities = {f.troll}})
	testing.expect(t, r.use.cancelled && !r.use.used)
	testing.expect(t, r.n_reactions == 1 && r.reactions[0].accepted)
	spent := false
	for d in r.deltas[:r.n_deltas] {
		spent ||= d.entity == f.mage && d.kind == .Resource
	}
	testing.expect(t, spent)

	// A policy wins over the assumption.
	testing.expect_value(t, arb.set_reaction_policy(sys, f.mage, .Never, counter), arb.Error.None)
	r = arb.preview_ability_with(sys, {dice = .Mean, accept_reactions = true}, f.wizard, bolt, {entities = {f.troll}})
	testing.expect(t, r.use.used)
	testing.expect(t, r.n_reactions == 1 && !r.reactions[0].accepted && r.reactions[0].by_policy)
	testing.expect_value(t, len(a.asked), 0)
}

// A preview while a decision is pending, and one from inside the decide callback: the paused
// action finishes exactly as without them.
@(test)
test_preview_during_decision :: proc(t: ^testing.T) {
	run :: proc(t: ^testing.T, with_previews: bool) -> (hash: u64, log: string) {
		w: Mock_World
		defer free_world(&w)
		sys := new_world_system(&w, seed = 21)
		defer free_system(sys)
		if !load_testbeds(t, sys) {
			return
		}
		f := fight_scene(t, sys, &w)
		bolt := ability(t, sys, "testbed_d20::Fire_Bolt")
		attack := ability(t, sys, "testbed_d20::Attack")
		testing.expect_value(t, arb.begin_interactive(sys), arb.Error.None)
		cursor := arb.log_cursor(sys)
		r := arb.use_ability(sys, f.wizard, bolt, {entities = {f.troll}})
		testing.expect_value(t, r.err, arb.Error.Awaiting_Decision)
		if with_previews {
			before := arb.world_hash(sys)
			p := arb.preview_ability(sys, f.fighter, attack, {entities = {f.goblins[0]}})
			testing.expect(t, p.use.used)
			// The pending decision's own question, previewed both ways.
			for yes in ([]bool{false, true}) {
				arb.preview_begin(sys, {accept_reactions = yes})
				arb.use_ability(sys, f.wizard, bolt, {entities = {f.troll}})
				arb.preview_end(sys)
			}
			testing.expect_value(t, arb.world_hash(sys), before)
			// Still locked for real changes.
			testing.expect_value(t, arb.resource_set(sys, f.troll, res(t, sys, "testbed_d20::hp"), arb.num(1)), arb.Error.Invalid_State)
		}
		res := arb.decide(sys, true)
		testing.expect_value(t, res.err, arb.Error.None)
		arb.end_interactive(sys)
		return arb.world_hash(sys), log_text(sys, cursor)
	}
	h1, l1 := run(t, false)
	h2, l2 := run(t, true)
	testing.expect_value(t, h2, h1)
	testing.expect_value(t, l2, l1)
}

// An AI deciding a reaction previews from inside the decide callback.
@(test)
test_preview_from_decide_callback :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 4)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	f := fight_scene(t, sys, &w)
	Judge :: struct {
		world:   ^Mock_World,
		sys:     ^arb.System,
		f:       ^Fight,
		asked:   int,
		damage:  arb.Number, // what the bolt would do to the troll
		hash_ok: bool,
		use:     arb.Use_Result,
	}
	j := Judge{world = &w, sys = sys, f = &f}
	sys.callbacks.user = &j
	sys.callbacks.distance = proc(user: rawptr, x, y: arb.Spot, measure: arb.Tag_Id) -> arb.Number {
		j := (^Judge)(user)
		return arb.num(grid_distance(spot_pos(j.world, x), spot_pos(j.world, y)))
	}
	sys.callbacks.line_of_sight = proc(user: rawptr, x, y: arb.Spot, kind: arb.Tag_Id) -> bool { return true }
	sys.callbacks.decide = proc(user: rawptr, d: ^arb.Decision) -> bool {
		j := (^Judge)(user)
		j.asked += 1
		sys := j.sys
		before := arb.world_hash(sys)
		bolt, _ := arb.lookup_ability(sys, "testbed_d20::Fire_Bolt")
		// The wizard already paid for this bolt: the AI gives the action back inside its preview.
		hp, _ := arb.lookup_resource(sys, "testbed_d20::hp")
		action, _ := arb.lookup_resource(sys, "testbed_d20::action")
		was := arb.resource_get(sys, j.f.troll, hp)
		arb.preview_begin(sys, {dice = .Max})
		arb.resource_set(sys, j.f.wizard, action, arb.num(1))
		j.use = arb.use_ability(sys, j.f.wizard, bolt, {entities = {j.f.troll}})
		j.damage = arb.number_sub(was, arb.resource_get(sys, j.f.troll, hp))
		arb.preview_end(sys)
		j.hash_ok = arb.world_hash(sys) == before
		return j.damage.i > arb.num(5).i // worth a counterspell
	}
	r := arb.use_ability(sys, f.wizard, ability(t, sys, "testbed_d20::Fire_Bolt"), {entities = {f.troll}})
	testing.expect_value(t, j.asked, 1)
	testing.expect(t, j.hash_ok)
	testing.expectf(t, j.damage.i > arb.num(5).i, "damage %v, use %v", j.damage, j.use)
	testing.expect(t, r.cancelled)
}

// MARK: abilities on entities

@(test)
test_ability_grants :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	f := fight_scene(t, sys, &w)
	attack := ability(t, sys, "testbed_d20::Attack")
	dash := ability(t, sys, "testbed_d20::Dash")
	bolt := ability(t, sys, "testbed_d20::Fire_Bolt")
	haste := status(t, sys, "testbed_d20::Haste")

	// Template: the fighter's list, in template order; Haste (applied by the scene) adds Dash.
	list :: proc(sys: ^arb.System, e: arb.Entity) -> []arb.Ability_Id {
		out := make([]arb.Ability_Id, 16, context.temp_allocator)
		n, _ := arb.entity_abilities(sys, e, out)
		return out[:n]
	}
	names :: proc(sys: ^arb.System, ids: []arb.Ability_Id) -> string {
		b := strings.builder_make(context.temp_allocator)
		for id, i in ids {
			if i > 0 {
				strings.write_string(&b, ", ")
			}
			strings.write_string(&b, arb.ability_name(sys, id))
		}
		return strings.to_string(b)
	}
	testing.expect_value(t, names(sys, list(sys, f.fighter)),
		"testbed_d20::Attack, testbed_d20::Second_Wind, testbed_d20::Flurry_Of_Blows, testbed_d20::Dash")
	testing.expect(t, arb.has_ability(sys, f.fighter, dash))
	testing.expect(t, !arb.has_ability(sys, f.wizard, dash))

	// Counted: Odin grants Attack again; one revoke leaves it, the status's end removes Dash only.
	testing.expect_value(t, arb.grant_ability(sys, f.fighter, attack), arb.Error.None)
	testing.expect_value(t, arb.revoke_ability(sys, f.fighter, attack), arb.Error.None)
	testing.expect(t, arb.has_ability(sys, f.fighter, attack))
	testing.expect(t, arb.remove_status(sys, f.fighter, haste))
	testing.expect(t, !arb.has_ability(sys, f.fighter, dash))
	testing.expect_value(t, arb.revoke_ability(sys, f.fighter, dash), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.revoke_ability(sys, f.fighter, attack), arb.Error.None)
	testing.expect(t, !arb.has_ability(sys, f.fighter, attack))
	testing.expect_value(t, arb.grant_ability(sys, f.fighter, 0), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.grant_ability(sys, {}, attack), arb.Error.Invalid_Handle)

	// The log names Odin grants.
	cursor := arb.log_cursor(sys)
	arb.grant_ability(sys, f.goblins[0], bolt)
	arb.revoke_ability(sys, f.goblins[0], bolt)
	text := log_text(sys, cursor)
	testing.expect(t, strings.contains(text, " ability+ e3.1 testbed_d20::Fire_Bolt\n") && strings.contains(text, " ability- e3.1 testbed_d20::Fire_Bolt\n"), text)

	// Previews undo grants and revokes, order included (revoking the first and re-granting it).
	before := arb.world_hash(sys)
	order := names(sys, list(sys, f.wizard))
	arb.preview_begin(sys)
	arb.revoke_ability(sys, f.wizard, attack)
	arb.grant_ability(sys, f.wizard, attack)
	arb.grant_ability(sys, f.wizard, dash)
	testing.expect(t, names(sys, list(sys, f.wizard)) != order)
	arb.preview_end(sys)
	testing.expect_value(t, names(sys, list(sys, f.wizard)), order)
	testing.expect_value(t, arb.world_hash(sys), before)
}

@(test)
test_ability_grants_dsl :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, PREVIEW_DICE_SOURCE) {
		return
	}
	a := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	b := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	doom := ability(t, sys, "test::Doom")
	volley := ability(t, sys, "test::Volley")
	learn := ability(t, sys, "test::Learn")
	testing.expect(t, arb.has_ability(sys, b, volley) && !arb.has_ability(sys, b, doom))

	// Previewed first: nothing sticks.
	r := arb.preview_ability(sys, a, learn, {entities = {b}})
	testing.expect(t, r.use.used)
	testing.expect(t, arb.has_ability(sys, b, volley) && !arb.has_ability(sys, b, doom))

	res := arb.use_ability(sys, a, learn, {entities = {b}})
	testing.expect(t, res.used)
	testing.expect(t, arb.has_ability(sys, b, doom) && !arb.has_ability(sys, b, volley))
}

// MARK: queries

@(test)
test_queries :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	f := fight_scene(t, sys, &w)

	// Allocation-free: every query runs with allocators that fail.
	context.allocator = mem.panic_allocator()
	context.temp_allocator = mem.panic_allocator()

	usable: [8]arb.Usable_Ability
	n, total := arb.query_abilities(sys, f.fighter, usable[:])
	testing.expect(t, n == 4 && total == 4)
	second_wind := usable[1]
	testing.expect_value(t, second_wind.fail.reason, arb.Fail_Reason.Requirements) // full hp
	testing.expect(t, !second_wind.partial)
	testing.expect(t, usable[0].fail.reason == .None && usable[0].partial) // Attack: targets to pick
	testing.expect(t, usable[2].partial) // Flurry_Of_Blows takes an argument

	short: [2]arb.Usable_Ability
	n, total = arb.query_abilities(sys, f.wizard, short[:])
	testing.expect(t, n == 2 && total == 6)

	// The wizard has no slot left: Magic_Missile and Burning_Hands say so.
	arb.resource_set(sys, f.wizard, res(t, sys, "testbed_d20::spell_slot[1]"), arb.num(0))
	all: [8]arb.Usable_Ability
	n, _ = arb.query_abilities(sys, f.wizard, all[:])
	testing.expect_value(t, all[2].fail.reason, arb.Fail_Reason.Not_Enough)
	testing.expect_value(t, all[2].fail.resource, res(t, sys, "testbed_d20::spell_slot[1]"))

	// Targets of Attack (range 2) for the fighter: the game's candidates in range, with reasons.
	attack := ability(t, sys, "testbed_d20::Attack")
	options: [16]arb.Target_Option
	m, mt, cut := arb.query_targets(sys, f.fighter, attack, options[:])
	in_range := 0
	for e in w.placed {
		in_range += int(grid_distance(w.pos[f.fighter], w.pos[e]) <= 2)
	}
	testing.expect(t, m == in_range && mt == m && !cut && m > 1)
	for o, i in options[:m] {
		testing.expect(t, grid_distance(w.pos[f.fighter], w.pos[o.entity]) <= 2)
		want := o.entity == f.fighter ? arb.Fail_Reason.Filtered : arb.Fail_Reason.None
		testing.expectf(t, o.fail.reason == want, "%d %v: %v, want %v", i, o.entity, o.fail.reason, want)
	}
	// Areas: the places the game proposes (here, where each placed entity stands).
	bn, burn_total, _ := arb.query_targets(sys, f.wizard, ability(t, sys, "testbed_d20::Burning_Hands"), options[:])
	testing.expect_value(t, burn_total, len(w.placed))
	for o in options[:bn] {
		testing.expect(t, o.entity == {} && o.place != 0)
	}

	statuses: [8]arb.Status_Entry
	sn, _ := arb.query_statuses(sys, f.goblins[1], statuses[:])
	testing.expect_value(t, sn, 2) // Action_Economy, Burning
	testing.expect(t, statuses[0].permanent && statuses[1].status == status(t, sys, "testbed_d20::Burning"))
	testing.expect(t, statuses[1].remaining == 3 && statuses[1].source == f.wizard && statuses[1].stacks == 1)

	resources: [32]arb.Resource_Entry
	rn, rtotal := arb.query_resources(sys, f.wizard, resources[:])
	testing.expect(t, rn == rtotal && rn == len(sys.defs.resources) - 1)
	hp := resources[int(res(t, sys, "testbed_d20::hp")) - 1]
	testing.expect(t, hp.bounded)
	expect_num(t, hp.value, 18, "wizard hp")
	expect_num(t, hp.max, 18, "wizard max hp")

	// AI hints.
	role, threat := arb.lookup_hint_key(sys, "role"), arb.lookup_hint_key(sys, "threat")
	testing.expect(t, role != 0 && threat != 0 && arb.lookup_hint_key(sys, "nope") == 0)
	testing.expect_value(t, arb.hint_key_name(sys, threat), "threat")
	bolt := int(ability(t, sys, "testbed_d20::Fire_Bolt"))
	hints: [4]arb.AI_Hint
	hn, _ := arb.query_ai_hints(sys, .Ability, bolt, hints[:])
	testing.expect_value(t, hn, 2)
	testing.expect(t, hints[0].key == role && hints[0].type == .Tag && hints[0].value.tag == tag(t, sys, "testbed_d20::ai_role.damage"))
	h, found := arb.ai_hint(sys, .Ability, bolt, threat)
	testing.expect(t, found && h.type == .Number)
	expect_num(t, h.value.num, 2, "threat")
	per_turn, has := arb.ai_hint(sys, .Status, int(status(t, sys, "testbed_d20::Burning")), arb.lookup_hint_key(sys, "damage_per_turn"))
	testing.expect(t, has)
	expect_num(t, per_turn.value.num, 4.5, "damage_per_turn")
	_, none := arb.ai_hint(sys, .Ability, int(attack), role)
	testing.expect(t, !none)
}

// MARK: async

Async_Plan :: struct {
	f:        ^Fight,
	results:  [dynamic]arb.Preview_Result,
	release:  sync.Sema, // the test lets the job finish once it checked .Busy
	hold:     bool,
	started:  sync.Sema,
}

plan_previews :: proc(sys: ^arb.System, user: rawptr) {
	p := (^Async_Plan)(user)
	if p.hold {
		sync.sema_post(&p.started)
		sync.sema_wait(&p.release)
	}
	bolt, _ := arb.lookup_ability(sys, "testbed_d20::Fire_Bolt")
	attack, _ := arb.lookup_ability(sys, "testbed_d20::Attack")
	for mode in arb.Dice_Mode {
		append(&p.results, arb.preview_ability_with(sys, {dice = mode, seed = 99}, p.f.wizard, bolt, {entities = {p.f.troll}}))
		append(&p.results, arb.preview_ability_with(sys, {dice = mode, seed = 99}, p.f.fighter, attack, {entities = {p.f.goblins[0]}}))
	}
}

@(test)
test_async_previews :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 8)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	f := fight_scene(t, sys, &w)
	inline := Async_Plan{f = &f}
	defer delete(inline.results)
	plan_previews(sys, &inline)
	before := arb.world_hash(sys)

	job := Async_Plan{f = &f, hold = true, results = make([dynamic]arb.Preview_Result, 0, 16)}
	defer delete(job.results)
	testing.expect_value(t, arb.run_async(sys, plan_previews, &job), arb.Error.None)
	sync.sema_wait(&job.started)
	// The job owns the library: everything that can fail says so.
	testing.expect(t, !arb.async_done(sys))
	testing.expect_value(t, arb.use_ability(sys, f.wizard, 1, {}).err, arb.Error.Busy)
	testing.expect_value(t, arb.resource_set(sys, f.troll, 1, arb.num(1)), arb.Error.Busy)
	testing.expect_value(t, arb.preview_begin(sys), arb.Error.Busy)
	testing.expect_value(t, arb.preview_ability(sys, f.wizard, 1, {}).err, arb.Error.Busy)
	testing.expect_value(t, arb.run_async(sys, plan_previews, &job), arb.Error.Busy)
	testing.expect_value(t, arb.advance_clock(sys, 1, arb.num(1)), arb.Error.Busy)
	testing.expect_value(t, arb.set_order(sys, f.troll, 1), arb.Error.Busy)
	sync.sema_post(&job.release)
	arb.async_wait(sys)
	testing.expect(t, arb.async_done(sys))

	testing.expect_value(t, len(job.results), len(inline.results))
	for r, i in job.results {
		testing.expect(t, r == inline.results[i])
	}
	testing.expect_value(t, arb.world_hash(sys), before)

	// Polling works too, and a second job can follow.
	clear(&job.results)
	job.hold = false
	testing.expect_value(t, arb.run_async(sys, plan_previews, &job), arb.Error.None)
	for !arb.async_done(sys) {}
	testing.expect_value(t, len(job.results), len(inline.results))
	arb.end_interactive(sys)
}

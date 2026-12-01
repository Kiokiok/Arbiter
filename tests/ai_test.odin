package arbiter_tests

import "core:log"
import "core:strings"
import "core:testing"
import arb "../arbiter"

/*
A dummy AI, through the public API only: queries for the options, mean-dice previews to rank
every one, probability previews for the top few, then the best is used for real. Greedy on
expected harm to the other side minus harm to its own, plus a bonus for the chance to take an
enemy down, plus what the statuses it applies or removes are worth by their `ai` hints.
Rules-agnostic: the content names the health resource, which way is worse, and the two sides'
tags.
*/

AI_TOP :: 5

AI_Choice :: struct {
	ability:   arb.Ability_Id,
	targets:   [1]arb.Entity,
	n_targets: int,
	place:     arb.Place,
	args:      [1]arb.Arg,
	n_args:    int,
	score:     f64,
	ok:        bool,
}

Dummy_AI :: struct {
	health:  arb.Resource_Id,
	rising:  bool,       // harm raises it (stress), instead of lowering it (hp)
	down_at: arb.Number, // hp 0, stress 6
	sides:   [2]arb.Tag_Id,
	world:   ^Mock_World,
	result:  ^arb.Probability_Result,
	actor:   arb.Entity, // the job's input...
	choice:  AI_Choice,  // ...and output
	exact:   int,        // probability previews made
}

ai_side :: proc(sys: ^arb.System, ai: ^Dummy_AI, e: arb.Entity) -> int {
	switch {
	case arb.has_tag(sys, e, ai.sides[0]): return 0
	case arb.has_tag(sys, e, ai.sides[1]): return 1
	}
	return -1
}

// +1 for harm to the actor's enemies, -1 for harm to its side, 0 for anyone else.
ai_sign :: proc(sys: ^arb.System, ai: ^Dummy_AI, actor, e: arb.Entity) -> f64 {
	a, b := ai_side(sys, ai, actor), ai_side(sys, ai, e)
	switch {
	case a < 0 || b < 0: return 0
	case a == b:         return -1
	}
	return 1
}

ai_down :: proc(sys: ^arb.System, ai: ^Dummy_AI, e: arb.Entity) -> bool {
	v := arb.resource_get(sys, e, ai.health)
	return v.i >= ai.down_at.i if ai.rising else v.i <= ai.down_at.i
}

ai_harm :: proc(ai: ^Dummy_AI, before, after: f64) -> f64 {
	return after - before if ai.rising else before - after
}

/*
What a status costs its holder, in health: `ai { harmful = 1, damage_per_turn = 4.5, value = 2 }`
counts `value` plus its damage over AI_STATUS_TURNS turns; a `helpful = 1` status counts the same
in the holder's favour. Without these hints a status is worth nothing.
*/
AI_STATUS_TURNS :: 2

ai_status_harm :: proc(sys: ^arb.System, s: arb.Status_Id) -> f64 {
	hint :: proc(sys: ^arb.System, s: arb.Status_Id, name: string) -> f64 {
		key := arb.lookup_hint_key(sys, name)
		if key == 0 {
			return 0
		}
		h, ok := arb.ai_hint(sys, .Status, int(s), key)
		return arb.to_f64(h.value.num) if ok && h.type == .Number else 0
	}
	worth := hint(sys, s, "value") + hint(sys, s, "damage_per_turn") * AI_STATUS_TURNS
	switch {
	case hint(sys, s, "harmful") > 0: return worth
	case hint(sys, s, "helpful") > 0: return -worth
	}
	return 0
}

ai_targets :: proc(c: ^AI_Choice) -> arb.Targets {
	return {entities = c.targets[:c.n_targets], place = c.place}
}

// The job: pick what `ai.actor` does.
ai_choose :: proc(sys: ^arb.System, user: rawptr) {
	ai := (^Dummy_AI)(user)
	actor := ai.actor
	ai.choice = {}
	cands: [64]AI_Choice
	n := 0
	add :: proc(sys: ^arb.System, cands: ^[64]AI_Choice, n: ^int, actor: arb.Entity, c: AI_Choice) {
		c := c
		if n^ >= len(cands) {
			return
		}
		if ok, _ := arb.can_use(sys, actor, c.ability, ai_targets(&c), ..c.args[:c.n_args]); ok {
			cands[n^] = c
			n^ += 1
		}
	}
	usable: [16]arb.Usable_Ability
	m, _ := arb.query_abilities(sys, actor, usable[:])
	for u in usable[:m] {
		if u.fail.reason != .None {
			continue
		}
		def := sys.defs.abilities[u.ability]
		base := AI_Choice{ability = u.ability}
		if def.params.count > 0 {
			base.args[0] = arb.arg(arb.num(2)) // Flurry_Of_Blows: two hits
			base.n_args = 1
		}
		#partial switch def.target {
		case .Self:
			add(sys, &cands, &n, actor, base)
		case:
			// Entities, places or areas: the candidates the game proposes, as checked.
			options: [32]arb.Target_Option
			k, _, _ := arb.query_targets(sys, actor, u.ability, options[:], ..base.args[:base.n_args])
			for o in options[:k] {
				if o.fail.reason == .None {
					c := base
					if o.entity != {} {
						c.targets[0] = o.entity
						c.n_targets = 1
					}
					c.place = o.place
					add(sys, &cands, &n, actor, c)
				}
			}
		}
	}

	// Rank everything at mean dice.
	for &c in cands[:n] {
		r := arb.preview_ability(sys, actor, c.ability, ai_targets(&c), ..c.args[:c.n_args])
		for d in r.deltas[:r.n_deltas] {
			if d.kind == .Resource && d.id == u16(ai.health) {
				c.score += ai_sign(sys, ai, actor, d.entity) * ai_harm(ai, arb.to_f64(d.before), arb.to_f64(d.after))
			}
		}
		for s in r.statuses[:r.n_statuses] {
			gained := f64(int(s.after_stacks > 0) - int(s.before_stacks > 0))
			c.score += ai_sign(sys, ai, actor, s.entity) * ai_status_harm(sys, s.status) * gained
		}
	}
	for i in 1 ..< n { // stable: ties keep their order
		x := cands[i]
		j := i
		for j > 0 && cands[j - 1].score < x.score {
			cands[j] = cands[j - 1]
			j -= 1
		}
		cands[j] = x
	}

	// The top few, with probabilities.
	r := ai.result
	for &c in cands[:min(n, AI_TOP)] {
		arb.preview_probabilities(sys, r, {}, actor, c.ability, ai_targets(&c), ..c.args[:c.n_args])
		ai.exact += 1
		c.score = 0
		for v in r.values[:r.n_values] {
			if v.kind != .Resource || v.id != u16(ai.health) {
				continue
			}
			sign := ai_sign(sys, ai, actor, v.entity)
			c.score += sign * ai_harm(ai, arb.to_f64(v.before), v.mean)
			if !ai_down(sys, ai, v.entity) {
				down := arb.preview_chance_at_least(sys, r, v.entity, ai.health, ai.down_at) if ai.rising else arb.preview_chance_at_most(sys, r, v.entity, ai.health, ai.down_at)
				c.score += 3 * sign * down
			}
		}
		for s in r.statuses[:r.n_statuses] {
			gained := s.chance - (1 if s.before else 0)
			c.score += ai_sign(sys, ai, actor, s.entity) * ai_status_harm(sys, s.status) * gained
		}
		if c.score > ai.choice.score {
			ai.choice = c
			ai.choice.ok = true
		}
	}
}

// A fight between the two sides: every turn the actor's AI choice is used for real. Returns how
// many actions were taken.
ai_fight :: proc(t: ^testing.T, sys: ^arb.System, ai: ^Dummy_AI, combatants: []arb.Entity, module, initiative: string, rounds: int, async: bool) -> (actions: int) {
	loop, ok := turn_loop_begin(sys, module, combatants, initiative)
	testing.expect(t, ok)
	for _ in 0 ..< rounds * len(combatants) {
		actor := turn_loop_current(&loop)
		if !ai_down(sys, ai, actor) {
			ai.actor = actor
			if async {
				testing.expect_value(t, arb.run_async(sys, ai_choose, ai), arb.Error.None)
				arb.async_wait(sys)
			} else {
				ai_choose(sys, ai)
			}
			if c := &ai.choice; c.ok {
				res := arb.use_ability(sys, actor, c.ability, ai_targets(c), ..c.args[:c.n_args])
				testing.expectf(t, res.used || res.cancelled, "%v: %v", arb.ability_name(sys, c.ability), res)
				actions += 1
			}
		}
		standing: [2]int
		for e in combatants {
			if s := ai_side(sys, ai, e); s >= 0 && !ai_down(sys, ai, e) {
				standing[s] += 1
			}
		}
		if standing[0] == 0 || standing[1] == 0 {
			break
		}
		turn_loop_next(&loop)
	}
	turn_loop_end(&loop)
	return
}

Fight_Run :: struct {
	hash:    u64,
	log:     string,
	actions: int,
	exact:   int,
	harmed:  int, // combatants that ended worse than they started
}

d20_ai_fight :: proc(t: ^testing.T, async: bool) -> (run: Fight_Run) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 13)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	party, goblins := tag(t, sys, "testbed_d20::faction.party"), tag(t, sys, "testbed_d20::faction.goblins")
	wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::wizard"))
	fighter := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	g1 := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	g2 := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	troll := spawn_ok(t, sys, templ(t, sys, "testbed_d20::troll"))
	arb.add_tag(sys, troll, goblins)
	place(&w, wizard, 0, 0)
	place(&w, fighter, 1, 0)
	place(&w, g1, 2, 0)
	place(&w, g2, 2, 1)
	place(&w, troll, 3, 0)
	hp := res(t, sys, "testbed_d20::hp")
	ai := Dummy_AI{health = hp, down_at = arb.num(0), sides = {party, goblins}, world = &w, result = new_result()}
	defer free(ai.result)
	all := []arb.Entity{wizard, fighter, g1, g2, troll}
	start: [5]arb.Number
	for e, i in all {
		start[i] = arb.resource_get(sys, e, hp)
	}
	cursor := arb.log_cursor(sys)
	run.actions = ai_fight(t, sys, &ai, all, "testbed_d20", "testbed_d20::Initiative", 6, async)
	arb.end_interactive(sys)
	for e, i in all {
		run.harmed += int(arb.resource_get(sys, e, hp).i < start[i].i)
	}
	run.exact = ai.exact
	run.hash = arb.world_hash(sys)
	run.log = log_text(sys, cursor)
	return
}

bands_ai_fight :: proc(t: ^testing.T, async: bool) -> (run: Fight_Run) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 29)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	ours, theirs := tag(t, sys, "testbed_bands::band.ours"), tag(t, sys, "testbed_bands::band.theirs")
	scout := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout"))
	warden := spawn_ok(t, sys, templ(t, sys, "testbed_bands::warden"))
	veteran := spawn_ok(t, sys, templ(t, sys, "testbed_bands::veteran"))
	rival := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout"))
	arb.add_tag(sys, scout, ours)
	arb.add_tag(sys, warden, ours)
	arb.add_tag(sys, veteran, theirs)
	arb.add_tag(sys, rival, theirs)
	momentum := res(t, sys, "testbed_bands::momentum")
	for e in ([]arb.Entity{scout, warden, veteran, rival}) {
		arb.resource_set(sys, e, momentum, arb.num(6))
	}
	place(&w, scout, 0, 0)
	place(&w, warden, 0, 1)
	place(&w, veteran, 1, 0)
	place(&w, rival, 1, 1)
	stress := res(t, sys, "testbed_bands::stress")
	ai := Dummy_AI{health = stress, rising = true, down_at = arb.num(6), sides = {ours, theirs}, world = &w, result = new_result()}
	defer free(ai.result)
	all := []arb.Entity{scout, warden, veteran, rival}
	cursor := arb.log_cursor(sys)
	run.actions = ai_fight(t, sys, &ai, all, "testbed_bands", "testbed_bands::Order", 4, async)
	arb.end_interactive(sys)
	for e in all {
		run.harmed += int(arb.resource_get(sys, e, stress).i > 0)
	}
	run.exact = ai.exact
	run.hash = arb.world_hash(sys)
	run.log = log_text(sys, cursor)
	return
}

@(test)
test_dummy_ai_d20 :: proc(t: ^testing.T) {
	inline := d20_ai_fight(t, false)
	async := d20_ai_fight(t, true)
	log.infof("d20: %d actions, %d probability previews, %d harmed", inline.actions, inline.exact, inline.harmed)
	testing.expect(t, inline.actions >= 5)
	testing.expect(t, inline.exact >= inline.actions)
	testing.expect(t, inline.harmed >= 1)
	testing.expect_value(t, async.hash, inline.hash)
	testing.expect_value(t, async.log, inline.log)
	testing.expect_value(t, async.actions, inline.actions)
}

@(test)
test_dummy_ai_bands :: proc(t: ^testing.T) {
	inline := bands_ai_fight(t, false)
	async := bands_ai_fight(t, true)
	log.infof("bands: %d actions, %d probability previews, %d harmed", inline.actions, inline.exact, inline.harmed)
	testing.expect(t, inline.actions >= 4)
	testing.expect(t, inline.harmed >= 1)
	testing.expect_value(t, async.hash, inline.hash)
	testing.expect_value(t, async.log, inline.log)
}

// The AI weighs statuses by their hints: a hex worth 5 beats a 1-damage poke; worth 0.1, it does not.
@(test)
test_dummy_ai_values_statuses :: proc(t: ^testing.T) {
	for value in ([]string{"5", "0.1"}) {
		w: Mock_World
		defer free_world(&w)
		sys := new_world_system(&w, seed = 1)
		defer free_system(sys)
		source, _ := strings.replace(AI_STATUS_SOURCE, "VALUE", value, 1, context.temp_allocator)
		if !load_source(t, sys, source) {
			return
		}
		a := spawn_ok(t, sys, templ(t, sys, "test::fighter"))
		b := spawn_ok(t, sys, templ(t, sys, "test::fighter"))
		arb.add_tag(sys, a, tag(t, sys, "test::side.a"))
		arb.add_tag(sys, b, tag(t, sys, "test::side.b"))
		place(&w, a, 0, 0)
		place(&w, b, 1, 0)
		ai := Dummy_AI{health = res(t, sys, "test::hp"), down_at = arb.num(0), world = &w, result = new_result(),
			sides = {tag(t, sys, "test::side.a"), tag(t, sys, "test::side.b")}, actor = a}
		defer free(ai.result)
		ai_choose(sys, &ai)
		testing.expect(t, ai.choice.ok)
		want := value == "5" ? "test::Hex" : "test::Poke"
		testing.expectf(t, ai.choice.ability == ability(t, sys, want), "value %s: chose %s", value, arb.ability_name(sys, ai.choice.ability))
		testing.expect(t, !arb.has_status(sys, b, status(t, sys, "test::Hexed"))) // only previewed
	}
}

@(private="file")
AI_STATUS_SOURCE :: `
Stat  :: pipeline { flat: sum, result = base + flat }
level :: attribute { pipeline = Stat, base = 1 }
hp    :: resource { max = 20 }
side  :: tag { a, b }

Turn_Ended :: event(entity: Entity)
Hexed :: status {
    duration = 3 per Turn_Ended(owner)
    ai { harmful = 1, value = VALUE }
}

Poke :: ability {
    target = single(range = 5)
    filter = target != caster
    resolve { modify(target.hp, -1) }
}

Hex :: ability {
    target = single(range = 5)
    filter = target != caster
    resolve { apply_status(target, Hexed, caster) }
}

fighter :: template { abilities { Poke, Hex } }
`


package arbiter_tests

import "core:math"
import "core:strings"
import "core:testing"
import arb "../arbiter"

// A position in the mock worlds (the game's own data: the library never sees it).
Pos :: [3]f32

/*
A free-range world for the callbacks: positions by entity, places as indices into a table of
positions (the game's own encoding), Chebyshev distance, blocked sight lines between entities,
the testbeds' Sphere, Cone and Line areas, and a hook to try re-entering the library from inside
a callback.
*/
Mock_World :: struct {
	sys:     ^arb.System,
	placed:  [dynamic]arb.Entity, // in placement order (query_area reports them reversed)
	pos:     map[arb.Entity]Pos,
	spots:   [dynamic]Pos,        // place p is spots[p - 1]
	blocked: [dynamic][2]arb.Entity,
	covered: [dynamic]arb.Entity,  // behind a wall: not seen from any place (an area's center)
	measures: [dynamic]arb.Tag_Id, // every measure the library passed to distance
	reenter: bool,
	reentry_errors: [dynamic]arb.Error,
}

mock_world_callbacks :: proc(w: ^Mock_World) -> arb.World_Callbacks {
	return {
		user = w,
		distance = proc(user: rawptr, a, b: arb.Spot, measure: arb.Tag_Id) -> arb.Number {
			w := (^Mock_World)(user)
			if w.reenter && a.entity != {} {
				// The game must not change the library from here.
				_, err := arb.apply_status(w.sys, a.entity, 1)
				append(&w.reentry_errors, err)
				append(&w.reentry_errors, arb.run_effect(w.sys, 1))
				append(&w.reentry_errors, arb.use_ability(w.sys, a.entity, 1, {entities = {b.entity}}).err)
			}
			if measure != 0 {
				append(&w.measures, measure)
			}
			return arb.num(grid_distance(spot_pos(w, a), spot_pos(w, b)))
		},
		line_of_sight = proc(user: rawptr, a, b: arb.Spot, kind: arb.Tag_Id) -> bool {
			w := (^Mock_World)(user)
			for pair in w.blocked {
				if (pair[0] == a.entity && pair[1] == b.entity) || (pair[0] == b.entity && pair[1] == a.entity) {
					return false
				}
			}
			for e in w.covered {
				if (a.entity == {} && b.entity == e) || (b.entity == {} && a.entity == e) {
					return false
				}
			}
			return true
		},
		place_of = proc(user: rawptr, e: arb.Entity) -> arb.Place {
			w := (^Mock_World)(user)
			return place_at(w, w.pos[e])
		},
		query_area = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int {
			w := (^Mock_World)(user)
			n := 0
			#reverse for e in w.placed {
				if n < len(out) && arb.is_alive(w.sys, e) && in_area(w, q, w.pos[e]) {
					out[n] = e
					n += 1
				}
			}
			return n
		},
		candidate_entities = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Entity) -> int {
			w := (^Mock_World)(user)
			n := 0
			for e in w.placed {
				if arb.is_alive(w.sys, e) && (q.range.i == 0 || arb.num(grid_distance(w.pos[q.caster], w.pos[e])).i <= q.range.i) {
					if n < len(out) {
						out[n] = e
					}
					n += 1
				}
			}
			return n
		},
		candidate_places = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Place) -> int {
			w := (^Mock_World)(user)
			n := 0
			for e in w.placed {
				if arb.is_alive(w.sys, e) && (q.range.i == 0 || arb.num(grid_distance(w.pos[q.caster], w.pos[e])).i <= q.range.i) {
					if n < len(out) {
						out[n] = place_at(w, w.pos[e])
					}
					n += 1
				}
			}
			return n
		},
	}
}

// Chebyshev distance on the grid (x, y): a diagonal step costs one, like most grid tactics.
grid_distance :: proc(a, b: Pos) -> i64 {
	return i64(max(abs(a.x - b.x), abs(a.y - b.y)))
}

// The place at position `p` (added to the table the first time).
place_at :: proc(w: ^Mock_World, p: Pos) -> arb.Place {
	for s, i in w.spots {
		if s == p {
			return arb.Place(i + 1)
		}
	}
	append(&w.spots, p)
	return arb.Place(len(w.spots))
}

spot_pos :: proc(w: ^Mock_World, s: arb.Spot) -> Pos {
	if s.entity != {} {
		return w.pos[s.entity]
	}
	i := int(s.place) - 1
	return w.spots[i] if i >= 0 && i < len(w.spots) else {}
}

// The testbeds' areas, by declared name: Sphere(radius), Cone(length, angle), Line(length, width).
in_area :: proc(w: ^Mock_World, q: arb.Area_Query, p: Pos) -> bool {
	name := arb.area_name(w.sys, q.area)
	name = name[strings.last_index(name, "::") + 2:]
	center := spot_pos(w, {place = q.place})
	switch name {
	case "Sphere":
		return f64(grid_distance(p, center)) <= arb.to_f64(q.params[0])
	case "Cone", "Line":
		origin := w.pos[q.caster]
		dir := [2]f64{f64(center.x - origin.x), f64(center.y - origin.y)}
		v := [2]f64{f64(p.x - origin.x), f64(p.y - origin.y)}
		dl := math.sqrt(dir.x * dir.x + dir.y * dir.y)
		vl := math.sqrt(v.x * v.x + v.y * v.y)
		if dl == 0 || vl == 0 {
			return false
		}
		along := (v.x * dir.x + v.y * dir.y) / dl
		length := arb.to_f64(q.params[0])
		if name == "Cone" {
			angle := math.acos(clamp(along / vl, -1, 1)) * 180 / math.PI
			return vl <= length && angle <= arb.to_f64(q.params[1]) / 2
		}
		across := abs(v.x * dir.y - v.y * dir.x) / dl
		return along >= 0 && along <= length && across <= arb.to_f64(q.params[1]) / 2
	}
	return false
}

place :: proc(w: ^Mock_World, e: arb.Entity, x, y: f32) {
	append(&w.placed, e)
	w.pos[e] = {x, y, 0}
	place_at(w, {x, y, 0}) // known now: callbacks then find it without allocating
}

new_world_system :: proc(w: ^Mock_World, seed: u64 = 0) -> ^arb.System {
	sys := new_system(seed)
	sys.callbacks = mock_world_callbacks(w)
	w.sys = sys
	w.pos = make(map[arb.Entity]Pos)
	return sys
}

free_world :: proc(w: ^Mock_World) {
	delete(w.placed)
	delete(w.pos)
	delete(w.spots)
	delete(w.blocked)
	delete(w.covered)
	delete(w.measures)
	delete(w.reentry_errors)
}

ability :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Ability_Id {
	id, ok := arb.lookup_ability(sys, name)
	testing.expectf(t, ok, "ability %s not found", name, loc = loc)
	return id
}

expect_fail :: proc(t: ^testing.T, sys: ^arb.System, caster: arb.Entity, ab: arb.Ability_Id, targets: arb.Targets, want: arb.Fail_Reason, target := -1, loc := #caller_location) {
	ok, fail := arb.can_use(sys, caster, ab, targets)
	testing.expectf(t, !ok && fail.reason == want && fail.target == target, "expected %v (target %d), got %v", want, target, fail, loc = loc)
}

@(test)
test_can_use_reasons :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	near, far, hidden := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin")), spawn_ok(t, sys), spawn_ok(t, sys)
	place(&w, wizard, 0, 0)
	place(&w, near, 5, 0)
	place(&w, far, 30, 0)
	place(&w, hidden, 0, 5)
	append(&w.blocked, [2]arb.Entity{wizard, hidden})
	bolt := ability(t, sys, "testbed_d20::Fire_Bolt")
	missile := ability(t, sys, "testbed_d20::Magic_Missile")

	start := arb.log_cursor(sys)
	ok, _ := arb.can_use(sys, wizard, bolt, {entities = {near}})
	testing.expect(t, ok)
	expect_fail(t, sys, wizard, bolt, {entities = {far}}, .Out_Of_Range, 0)
	expect_fail(t, sys, wizard, bolt, {entities = {hidden}}, .No_Line_Of_Sight, 0)
	expect_fail(t, sys, wizard, bolt, {entities = {wizard}}, .Filtered, 0)
	expect_fail(t, sys, wizard, bolt, {}, .Target_Count)
	expect_fail(t, sys, wizard, bolt, {entities = {near, far}}, .Target_Count)
	expect_fail(t, sys, wizard, bolt, {entities = {arb.Entity{}}}, .Invalid_Target, 0)
	expect_fail(t, sys, wizard, missile, {entities = {near, far, near}}, .Duplicate_Target, 2)
	expect_fail(t, sys, wizard, missile, {entities = {near, far, hidden, near}}, .Target_Count)
	expect_fail(t, sys, arb.Entity{}, bolt, {entities = {near}}, .Invalid_Caster)
	expect_fail(t, sys, wizard, 0, {}, .Unknown_Ability)
	_, fail := arb.can_use(sys, wizard, bolt, {entities = {near}}, arb.arg(arb.num(1)))
	testing.expect_value(t, fail.reason, arb.Fail_Reason.Wrong_Arguments)

	// Costs and requirements.
	action := res(t, sys, "testbed_d20::action")
	arb.resource_set(sys, wizard, action, {})
	start = arb.log_cursor(sys)
	_, fail = arb.can_use(sys, wizard, bolt, {entities = {near}})
	testing.expect_value(t, fail.reason, arb.Fail_Reason.Not_Enough)
	testing.expect_value(t, fail.resource, action)
	wind := ability(t, sys, "testbed_d20::Second_Wind")
	expect_fail(t, sys, wizard, wind, {}, .Requirements) // not hurt
	expect_fail(t, sys, wizard, wind, {entities = {near}}, .Target_Count)
	testing.expect_value(t, log_text(sys, start), "") // can_use changed nothing

	// Without the world callbacks, range and areas cannot be checked.
	sys.callbacks = {}
	arb.resource_set(sys, wizard, action, arb.num(1))
	expect_fail(t, sys, wizard, bolt, {entities = {near}}, .No_World, 0)
	expect_fail(t, sys, wizard, ability(t, sys, "testbed_d20::Burning_Hands"), {}, .No_World)
}

@(test)
test_use_ability :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 3)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	goblin := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	place(&w, wizard, 0, 0)
	place(&w, goblin, 3, 0)
	hp, action := res(t, sys, "testbed_d20::hp"), res(t, sys, "testbed_d20::action")
	arb.set_base(sys, goblin, attr(t, sys, "testbed_d20::max_hp"), arb.num(40))
	arb.resource_set(sys, goblin, hp, arb.num(40))
	cues: [8]arb.Cue
	arb.poll_cues(sys, cues[:]) // drop anything earlier

	r := arb.use_ability(sys, wizard, ability(t, sys, "testbed_d20::Fire_Bolt"), {entities = {goblin}})
	testing.expect(t, r.used && !r.cancelled && r.err == .None)
	testing.expect_value(t, arb.resource_get(sys, wizard, action), arb.num(0))
	lost := 40 - arb.to_int(arb.resource_get(sys, goblin, hp))
	testing.expectf(t, lost >= 1 && lost <= 9, "1d10 + 0 - armor 10/5, at least 1: lost %d", lost)
	n, missed := arb.poll_cues(sys, cues[:])
	testing.expect_value(t, missed, 0)
	testing.expect(t, n >= 2)
	testing.expect_value(t, cues[0].kind, arb.Cue_Kind.Ability_Started)
	testing.expect_value(t, cues[0].target, goblin)
	testing.expect_value(t, cues[n - 1].kind, arb.Cue_Kind.Ability_Finished)

	// Out of actions: refused, nothing changes.
	r = arb.use_ability(sys, wizard, ability(t, sys, "testbed_d20::Fire_Bolt"), {entities = {goblin}})
	testing.expect(t, !r.used)
	testing.expect_value(t, r.fail.reason, arb.Fail_Reason.Not_Enough)

	// Second wind, once hurt: a bonus action.
	arb.resource_set(sys, wizard, hp, arb.num(10))
	r = arb.use_ability(sys, wizard, ability(t, sys, "testbed_d20::Second_Wind"), {})
	testing.expect(t, r.used)
	testing.expect(t, arb.resource_get(sys, wizard, hp).i > arb.num(10).i)
	testing.expect_value(t, arb.resource_get(sys, wizard, res(t, sys, "testbed_d20::bonus_action")), arb.num(0))
}

@(test)
test_counterspell_cancels :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	mage := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	arb.apply_status(sys, mage, status(t, sys, "testbed_d20::Counterspell"))
	give_counterspell_slot(t, sys, mage)
	arb.set_reaction_policy(sys, mage, .Always) // no one to ask: always counter
	place(&w, wizard, 0, 0)
	place(&w, mage, 2, 0)
	hp, action, reaction := res(t, sys, "testbed_d20::hp"), res(t, sys, "testbed_d20::action"), res(t, sys, "testbed_d20::reaction")
	before := arb.resource_get(sys, mage, hp)

	start := arb.log_cursor(sys)
	r := arb.use_ability(sys, wizard, ability(t, sys, "testbed_d20::Fire_Bolt"), {entities = {mage}})
	testing.expect(t, r.cancelled && !r.used)
	testing.expect_value(t, arb.resource_get(sys, wizard, action), arb.num(0)) // paid anyway
	testing.expect_value(t, arb.resource_get(sys, mage, reaction), arb.num(0))
	testing.expect_value(t, arb.resource_get(sys, mage, hp), before)
	testing.expect(t, strings.contains(log_text(sys, start), "ability cancelled e1.1 testbed_d20::Fire_Bolt"))

	// Its reaction is spent: the next bolt lands.
	arb.resource_set(sys, wizard, action, arb.num(1))
	r = arb.use_ability(sys, wizard, ability(t, sys, "testbed_d20::Fire_Bolt"), {entities = {mage}})
	testing.expect(t, r.used)
	testing.expect(t, arb.resource_get(sys, mage, hp).i < before.i)
}

@(test)
test_area_abilities :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	caster := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	place(&w, caster, 0, 0)
	ahead, side, behind, far := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	place(&w, ahead, 3, 0)
	place(&w, side, 3, 2)    // 34 degrees off the axis: inside a 90 degree cone
	place(&w, behind, -2, 0)
	place(&w, far, 9, 0)
	hp := res(t, sys, "testbed_d20::hp")
	start := arb.log_cursor(sys)
	r := arb.use_ability(sys, caster, ability(t, sys, "testbed_d20::Burning_Hands"), {place = place_at(&w, {1, 0, 0})})
	testing.expect(t, r.used)
	for e, i in ([]arb.Entity{ahead, side, behind, far}) {
		hit := arb.resource_get(sys, e, hp).i < arb.num(10).i
		testing.expectf(t, hit == (i < 2), "entity %d hit: %v", i, hit)
	}
	text := log_text(sys, start)
	// Targets in spawn order, whatever order the game reported them in.
	testing.expect(t, strings.contains(text, "ability e1.1 testbed_d20::Burning_Hands -> e2.1 (+1 more)"))
	testing.expect_value(t, arb.resource_get(sys, caster, res(t, sys, "testbed_d20::spell_slot[1]")), arb.num(1))

	// An empty area is still used.
	arb.resource_set(sys, caster, res(t, sys, "testbed_d20::action"), arb.num(1))
	r = arb.use_ability(sys, caster, ability(t, sys, "testbed_d20::Burning_Hands"), {place = place_at(&w, {0, 9, 0})})
	testing.expect(t, r.used)

	// testbed_bands: a sphere around a point within 6 of the caster.
	scout, warden := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout")), spawn_ok(t, sys, templ(t, sys, "testbed_bands::warden"))
	place(&w, scout, 20, 20)
	place(&w, warden, 22, 20)
	stress := res(t, sys, "testbed_bands::stress")
	arb.resource_set(sys, scout, stress, arb.num(3))
	arb.resource_set(sys, warden, stress, arb.num(2))
	arb.resource_set(sys, scout, res(t, sys, "testbed_bands::momentum"), arb.num(4))
	rally := ability(t, sys, "testbed_bands::Rally")
	expect_fail(t, sys, scout, rally, {place = place_at(&w, {30, 20, 0})}, .Out_Of_Range)
	r = arb.use_ability(sys, scout, rally, {place = place_at(&w, {21, 20, 0})})
	testing.expect(t, r.used)
	testing.expect_value(t, arb.resource_get(sys, scout, stress), arb.num(2))
	testing.expect_value(t, arb.resource_get(sys, warden, stress), arb.num(1))
	testing.expect_value(t, arb.resource_get(sys, scout, res(t, sys, "testbed_bands::momentum")), arb.num(2))
}

@(test)
test_callbacks_cannot_reenter :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	goblin := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	place(&w, wizard, 0, 0)
	place(&w, goblin, 2, 0)
	w.reenter = true
	statuses := sys.status_count
	r := arb.use_ability(sys, wizard, ability(t, sys, "testbed_d20::Fire_Bolt"), {entities = {goblin}})
	testing.expect(t, r.used) // the ability itself is fine
	testing.expect_value(t, len(w.reentry_errors), 3)
	for err in w.reentry_errors {
		testing.expect_value(t, err, arb.Error.Invalid_State)
	}
	testing.expect_value(t, sys.status_count, statuses) // nothing was applied from the callback
}

// Abilities in both testbeds, against golden logs.
@(test)
test_ability_fights_golden :: proc(t: ^testing.T) {
	logs: [2]string
	for run_index in 0 ..< 2 {
		w: Mock_World
		defer free_world(&w)
		sys := new_world_system(&w, seed = 99)
		defer free_system(sys)
		if !load_testbeds(t, sys) {
			return
		}
		start := arb.log_cursor(sys)
		wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
		goblins: [3]arb.Entity
		for &g, i in goblins {
			g = spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
			place(&w, g, f32(2 + i), f32(i) - 1) // in front of the wizard
		}
		place(&w, wizard, 0, 0)
		arb.apply_status(sys, goblins[2], status(t, sys, "testbed_d20::Counterspell"))
		give_counterspell_slot(t, sys, goblins[2])
		arb.set_reaction_policy(sys, goblins[2], .Always)
		loop, _ := turn_loop_begin(sys, "testbed_d20", {wizard, goblins[0], goblins[1], goblins[2]}, "testbed_d20::Initiative")
		bolt, missile, hands := ability(t, sys, "testbed_d20::Fire_Bolt"), ability(t, sys, "testbed_d20::Magic_Missile"), ability(t, sys, "testbed_d20::Burning_Hands")
		for round in 0 ..< 3 {
			for _ in 0 ..< 4 {
				if turn_loop_current(&loop) == wizard {
					switch round {
					case 0: arb.use_ability(sys, wizard, bolt, {entities = {goblins[2]}}) // counterspelled
					case 1: arb.use_ability(sys, wizard, missile, {entities = goblins[:]})
					case 2: arb.use_ability(sys, wizard, hands, {place = place_at(&w, {1, 0, 0})})
					}
				}
				turn_loop_next(&loop)
			}
		}
		turn_loop_end(&loop)

		scout := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout"))
		warden := spawn_ok(t, sys, templ(t, sys, "testbed_bands::warden"))
		place(&w, scout, 50, 50)
		place(&w, warden, 51, 50)
		arb.resource_set(sys, scout, res(t, sys, "testbed_bands::momentum"), arb.num(4))
		arb.use_ability(sys, scout, ability(t, sys, "testbed_bands::Strike"), {entities = {warden}})
		arb.use_ability(sys, scout, ability(t, sys, "testbed_bands::Rally"), {place = place_at(&w, {50, 50, 0})})
		logs[run_index] = log_text(sys, start)
	}
	testing.expect(t, logs[0] == logs[1], "the same script must produce the same log")
	expect_golden(t, "log/abilities_p4b.txt", logs[0])
}

@(test)
test_ability_parameters :: proc(t: ^testing.T) {
	SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
level :: attribute { pipeline = Stat, base = 3 }
hp :: resource { max = 100 }
slot :: resource[1..3] { max = 2 }
Upcast :: ability(power: Number) {
    cost     { slot[1] = 1 }
    target   = self
    requires = power <= $level
    resolve {
        modify(caster.hp, -power * 10)
    }
}
`
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, SOURCE) {
		return
	}
	e := spawn_ok(t, sys)
	up := ability(t, sys, "test::Upcast")
	ok, fail := arb.can_use(sys, e, up, {}, arb.arg(arb.num(4)))
	testing.expect(t, !ok && fail.reason == .Requirements)
	_, fail = arb.can_use(sys, e, up, {})
	testing.expect_value(t, fail.reason, arb.Fail_Reason.Wrong_Arguments)
	r := arb.use_ability(sys, e, up, {}, arb.arg(arb.num(2)))
	testing.expect(t, r.used)
	testing.expect_value(t, arb.resource_get(sys, e, res(t, sys, "test::hp")), arb.num(80))
	testing.expect_value(t, arb.resource_get(sys, e, res(t, sys, "test::slot[1]")), arb.num(1))
}

@(private="file")
CUE_SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
hp :: resource { max = 100 }
fx :: cue { hit, aura, thorns }
Tick :: event()
Aura :: status { duration = 1 per Tick, cue = fx.aura }
Hit :: event(target: Entity) [amount]
// Cues from a listener come from its owner, within the same ability use.
Thorns :: passive {
    on after Hit when [ev.target == owner] {
        cue(owner, fx.thorns)
    }
}
Smite :: ability {
    target  = single()
    resolve {
        emit Hit(target) [7] {
            modify(target.hp, -ev.amount)
            cue(target, fx.hit, ev.amount)
        }
        apply_status(target, Aura, caster)
    }
}
Sphere :: area(radius)
Blessing :: ability {
    target  = Sphere(radius = 2)
    resolve {
    }
}
Hush :: passive {
    on before Ability_Used when [ev.ability == Blessing] {
        ev.cancelled = true
    }
}
`

cue_id :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Cue_Id {
	id, ok := arb.lookup_cue(sys, name)
	testing.expectf(t, ok, "cue %s not found", name, loc = loc)
	return id
}

// Cue names: their own table, listed for the game; nested names; not tags.
@(test)
test_cue_names :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	hit := cue_id(t, sys, "testbed_d20::fx.fire.hit")
	testing.expect_value(t, arb.cue_name(sys, hit), "testbed_d20::fx.fire.hit")
	names := make(map[string]bool, context.temp_allocator)
	for i in 1 ..< arb.cue_count(sys) {
		names[arb.cue_name(sys, arb.Cue_Id(i))] = true
	}
	for want in ([]string{"testbed_d20::fx", "testbed_d20::fx.fire", "testbed_d20::fx.fire.loop", "testbed_d20::fx.damage", "testbed_bands::fx.rally"}) {
		testing.expectf(t, want in names, "%s is listed", want)
	}
	_, is_tag := arb.lookup_tag(sys, "testbed_d20::fx.fire.hit")
	testing.expect(t, !is_tag)
	testing.expect_value(t, arb.cue_name(sys, 0), "")
}

@(test)
test_cues :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_source(t, sys, CUE_SOURCE) {
		return
	}
	caster, target := spawn_ok(t, sys), spawn_ok(t, sys)
	place(&w, caster, 0, 0)
	place(&w, target, 1, 0)
	arb.apply_status(sys, target, status(t, sys, "test::Thorns"))
	cues: [16]arb.Cue
	arb.poll_cues(sys, cues[:])

	smite := ability(t, sys, "test::Smite")
	testing.expect(t, arb.use_ability(sys, caster, smite, {entities = {target}}).used)
	n, _ := arb.poll_cues(sys, cues[:])
	testing.expect_value(t, n, 5)
	want := [5]arb.Cue_Kind{.Ability_Started, .Custom, .Custom, .Status_Started, .Ability_Finished}
	for c, i in cues[:n] {
		testing.expectf(t, c.kind == want[i], "cue %d: %v, want %v", i, c.kind, want[i])
		testing.expectf(t, c.use == cues[0].use && c.use != 0, "cue %d belongs to the use", i)
	}
	testing.expect_value(t, cues[0].source, caster)
	testing.expect_value(t, cues[1].cue, cue_id(t, sys, "test::fx.hit"))
	testing.expect_value(t, cues[1].value, arb.num(7))
	testing.expect_value(t, cues[1].source, caster)  // raised by the ability
	testing.expect_value(t, cues[2].cue, cue_id(t, sys, "test::fx.thorns"))
	testing.expect_value(t, cues[2].source, target)  // raised by the target's listener
	aura := cues[3]
	testing.expect_value(t, aura.cue, cue_id(t, sys, "test::fx.aura"))
	testing.expect_value(t, aura.entity, target)
	testing.expect_value(t, aura.source, caster)

	// The status's Stopped cue pairs with its Started one (same instance), outside any use.
	arb.remove_status(sys, target, status(t, sys, "test::Aura"))
	n, _ = arb.poll_cues(sys, cues[:])
	testing.expect_value(t, n, 1)
	testing.expect_value(t, cues[0].kind, arb.Cue_Kind.Status_Stopped)
	testing.expect_value(t, cues[0].status, aura.status)
	testing.expect_value(t, cues[0].use, 0)

	// A destroyed owner stops its looping cues too.
	arb.apply_status(sys, target, status(t, sys, "test::Aura"))
	arb.destroy_entity(sys, target)
	n, _ = arb.poll_cues(sys, cues[:])
	testing.expect_value(t, cues[n - 1].kind, arb.Cue_Kind.Status_Stopped)

	// Cancelled uses: Started, then Cancelled, carrying the area's place.
	arb.apply_status(sys, caster, status(t, sys, "test::Hush"))
	r := arb.use_ability(sys, caster, ability(t, sys, "test::Blessing"), {place = 45})
	testing.expect(t, r.cancelled)
	n, _ = arb.poll_cues(sys, cues[:])
	testing.expect_value(t, n, 2)
	testing.expect_value(t, cues[0].kind, arb.Cue_Kind.Ability_Started)
	testing.expect_value(t, cues[1].kind, arb.Cue_Kind.Ability_Cancelled)
	testing.expect_value(t, cues[1].place, arb.Place(45))
	testing.expect(t, cues[1].use != aura.use)

	// Overflow: the oldest are lost, and counted.
	for _ in 0 ..< arb.CUE_RING + 3 {
		arb.use_ability(sys, caster, ability(t, sys, "test::Blessing"), {place = 1})
	}
	_, lost := arb.poll_cues(sys, cues[:])
	testing.expect_value(t, lost, u64(2 * (arb.CUE_RING + 3) - arb.CUE_RING))
}

// Counterspell costs a level 3 slot: level 5 unlocks them.
give_counterspell_slot :: proc(t: ^testing.T, sys: ^arb.System, e: arb.Entity) {
	arb.set_base(sys, e, attr(t, sys, "testbed_d20::level"), arb.num(5))
	arb.resource_set(sys, e, res(t, sys, "testbed_d20::spell_slot[3]"), arb.num(1))
}

// Fireball: one roll for everyone in 6 meters of the place; a Dexterity save halves it; cover
// shelters; a level 3 slot.
@(test)
test_fireball :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 8)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::wizard"))
	place(&w, wizard, 0, 0)
	hp, max_hp := res(t, sys, "testbed_d20::hp"), attr(t, sys, "testbed_d20::max_hp")
	goblins: [5]arb.Entity
	at := [5][2]f32{{30, 0}, {33, 2}, {26, -4}, {30, 5}, {40, 0}} // the last two: behind a wall, too far
	for &g, i in goblins {
		g = spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
		place(&w, g, at[i].x, at[i].y)
		arb.set_base(sys, g, max_hp, arb.num(100))
		arb.resource_set(sys, g, hp, arb.num(100))
	}
	append(&w.covered, goblins[3])
	fireball := ability(t, sys, "testbed_d20::Fireball")
	slot3 := res(t, sys, "testbed_d20::spell_slot[3]")
	testing.expect_value(t, arb.resource_get(sys, wizard, slot3), arb.num(2))
	expect_fail(t, sys, wizard, fireball, {place = place_at(&w, {50, 0, 0})}, .Out_Of_Range)

	saved, failed := 0, 0
	for _ in 0 ..< 2 {
		refill(t, sys, wizard)
		start := arb.log_cursor(sys)
		before: [5]i64
		for g, i in goblins {
			before[i] = arb.to_int(arb.resource_get(sys, g, hp))
		}
		r := arb.use_ability(sys, wizard, fireball, {place = place_at(&w, {30, 0, 0})})
		testing.expectf(t, r.used, "%v", r)
		lost: [5]i64
		for g, i in goblins {
			lost[i] = before[i] - arb.to_int(arb.resource_get(sys, g, hp))
		}
		for i in 0 ..< 3 {
			testing.expectf(t, lost[i] >= 1 && lost[i] <= 48, "goblin %d lost %d", i, lost[i])
		}
		testing.expect_value(t, lost[3], 0) // cover
		testing.expect_value(t, lost[4], 0) // outside
		text := log_text(sys, start)
		saved += strings.count(text, "outcome Success")
		failed += strings.count(text, "outcome Failure")
		testing.expectf(t, strings.count(text, "check testbed_d20::Saving_Throw") == 3, "%s", text) // one save per creature hit
	}
	testing.expect_value(t, arb.resource_get(sys, wizard, slot3), arb.num(0))
	testing.expectf(t, saved > 0 && failed > 0, "saves %d, failures %d", saved, failed)
	expect_fail(t, sys, wizard, fireball, {place = place_at(&w, {30, 0, 0})}, .Not_Enough)
}


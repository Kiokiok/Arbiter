package arbiter_tests

import "core:math"
import "core:testing"
import arb "../arbiter"

// MARK: helpers

new_result :: proc() -> ^arb.Probability_Result {
	return new(arb.Probability_Result)
}

expect_near :: proc(t: ^testing.T, got, want, tolerance: f64, what: string, loc := #caller_location) {
	testing.expectf(t, math.abs(got - want) <= tolerance, "%s = %.6f, want %.6f (±%v)", what, got, want, tolerance, loc = loc)
}

// The chance of each value of a resource after `n` real uses (random previews: the real rules on
// the real RNG, one seed each).
sampled_runs :: proc(sys: ^arb.System, n: int, caster: arb.Entity, ab: arb.Ability_Id, targets: arb.Targets, e: arb.Entity, res: arb.Resource_Id) -> map[i64]f64 {
	hist := make(map[i64]f64, 64, context.temp_allocator)
	for i in 0 ..< n {
		arb.preview_begin(sys, {dice = .Random, seed = u64(i) * 2654435761 + 17})
		arb.use_ability(sys, caster, ab, targets)
		hist[arb.resource_get(sys, e, res).i] += 1 / f64(n)
		arb.preview_end(sys)
	}
	return hist
}

PROBABILITY_SOURCE :: `
Plain :: pipeline { flat: sum, result = base + flat }
armor :: attribute { pipeline = Plain, base = 12 }
hp    :: resource { max = 100 }
mark  :: tag { hit }

Swing :: check<attacker, defender> [bonus] -> (total) {
    total := d20 + 4 + bonus
    #Hit  [total >= defender.armor]
    #Miss
}

Tick :: event()
Wound :: status { duration = 2 per Tick }

Pools :: ability {
    target = single(range = 0)
    resolve {
        modify(target.hp, -roll(3d6))
    }
}

Two_Pools :: ability {
    target = single(range = 0)
    resolve {
        modify(target.hp, -(roll(2d4) + roll(1d6)))
    }
}

Strike :: ability {
    target = single(range = 0)
    resolve {
        Swing<caster, target>() {
        #Hit:
            modify(target.hp, -roll(2d6))
            if chance(0.25) {
                apply_status(target, Wound, caster)
            }
        #Miss:
        }
    }
}

Storm :: ability {
    target = single(range = 0)
    resolve {
        for i in 1 ..= 5 {
            modify(target.hp, -roll(3d6))
        }
    }
}

Choice :: ability {
    target = single(range = 0)
    resolve {
        k := pick(1, 0, 3)
        modify(target.hp, -k)
        modify(target.hp, -range(1, 4))
    }
}

dummy :: template { abilities { Pools, Strike } }
`

// MARK: pools and draws

@(test)
test_probability_pools_exact :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, PROBABILITY_SOURCE) {
		return
	}
	a := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	b := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	hp := res(t, sys, "test::hp")
	r := new_result()
	defer free(r)

	// 3d6: one draw of 16 totals, exact against brute force over 216 faces.
	before := arb.world_hash(sys)
	testing.expect_value(t, arb.preview_probabilities(sys, r, {}, a, ability(t, sys, "test::Pools"), {entities = {b}}), arb.Error.None)
	testing.expect(t, !r.sampled && r.leaves == 16)
	expect_near(t, r.total, 1, 1e-12, "total")
	expect_near(t, r.used, 1, 1e-12, "used")
	counts: [19]int
	for x in 1 ..= 6 {
		for y in 1 ..= 6 {
			for z in 1 ..= 6 {
				counts[x + y + z] += 1
			}
		}
	}
	for s in 3 ..= 18 {
		expect_near(t, arb.preview_chance_at_most(sys, r, b, hp, arb.num(100 - s)) - arb.preview_chance_at_most(sys, r, b, hp, arb.num(100 - s - 1)),
			f64(counts[s]) / 216, 1e-12, "P(3d6 = s)")
	}
	expect_near(t, arb.preview_expected(sys, r, b, hp), 100 - 10.5, 1e-9, "expected hp")
	v, ok := arb.preview_value(r, b, .Resource, u16(hp))
	testing.expect(t, ok && v.complete && v.min == arb.num(82) && v.max == arb.num(97))
	expect_near(t, v.changed, 1, 1e-12, "changed")
	testing.expect_value(t, arb.world_hash(sys), before)

	// Exactly as many leaves as the cap: still enumerated; one fewer: sampled.
	arb.preview_probabilities(sys, r, {max_leaves = 16}, a, ability(t, sys, "test::Pools"), {entities = {b}})
	testing.expect(t, !r.sampled && r.leaves == 16)
	arb.preview_probabilities(sys, r, {max_leaves = 15, samples = 50}, a, ability(t, sys, "test::Pools"), {entities = {b}})
	testing.expect(t, r.sampled && r.leaves == 50)

	// Two pools: 7 × 6 leaves, the sum's distribution by brute force.
	arb.preview_probabilities(sys, r, {}, a, ability(t, sys, "test::Two_Pools"), {entities = {b}})
	testing.expect_value(t, r.leaves, 42)
	sums: [15]int
	for x in 1 ..= 4 {
		for y in 1 ..= 4 {
			for z in 1 ..= 6 {
				sums[x + y + z] += 1
			}
		}
	}
	points: [32]arb.Dist_Point
	n, _ := arb.preview_distribution(r, b, .Resource, u16(hp), points[:])
	testing.expect_value(t, n, 12) // totals 3..14
	for pt in points[:n] {
		s := 100 - arb.to_int(pt.value)
		expect_near(t, pt.chance, f64(sums[s]) / 96, 1e-12, "P(2d4 + 1d6 = s)")
	}
	for i in 1 ..< n {
		testing.expect(t, points[i - 1].value.i < points[i].value.i) // lowest first
	}

	// pick and range: pick(1, 0, 3) skips the zero weight; range(1, 4) uniform.
	arb.preview_probabilities(sys, r, {}, a, ability(t, sys, "test::Choice"), {entities = {b}})
	testing.expect_value(t, r.leaves, 8)
	// k = 1 (1/4) or 3 (3/4), then 1..4: hp 100 - k - x.
	expect_near(t, arb.preview_expected(sys, r, b, hp), 100 - (0.25 * 1 + 0.75 * 3) - 2.5, 1e-9, "expected hp")
	expect_near(t, arb.preview_chance_at_least(sys, r, b, hp, arb.num(98)), 0.25 * 0.25, 1e-12, "P(hp >= 98)")
	testing.expect_value(t, arb.world_hash(sys), before)
}

@(test)
test_probability_check_outcomes :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, PROBABILITY_SOURCE) {
		return
	}
	a := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	b := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	hp := res(t, sys, "test::hp")
	swing, _ := arb.lookup_check(sys, "test::Swing")
	hit, _ := arb.lookup_outcome(sys, swing, "Hit")
	miss, _ := arb.lookup_outcome(sys, swing, "Miss")
	testing.expect(t, hit == 1 && miss == 2)
	_, none := arb.lookup_outcome(sys, swing, "Crit")
	testing.expect(t, !none)
	wound := status(t, sys, "test::Wound")
	strike := ability(t, sys, "test::Strike")
	r := new_result()
	defer free(r)

	// d20 + 4 >= 12: natural 8 or more, 13/20. On a hit, 2d6 and a 25% Wound.
	arb.preview_probabilities(sys, r, {}, a, strike, {entities = {b}})
	testing.expect(t, !r.sampled)
	testing.expect_value(t, r.leaves, 7 + 13 * 11 * 2) // misses; hits × 11 totals × Wound or not
	expect_near(t, r.total, 1, 1e-12, "total")
	expect_near(t, arb.preview_outcome_chance(r, swing, hit), 13.0 / 20, 1e-12, "P(hit)")
	expect_near(t, arb.preview_outcome_chance(r, swing, miss), 7.0 / 20, 1e-12, "P(miss)")
	expect_near(t, arb.preview_expected(sys, r, b, hp), 100 - 13.0 / 20 * 7, 1e-9, "expected hp")
	testing.expect_value(t, r.n_intents, 0)
	testing.expect_value(t, r.n_statuses, 1)
	testing.expect(t, r.statuses[0].entity == b && r.statuses[0].status == wound && !r.statuses[0].before)
	expect_near(t, arb.preview_status_chance(sys, r, b, wound), 13.0 / 20 * 0.25, 1e-12, "P(Wound)")
	testing.expect(t, !arb.has_status(sys, b, wound))

	// The same against 10,000 sampled real runs.
	hist := sampled_runs(sys, 10_000, a, strike, {entities = {b}}, b, hp)
	for value, chance in hist {
		exact := arb.preview_chance_at_most(sys, r, b, hp, arb.Number{i = value}) - arb.preview_chance_at_most(sys, r, b, hp, arb.Number{i = value - 1})
		expect_near(t, chance, exact, 0.015, "sampled vs exact")
	}

	// Sampling agrees with enumeration; above the cap it is used on its own.
	s := new_result()
	defer free(s)
	arb.preview_probabilities(sys, s, {sample = true, samples = 4000, seed = 9}, a, strike, {entities = {b}})
	testing.expect(t, s.sampled && s.leaves == 4000)
	expect_near(t, s.total, 1, 1e-9, "sampled total")
	expect_near(t, arb.preview_outcome_chance(s, swing, hit), 13.0 / 20, 0.03, "sampled P(hit)")
	expect_near(t, arb.preview_expected(sys, s, b, hp), arb.preview_expected(sys, r, b, hp), 0.3, "sampled expected hp")
	arb.preview_probabilities(sys, s, {max_leaves = 100, samples = 500}, a, strike, {entities = {b}})
	testing.expect(t, s.sampled && s.leaves == 500)

	// Five 3d6 rolls: 16^5 leaves, sampled from the first leaf on.
	arb.preview_probabilities(sys, s, {samples = 2000, seed = 3}, a, ability(t, sys, "test::Storm"), {entities = {b}})
	testing.expect(t, s.sampled && s.leaves == 2000)
	expect_near(t, arb.preview_expected(sys, s, b, hp), 100 - 5 * 10.5, 0.6, "Storm expected hp")

	// Reproducible: the same seed, the same result.
	s2 := new_result()
	defer free(s2)
	arb.preview_probabilities(sys, s2, {samples = 2000, seed = 3}, a, ability(t, sys, "test::Storm"), {entities = {b}})
	testing.expect(t, arb.preview_expected(sys, s, b, hp) == arb.preview_expected(sys, s2, b, hp))
}

// MARK: the d20 testbed

@(test)
test_probability_fire_bolt :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::wizard"))
	troll := spawn_ok(t, sys, templ(t, sys, "testbed_d20::troll"))
	place(&w, wizard, 0, 0)
	place(&w, troll, 5, 0)
	bolt := ability(t, sys, "testbed_d20::Fire_Bolt")
	hp := res(t, sys, "testbed_d20::hp")
	attack, _ := arb.lookup_check(sys, "testbed_d20::Attack_Roll")
	crit, _ := arb.lookup_outcome(sys, attack, "Crit")
	hit, _ := arb.lookup_outcome(sys, attack, "Hit")
	fumble, _ := arb.lookup_outcome(sys, attack, "Fumble")
	burning := status(t, sys, "testbed_d20::Burning")
	r := new_result()
	defer free(r)

	// Armor 10, bonus 2 + tier 1: natural 7+ hits, 20 crits (2d10 + burning), 1 fumbles.
	before := arb.world_hash(sys)
	cursor := arb.log_cursor(sys)
	arb.preview_probabilities(sys, r, {}, wizard, bolt, {entities = {troll}})
	testing.expect(t, !r.sampled)
	testing.expect_value(t, r.leaves, 1 + 5 + 13 * 10 + 19)
	expect_near(t, arb.preview_outcome_chance(r, attack, crit), 0.05, 1e-12, "P(crit)")
	expect_near(t, arb.preview_outcome_chance(r, attack, fumble), 0.05, 1e-12, "P(fumble)")
	expect_near(t, arb.preview_outcome_chance(r, attack, hit), 0.65, 1e-12, "P(hit)")
	expect_near(t, arb.preview_status_chance(sys, r, troll, burning), 0.05, 1e-12, "P(Burning)")
	testing.expect(t, !arb.has_status(sys, troll, burning))
	// The wizard's action is spent in every leaf.
	action := res(t, sys, "testbed_d20::action")
	expect_near(t, arb.preview_chance_at_most(sys, r, wizard, action, arb.num(0)), 1, 1e-12, "action spent")
	testing.expect_value(t, arb.world_hash(sys), before)
	testing.expect_value(t, arb.log_cursor(sys), cursor)

	hist := sampled_runs(sys, 10_000, wizard, bolt, {entities = {troll}}, troll, hp)
	for value, chance in hist {
		exact := arb.preview_chance_at_most(sys, r, troll, hp, arb.Number{i = value}) - arb.preview_chance_at_most(sys, r, troll, hp, arb.Number{i = value - 1})
		expect_near(t, chance, exact, 0.015, "sampled vs exact")
	}
	// P(kill) on a goblin (7 hp): against sampled runs too.
	goblin := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	place(&w, goblin, 3, 0)
	arb.preview_probabilities(sys, r, {}, wizard, bolt, {entities = {goblin}})
	kill := arb.preview_chance_at_most(sys, r, goblin, hp, arb.num(0))
	testing.expect(t, kill > 0 && kill < 1)
	ghist := sampled_runs(sys, 10_000, wizard, bolt, {entities = {goblin}}, goblin, hp)
	expect_near(t, ghist[0], kill, 0.015, "P(kill) sampled vs exact")
}

// Reactions, assumed accepted, in every leaf: the counterspell cancels every use.
@(test)
test_probability_reactions :: proc(t: ^testing.T) {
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
	r := new_result()
	defer free(r)
	arb.preview_probabilities(sys, r, {accept_reactions = true}, f.wizard, bolt, {entities = {f.troll}})
	expect_near(t, r.cancelled, 1, 1e-12, "cancelled")
	expect_near(t, r.used, 0, 1e-12, "used")
	testing.expect(t, r.n_reactions == 1 && r.reactions[0].reaction.status == counter && r.reactions[0].reaction.accepted)
	expect_near(t, r.reactions[0].chance, 1, 1e-12, "P(counterspell)")
	testing.expect_value(t, r.leaves, 1) // cancelled before any draw

	// Declined: listed in every leaf, never accepted; Bless (1d4 on the attack) is enumerated.
	arb.preview_probabilities(sys, r, {}, f.wizard, bolt, {entities = {f.troll}})
	expect_near(t, r.used, 1, 1e-12, "used")
	expect_near(t, r.reactions[0].chance, 1, 1e-12, "P(asked)")
	testing.expect(t, !r.reactions[0].reaction.accepted)
	expect_near(t, r.total, 1, 1e-9, "total")
	testing.expect(t, r.leaves > 155) // the d4 of Bless multiplies the attack's leaves
}

// MARK: lookahead

@(test)
test_probability_commit :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, PROBABILITY_SOURCE) {
		return
	}
	a := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	b := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	hp := res(t, sys, "test::hp")
	strike := ability(t, sys, "test::Strike")
	swing, _ := arb.lookup_check(sys, "test::Swing")
	hit, _ := arb.lookup_outcome(sys, swing, "Hit")
	miss, _ := arb.lookup_outcome(sys, swing, "Miss")
	r := new_result()
	defer free(r)
	before := arb.world_hash(sys)

	_, err := arb.preview_commit(sys, r, 0, 0)
	testing.expect_value(t, err, arb.Error.Invalid_State) // outside a preview

	arb.preview_begin(sys)
	arb.preview_probabilities(sys, r, {}, a, strike, {entities = {b}})
	use, cerr := arb.preview_commit(sys, r, swing, hit)
	testing.expect(t, cerr == .None && use.used)
	after_hit := arb.resource_get(sys, b, hp)
	// The most likely hit: 2d6 at its most likely total, 7.
	testing.expect_value(t, after_hit, arb.num(93))

	// Chain: from there, a second strike's chances see 93 hp.
	r2 := new_result()
	defer free(r2)
	arb.preview_probabilities(sys, r2, {}, a, strike, {entities = {b}})
	expect_near(t, arb.preview_expected(sys, r2, b, hp), 93 - 13.0 / 20 * 7, 1e-9, "second strike")
	arb.preview_begin(sys) // a branch: the miss instead
	arb.preview_commit(sys, r2, swing, miss)
	testing.expect_value(t, arb.resource_get(sys, b, hp), arb.num(93))
	arb.preview_end(sys)
	_, nerr := arb.preview_commit(sys, r2, swing, 7)
	testing.expect_value(t, nerr, arb.Error.Invalid_Argument)
	arb.preview_end(sys)

	testing.expect_value(t, arb.resource_get(sys, b, hp), arb.num(100))
	testing.expect_value(t, arb.world_hash(sys), before)
}

// A use that cannot happen: nothing but the reason.
@(test)
test_probability_unusable :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, PROBABILITY_SOURCE) {
		return
	}
	a := spawn_ok(t, sys, templ(t, sys, "test::dummy"))
	r := new_result()
	defer free(r)
	testing.expect_value(t, arb.preview_probabilities(sys, r, {}, a, ability(t, sys, "test::Strike"), {}), arb.Error.None)
	testing.expect(t, r.fail.reason == .Target_Count && r.leaves == 0)
}

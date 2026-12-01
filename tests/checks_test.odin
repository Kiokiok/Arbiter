package arbiter_tests

import "core:strings"
import "core:testing"
import arb "../arbiter"

// The records written since `start`, for write_check_breakdown.
records_since :: proc(sys: ^arb.System, start: arb.Log_Cursor) -> []arb.Log_Record {
	out := make([dynamic]arb.Log_Record, context.temp_allocator)
	buf: [256]arb.Log_Record
	cursor := start
	for {
		n, _ := arb.log_read(sys, &cursor, buf[:])
		if n == 0 {
			break
		}
		append(&out, ..buf[:n])
	}
	return out[:]
}

breakdown_text :: proc(sys: ^arb.System, start: arb.Log_Cursor) -> string {
	b := strings.builder_make(context.temp_allocator)
	arb.write_check_breakdown(sys, strings.to_writer(&b), records_since(sys, start))
	return strings.to_string(b)
}

// Checks that are not dice: a percentage shot, a stat contest, a loot table. Counters are
// resources set to 0 first (resources start full).
@(private="file")
GENERIC_SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
aim      :: attribute { pipeline = Stat, base = 70 }
defense  :: attribute { pipeline = Stat, base = 20 }
strength :: attribute { pipeline = Stat, base = 10 }
hits     :: resource { max = 1000000 }
misses   :: resource { max = 1000000 }
wins     :: resource { max = 1000000 }
loot     :: resource[1..3] { max = 1000000 }

// XCOM-style: one percentage, one draw. Cover and flanking are listeners.
Shot :: check<shooter, target>(aim) [chance] -> (p) {
    p := clamp(aim - target.defense + chance, 0, 100)
    #Hit [chance(p / 100)]
    #Miss
}
In_Cover :: status { on before Shot when [ev.target == owner] { ev.chance -= 40 } }
Flanker  :: status { on before Shot when [ev.shooter == owner] { ev.chance += 20 } }

// No randomness: a contest of strength.
Arm_Wrestle :: check<me, rival> [edge] -> (margin) {
    margin := $strength + edge - rival.strength
    #Win  [margin > 0]
    #Draw [margin == 0]
    #Lose
}

// A loot table: 50% common, 30% rare, 20% epic, never cursed.
Loot :: check<opener> -> (n) {
    n := pick(50, 30, 20, 0)
    #Common [n == 1]
    #Rare   [n == 2]
    #Epic   [n == 3]
    #Cursed
}

shoot :: effect(a: Entity, b: Entity) {
    r := Shot<a, b>(a.aim)
    if r == #Hit {
        modify(a.hits, 1)
    } else {
        modify(a.misses, 1)
    }
}
wrestle :: effect(a: Entity, b: Entity) {
    Arm_Wrestle<a, b>() {
    #Win:
        modify(a.wins, 1)
    #Draw, #Lose:
    }
}
// The caller gives the adjustable value a starting value; listeners still adjust it.
wrestle_edged :: effect(a: Entity, b: Entity, edge: Number) {
    Arm_Wrestle<a, b>() [edge = edge] {
    #Win:
        modify(a.wins, 1)
    #Draw, #Lose:
    }
}
open_chest :: effect(a: Entity) {
    Loot<a>() {
    #Common:
        modify(a.loot[1], 1)
    #Rare:
        modify(a.loot[2], 1)
    #Epic:
        modify(a.loot[3], 1)
    }
}
`

zero :: proc(t: ^testing.T, sys: ^arb.System, e: arb.Entity, names: ..string) {
	for n in names {
		arb.resource_set(sys, e, res(t, sys, n), {})
	}
}

@(test)
test_check_starting_values :: proc(t: ^testing.T) {
	sys := new_system(seed = 11)
	defer free_system(sys)
	if !load_source(t, sys, GENERIC_SOURCE) {
		return
	}
	a, b := spawn_ok(t, sys), spawn_ok(t, sys)
	zero(t, sys, a, "test::wins")
	wins := res(t, sys, "test::wins")
	wrestle := effect(t, sys, "test::wrestle")
	edged := effect(t, sys, "test::wrestle_edged")

	// Equal strength: a draw, unless the caller gives an edge.
	arb.run_effect(sys, wrestle, arb.arg(a), arb.arg(b))
	testing.expect_value(t, arb.to_int(arb.resource_get(sys, a, wins)), 0)
	start := arb.log_cursor(sys)
	arb.run_effect(sys, edged, arb.arg(a), arb.arg(b), arb.arg(arb.num(1)))
	testing.expect_value(t, arb.to_int(arb.resource_get(sys, a, wins)), 1)
	text := breakdown_text(sys, start)
	testing.expectf(t, strings.contains(text, "margin 1 -> Win"), "breakdown: %s", text)
	arb.run_effect(sys, edged, arb.arg(a), arb.arg(b), arb.arg(arb.num(-1)))
	testing.expect_value(t, arb.to_int(arb.resource_get(sys, a, wins)), 1)
}

@(test)
test_generic_checks :: proc(t: ^testing.T) {
	sys := new_system(seed = 11)
	defer free_system(sys)
	if !load_source(t, sys, GENERIC_SOURCE) {
		return
	}
	a, b := spawn_ok(t, sys), spawn_ok(t, sys)
	zero(t, sys, a, "test::hits", "test::misses", "test::wins", "test::loot[1]", "test::loot[2]", "test::loot[3]")
	hits, misses := res(t, sys, "test::hits"), res(t, sys, "test::misses")

	// chance(p): 70 - 20 = 50%; with cover 10%; cover and flanking 30%.
	shoot := effect(t, sys, "test::shoot")
	rate :: proc(t: ^testing.T, sys: ^arb.System, shoot: arb.Effect_Id, a, b: arb.Entity, hits, misses: arb.Resource_Id) -> f64 {
		zero(t, sys, a, "test::hits", "test::misses")
		for _ in 0 ..< 4000 {
			arb.run_effect(sys, shoot, arb.arg(a), arb.arg(b))
		}
		h := arb.to_f64(arb.resource_get(sys, a, hits))
		return h / (h + arb.to_f64(arb.resource_get(sys, a, misses)))
	}
	testing.expectf(t, abs(rate(t, sys, shoot, a, b, hits, misses) - 0.5) < 0.03, "50%% shot")
	arb.apply_status(sys, b, status(t, sys, "test::In_Cover"))
	testing.expectf(t, abs(rate(t, sys, shoot, a, b, hits, misses) - 0.1) < 0.02, "10%% shot in cover")
	arb.apply_status(sys, a, status(t, sys, "test::Flanker"))
	testing.expectf(t, abs(rate(t, sys, shoot, a, b, hits, misses) - 0.3) < 0.03, "30%% shot, flanked in cover")

	// The breakdown names the factors and their sources.
	start := arb.log_cursor(sys)
	arb.run_effect(sys, shoot, arb.arg(a), arb.arg(b))
	text := breakdown_text(sys, start)
	testing.expectf(t, strings.has_prefix(text, "test::Shot e1.1 vs e2.1: chance 0 -> -40 (In_Cover), chance -40 -> -20 (Flanker), chance 30% "), "%s", text)
	testing.expectf(t, strings.contains(text, ", p 30 -> "), "%s", text)

	// No randomness: no draws at all, and the same answer every time.
	str := attr(t, sys, "test::strength")
	arb.set_base(sys, a, str, arb.num(12))
	wrestle := effect(t, sys, "test::wrestle")
	before := arb.log_cursor(sys)
	for _ in 0 ..< 5 {
		arb.run_effect(sys, wrestle, arb.arg(a), arb.arg(b))
	}
	testing.expect_value(t, arb.resource_get(sys, a, res(t, sys, "test::wins")), arb.num(5))
	testing.expect(t, !strings.contains(log_text(sys, before), " d"), "no draws")
	start = arb.log_cursor(sys)
	arb.run_effect(sys, wrestle, arb.arg(a), arb.arg(b))
	testing.expect_value(t, breakdown_text(sys, start), "test::Arm_Wrestle e1.1 vs e2.1: margin 2 -> Win")

	// pick(...): 50 / 30 / 20, and a zero weight is never picked.
	chest := effect(t, sys, "test::open_chest")
	for _ in 0 ..< 5000 {
		arb.run_effect(sys, chest, arb.arg(a))
	}
	got: [3]f64
	for i in 0 ..< 3 {
		got[i] = arb.to_f64(arb.resource_get(sys, a, res(t, sys, i == 0 ? "test::loot[1]" : i == 1 ? "test::loot[2]" : "test::loot[3]"))) / 5000
	}
	testing.expectf(t, abs(got[0] - 0.5) < 0.03 && abs(got[1] - 0.3) < 0.03 && abs(got[2] - 0.2) < 0.03, "%v", got)
	testing.expectf(t, abs(got[0] + got[1] + got[2] - 1) < 0.0001, "never cursed: %v", got)
}

// testbed_d20's Attack_Roll: advantage and disadvantage, the decided phase, crits.
@(test)
test_attack_roll_phases :: proc(t: ^testing.T) {
	sys := new_system(seed = 21)
	defer free_system(sys)
	sys.callbacks = near_world()
	if !load_testbeds(t, sys) {
		return
	}
	fighter := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	goblin := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	arb.set_base(sys, goblin, attr(t, sys, "testbed_d20::max_hp"), arb.num(1000))
	arb.resource_set(sys, goblin, res(t, sys, "testbed_d20::hp"), arb.num(1000))
	attack := ability(t, sys, "testbed_d20::Attack")
	one_attack :: proc(t: ^testing.T, sys: ^arb.System, a, b: arb.Entity, attack: arb.Ability_Id) -> string {
		refill(t, sys, a)
		start := arb.log_cursor(sys)
		arb.use_ability(sys, a, attack, {entities = {b}})
		return breakdown_text(sys, start)
	}
	dice_in :: proc(text: string) -> int {
		return strings.count(text, " d20 ")
	}

	// Plain: one d20. Flanking (advantage): two. Advantage and disadvantage cancel: one.
	testing.expect_value(t, dice_in(one_attack(t, sys, fighter, goblin, attack)), 1)
	flank := status(t, sys, "testbed_d20::Flanking")
	arb.apply_status(sys, fighter, flank)
	text := one_attack(t, sys, fighter, goblin, attack)
	testing.expectf(t, dice_in(text) == 2 && strings.contains(text, "advantage 0 -> 1 (Flanking)"), "%s", text)

	arb.apply_status(sys, fighter, status(t, sys, "testbed_d20::Blinded"))
	text = one_attack(t, sys, fighter, goblin, attack)
	testing.expectf(t, dice_in(text) == 1 && strings.contains(text, "disadvantage 0 -> 1 (Blinded)"), "they cancel: %s", text)
	arb.remove_status(sys, fighter, flank)
	text = one_attack(t, sys, fighter, goblin, attack)
	testing.expectf(t, dice_in(text) == 2, "disadvantage alone: two d20s: %s", text)
	arb.remove_status(sys, fighter, status(t, sys, "testbed_d20::Blinded"))

	// Bardic inspiration: a miss gets +1d6 after the roll, on the same d20 (replayed).
	inspired := 0
	for _ in 0 ..< 60 {
		arb.apply_status(sys, fighter, status(t, sys, "testbed_d20::Bardic_Inspiration"))
		text = one_attack(t, sys, fighter, goblin, attack)
		if strings.contains(text, "(Bardic_Inspiration)") {
			inspired += 1
			testing.expectf(t, dice_in(text) == 1, "the d20 is replayed, not rerolled: %s", text)
		}
		arb.remove_status(sys, fighter, status(t, sys, "testbed_d20::Bardic_Inspiration"))
	}
	testing.expect(t, inspired > 0)

	// Lucky: a miss is retried (fresh d20), once; luck is spent.
	arb.apply_status(sys, fighter, status(t, sys, "testbed_d20::Lucky"))
	retried := 0
	luck := res(t, sys, "testbed_d20::luck")
	for _ in 0 ..< 60 {
		arb.resource_set(sys, fighter, luck, arb.num(3))
		text = one_attack(t, sys, fighter, goblin, attack)
		if strings.contains(text, "retry (Lucky)") {
			retried += 1
			testing.expectf(t, strings.count(text, "retry") == 1 && dice_in(text) == 2, "one retry, two d20s: %s", text)
			testing.expect_value(t, arb.resource_get(sys, fighter, luck), arb.num(2))
		}
	}
	testing.expect(t, retried > 0)
	arb.remove_status(sys, fighter, status(t, sys, "testbed_d20::Lucky"))

	// Brutal strikes: a hit on a prone target is forced to a crit.
	arb.apply_status(sys, fighter, status(t, sys, "testbed_d20::Brutal_Strikes"))
	arb.add_tag(sys, goblin, tag(t, sys, "testbed_d20::state.prone"))
	forced := 0
	for _ in 0 ..< 40 {
		text = one_attack(t, sys, fighter, goblin, attack)
		testing.expectf(t, !strings.contains(text, "-> Hit"), "no plain hit on a prone target: %s", text)
		if strings.contains(text, "-> Crit (forced)") {
			forced += 1
		}
	}
	testing.expect(t, forced > 0)
}

// Two retry passives cannot loop: each listener retries at most once per check.
@(private="file")
RETRY_SOURCE :: `
Coin :: check<flipper> {
    heads := chance(50%)
    #Heads [heads]
    #Tails
}
Stubborn :: passive { on decided Coin when [ev.flipper == owner && ev.outcome == #Tails] { retry() } }
Obstinate :: passive { on decided Coin when [ev.flipper == owner && ev.outcome == #Tails] { retry() } }
Sure_Thing :: passive { on decided Coin when [ev.flipper == owner] { ev.outcome = #Heads } }
flip :: effect(e: Entity) {
    r := Coin<e>()
}
`

@(test)
test_retry_bounds :: proc(t: ^testing.T) {
	sys := new_system(seed = 3)
	defer free_system(sys)
	if !load_source(t, sys, RETRY_SOURCE) {
		return
	}
	e := spawn_ok(t, sys)
	arb.apply_status(sys, e, status(t, sys, "test::Stubborn"))
	arb.apply_status(sys, e, status(t, sys, "test::Obstinate"))
	flip := effect(t, sys, "test::flip")
	most := 0
	for _ in 0 ..< 200 {
		start := arb.log_cursor(sys)
		testing.expect_value(t, arb.run_effect(sys, flip, arb.arg(e)), arb.Error.None)
		most = max(most, strings.count(breakdown_text(sys, start), "retry"))
	}
	testing.expect_value(t, most, 2) // at most once per listener

	// A forced outcome wins over the draws.
	arb.apply_status(sys, e, status(t, sys, "test::Sure_Thing"))
	for _ in 0 ..< 20 {
		start := arb.log_cursor(sys)
		arb.run_effect(sys, flip, arb.arg(e))
		testing.expect(t, strings.contains(breakdown_text(sys, start), "-> Heads"))
	}
}

// chance and pick are defined by RNG spec steps 5 and 6 on rng_range: the same seed gives the
// same draws in formulas and checks alike.
@(test)
test_chance_and_pick_determinism :: proc(t: ^testing.T) {
	SOURCE :: `
Flip :: formula chance(35%)
Choose :: formula pick(1, 0, 3)
`
	runs: [2][64]i64
	for r in 0 ..< 2 {
		sys := new_system(seed = 77)
		defer free_system(sys)
		if !load_source(t, sys, SOURCE) {
			return
		}
		flip, _ := arb.lookup_formula(sys, "test::Flip")
		choose, _ := arb.lookup_formula(sys, "test::Choose")
		for i in 0 ..< 32 {
			v, _ := arb.eval_formula(sys, flip)
			runs[r][i] = i64(v.b)
			w, _ := arb.eval_formula(sys, choose)
			runs[r][32 + i] = arb.to_int(w.num)
			testing.expect(t, arb.to_int(w.num) == 1 || arb.to_int(w.num) == 3)
		}
	}
	testing.expect_value(t, runs[0], runs[1])
}

// testbed_bands' Move: 2d6 + edge bands, and Daring forces a weak hit up.
@(private="file")
BANDS_PROBE :: `
strong :: resource { max = 1000000 }
weak   :: resource { max = 1000000 }
missed :: resource { max = 1000000 }
`

@(test)
test_bands_move :: proc(t: ^testing.T) {
	sys := new_system(seed = 8)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	scout := spawn_ok(t, sys, templ(t, sys, "testbed_bands::scout")) // edge 2
	momentum := res(t, sys, "testbed_bands::momentum")
	danger := effect(t, sys, "testbed_bands::face_danger")
	counts: [3]int
	for _ in 0 ..< 3600 {
		start := arb.log_cursor(sys)
		arb.resource_set(sys, scout, momentum, {})
		arb.resource_set(sys, scout, res(t, sys, "testbed_bands::stress"), {})
		arb.run_effect(sys, danger, arb.arg(scout))
		text := breakdown_text(sys, start)
		switch {
		case strings.has_suffix(text, "-> Strong"): counts[0] += 1
		case strings.has_suffix(text, "-> Weak"):   counts[1] += 1
		case strings.has_suffix(text, "-> Miss"):   counts[2] += 1
		}
	}
	// 2d6 + 2: strong (>= 10) 15/36, weak (7..9) 15/36, miss 6/36.
	testing.expectf(t, abs(counts[0] - 1500) < 130 && abs(counts[1] - 1500) < 130 && abs(counts[2] - 600) < 90, "%v", counts)

	// Daring: with 2 momentum, a weak hit becomes strong (and the momentum is spent).
	arb.apply_status(sys, scout, status(t, sys, "testbed_bands::Daring"))
	upgraded := 0
	for _ in 0 ..< 200 {
		arb.resource_set(sys, scout, momentum, arb.num(2))
		start := arb.log_cursor(sys)
		arb.run_effect(sys, danger, arb.arg(scout))
		text := breakdown_text(sys, start)
		testing.expect(t, !strings.has_suffix(text, "-> Weak"))
		if strings.has_suffix(text, "-> Strong (forced)") {
			upgraded += 1
		}
	}
	testing.expect(t, upgraded > 0)
}

// M3: Fire_Bolt through Attack_Roll (Bless, flanking, inspiration, a crit's Burning), fire
// resistance, in tooltip lines and the nested log; run twice: identical.
@(test)
test_fire_bolt_breakdown_golden :: proc(t: ^testing.T) {
	outputs: [2]string
	for run_index in 0 ..< 2 {
		sys := new_system(seed = 2026)
		defer free_system(sys)
		sys.callbacks = near_world()
		if !load_testbeds(t, sys) {
			return
		}
		b := strings.builder_make(context.temp_allocator)
		wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
		salamander := spawn_ok(t, sys, templ(t, sys, "testbed_d20::salamander"))
		goblin := spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
		armor := attr(t, sys, "testbed_d20::armor")
		bonus, _ := arb.lookup_bucket(sys, armor, "bonus")
		for e in ([]arb.Entity{salamander, goblin}) {
			arb.set_base(sys, e, attr(t, sys, "testbed_d20::max_hp"), arb.num(500))
			arb.resource_set(sys, e, res(t, sys, "testbed_d20::hp"), arb.num(500))
			arb.add_modifier(sys, e, armor, bonus, arb.num(6)) // well armored: misses happen
		}
		arb.apply_status(sys, wizard, status(t, sys, "testbed_d20::Bless"), wizard)
		arb.apply_status(sys, wizard, status(t, sys, "testbed_d20::Lucky"))
		bolt := ability(t, sys, "testbed_d20::Fire_Bolt")
		start := arb.log_cursor(sys)
		for i in 0 ..< 24 {
			target := i % 2 == 0 ? salamander : goblin
			if i % 6 == 3 {
				arb.apply_status(sys, wizard, status(t, sys, "testbed_d20::Flanking"))
			}
			if i % 5 == 1 {
				arb.apply_status(sys, wizard, status(t, sys, "testbed_d20::Bardic_Inspiration"))
			}
			refill(t, sys, wizard)
			arb.resource_set(sys, wizard, res(t, sys, "testbed_d20::luck"), arb.num(1))
			use_start := arb.log_cursor(sys)
			arb.use_ability(sys, wizard, bolt, {entities = {target}})
			arb.write_check_breakdown(sys, strings.to_writer(&b), records_since(sys, use_start))
			strings.write_string(&b, "\n")
			arb.remove_status(sys, wizard, status(t, sys, "testbed_d20::Flanking")) // one flanked bolt
		}
		strings.write_string(&b, "\n")
		strings.write_string(&b, log_text(sys, start))
		outputs[run_index] = strings.to_string(b)
	}
	testing.expect(t, outputs[0] == outputs[1], "the same script must produce the same output")
	expect_golden(t, "log/fire_bolt_p5.txt", outputs[0])
}

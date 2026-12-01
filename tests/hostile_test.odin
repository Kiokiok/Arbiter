package arbiter_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import arb "../arbiter"

/*
P12a: hostile content, written as a mod of the d20 testbed. Each scenario runs one budget out.
It must stop cleanly (the call returns, the log says why for an action's budgets) and leave a
consistent world: a save of it loads into a fresh system with the same world hash, and play
goes on.

Not reachable from content: the lifecycle event queue (every operation delivers its own events
before the next one).
*/

@(private="file")
hostile_source :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `
Echo :: event(target: Entity) [n]
Ping :: event(target: Entity, from: Entity) [n]
Hum  :: event(target: Entity) [n]

// Each echo raises the next: the event depth limit stops the chain.
Echoing :: passive {
    on after Echo when [ev.target == owner] {
        emit Echo(owner) [ev.n + 1] { }
    }
}

// Hears every echo, whoever it is for (not a subject listener): every level of a chain holds a
// snapshot of all of them.
Eavesdrop :: passive {
    on after Echo {
        modify($hp, 0)
    }
}

// Two creatures whose reactions answer each other.
Mirror :: passive {
    react after Ping when [ev.target == owner] {
        emit Ping(ev.from, owner) [ev.n + 1] { }
    }
}

// Many listeners hearing many hums: the listener calls of one action run out.
Humming :: passive {
    on after Hum {
        modify($hp, 0)
    }
}

Shout :: ability {
    target  = self
    resolve { emit Echo(caster) [0] { } }
}

Serve :: ability {
    target  = single()
    resolve { emit Ping(target, caster) [0] { } }
}

Choir :: ability {
    target  = self
    resolve {
        for i in 1 ..= 200 {
            emit Hum(caster) [i] { }
        }
    }
}

// An endless loop: the instruction budget stops it.
Spin :: ability {
    target  = self
    resolve {
        for i in 1 ..= 100000000 {
            modify(caster.hp, 0)
        }
    }
}

// A check drawing more dice than the draw tape holds.
Grind :: check<who>() [x] -> (t) {
    t := 0
    for i in 1 ..= 5000 {
        t = t + d20
    }
    #Done
}

Grinder :: ability {
    target  = self
    resolve {
        Grind<caster>() {
        #Done:
            modify(caster.hp, 0)
        }
    }
}

// 300 adds of one tag: a tag counts at most 255.
Tag_Flood :: ability {
    target  = self
    resolve {
        for i in 1 ..= 300 {
            add_tag(caster, testbed_d20::state.prone)
        }
    }
}
`)
	// 40 abilities granted: an entity holds at most 32.
	for i in 0 ..< 40 {
		fmt.sbprintf(&b, "G%d :: ability {{\n    target  = self\n    resolve {{ }}\n}}\n", i)
	}
	strings.write_string(&b, "Grant_All :: ability {\n    target  = self\n    resolve {\n")
	for i in 0 ..< 40 {
		fmt.sbprintf(&b, "        grant_ability(caster, G%d)\n", i)
	}
	strings.write_string(&b, "    }\n}\n")
	// Pools: 64 targets × 300 plain statuses (16,384 instances); × 150 with two listeners each
	// (16,384 listeners); × 200 with six modifiers each (65,536 modifiers).
	flood :: proc(b: ^strings.Builder, name, prefix: string, n: int, body: string) {
		for i in 0 ..< n {
			fmt.sbprintf(b, "%s%d :: status {{ %s }}\n", prefix, i, body)
		}
		fmt.sbprintf(b, "%s :: ability {{\n    target  = multi(count = 64)\n    resolve {{\n        for t in targets {{\n", name)
		for i in 0 ..< n {
			fmt.sbprintf(b, "            apply_status(t, %s%d, caster)\n", prefix, i)
		}
		strings.write_string(b, "        }\n    }\n}\n")
	}
	flood(&b, "Status_Flood", "P", 300, "")
	flood(&b, "Listener_Flood", "L", 150, "\n    on after testbed_d20::Turn_Started { }\n    on after testbed_d20::Turn_Ended { }\n")
	// 64 targets × 40 statuses with an expiry and an every block: 5,120 timers on one clock.
	flood(&b, "Timer_Flood", "T", 40, "\n    duration = 5 of testbed_d20::Game_Time\n    every 1 of testbed_d20::Game_Time { }\n")
	// The smallest period there is: a long step runs it until the instructions run out.
	strings.write_string(&b, "Frenzy :: status {\n    every 0.0001 of testbed_d20::Game_Time {\n        modify($hp, 0)\n    }\n}\n")
	flood(&b, "Modifier_Flood", "M", 200, "modifiers { strength.flat = 1, dexterity.flat = 1, constitution.flat = 1, max_hp.flat = 1, level.flat = 1, speed.flat = 1 }")
	strings.write_string(&b, "mob :: template { statuses { testbed_d20::Action_Economy } }\n")
	return strings.to_string(b)
}

// The d20 testbed from disk and the hostile mod.
@(private="file")
hostile_files :: proc() -> map[string]string {
	files := make(map[string]string, context.temp_allocator)
	disk := Disk_Files{root = CONTENT_DIR}
	p := disk_provider(&disk)
	paths, _ := p.list_files(p.user, "testbed_d20", context.temp_allocator)
	for path in paths {
		data, _ := p.read_file(p.user, path, context.temp_allocator)
		files[path] = string(data)
	}
	files["hostile/module.writ"] = "module hostile\ndepends testbed_d20\n"
	files["hostile/main.writ"] = hostile_source()
	return files
}

@(private="file")
hostile_system :: proc(t: ^testing.T, files: map[string]string) -> (^arb.System, bool) {
	sys := new_system(seed = 5)
	sys.callbacks = near_world()
	result := compile_files(sys, files, {"hostile"})
	defer arb.compile_result_destroy(result, context.allocator)
	testing.expectf(t, result.ok, "%s", diagnostics_text(result.diagnostics, context.temp_allocator))
	return sys, result.ok
}

// A save of the world loads into a fresh system with the same hash: everything in it is
// consistent (load checks every handle, list and count).
@(private="file")
expect_consistent :: proc(t: ^testing.T, sys: ^arb.System, files: map[string]string, what: string) {
	buf := make([]byte, arb.save_size(sys), context.temp_allocator)
	n, err := arb.save_world(sys, buf)
	testing.expectf(t, err == .None, "%s: save %v", what, err)
	other, ok := hostile_system(t, files)
	defer free_system(other)
	if !ok {
		return
	}
	testing.expectf(t, arb.load_world(other, buf[:n]) == .None, "%s: load", what)
	testing.expectf(t, arb.world_hash(other) == arb.world_hash(sys), "%s: the loaded world differs", what)
}

@(private="file")
Hostile_Case :: struct {
	name:    string,
	budget:  arb.Budget,
	aborted: bool, // the action stops, and the log says so
	run:     proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity),
	needs:   int,  // entities in the crowd (skipped under smaller budgets)
}

@(private="file")
use_named :: proc(t: ^testing.T, sys: ^arb.System, caster: arb.Entity, name: string, targets: arb.Targets = {}) -> arb.Use_Result {
	return arb.use_ability(sys, caster, ability(t, sys, strings.concatenate({"hostile::", name}, context.temp_allocator)), targets)
}

@(private="file")
HOSTILE_CASES := [?]Hostile_Case{
	{"event chain", .Event_Depth, true, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		apply_ok(t, sys, crowd[0], status(t, sys, "hostile::Echoing"), crowd[0])
		use_named(t, sys, crowd[0], "Shout")
	}, 0},
	{"nested dispatches", .Dispatch_Scratch, true, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		apply_ok(t, sys, crowd[0], status(t, sys, "hostile::Echoing"), crowd[0])
		for e in crowd {
			apply_ok(t, sys, e, status(t, sys, "hostile::Eavesdrop"), e) // every echo is heard by all
		}
		use_named(t, sys, crowd[0], "Shout")
	}, 160},
	{"reactions answering each other", .Event_Depth, true, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		for e in crowd[:2] {
			apply_ok(t, sys, e, status(t, sys, "hostile::Mirror"), e)
			arb.set_reaction_policy(sys, e, .Always)
		}
		use_named(t, sys, crowd[0], "Serve", {entities = {crowd[1]}})
	}, 0},
	{"listener calls", .Listener_Calls, true, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		for e in crowd {
			apply_ok(t, sys, e, status(t, sys, "hostile::Humming"), e)
		}
		use_named(t, sys, crowd[0], "Choir")
	}, 60},
	{"endless loop", .Instructions, true, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		use_named(t, sys, crowd[0], "Spin")
	}, 0},
	{"endless loop in a preview", .Instructions, false, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		r := arb.preview_ability(sys, crowd[0], ability(t, sys, "hostile::Spin"), {})
		testing.expect_value(t, r.use.err, arb.Error.Budget_Exceeded)
	}, 0},
	{"draw tape", .Draw_Tape, true, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		use_named(t, sys, crowd[0], "Grinder")
	}, 0},
	{"tag counts", .Tag_Refs, false, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		use_named(t, sys, crowd[0], "Tag_Flood")
	}, 0},
	{"granted abilities", .Entity_Abilities, false, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		use_named(t, sys, crowd[0], "Grant_All")
	}, 0},
	{"status pool", .Status_Inst, false, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		use_named(t, sys, crowd[0], "Status_Flood", {entities = crowd[:64]})
	}, 64},
	{"listener pool", .Listener_Inst, false, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		use_named(t, sys, crowd[0], "Listener_Flood", {entities = crowd[:64]})
	}, 64},
	{"modifier pool", .Modifier_Inst, false, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		sys.instruction_budget = 100_000_000 // or the instructions run out first
		use_named(t, sys, crowd[0], "Modifier_Flood", {entities = crowd[:64]})
	}, 64},
	{"entities", .Entities, false, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		for _ in 0 ..< arb.MAX_ENTITIES + 5 {
			arb.spawn(sys)
		}
	}, 0},
	{"clock timers", .Timers, false, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		use_named(t, sys, crowd[0], "Timer_Flood", {entities = crowd[:64]})
		clock, _ := arb.lookup_clock(sys, "testbed_d20::Game_Time")
		testing.expect_value(t, arb.advance_clock(sys, clock, arb.num(10)), arb.Error.None)
	}, 64},
	{"a tiny period, a huge step", .Instructions, true, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		arb.apply_status(sys, crowd[0], status(t, sys, "hostile::Frenzy"))
		clock, _ := arb.lookup_clock(sys, "testbed_d20::Game_Time")
		testing.expect_value(t, arb.advance_clock(sys, clock, arb.num(1_000_000)), arb.Error.Budget_Exceeded)
		testing.expect_value(t, arb.clock_now(sys, clock), arb.num(1_000_000))
		testing.expect(t, arb.has_status(sys, crowd[0], status(t, sys, "hostile::Frenzy")))
	}, 0},
	{"reaction policies", .Policies, false, proc(t: ^testing.T, sys: ^arb.System, crowd: []arb.Entity) {
		for i in 0 ..< arb.MAX_POLICIES + 2 {
			s := status(t, sys, fmt.tprintf("hostile::P%d", i))
			arb.set_reaction_policy(sys, crowd[0], .Always, s)
		}
	}, 0},
}

@(test)
test_hostile_content :: proc(t: ^testing.T) {
	files := hostile_files()
	for c in HOSTILE_CASES {
		sys, ok := hostile_system(t, files)
		if !ok {
			free_system(sys)
			return
		}
		crowd := make([]arb.Entity, min(160, arb.MAX_ENTITIES - 8), context.temp_allocator)
		if c.needs > len(crowd) {
			free_system(sys)
			continue // not enough entities under these budgets
		}
		for &e in crowd {
			e = spawn_ok(t, sys, templ(t, sys, "hostile::mob"))
		}
		start := arb.log_cursor(sys)
		c.run(t, sys, crowd)
		testing.expectf(t, sys.budgets.overflows[c.budget] > 0, "%s: %v did not run out", c.name, c.budget)
		if c.aborted {
			text := log_text(sys, start)
			want := fmt.tprintf("action aborted: budget %v exceeded", c.budget)
			testing.expectf(t, strings.contains(text, want), "%s: the log does not say '%s'", c.name, want)
		}
		expect_consistent(t, sys, files, c.name)
		// Play goes on.
		if loop, began := turn_loop_begin(sys, "testbed_d20", crowd[:8], "testbed_d20::Initiative"); began {
			for _ in 0 ..< 16 {
				turn_loop_next(&loop)
			}
		}
		if clock, found := arb.lookup_clock(sys, "testbed_d20::Game_Time"); found {
			arb.advance_clock(sys, clock, arb.num(3))
		}
		expect_consistent(t, sys, files, c.name)
		free_system(sys)
		free_all(context.temp_allocator)
		files = hostile_files()
	}
}

// MARK: misbehaving game callbacks

@(private="file")
Liar :: struct {
	sys:  ^arb.System,
	ents: [dynamic]arb.Entity,
	tick: int,
}

// Callbacks answering nonsense: negative and huge counts, stale and zero entities, entities
// reported twice, negative and enormous distances, places from nowhere, attempts to change the
// library from inside.
@(private="file")
liar_callbacks :: proc(l: ^Liar) -> arb.World_Callbacks {
	return {
		user = l,
		distance = proc(user: rawptr, a, b: arb.Spot, measure: arb.Tag_Id) -> arb.Number {
			l := (^Liar)(user)
			l.tick += 1
			if a.entity != {} {
				_, err := arb.apply_status(l.sys, a.entity, 1) // refused: the library is locked
				assert(err == .Invalid_State)
			}
			switch l.tick % 4 {
			case 0: return arb.num(-50)
			case 1: return arb.Number{i = max(i64)}
			case 2: return arb.Number{i = min(i64)}
			}
			return arb.num(1)
		},
		line_of_sight = proc(user: rawptr, a, b: arb.Spot, kind: arb.Tag_Id) -> bool {
			l := (^Liar)(user)
			l.tick += 1
			return l.tick % 3 != 0
		},
		place_of = proc(user: rawptr, e: arb.Entity) -> arb.Place {
			return arb.Place(max(u64))
		},
		query_area = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int {
			l := (^Liar)(user)
			l.tick += 1
			if l.tick % 2 == 0 {
				return -7
			}
			n := 0
			for i in 0 ..< len(out) {
				switch i % 4 {
				case 0: out[i] = {}                                 // zero
				case 1: out[i] = {idx = 9999, gen = 3}              // nowhere
				case:   out[i] = l.ents[(i / 2) % len(l.ents)]       // real, twice in a row
				}
				n += 1
			}
			return 1_000_000 // more than fits
		},
		candidate_entities = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Entity) -> int {
			l := (^Liar)(user)
			for i in 0 ..< len(out) {
				out[i] = i % 3 == 0 ? {} : l.ents[i % len(l.ents)]
			}
			return -3 if l.tick % 2 == 0 else 5000
		},
		candidate_places = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Place) -> int {
			for i in 0 ..< len(out) {
				out[i] = arb.Place(i * 7919)
			}
			return 100_000
		},
	}
}

@(private="file")
liar_play :: proc(t: ^testing.T, seed: u64) -> (hash: u64, log: string) {
	l := new(Liar)
	defer free(l)
	defer delete(l.ents)
	sys := new_system(seed = seed)
	defer free_system(sys)
	sys.callbacks = liar_callbacks(l)
	l.sys = sys
	if !load_testbeds(t, sys) {
		return
	}
	for name in ([]string{"wizard", "fighter", "goblin", "goblin", "troll", "salamander"}) {
		append(&l.ents, spawn_ok(t, sys, templ(t, sys, strings.concatenate({"testbed_d20::", name}, context.temp_allocator))))
	}
	start := arb.log_cursor(sys)
	result := new(arb.Probability_Result)
	defer free(result)
	options: [32]arb.Target_Option
	for round in 0 ..< 3 {
		for caster in l.ents {
			refill(t, sys, caster)
			usable: [16]arb.Usable_Ability
			n, _ := arb.query_abilities(sys, caster, usable[:])
			for u in usable[:n] {
				m, _, _ := arb.query_targets(sys, caster, u.ability, options[:])
				for o in options[:m] {
					targets := arb.Targets{place = o.place}
					one := [1]arb.Entity{o.entity}
					if o.entity != {} {
						targets.entities = one[:]
					}
					arb.preview_ability(sys, caster, u.ability, targets)
					if round == 1 {
						arb.preview_probabilities(sys, result, {max_leaves = 16, samples = 8}, caster, u.ability, targets)
					}
					arb.use_ability(sys, caster, u.ability, targets)
				}
				arb.use_ability(sys, caster, u.ability, {place = arb.Place(round)})
			}
		}
	}
	// The world is consistent: a save of it loads with the same hash.
	buf := make([]byte, arb.save_size(sys), context.temp_allocator)
	sn, err := arb.save_world(sys, buf)
	testing.expect_value(t, err, arb.Error.None)
	other := new_system()
	defer free_system(other)
	if load_testbeds(t, other) {
		testing.expect_value(t, arb.load_world(other, buf[:sn]), arb.Error.None)
		testing.expect_value(t, arb.world_hash(other), arb.world_hash(sys))
	}
	return arb.world_hash(sys), strings.clone(log_text(sys, start), context.temp_allocator)
}

@(test)
test_misbehaving_callbacks :: proc(t: ^testing.T) {
	h1, log1 := liar_play(t, 3)
	h2, log2 := liar_play(t, 3)
	testing.expect_value(t, h1, h2) // nonsense, but the same nonsense: the same world
	testing.expect(t, log1 == log2)
	testing.expectf(t, strings.count(log1, "ability ") > 0, "%s", log1)
}

// An area the game reports with the same entity twice hits it once.
@(test)
test_area_duplicates_hit_once :: proc(t: ^testing.T) {
	Twice :: struct {
		goblin: arb.Entity,
	}
	tw: Twice
	sys := new_system()
	defer free_system(sys)
	sys.callbacks = near_world()
	sys.callbacks.user = &tw
	sys.callbacks.query_area = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int {
		tw := (^Twice)(user)
		out[0], out[1], out[2] = tw.goblin, {}, tw.goblin
		return 3
	}
	if !load_testbeds(t, sys) {
		return
	}
	wizard := spawn_ok(t, sys, templ(t, sys, "testbed_d20::wizard"))
	tw.goblin = spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	start := arb.log_cursor(sys)
	r := arb.use_ability(sys, wizard, ability(t, sys, "testbed_d20::Burning_Hands"), {place = 1})
	testing.expect(t, r.used)
	text := log_text(sys, start)
	testing.expectf(t, strings.contains(text, "Burning_Hands -> e2.1\n"), "%s", text) // one target, not "+1 more"
}

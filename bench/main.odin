/*
Benchmarks for Arbiter, with a regression check against a saved baseline.

	build bench                      run everything, compare with bench/baseline.txt if present
	build bench --save               run and overwrite bench/baseline.txt
	build bench --filter vm_         run only benchmarks whose name contains "vm_"
	build bench --tolerance 10       flag changes above 10% (default 15)
	build bench --repeat 5           run the suite 5 times: median of the runs, and their spread
	build bench --raw out.txt        append every result to out.txt (`name ns` lines), quietly
	build bench --compare a.txt b.txt   compare two raw files (see `build ab`)
	old_bench | build bench --collect a.txt   append the results table read from stdin to a raw
	                                           file (any version of this harness prints one)
	build ab [ref] [--rounds N] [--layouts N] [--filter x]   A/B against a git ref (default HEAD), interleaved, pooled over layouts

Timings use `core:time` stopwatches: each result is the median of several samples, each
sample calibrated to take at least SAMPLE_MS. Numbers are only comparable on the same machine
and build flags, so the baseline file is local and machine-specific.

**Spread** is (max - min) / median over the runs of one benchmark. A difference between two
builds is only reported as a change when their run ranges do not overlap and the medians differ
by at least MIN_CHANGE percent; smaller non-overlapping differences are "small". Anything else
is within the noise of this machine, now. Calibration (perf-notes, Step 0): with 5 rounds the
same executable against itself flags about 1 benchmark in 31.
*/
package arbiter_bench

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import si "core:sys/info"
import "core:time"
import arb "../arbiter"
import gen "../tools/writ_gen"

BASELINE_PATH :: #directory + "/baseline.txt"
MIN_CHANGE    :: 3.0 // percent, for `--compare`
SAMPLES      :: 9
SAMPLE_MS     :: 20

// Formulas evaluated through the public API (`eval_formula`).
@(rodata)
FORMULA_BENCHES := [?][2]string {
	{"vm_const_load",   "Base"},
	{"vm_arith_chain",  "((1 + 2) * 3 - 4) / 2 + ((5 + 6) * 7 - 8) / 3 + ((9 + 10) * 11 - 12) / 4 + ((13 + 14) * 15 - 16) / 5"},
	{"vm_branchy",      "1 < 2 && 3 > 2 || false ? (4 >= 4 ? 10 : 20) : (true && !false ? 30 : 40)"},
	{"vm_builtins",     "clamp(max(1, 2, 3, 4) + min(5, 6, 7) - abs(-8), 0, 100) * max(1.5, 2.5)"},
	{"vm_d20",          "d20 + 5"},
	{"vm_advantage",    "max(d20, d20) + 5"},
	{"vm_range",        "range(1, 100)"},
	{"vm_dice_pool_100", "roll(dice(100, 6))"},
	{"vm_attack",       "max(d20, d20) + Bonus >= Armor ? roll(2d6) + Bonus : 0"},
	// The three constant benches above fold to one load since P12c; these keep measuring the
	// VM's arithmetic, branches and builtins on a value known only at run time (one draw).
	{"vm_arith_runtime",    "{\n    x := range(1, 1)\n    return ((x + 2) * 3 - 4) / 2 + ((x + 6) * 7 - 8) / 3 + ((x + 10) * 11 - 12) / 4 + ((x + 14) * 15 - 16) / 5\n}"},
	{"vm_branchy_runtime",  "{\n    x := range(1, 1)\n    return x < 2 && 3 > x || x > 5 ? (4 >= x ? 10 : 20) : (x == 1 && !(x > 3) ? 30 : 40)\n}"},
	{"vm_builtins_runtime", "{\n    x := range(1, 1)\n    return clamp(max(x, 2, 3, 4) + min(5, 6, x) - abs(-x), 0, 100) * max(x, 2.5)\n}"},
}

@(rodata)
SHARED_SOURCE := `
Base  :: const 10
Bonus :: const 5
Armor :: const 15
`

Result :: struct {
	name:      string,
	ns_per_op: f64,
	detail:    string,
}

sink: u64 // results are folded in here so the optimiser cannot drop the work
quiet: bool // --raw: no table while measuring

main :: proc() {
	save := false
	filter := ""
	raw := ""
	tolerance := 15.0
	repeat := 1
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--save":
			save = true
		case "--filter":
			i += 1
			filter = args[i] if i < len(args) else ""
		case "--tolerance":
			i += 1
			tolerance, _ = strconv.parse_f64(args[i] if i < len(args) else "15")
		case "--repeat":
			i += 1
			repeat, _ = strconv.parse_int(args[i] if i < len(args) else "1")
			repeat = max(repeat, 1)
		case "--raw":
			i += 1
			raw = args[i] if i < len(args) else ""
		case "--collect":
			if i + 1 >= len(args) {
				fmt.eprintln("--collect needs a raw file")
				os.exit(2)
			}
			os.exit(collect_table(args[i + 1]))
		case "--compare":
			if i + 2 >= len(args) {
				fmt.eprintln("--compare needs two raw files")
				os.exit(2)
			}
			os.exit(compare_raw(args[i + 1], args[i + 2]))
		case:
			fmt.eprintln("unknown argument:", args[i])
			os.exit(2)
		}
	}

	when ODIN_DEBUG {
		fmt.println("warning: debug build; numbers are not representative (use -o:speed)")
	}
	if raw != "" {
		quiet = true
		for _ in 0 ..< repeat {
			once := make([dynamic]Result, 0, 32, context.allocator)
			run_benchmarks(&once, filter, exact = false)
			append_raw(raw, once[:])
		}
		os.exit(0)
	}
	fmt.printfln("%-20s %12s  %s", "benchmark", "ns/op", "detail")

	results := make([dynamic]Result, 0, 32, context.allocator)
	if repeat == 1 {
		run_benchmarks(&results, filter, exact = false)
	} else {
		results = run_repeated(filter, repeat)
	}

	baseline := load_baseline()
	// A noisy machine can slow one sample run: re-measure apparent regressions and keep the
	// faster result, so only reproducible regressions are reported.
	for &r in results {
		if base, found := baseline[r.name]; found && repeat == 1 && (r.ns_per_op - base) / base * 100 > tolerance {
			fmt.printfln("re-measuring %s", r.name)
			again := make([dynamic]Result, 0, 1, context.allocator)
			run_benchmarks(&again, r.name, exact = true)
			if len(again) == 1 && again[0].ns_per_op < r.ns_per_op {
				r = again[0]
			}
		}
	}

	status := compare_with_baseline(results[:], baseline, tolerance)
	if save {
		save_baseline(results[:])
		fmt.println("baseline saved to", BASELINE_PATH)
		status = 0
	}
	fmt.println("(sink:", sink % 10, ")")
	os.exit(status)
}

// MARK: benchmarks

run_benchmarks :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	bench_formulas(results, filter, exact)
	bench_world(results, filter, exact)
	if matches("round_64", filter, exact) || matches("status_apply_remove", filter, exact) {
		bench_round(results, filter, exact)
	}
	if matches("clock_step_1k", filter, exact) || matches("every_dot_1k", filter, exact) {
		bench_clocks(results, filter, exact)
	}
	if matches("damage_event_2k", filter, exact) || matches("emit_no_listeners", filter, exact) || matches("dispatch_64_listeners", filter, exact) {
		bench_events(results, filter, exact)
	}
	if matches("use_ability_single", filter, exact) || matches("can_use_single", filter, exact) || matches("use_ability_area_8", filter, exact) {
		bench_abilities(results, filter, exact)
	}
	if matches("check_attack_roll", filter, exact) || matches("check_shot", filter, exact) {
		bench_checks(results, filter, exact)
	}
	if matches("use_ability_interactive", filter, exact) || matches("reaction_window", filter, exact) {
		bench_reactions(results, filter, exact)
	}
	if matches("preview_mean", filter, exact) || matches("query_abilities_8", filter, exact) {
		bench_preview(results, filter, exact)
	}
	if matches("preview_50", filter, exact) || matches("preview_tooltip_50", filter, exact) || matches("preview_probabilities_bolt", filter, exact) {
		bench_ai_turn(results, filter, exact)
	}
	for name in NATIVE_BENCHES {
		if matches(name, filter, exact) {
			bench_natives(results, filter, exact)
			break
		}
	}
	if matches("spawn_churn", filter, exact) || matches("serialize_round_trip", filter, exact) {
		bench_serialization(results, filter, exact)
	}
	if matches("save_world_2k", filter, exact) || matches("load_world_2k", filter, exact) {
		bench_save(results, filter, exact, 2000, {"save_world_2k", "load_world_2k"})
	}
	if matches("save_world_8", filter, exact) || matches("load_world_8", filter, exact) {
		bench_save(results, filter, exact, 8, {"save_world_8", "load_world_8"})
	}
	if matches("compile_5k_formulas", filter, exact) {
		bench_compile(results)
	}
	if matches("compile_5k_mixed", filter, exact) {
		bench_compile_mixed(results)
	}
}

// Save and load of a world: the d20 testbed, `count` goblins (its passives, half of them burning
// from one source), 8 of them in combat. Load includes its check of the whole save, the world's
// reset and the rebuild of every entity. With 8 goblins it shows what a load costs whatever the
// world's size (a search that loads a save per candidate move).
bench_save :: proc(results: ^[dynamic]Result, filter: string, exact: bool, count: int, names: [2]string) {
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	arb.init(sys, seed = 1)
	defer arb.destroy(sys)
	if !load_d20(sys) {
		os.exit(1)
	}
	goblin, _ := arb.lookup_template(sys, "testbed_d20::goblin")
	burning, _ := arb.lookup_status(sys, "testbed_d20::Burning")
	combatants: [8]arb.Entity
	for i in 0 ..< count {
		e, _ := arb.spawn(sys, goblin)
		if i < len(combatants) {
			combatants[i] = e
		}
		if i % 2 == 1 {
			arb.apply_status(sys, e, burning, combatants[0])
		}
	}
	for e, i in combatants {
		arb.set_order(sys, e, i32(i - len(combatants))) // the game's turn order
	}
	Save_Run :: struct {
		sys:  ^arb.System,
		buf:  []byte,
		size: int,
	}
	r := Save_Run{sys = sys, buf = make([]byte, arb.save_size(sys), context.allocator)}
	defer delete(r.buf, context.allocator)
	r.size, _ = arb.save_world(sys, r.buf)
	detail := fmt.tprintf("%d goblins (half burning), 8 in combat: %d bytes", count, r.size)
	if matches(names[0], filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Save_Run)(user)
			for _ in 0 ..< n {
				size, _ := arb.save_world(r.sys, r.buf)
				sink += u64(size)
			}
		}, &r, min_runs = 4)
		add_result(results, names[0], ns, detail)
	}
	if matches(names[1], filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Save_Run)(user)
			for _ in 0 ..< n {
				err := arb.load_world(r.sys, r.buf[:r.size])
				sink += u64(err)
			}
		}, &r, min_runs = 4)
		add_result(results, names[1], ns, detail)
	}
}

// Spawn churn and serialization: a world filled up to its budget (all but the churned entities),
// then per frame 500 spawns and 500 destroys of an entity with 4 passives (modifiers, tags,
// listeners); and serialize, unload, deserialize. Neither cost may depend on the world's size:
// compare with -define:ARBITER_MAX_ENTITIES=20480 (and the status, modifier, listener budgets ×10).
@(rodata)
CHURN_SOURCE := `
Stat :: pipeline { flat: sum, result = base + flat }
strength :: attribute { pipeline = Stat, base = 10 }
armor    :: attribute { pipeline = Stat, base = 10 }
hp       :: resource { max = 100 }
state    :: tag { a, b }
P1  :: passive { tags { state.a }, modifiers { strength.flat = 1 } }
Turn_Started :: event(entity: Entity)
P2  :: passive { modifiers { armor.flat = 2 }, on after Turn_Started when [ev.entity == owner] { modify($hp, 1) } }
P3  :: passive { live_modifiers { armor.flat = owner.strength / 2 } }
P4  :: passive { tags { state.b }, on Status_Removed when [ev.target == owner] { modify($hp, -1) } }
Hex :: status { on source_lost { modify(owner.hp, -1) } }
mob :: template { statuses { P1, P2, P3, P4 } }
`

CHURN_FRAME :: 500

bench_serialization :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	arb.init(sys, seed = 1)
	defer arb.destroy(sys)
	if !load(sys, CHURN_SOURCE) {
		os.exit(1)
	}
	Churn_Run :: struct {
		sys:    ^arb.System,
		mob:    arb.Template_Id,
		hex:    arb.Status_Id,
		frame:  [CHURN_FRAME]arb.Entity,
		e, src: arb.Entity,
		buf:    [4096]byte,
	}
	r := new(Churn_Run, context.allocator)
	defer free(r, context.allocator)
	r.sys = sys
	r.mob, _ = arb.lookup_template(sys, "bench::mob")
	r.hex, _ = arb.lookup_status(sys, "bench::Hex")
	background := arb.MAX_ENTITIES - CHURN_FRAME - 8
	for _ in 0 ..< background {
		arb.spawn(sys, r.mob)
	}
	world := fmt.tprintf("%d entities in the world", background)
	if matches("spawn_churn", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Churn_Run)(user)
			for _ in 0 ..< n {
				for &e in r.frame {
					e, _ = arb.spawn(r.sys, r.mob)
				}
				for e in r.frame {
					arb.destroy_entity(r.sys, e)
				}
			}
		}, r, min_runs = 4)
		add_result(results, "spawn_churn", ns, fmt.tprintf("one frame: %d spawns and destroys, 4 passives each; %s", CHURN_FRAME, world))
	}
	if matches("serialize_round_trip", filter, exact) {
		r.src, _ = arb.spawn(sys, r.mob)
		r.e, _ = arb.spawn(sys, r.mob)
		arb.apply_status(sys, r.e, r.hex, r.src)
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Churn_Run)(user)
			for _ in 0 ..< n {
				size, _ := arb.serialize_entity(r.sys, r.e, r.buf[:])
				arb.unload_entity(r.sys, r.e)
				r.e, _ = arb.deserialize_entity(r.sys, r.buf[:size])
			}
		}, r)
		add_result(results, "serialize_round_trip", ns, fmt.tprintf("serialize, unload, deserialize: 5 statuses (one from another entity); %s", world))
	}
}

matches :: proc(name, filter: string, exact: bool) -> bool {
	return filter == "" || (exact ? name == filter : strings.contains(name, filter))
}

bench_formulas :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	b := strings.builder_make(context.allocator)
	strings.write_string(&b, SHARED_SOURCE)
	for f in FORMULA_BENCHES {
		fmt.sbprintf(&b, "%s :: formula %s\n", f[0], f[1])
	}

	sys := new(arb.System, context.allocator)
	arb.init(sys, seed = 1)
	if !load(sys, strings.to_string(b)) {
		os.exit(1)
	}

	for f in FORMULA_BENCHES {
		name := f[0]
		if !matches(name, filter, exact) {
			continue
		}
		id, _ := arb.lookup_formula(sys, fmt.tprintf("bench::%s", name))

		before := sys.vm.stats
		ns := measure(proc(user: rawptr, n: int) {
			s := (^Formula_Run)(user)
			for _ in 0 ..< n {
				v, _ := arb.eval_formula(s.sys, s.id)
				sink += v.raw
			}
		}, &Formula_Run{sys, id})
		after := sys.vm.stats
		instr := f64(after.instructions - before.instructions) / f64(after.runs - before.runs)

		add_result(results, name, ns, fmt.aprintf("%.1f instr/op, %.2f ns/instr", instr, ns / instr, allocator = context.allocator))
	}

	arb.destroy(sys)
	free(sys, context.allocator)
}

Formula_Run :: struct {
	sys: ^arb.System,
	id:  arb.Formula_Id,
}

@(rodata)
WORLD_SOURCE := `
Stat :: pipeline {
    flat: sum
    percent: sum
    set: last
    result = has(set) ? set : (base + flat) * (100 + percent) / 100
}
dexterity :: attribute { pipeline = Stat, base = 10, min = 1, max = 30 }
dex_mod   :: attribute { pipeline = Stat, derived = (self.dexterity - 10) / 2 }
armor     :: attribute { pipeline = Stat, derived = 10 + self.dex_mod }
max_hp    :: attribute { pipeline = Stat, base = 20, min = 1 }
hp        :: resource { max = self.max_hp }
action    :: resource { max = 1 }
size      :: tag { small, medium }
goblin    :: template { tags { size.small }, attributes { dexterity = 14, max_hp = 7 } }
pool      :: resource { max = 1000000000 }

Leaf :: effect(t: Entity) { }
calls_8 :: effect(t: Entity) {
    Leaf(t)
    Leaf(t)
    Leaf(t)
    Leaf(t)
    Leaf(t)
    Leaf(t)
    Leaf(t)
    Leaf(t)
}
deal :: effect(target: Entity, amount: Number) {
    final := max(amount - target.armor / 5, 1)
    modify(target.pool, -final)
}
`

World_Run :: struct {
	sys:            ^arb.System,
	e:              arb.Entity, // 30 modifiers on dexterity
	bare:           arb.Entity, // no modifiers
	dex, armor:     arb.Attribute_Id,
	four:           [4]arb.Attribute_Id, // dexterity, dex_mod, armor, max_hp
	goblin:         arb.Template_Id,
	toggle:         i64,
	leaf, calls_8, deal: arb.Effect_Id,
}

// Attribute reads, recomputes and entity churn (architecture §15 targets).
bench_world :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	arb.init(sys, seed = 1)
	defer arb.destroy(sys)
	if !load(sys, WORLD_SOURCE) {
		os.exit(1)
	}
	w := World_Run{sys = sys}
	w.dex, _ = arb.lookup_attribute(sys, "bench::dexterity")
	w.armor, _ = arb.lookup_attribute(sys, "bench::armor")
	for name, i in ([4]string{"dexterity", "dex_mod", "armor", "max_hp"}) {
		w.four[i], _ = arb.lookup_attribute(sys, fmt.tprintf("bench::%s", name))
	}
	w.goblin, _ = arb.lookup_template(sys, "bench::goblin")
	w.leaf, _ = arb.lookup_effect(sys, "bench::Leaf")
	w.calls_8, _ = arb.lookup_effect(sys, "bench::calls_8")
	w.deal, _ = arb.lookup_effect(sys, "bench::deal")
	w.e, _ = arb.spawn(sys, w.goblin)
	flat, _ := arb.lookup_bucket(sys, w.dex, "flat")
	for i in 0 ..< 30 {
		arb.add_modifier(sys, w.e, w.dex, flat, arb.num(i64(i % 3) - 1))
	}
	w.bare, _ = arb.spawn(sys, w.goblin)
	arb.settle(sys)

	Bench :: struct {
		name: string,
		run:  proc(user: rawptr, n: int),
	}
	benches := [?]Bench{
		{"attr_get_clean", proc(user: rawptr, n: int) {
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				sink += u64(arb.get(w.sys, w.e, w.armor).i)
			}
		}},
		{"attr_get_4", proc(user: rawptr, n: int) {
			// Four clean attributes of one entity, one get each: compare attr_get_many_4.
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				for a in w.four {
					sink += u64(arb.get(w.sys, w.e, a).i)
				}
			}
		}},
		{"attr_get_many_4", proc(user: rawptr, n: int) {
			// The same four in one get_many: one handle check.
			w := (^World_Run)(user)
			out: [4]arb.Number
			for _ in 0 ..< n {
				arb.get_many(w.sys, w.e, w.four[:], out[:])
				for v in out {
					sink += u64(v.i)
				}
			}
		}},
		{"attr_recompute_30mods", proc(user: rawptr, n: int) {
			// set_base (logged) marks dexterity dirty; get folds its 30 modifiers.
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				w.toggle ~= 1
				arb.set_base(w.sys, w.e, w.dex, arb.num(14 + w.toggle))
				sink += u64(arb.get(w.sys, w.e, w.dex).i)
			}
		}},
		{"attr_chain_3_dirty", proc(user: rawptr, n: int) {
			// dexterity → dex_mod → armor, all recomputed by one read of armor.
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				w.toggle ~= 1
				arb.set_base(w.sys, w.e, w.dex, arb.num(14 + w.toggle * 2))
				sink += u64(arb.get(w.sys, w.e, w.armor).i)
			}
		}},
		// The parts of attr_chain_3_dirty, to see where the time goes.
		{"attr_set_base", proc(user: rawptr, n: int) {
			// Only the write: rounding, log record, dirty marking of dexterity and its dependents.
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				w.toggle ~= 1
				arb.set_base(w.sys, w.e, w.dex, arb.num(14 + w.toggle))
			}
		}},
		{"attr_recompute_0mods", proc(user: rawptr, n: int) {
			// set_base + one recompute with no modifiers: the fixed cost of a recompute.
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				w.toggle ~= 1
				arb.set_base(w.sys, w.bare, w.dex, arb.num(14 + w.toggle))
				sink += u64(arb.get(w.sys, w.bare, w.dex).i)
			}
		}},
		{"attr_chain_3_0mods", proc(user: rawptr, n: int) {
			// The 3-attribute chain without modifiers: recompute overhead x3.
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				w.toggle ~= 1
				arb.set_base(w.sys, w.bare, w.dex, arb.num(14 + w.toggle * 2))
				sink += u64(arb.get(w.sys, w.bare, w.armor).i)
			}
		}},
		{"effect_empty", proc(user: rawptr, n: int) {
			// run_effect overhead: argument checks, one VM run of an empty proc.
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				arb.run_effect(w.sys, w.leaf, arb.arg(w.e))
			}
		}},
		{"vm_call_8", proc(user: rawptr, n: int) {
			// One run_effect making 8 calls: (this - effect_empty) / 8 = cost per call.
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				arb.run_effect(w.sys, w.calls_8, arb.arg(w.e))
			}
		}},
		{"effect_deal_damage", proc(user: rawptr, n: int) {
			// Reads armor (clean), computes, writes a resource (clamp + log record).
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				arb.run_effect(w.sys, w.deal, arb.arg(w.e), arb.arg(arb.num(5)))
			}
		}},
		{"spawn_destroy", proc(user: rawptr, n: int) {
			w := (^World_Run)(user)
			for _ in 0 ..< n {
				e, _ := arb.spawn(w.sys, w.goblin)
				arb.destroy_entity(w.sys, e)
			}
		}},
	}
	for b in benches {
		if matches(b.name, filter, exact) {
			add_result(results, b.name, measure(b.run, &w), "")
		}
	}
}

// A combat round: 64 combatants with 8 statuses each (snapshot and live modifiers, turn
// listeners, counted durations), long enough to stay in a steady state. The game's turn loop
// emits each combatant's turn start and end, then the round's end.
@(rodata)
ROUND_SOURCE := `
Stat :: pipeline { flat: sum, percent: sum, result = (base + flat) * (100 + percent) / 100 }
strength :: attribute { pipeline = Stat, base = 10 }
armor    :: attribute { pipeline = Stat, base = 10 }
speed    :: attribute { pipeline = Stat, base = 9, precision = .Fractional }
level    :: attribute { pipeline = Stat, base = 3 }
hp       :: resource { max = 1000000000 }
state    :: tag { a, b, c, d }
Turn_Started :: event(entity: Entity)
Turn_Ended   :: event(entity: Entity)
Round_Ended  :: event()
Game_Time    :: clock
Long     :: const 1000000
S1 :: status { duration = Long per Round_Ended, tags { state.a }, modifiers { strength.flat = 1 } }
S2 :: status { duration = Long per Round_Ended, tags { state.b }, modifiers { armor.flat = 2 } }
S3 :: status { duration = Long per Turn_Ended(owner), modifiers { armor.percent = 10 } }
S4 :: status { duration = Long per Turn_Ended(owner), modifiers { strength.percent = -5 * stacks } }
S5 :: status { duration = Long per Round_Ended, live_modifiers { speed.percent = self.level * 2 } }
S6 :: status { duration = Long per Round_Ended, tags { state.c }, live_modifiers { armor.flat = self.strength / 4 } }
S7 :: status {
    duration = Long per Turn_Ended(owner)
    on after Turn_Started when [ev.entity == owner] {
        modify(owner.hp, -1)
    }
}
S8 :: status {
    duration = Long per Turn_Ended(owner)
    tags { state.d }
    on after Turn_Ended when [ev.entity == owner] {
        modify(owner.hp, 1)
    }
}
// Real time: long timed statuses, short ones, and a damage over time each second.
Lasting :: status { duration = Long of Game_Time }
Brief   :: status { duration = 1 of Game_Time }
Dot     :: status {
    every 1 of Game_Time {
        modify(owner.hp, -1)
    }
}
`

// One damage event in a world of 2,000 entities that all carry a resistance passive (a subject
// listener: `when ev.target == owner`) plus an after-listener: dispatch only visits the target's.
@(rodata)
EVENTS_SOURCE := `
Stat :: pipeline { flat: sum, result = base + flat }
armor :: attribute { pipeline = Stat, base = 10 }
hp :: resource { max = 1000000000 }
damage :: tag { fire, cold }
Damaged :: event(target: Entity, kind: Tag) [amount]
Quiet :: event(target: Entity) [amount]
Resist :: passive {
    on before Damaged when [ev.target == owner && ev.kind == damage.fire] {
        ev.amount = floor(ev.amount / 2)
    }
}
Flinch :: passive {
    on after Damaged when [ev.target == owner && ev.amount > 100] {
        modify(owner.hp, 1)
    }
}
hit :: effect(target: Entity, amount: Number) {
    emit Damaged(target = target, kind = damage.fire) [amount = amount] {
        modify(target.hp, -ev.amount)
    }
}
hit_quiet :: effect(target: Entity, amount: Number) {
    emit Quiet(target = target) [amount = amount] {
        modify(target.hp, -ev.amount)
    }
}
Ping :: event(source: Entity)
Aura :: passive {
    on after Ping { }
}
ping :: effect(source: Entity) {
    emit Ping(source = source)
}
`

bench_events :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	arb.init(sys, seed = 1)
	defer arb.destroy(sys)
	if !load(sys, EVENTS_SOURCE) {
		os.exit(1)
	}
	Event_Run :: struct {
		sys:    ^arb.System,
		hit:    arb.Effect_Id,
		quiet:  arb.Effect_Id,
		ping:   arb.Effect_Id,
		target: arb.Entity,
	}
	r := Event_Run{sys = sys}
	r.hit, _ = arb.lookup_effect(sys, "bench::hit")
	r.quiet, _ = arb.lookup_effect(sys, "bench::hit_quiet")
	r.ping, _ = arb.lookup_effect(sys, "bench::ping")
	resist, _ := arb.lookup_status(sys, "bench::Resist")
	flinch, _ := arb.lookup_status(sys, "bench::Flinch")
	for i in 0 ..< 2000 {
		e, _ := arb.spawn(sys)
		arb.apply_status(sys, e, resist)
		arb.apply_status(sys, e, flinch)
		if i == 1000 {
			r.target = e
		}
	}
	if matches("damage_event_2k", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Event_Run)(user)
			for _ in 0 ..< n {
				arb.run_effect(r.sys, r.hit, arb.arg(r.target), arb.arg(arb.num(1)))
			}
		}, &r)
		add_result(results, "damage_event_2k", ns, "emit, 2 subject listeners of 4,000, body, after")
	}
	if matches("emit_no_listeners", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Event_Run)(user)
			for _ in 0 ..< n {
				arb.run_effect(r.sys, r.quiet, arb.arg(r.target), arb.arg(arb.num(1)))
			}
		}, &r)
		add_result(results, "emit_no_listeners", ns, "the same effect on an event nobody listens to")
	}
	if matches("dispatch_64_listeners", filter, exact) {
		// 64 more entities, each with a listener that runs (empty body) on every Ping: the
		// per-listener cost of a dispatch, mostly vm_run's.
		aura, _ := arb.lookup_status(sys, "bench::Aura")
		for _ in 0 ..< 64 {
			e, _ := arb.spawn(sys)
			arb.apply_status(sys, e, aura)
		}
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Event_Run)(user)
			for _ in 0 ..< n {
				arb.run_effect(r.sys, r.ping, arb.arg(r.target))
			}
		}, &r)
		add_result(results, "dispatch_64_listeners", ns, "emit to 64 global listeners that all run (empty bodies)")
	}
}

// Abilities: a single-target bolt (range and sight through callbacks) and an area hitting 8 of
// 2,000 entities (the game's query_area answers; here it returns a fixed set).
@(rodata)
ABILITY_SOURCE := `
Stat :: pipeline { flat: sum, result = base + flat }
armor :: attribute { pipeline = Stat, base = 10 }
hp :: resource { max = 1000000000 }
action :: resource { max = 1000000000 }
fire :: tag { }
Sphere :: area(radius)
Bolt :: ability {
    cost    { action = 1 }
    target  = single(range = 18)
    filter  = target != caster && target.hp > 0
    resolve {
        modify(target.hp, -(roll(1d10) - target.armor / 5))
    }
}
Blast :: ability {
    cost    { action = 1 }
    target  = Sphere(radius = 4, range = 20)
    filter  = target != caster
    resolve {
        for t in targets {
            modify(t.hp, -roll(2d6))
        }
    }
}
`

Bench_World :: struct {
	area: [8]arb.Entity,
}

bench_abilities :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	world := new(Bench_World, context.allocator)
	defer free(world, context.allocator)
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	callbacks := arb.World_Callbacks{
		user           = world,
		distance       = proc(user: rawptr, a, b: arb.Spot, measure: arb.Tag_Id) -> arb.Number { return arb.num(a.entity != {} && b.entity != {} ? 5 : 10) },
		line_of_sight  = proc(user: rawptr, a, b: arb.Spot, kind: arb.Tag_Id) -> bool { return true },
		query_area     = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int {
			w := (^Bench_World)(user)
			return copy(out, w.area[:])
		},
	}
	arb.init(sys, callbacks, seed = 1)
	defer arb.destroy(sys)
	if !load(sys, ABILITY_SOURCE) {
		os.exit(1)
	}
	Ability_Run :: struct {
		sys:     ^arb.System,
		bolt:    arb.Ability_Id,
		blast:   arb.Ability_Id,
		caster:  arb.Entity,
		target:  arb.Entity,
		targets: [1]arb.Entity,
	}
	r := Ability_Run{sys = sys}
	r.bolt, _ = arb.lookup_ability(sys, "bench::Bolt")
	r.blast, _ = arb.lookup_ability(sys, "bench::Blast")
	for i in 0 ..< 2000 {
		e, _ := arb.spawn(sys)
		switch {
		case i == 0:            r.caster = e
		case i == 1:            r.target = e
		case i % 250 == 7:      world.area[i / 250] = e
		}
	}
	r.targets[0] = r.target
	if matches("can_use_single", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Ability_Run)(user)
			for _ in 0 ..< n {
				ok, _ := arb.can_use(r.sys, r.caster, r.bolt, {entities = r.targets[:]})
				sink += u64(ok)
			}
		}, &r)
		add_result(results, "can_use_single", ns, "targets, range and sight callbacks, filter, cost")
	}
	if matches("use_ability_single", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Ability_Run)(user)
			for _ in 0 ..< n {
				arb.use_ability(r.sys, r.caster, r.bolt, {entities = r.targets[:]})
			}
		}, &r)
		add_result(results, "use_ability_single", ns, "checks, cost, Ability_Used, resolve, log, cue")
	}
	if matches("use_ability_area_8", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Ability_Run)(user)
			for _ in 0 ..< n {
				arb.use_ability(r.sys, r.caster, r.blast, {place = 12})
			}
		}, &r)
		add_result(results, "use_ability_area_8", ns, "query_area (8 found), spawn-order sort, filter each, resolve over 8")
	}
}

// Checks: a d20 attack roll with two before-listeners (a rolled bonus, advantage) and a
// percentage shot; each with its scope, draws, results and outcome logged.
@(rodata)
CHECK_SOURCE := `
Stat :: pipeline { flat: sum, result = base + flat }
armor :: attribute { pipeline = Stat, base = 14 }
Attack_Roll :: check<attacker, defender> [advantage, bonus] -> (natural, total) {
    natural := advantage > 0 ? max(d20, d20) : d20
    total   := natural + 5 + bonus
    #Crit [natural == 20]
    #Hit  [total >= defender.armor]
    #Miss
}
Shot :: check<shooter>(p) [chance] {
    #Hit [chance((p + chance) / 100)]
    #Miss
}
Blessed :: status { on before Attack_Roll when [ev.attacker == owner] { ev.bonus += roll(1d4) } }
Flanking :: status { on before Attack_Roll when [ev.attacker == owner] { ev.advantage += 1 } }
attack :: effect(a: Entity, b: Entity) {
    Attack_Roll<a, b>() {
    #Crit, #Hit:
    #Miss:
    }
}
shoot :: effect(a: Entity) {
    r := Shot<a>(65)
}
`

bench_checks :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	arb.init(sys, seed = 1)
	defer arb.destroy(sys)
	if !load(sys, CHECK_SOURCE) {
		os.exit(1)
	}
	Check_Run :: struct {
		sys:    ^arb.System,
		attack: arb.Effect_Id,
		shoot:  arb.Effect_Id,
		a, b:   arb.Entity,
	}
	r := Check_Run{sys = sys}
	r.attack, _ = arb.lookup_effect(sys, "bench::attack")
	r.shoot, _ = arb.lookup_effect(sys, "bench::shoot")
	r.a, _ = arb.spawn(sys)
	r.b, _ = arb.spawn(sys)
	blessed, _ := arb.lookup_status(sys, "bench::Blessed")
	flanking, _ := arb.lookup_status(sys, "bench::Flanking")
	arb.apply_status(sys, r.a, blessed)
	arb.apply_status(sys, r.a, flanking)
	if matches("check_attack_roll", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Check_Run)(user)
			for _ in 0 ..< n {
				arb.run_effect(r.sys, r.attack, arb.arg(r.a), arb.arg(r.b))
			}
		}, &r)
		add_result(results, "check_attack_roll", ns, "2 before-listeners (1d4 bonus, advantage), 2d20 body, logged")
	}
	if matches("check_shot", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Check_Run)(user)
			for _ in 0 ..< n {
				arb.run_effect(r.sys, r.shoot, arb.arg(r.a))
			}
		}, &r)
		add_result(results, "check_shot", ns, "chance(p), no listeners, logged")
	}
}

// Reactions: one window answered by the callback, and the cost of interactive mode (a thread
// handoff per action) on an ability use that asks nothing.
@(rodata)
REACTION_SOURCE := `
Hit :: event(target: Entity) [amount]
Guard :: status { react before Hit when [ev.target == owner] { ev.amount -= 1 } }
hit :: effect(t: Entity) { emit Hit(t) [5] }
`

bench_reactions :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	if matches("reaction_window", filter, exact) {
		sys := new(arb.System, context.allocator)
		defer free(sys, context.allocator)
		arb.init(sys, {decide = proc(user: rawptr, d: ^arb.Decision) -> bool { return true }}, seed = 1)
		defer arb.destroy(sys)
		if !load(sys, REACTION_SOURCE) {
			os.exit(1)
		}
		Window_Run :: struct {
			sys:    ^arb.System,
			hit:    arb.Effect_Id,
			target: arb.Entity,
		}
		r := Window_Run{sys = sys}
		r.hit, _ = arb.lookup_effect(sys, "bench::hit")
		r.target, _ = arb.spawn(sys)
		guard, _ := arb.lookup_status(sys, "bench::Guard")
		arb.apply_status(sys, r.target, guard)
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Window_Run)(user)
			for _ in 0 ..< n {
				arb.run_effect(r.sys, r.hit, arb.arg(r.target))
			}
		}, &r)
		add_result(results, "reaction_window", ns, "emit, 1 reaction asked (callback yes), field change logged")
	}
	if matches("use_ability_interactive", filter, exact) {
		sys := new(arb.System, context.allocator)
		defer free(sys, context.allocator)
		arb.init(sys, {distance = proc(user: rawptr, a, b: arb.Spot, measure: arb.Tag_Id) -> arb.Number { return arb.num(5) }}, seed = 1)
		defer arb.destroy(sys)
		if !load(sys, ABILITY_SOURCE) {
			os.exit(1)
		}
		Use_Run :: struct {
			sys:     ^arb.System,
			bolt:    arb.Ability_Id,
			caster:  arb.Entity,
			targets: [1]arb.Entity,
		}
		r := Use_Run{sys = sys}
		r.bolt, _ = arb.lookup_ability(sys, "bench::Bolt")
		r.caster, _ = arb.spawn(sys)
		r.targets[0], _ = arb.spawn(sys)
		arb.begin_interactive(sys)
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Use_Run)(user)
			for _ in 0 ..< n {
				arb.use_ability(r.sys, r.caster, r.bolt, {entities = r.targets[:]})
			}
		}, &r)
		add_result(results, "use_ability_interactive", ns, "use_ability_single on the worker thread: 2 semaphore handoffs")
	}
}

// Previews and queries: a mean-dice preview of an attack-roll bolt with two before-listeners on
// the check, and the abilities of an entity that has eight.
@(rodata)
PREVIEW_SOURCE := `
Stat :: pipeline { flat: sum, result = base + flat }
armor  :: attribute { pipeline = Stat, base = 14 }
hp     :: resource { max = 100 }
action :: resource { max = 1 }
Attack_Roll :: check<attacker, defender> [advantage, bonus] -> (natural, total) {
    natural := advantage > 0 ? max(d20, d20) : d20
    total   := natural + 5 + bonus
    #Crit [natural == 20]
    #Hit  [total >= defender.armor]
    #Miss
}
Blessed :: status { on before Attack_Roll when [ev.attacker == owner] { ev.bonus += roll(1d4) } }
Flanking :: status { on before Attack_Roll when [ev.attacker == owner] { ev.advantage += 1 } }
Bolt :: ability {
    cost   { action = 1 }
    target = single(range = 18)
    filter = target != caster && target.hp > 0
    resolve {
        Attack_Roll<caster, target>() {
        #Crit:
            modify(target.hp, -roll(2d10))
        #Hit:
            modify(target.hp, -roll(1d10))
        #Miss:
        }
    }
}
Jab :: ability {
    cost     { action = 1 }
    target   = single(range = 2)
    requires = caster.hp > 0
    resolve { modify(target.hp, -1) }
}
Rest :: ability {
    target   = self
    requires = caster.hp < 100
    resolve { modify(caster.hp, 5) }
}
A3 :: ability { cost { action = 1 }, target = single(range = 18), resolve { modify(target.hp, -2) } }
A4 :: ability { cost { action = 1 }, target = single(range = 18), resolve { modify(target.hp, -3) } }
A5 :: ability { cost { action = 1 }, target = single(range = 18), resolve { modify(target.hp, -4) } }
A6 :: ability { cost { action = 1 }, target = single(range = 18), resolve { modify(target.hp, -5) } }
A7 :: ability { cost { action = 1 }, target = self, resolve { modify(caster.hp, 1) } }
hero :: template { abilities { Bolt, Jab, Rest, A3, A4, A5, A6, A7 } }
`

bench_preview :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	arb.init(sys, {distance = proc(user: rawptr, a, b: arb.Spot, measure: arb.Tag_Id) -> arb.Number { return arb.num(5) }}, seed = 1)
	defer arb.destroy(sys)
	if !load(sys, PREVIEW_SOURCE) {
		os.exit(1)
	}
	Preview_Run :: struct {
		sys:     ^arb.System,
		bolt:    arb.Ability_Id,
		caster:  arb.Entity,
		targets: [1]arb.Entity,
		usable:  [8]arb.Usable_Ability,
	}
	r := new(Preview_Run, context.allocator)
	defer free(r, context.allocator)
	r.sys = sys
	r.bolt, _ = arb.lookup_ability(sys, "bench::Bolt")
	hero, _ := arb.lookup_template(sys, "bench::hero")
	r.caster, _ = arb.spawn(sys, hero)
	r.targets[0], _ = arb.spawn(sys, hero)
	blessed, _ := arb.lookup_status(sys, "bench::Blessed")
	flanking, _ := arb.lookup_status(sys, "bench::Flanking")
	arb.apply_status(sys, r.caster, blessed)
	arb.apply_status(sys, r.caster, flanking)
	if matches("preview_mean", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Preview_Run)(user)
			for _ in 0 ..< n {
				p := arb.preview_ability(r.sys, r.caster, r.bolt, {entities = r.targets[:]})
				sink += u64(p.n_deltas)
			}
		}, r)
		add_result(results, "preview_mean", ns, "preview_ability, mean dice: attack roll with 2 before-listeners, rollback")
	}
	if matches("query_abilities_8", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Preview_Run)(user)
			for _ in 0 ..< n {
				k, _ := arb.query_abilities(r.sys, r.caster, r.usable[:])
				sink += u64(k)
			}
		}, r)
		add_result(results, "query_abilities_8", ns, "8 abilities: caster, requires and costs each, no targets")
	}
}

// The d20 testbed, built into the executable.
D20_FILES := #load_directory("../content/testbed_d20")

load_d20 :: proc(sys: ^arb.System) -> bool {
	provider := arb.File_Provider{
		list_files = proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
			paths := make([dynamic]string, 0, len(D20_FILES), allocator)
			for f in D20_FILES {
				if strings.has_suffix(f.name, ".writ") {
					append(&paths, strings.concatenate({"testbed_d20/", f.name}, allocator))
				}
			}
			return paths[:], module == "testbed_d20"
		},
		read_file = proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
			for f in D20_FILES {
				if strings.concatenate({"testbed_d20/", f.name}, context.temp_allocator) == path {
					return slice.clone(f.data, allocator), true
				}
			}
			return nil, false
		},
	}
	result := arb.load_content(sys, provider, {"testbed_d20"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	for d in result.diagnostics {
		arb.write_diagnostic(os.to_stream(os.stderr), d)
	}
	return result.ok
}

// An AI turn in the d20 fight: the wizard and the fighter against three goblins and a troll.
// Every option is previewed at mean dice (50 previews, cycling through the options), then the
// best five get probability previews.
AI_Bench :: struct {
	sys:      ^arb.System,
	pos:      [64][3]f32, // by entity slot; place p is entity slot p's position
	sphere:   arb.Area_Id,
	party:    [2]arb.Entity,
	foes:     [4]arb.Entity,
	hp:       arb.Resource_Id,
	result:   ^arb.Probability_Result,
	bolt:     arb.Ability_Id,
	options:  [64]AI_Option,
	n:        int,
}

AI_Option :: struct {
	caster:  arb.Entity,
	ability: arb.Ability_Id,
	target:  [1]arb.Entity,
	n:       int,
	place:   arb.Place,
	score:   f64,
}

// A spot's position: an entity's, or a place (an entity slot).
bench_pos :: proc(b: ^AI_Bench, s: arb.Spot) -> [3]f32 {
	return b.pos[s.entity.idx] if s.entity != {} else b.pos[s.place]
}

bench_ai_turn :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	b := new(AI_Bench, context.allocator)
	defer free(b, context.allocator)
	b.result = new(arb.Probability_Result, context.allocator)
	defer free(b.result, context.allocator)
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	b.sys = sys
	callbacks := arb.World_Callbacks{
		user = b,
		distance = proc(user: rawptr, x, y: arb.Spot, measure: arb.Tag_Id) -> arb.Number {
			b := (^AI_Bench)(user)
			p, q := bench_pos(b, x), bench_pos(b, y)
			return arb.num(i64(max(abs(p.x - q.x), abs(p.y - q.y))))
		},
		line_of_sight = proc(user: rawptr, x, y: arb.Spot, kind: arb.Tag_Id) -> bool { return true },
		candidate_entities = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Entity) -> int {
			b := (^AI_Bench)(user)
			n := copy(out, b.party[:])
			return n + copy(out[n:], b.foes[:])
		},
		query_area = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int {
			b := (^AI_Bench)(user)
			n := 0
			reach := arb.to_f32(q.params[0]) / (q.area == b.sphere ? 1 : 2) // a sphere's radius, half a cone's length
			c := b.pos[q.place]
			for e in b.foes {
				p := b.pos[e.idx]
				if n < len(out) && max(abs(p.x - c.x), abs(p.y - c.y)) <= reach {
					out[n] = e
					n += 1
				}
			}
			return n
		},
	}
	arb.init(sys, callbacks, seed = 1)
	defer arb.destroy(sys)
	if !load_d20(sys) {
		os.exit(1)
	}
	templ :: proc(sys: ^arb.System, name: string) -> arb.Template_Id {
		id, _ := arb.lookup_template(sys, name)
		return id
	}
	spawn_at :: proc(b: ^AI_Bench, name: string, x, y: f32) -> arb.Entity {
		e, _ := arb.spawn(b.sys, templ(b.sys, name))
		b.pos[e.idx] = {x, y, 0}
		return e
	}
	b.party = {spawn_at(b, "testbed_d20::wizard", 0, 0), spawn_at(b, "testbed_d20::fighter", 1, 0)}
	b.foes = {spawn_at(b, "testbed_d20::goblin", 2, 0), spawn_at(b, "testbed_d20::goblin", 2, 1),
	          spawn_at(b, "testbed_d20::goblin", 3, 1), spawn_at(b, "testbed_d20::troll", 6, 0)}
	b.hp, _ = arb.lookup_resource(sys, "testbed_d20::hp")
	b.bolt, _ = arb.lookup_ability(sys, "testbed_d20::Fire_Bolt")
	b.sphere, _ = arb.lookup_area(sys, "testbed_d20::Sphere")
	bless, _ := arb.lookup_status(sys, "testbed_d20::Bless")
	arb.apply_status(sys, b.party[0], bless, b.party[1])

	// The options: every usable ability of the party, on every valid target (areas: at each foe).
	for caster in b.party {
		usable: [16]arb.Usable_Ability
		k, _ := arb.query_abilities(sys, caster, usable[:])
		for u in usable[:k] {
			if u.fail.reason != .None || sys.defs.abilities[u.ability].params.count > 0 {
				continue
			}
			#partial switch sys.defs.abilities[u.ability].target {
			case .Self:
				b.options[b.n] = {caster = caster, ability = u.ability}
				b.n += 1
			case .Single, .Multi:
				opts: [16]arb.Target_Option
				m, _, _ := arb.query_targets(sys, caster, u.ability, opts[:])
				for o in opts[:m] {
					if o.fail.reason == .None && b.n < len(b.options) {
						b.options[b.n] = {caster = caster, ability = u.ability, target = {o.entity}, n = 1}
						b.n += 1
					}
				}
			case:
				for f in b.foes {
					if b.n < len(b.options) {
						b.options[b.n] = {caster = caster, ability = u.ability, place = arb.Place(f.idx)}
						b.n += 1
					}
				}
			}
		}
	}
	if matches("preview_tooltip_50", filter, exact) {
		// What UI tooltips run synchronously: the 50 mean-dice previews of preview_50 alone.
		ns := measure(proc(user: rawptr, n: int) {
			b := (^AI_Bench)(user)
			for _ in 0 ..< n {
				for i in 0 ..< 50 {
					o := &b.options[i % b.n]
					r := arb.preview_ability(b.sys, o.caster, o.ability, {entities = o.target[:o.n], place = o.place})
					sink += u64(r.n_deltas)
				}
			}
		}, b, min_runs = 2)
		add_result(results, "preview_tooltip_50", ns, "50 mean-dice previews of the d20 party's options (target 100 µs)")
	}
	if matches("preview_50", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			b := (^AI_Bench)(user)
			for _ in 0 ..< n {
				for i in 0 ..< 50 {
					o := &b.options[i % b.n]
					r := arb.preview_ability(b.sys, o.caster, o.ability, {entities = o.target[:o.n], place = o.place})
					o.score = 0
					for d in r.deltas[:r.n_deltas] {
						if d.kind == .Resource && d.id == u16(b.hp) {
							o.score += arb.to_f64(d.before) - arb.to_f64(d.after)
						}
					}
				}
				// The best five, exact.
				best: [5]int = -1
				for o, i in b.options[:b.n] {
					for j in 0 ..< 5 {
						if best[j] < 0 || o.score > b.options[best[j]].score {
							copy(best[j + 1:], best[j:4])
							best[j] = i
							break
						}
					}
				}
				for i in best {
					if i >= 0 {
						o := &b.options[i]
						arb.preview_probabilities(b.sys, b.result, {}, o.caster, o.ability, {entities = o.target[:o.n], place = o.place})
						sink += u64(b.result.leaves)
					}
				}
			}
		}, b, min_runs = 2)
		add_result(results, "preview_50", ns, "d20 AI thinking job: 50 mean-dice previews, then probabilities of the best 5 (target 10 ms)")
	}
	if matches("preview_probabilities_bolt", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			b := (^AI_Bench)(user)
			for _ in 0 ..< n {
				arb.preview_probabilities(b.sys, b.result, {}, b.party[0], b.bolt, {entities = b.foes[:1]})
				sink += u64(b.result.leaves)
			}
		}, b, min_runs = 4)
		add_result(results, "preview_probabilities_bolt", ns, "Fire_Bolt with Bless on a goblin, exact (every leaf)")
	}
}

// Native procedures: 100 calls per run (loop overhead included, compare with the DSL loops next
// to them), a native writing through the API, and a pure native in can_use.
@(rodata)
NATIVE_SOURCE := `
hp :: resource { max = 100 }
nop :: effect() { }
native_nop_x100 :: effect() {
    for i in 1 ..= 100 { @nop() }
}
effect_nop_x100 :: effect() {
    for i in 1 ..= 100 { nop() }
}
native_loop_x100 :: effect() {
    s := 0
    for i in 1 ..= 100 { s = i }
}
native_add4_x100 :: effect() {
    s := 0
    for i in 1 ..= 100 { s = @add4(i, i, i, i) }
}
dsl_add4_x100 :: effect() {
    s := 0
    for i in 1 ..= 100 { s = i + i + i + i }
}
native_touch :: effect(t: Entity) { @touch(t) }
dsl_touch :: effect(t: Entity) {
    modify(t.hp, -1)
    modify(t.hp, 1)
}
Poke :: ability {
    target = single(range = 0)
    filter = @healthy(target)
    resolve { }
}
Poke_Dsl :: ability {
    target = single(range = 0)
    filter = target.hp > 50
    resolve { }
}
`

bench_hp: arb.Resource_Id

NATIVE_BENCHES := [?]string{"native_loop_x100", "native_nop_x100", "effect_nop_x100", "native_add4_x100", "dsl_add4_x100",
	"native_touch", "dsl_touch", "native_pure_filter", "dsl_filter"}

bench_nop :: proc() {}
bench_add4 :: proc(a, b, c, d: arb.Number) -> arb.Number {
	return arb.number_add(arb.number_add(a, b), arb.number_add(c, d))
}
bench_touch :: proc(sys: ^arb.System, e: arb.Entity) {
	arb.resource_add(sys, e, bench_hp, arb.num(-1))
	arb.resource_add(sys, e, bench_hp, arb.num(1))
}
bench_healthy :: proc(sys: ^arb.System, e: arb.Entity) -> bool {
	return arb.resource_get(sys, e, bench_hp).i > arb.num(50).i
}

bench_natives :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	arb.init(sys, seed = 1)
	defer arb.destroy(sys)
	arb.register_native(sys, "nop", bench_nop)
	arb.register_native(sys, "add4", bench_add4)
	arb.register_native(sys, "touch", bench_touch)
	arb.register_native(sys, "healthy", bench_healthy, {.Pure})
	if !load(sys, NATIVE_SOURCE) {
		os.exit(1)
	}
	bench_hp, _ = arb.lookup_resource(sys, "bench::hp")
	Native_Run :: struct {
		sys:     ^arb.System,
		effect:  arb.Effect_Id,
		ability: arb.Ability_Id,
		target:  [1]arb.Entity,
	}
	r := Native_Run{sys = sys}
	r.target[0], _ = arb.spawn(sys)
	run_effect_bench :: proc(results: ^[dynamic]Result, r: ^Native_Run, name, detail: string, filter: string, exact: bool) {
		if !matches(name, filter, exact) {
			return
		}
		r.effect, _ = arb.lookup_effect(r.sys, strings.concatenate({"bench::", name}, context.temp_allocator))
		takes_target := arb.effect_param_count(r.sys, r.effect) == 1
		ns: f64
		if takes_target {
			ns = measure(proc(user: rawptr, n: int) {
				r := (^Native_Run)(user)
				for _ in 0 ..< n {
					arb.run_effect(r.sys, r.effect, arb.arg(r.target[0]))
				}
			}, r)
		} else {
			ns = measure(proc(user: rawptr, n: int) {
				r := (^Native_Run)(user)
				for _ in 0 ..< n {
					arb.run_effect(r.sys, r.effect)
				}
			}, r)
		}
		add_result(results, name, ns, detail)
	}
	run_effect_bench(results, &r, "native_loop_x100", "the 100-iteration loop alone: subtract it from the x100 benchmarks", filter, exact)
	run_effect_bench(results, &r, "native_nop_x100", "100 calls of @nop(): no arguments, no result", filter, exact)
	run_effect_bench(results, &r, "effect_nop_x100", "100 calls of an empty DSL effect, for comparison", filter, exact)
	run_effect_bench(results, &r, "native_add4_x100", "100 calls of @add4(i, i, i, i) -> Number", filter, exact)
	run_effect_bench(results, &r, "dsl_add4_x100", "the same sum in DSL code, for comparison", filter, exact)
	run_effect_bench(results, &r, "native_touch", "@touch(t): 2 resource writes through the API (logged, events)", filter, exact)
	run_effect_bench(results, &r, "dsl_touch", "the same 2 writes with modify(), for comparison", filter, exact)
	can_use_bench :: proc(results: ^[dynamic]Result, r: ^Native_Run, name, ability, detail: string, filter: string, exact: bool) {
		if !matches(name, filter, exact) {
			return
		}
		r.ability, _ = arb.lookup_ability(r.sys, ability)
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Native_Run)(user)
			for _ in 0 ..< n {
				ok, _ := arb.can_use(r.sys, r.target[0], r.ability, {entities = r.target[:]})
				sink += u64(ok)
			}
		}, r)
		add_result(results, name, ns, detail)
	}
	can_use_bench(results, &r, "native_pure_filter", "bench::Poke", "can_use with filter = @healthy(target) (.Pure: locked while it runs)", filter, exact)
	can_use_bench(results, &r, "dsl_filter", "bench::Poke_Dsl", "can_use with filter = target.hp > 50, for comparison", filter, exact)
}

bench_round :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	arb.init(sys, seed = 1)
	defer arb.destroy(sys)
	if !load(sys, ROUND_SOURCE) {
		os.exit(1)
	}
	Round_Run :: struct {
		sys:                       ^arb.System,
		statuses:                  [8]arb.Status_Id,
		target:                    arb.Entity,
		combatants:                [64]arb.Entity,
		started, ended, round_end: arb.Event_Id,
	}
	r := Round_Run{sys = sys}
	for &st, i in r.statuses {
		st, _ = arb.lookup_status(sys, fmt.tprintf("bench::S%d", i + 1))
	}
	r.started, _ = arb.lookup_event(sys, "bench::Turn_Started")
	r.ended, _ = arb.lookup_event(sys, "bench::Turn_Ended")
	r.round_end, _ = arb.lookup_event(sys, "bench::Round_Ended")
	for &e, i in r.combatants {
		e, _ = arb.spawn(sys)
		arb.set_order(sys, e, i32(i - 64))
		for st in r.statuses {
			arb.apply_status(sys, e, st)
		}
	}
	r.target, _ = arb.spawn(sys)

	if matches("round_64", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Round_Run)(user)
			for _ in 0 ..< n {
				for e in r.combatants {
					arb.emit_event(r.sys, r.started, arb.arg_entity(e))
					arb.emit_event(r.sys, r.ended, arb.arg_entity(e))
				}
				arb.emit_event(r.sys, r.round_end)
			}
		}, &r, min_runs = 4)
		add_result(results, "round_64", ns, fmt.aprintf("%.1f us per round (64 turns, 512 statuses)", ns / 1000, allocator = context.allocator))
	}
	if matches("status_apply_remove", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			// Apply and remove a status with tags and a modifier (S1).
			r := (^Round_Run)(user)
			for _ in 0 ..< n {
				arb.apply_status(r.sys, r.target, r.statuses[0])
				arb.remove_status(r.sys, r.target, r.statuses[0])
			}
		}, &r)
		add_result(results, "status_apply_remove", ns, "")
	}
}

// Real time: one clock with 1,000 timed statuses (a step where none expires; one where 10 do,
// re-applied each time), and 1,000 damage-over-time statuses ticking once per step.
bench_clocks :: proc(results: ^[dynamic]Result, filter: string, exact: bool) {
	sys := new(arb.System, context.allocator)
	defer free(sys, context.allocator)
	arb.init(sys, seed = 1)
	defer arb.destroy(sys)
	if !load(sys, ROUND_SOURCE) {
		os.exit(1)
	}
	Clock_Run :: struct {
		sys:         ^arb.System,
		clock:       arb.Clock_Id,
		brief:       arb.Status_Id,
		brief_on:    [10]arb.Entity,
	}
	r := Clock_Run{sys = sys}
	r.clock, _ = arb.lookup_clock(sys, "bench::Game_Time")
	r.brief, _ = arb.lookup_status(sys, "bench::Brief")
	lasting, _ := arb.lookup_status(sys, "bench::Lasting")
	dot, _ := arb.lookup_status(sys, "bench::Dot")
	for i in 0 ..< 1000 {
		e, _ := arb.spawn(sys)
		arb.apply_status(sys, e, lasting)
		if i < len(r.brief_on) {
			r.brief_on[i] = e
		}
	}
	if matches("clock_step_1k", filter, exact) {
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Clock_Run)(user)
			for _ in 0 ..< n {
				arb.advance_clock(r.sys, r.clock, arb.Number{i = 1})
			}
		}, &r)
		add_result(results, "clock_step_1k", ns, "1,000 timed statuses, nothing due")
		ns = measure(proc(user: rawptr, n: int) {
			r := (^Clock_Run)(user)
			for _ in 0 ..< n {
				for e in r.brief_on {
					arb.apply_status(r.sys, e, r.brief)
				}
				arb.advance_clock(r.sys, r.clock, arb.num(1))
			}
		}, &r)
		add_result(results, "clock_step_1k_10", ns, "10 of them expire (applied again each step)")
	}
	if matches("every_dot_1k", filter, exact) {
		for _ in 0 ..< 1000 {
			e, _ := arb.spawn(sys)
			arb.apply_status(sys, e, dot)
		}
		ns := measure(proc(user: rawptr, n: int) {
			r := (^Clock_Run)(user)
			for _ in 0 ..< n {
				arb.advance_clock(r.sys, r.clock, arb.num(1))
			}
		}, &r)
		add_result(results, "every_dot_1k", ns, fmt.aprintf("%.1f ns per tick (1,000 every blocks per step)", ns / 1000, allocator = context.allocator))
	}
}

// Load time of a base-game-sized content set: 5,000 generated definitions of every kind.
bench_compile_mixed :: proc(results: ^[dynamic]Result) {
	files := gen.generate(42, 5000, {}, context.allocator)
	bytes := 0
	for f in files {
		bytes += len(f.text)
	}
	sys := new(arb.System, context.allocator)
	arb.init(sys)
	Mixed_Run :: struct { sys: ^arb.System, files: []gen.File }
	provider :: proc(r: ^Mixed_Run) -> arb.File_Provider {
		return {
			user = r,
			list_files = proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
				r := (^Mixed_Run)(user)
				paths := make([dynamic]string, 0, len(r.files), allocator)
				for f in r.files {
					if strings.has_prefix(f.path, "gen/") {
						append(&paths, f.path)
					}
				}
				return paths[:], module == "gen"
			},
			read_file = proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
				for f in (^Mixed_Run)(user).files {
					if f.path == path {
						return slice.clone(transmute([]byte)f.text, allocator), true
					}
				}
				return nil, false
			},
		}
	}
	run := Mixed_Run{sys, files}
	ns := measure(proc(user: rawptr, n: int) {
		r := (^Mixed_Run)(user)
		for _ in 0 ..< n {
			result := arb.load_content(r.sys, provider(r), {"gen"}, context.allocator)
			defer arb.compile_result_destroy(result, context.allocator)
			if !result.ok {
				os.exit(1)
			}
		}
	}, &run, min_runs = 1)
	add_result(results, "compile_5k_mixed", ns, fmt.aprintf("%.2f ms per load (%d KiB of generated source, target 1 s)", ns / 1e6, bytes / 1024, allocator = context.allocator))
	arb.destroy(sys)
	free(sys, context.allocator)
}

// Load time: 5000 formulas and 1000 consts with realistic expressions.
bench_compile :: proc(results: ^[dynamic]Result) {
	b := strings.builder_make(context.allocator)
	for i in 0 ..< 1000 {
		fmt.sbprintf(&b, "C%d :: const %d + %d * 2\n", i, i, i % 7)
	}
	for i in 0 ..< 5000 {
		fmt.sbprintf(&b, "F%d :: formula max(d20, d20) + C%d >= %d ? roll(dice(2, 6)) + C%d : range(1, 4)\n", i, i % 1000, 10 + i % 10, (i * 7) % 1000)
	}
	source := strings.to_string(b)

	sys := new(arb.System, context.allocator)
	arb.init(sys)
	Compile_Run :: struct { sys: ^arb.System, source: string }
	ns := measure(proc(user: rawptr, n: int) {
		r := (^Compile_Run)(user)
		for _ in 0 ..< n {
			if !load(r.sys, r.source) {
				os.exit(1)
			}
		}
	}, &Compile_Run{sys, source}, min_runs = 1)
	add_result(results, "compile_5k_formulas", ns, fmt.aprintf("%.2f ms per load (%d KiB source)", ns / 1e6, len(source) / 1024, allocator = context.allocator))
	arb.destroy(sys)
	free(sys, context.allocator)
}

// MARK: harness

// Returns the median nanoseconds per operation over SAMPLES samples.
measure :: proc(run: proc(user: rawptr, n: int), user: rawptr, min_runs := 64) -> f64 {
	// Warm up, then find a batch size that takes at least SAMPLE_MS.
	run(user, min_runs)
	n := min_runs
	for {
		sw: time.Stopwatch
		time.stopwatch_start(&sw)
		run(user, n)
		time.stopwatch_stop(&sw)
		if time.duration_milliseconds(time.stopwatch_duration(sw)) >= SAMPLE_MS || n >= 1 << 30 {
			break
		}
		n *= 2
	}

	samples: [SAMPLES]f64
	for &s in samples {
		sw: time.Stopwatch
		time.stopwatch_start(&sw)
		run(user, n)
		time.stopwatch_stop(&sw)
		s = f64(time.duration_nanoseconds(time.stopwatch_duration(sw))) / f64(n)
	}
	slice.sort(samples[:])
	return samples[SAMPLES / 2]
}

add_result :: proc(results: ^[dynamic]Result, name: string, ns: f64, detail: string) {
	append(results, Result{name, ns, detail})
	if !quiet {
		fmt.printfln("%-20s %12.2f  %s", name, ns, detail)
	}
}

// MARK: repeated runs and A/B

// The suite `n` times; each result is the median of its runs. Prints the spread.
run_repeated :: proc(filter: string, n: int) -> [dynamic]Result {
	quiet = true
	runs := make([dynamic][dynamic]Result, 0, n, context.allocator)
	for i in 0 ..< n {
		fmt.eprintf("\rrun %d/%d", i + 1, n)
		once := make([dynamic]Result, 0, 32, context.allocator)
		run_benchmarks(&once, filter, exact = false)
		append(&runs, once)
	}
	fmt.eprintln()
	quiet = false
	results := make([dynamic]Result, 0, 32, context.allocator)
	values := make([]f64, n, context.allocator)
	for r, j in runs[0] {
		for run, i in runs {
			values[i] = run[j].ns_per_op
		}
		s := summarize(values)
		append(&results, Result{r.name, s.median, r.detail})
		fmt.printfln("%-24s %12.2f  spread %5.1f%%  %s", r.name, s.median, s.spread, r.detail)
	}
	return results
}

Summary :: struct {
	median, lo, hi, spread: f64, // spread: (hi - lo) / median, in percent
}

summarize :: proc(values: []f64) -> (s: Summary) {
	sorted := slice.clone(values, context.temp_allocator)
	slice.sort(sorted)
	n := len(sorted)
	s.median = n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
	s.lo, s.hi = sorted[0], sorted[n - 1]
	if s.median > 0 {
		s.spread = (s.hi - s.lo) / s.median * 100
	}
	return
}

append_raw :: proc(path: string, results: []Result) {
	b := strings.builder_make(context.temp_allocator)
	for r in results {
		fmt.sbprintf(&b, "%s %.3f\n", r.name, r.ns_per_op)
	}
	old, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	data := strings.concatenate({string(old), strings.to_string(b)}, context.temp_allocator)
	if err := os.write_entire_file(path, transmute([]byte)data); err != nil {
		fmt.eprintln("cannot write", path, err)
		os.exit(1)
	}
}

// The results table another build printed (`name ns detail` lines after the header, up to the
// first blank line), into raw file `path`.
collect_table :: proc(path: string) -> int {
	// A pipe has no size: read until it ends.
	buf := make([dynamic]byte, 0, 16 << 10, context.allocator)
	chunk: [4096]byte
	for {
		n, err := os.read(os.stdin, chunk[:])
		append(&buf, ..chunk[:n])
		if err != nil || n == 0 {
			break
		}
	}
	data := buf[:]
	results := make([dynamic]Result, 0, 32, context.allocator)
	text := string(data)
	in_table := false
	for line in strings.split_lines_iterator(&text) {
		fields := strings.fields(line, context.allocator) // `\r` counts as whitespace
		if !in_table {
			in_table = len(fields) >= 2 && fields[0] == "benchmark"
			continue
		}
		if len(fields) < 2 {
			break
		}
		if v, ok := strconv.parse_f64(fields[1]); ok {
			append(&results, Result{name = fields[0], ns_per_op = v})
		}
	}
	if len(results) == 0 {
		fmt.eprintln("no results table on stdin")
		return 1
	}
	append_raw(path, results[:])
	return 0
}

// Every value per name, in file order (names keep their first-seen order).
read_raw :: proc(path: string) -> (names: [dynamic]string, values: map[string][dynamic]f64, ok: bool) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		fmt.eprintln("cannot read", path, err)
		return
	}
	names = make([dynamic]string, 0, 32, context.allocator)
	values = make(map[string][dynamic]f64, 32, context.allocator)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		fields := strings.fields(line, context.allocator)
		if len(fields) != 2 {
			continue
		}
		v, parsed := strconv.parse_f64(fields[1])
		if !parsed {
			continue
		}
		if fields[0] not_in values {
			append(&names, fields[0])
			values[fields[0]] = make([dynamic]f64, 0, 8, context.allocator)
		}
		append(&values[fields[0]], v)
	}
	return names, values, true
}

// `a` is the reference (base), `b` the build being judged.
compare_raw :: proc(a_path, b_path: string) -> int {
	_, a, a_ok := read_raw(a_path)
	names, b, b_ok := read_raw(b_path)
	if !a_ok || !b_ok {
		return 2
	}
	fmt.printfln("%-24s %11s %11s %8s %8s %8s  %s", "benchmark", "base", "now", "change", "spread", "spread", "verdict")
	fmt.printfln("%-24s %11s %11s %8s %8s %8s", "", "(median)", "(median)", "", "base", "now")
	changed := 0
	for name in names {
		bv := b[name]
		av, found := a[name]
		if !found {
			s := summarize(bv[:])
			fmt.printfln("%-24s %11s %11.2f %8s %7s  %7.1f%%  new", name, "-", s.median, "", "", s.spread)
			continue
		}
		sa, sb := summarize(av[:]), summarize(bv[:])
		change := sa.median > 0 ? (sb.median - sa.median) / sa.median * 100 : 0
		verdict := "noise"
		if sb.lo > sa.hi || sb.hi < sa.lo {
			switch {
			case abs(change) < MIN_CHANGE: verdict = "small"
			case change > 0:               verdict = "SLOWER"
			case:                          verdict = "faster"
			}
			if verdict != "small" {
				changed += 1
			}
		}
		fmt.printfln("%-24s %11.2f %11.2f %+7.1f%% %7.1f%% %7.1f%%  %s", name, sa.median, sb.median, change, sa.spread, sb.spread, verdict)
	}
	fmt.printfln("\n%d of %d changed (run ranges apart, medians %.0f%%+ apart); runs per side: %d", changed, len(names), MIN_CHANGE, len(a[names[0]]) if len(names) > 0 else 0)
	return 0
}

load :: proc(sys: ^arb.System, source: string) -> bool {
	Files :: struct { source: string }
	files := Files{source}
	provider := arb.File_Provider{
		user = &files,
		list_files = proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
			paths := make([]string, 2, allocator)
			paths[0], paths[1] = "bench/module.writ", "bench/main.writ"
			return paths, module == "bench"
		},
		read_file = proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
			text := path == "bench/module.writ" ? "module bench\n" : (^Files)(user).source
			return slice.clone(transmute([]byte)text, allocator), true
		},
	}
	result := arb.load_content(sys, provider, {"bench"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	for d in result.diagnostics {
		arb.write_diagnostic(os.to_stream(os.stderr), d)
	}
	return result.ok
}

// MARK: baseline

load_baseline :: proc() -> map[string]f64 {
	baseline := make(map[string]f64, 32, context.allocator)
	data, err := os.read_entire_file_from_path(BASELINE_PATH, context.allocator)
	if err != nil {
		return baseline
	}
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) == 2 && !strings.has_prefix(fields[0], "#") {
			baseline[fields[0]], _ = strconv.parse_f64(fields[1])
		}
	}
	return baseline
}

compare_with_baseline :: proc(results: []Result, baseline: map[string]f64, tolerance: f64) -> int {
	if len(baseline) == 0 {
		fmt.println("no baseline yet: run `build bench --save` to create one")
		return 0
	}

	regressions := 0
	fmt.printfln("\n%-20s %12s %12s %9s", "vs baseline", "baseline", "now", "change")
	for r in results {
		base, found := baseline[r.name]
		if !found || base == 0 {
			fmt.printfln("%-20s %12s %12.2f %9s", r.name, "-", r.ns_per_op, "new")
			continue
		}
		change := (r.ns_per_op - base) / base * 100
		verdict := ""
		if change > tolerance {
			verdict = "  REGRESSION"
			regressions += 1
		} else if change < -tolerance {
			verdict = "  faster"
		}
		fmt.printfln("%-20s %12.2f %12.2f %+8.1f%%%s", r.name, base, r.ns_per_op, change, verdict)
	}
	if regressions > 0 {
		fmt.printfln("%d regression(s) above %.0f%%", regressions, tolerance)
		return 1
	}
	return 0
}

save_baseline :: proc(results: []Result) {
	b := strings.builder_make(context.allocator)
	strings.write_string(&b, "# name ns_per_op (machine-specific; regenerate with `build bench --save`)\n")
	write_machine(&b)
	for r in results {
		fmt.sbprintf(&b, "%s %.3f\n", r.name, r.ns_per_op)
	}
	if err := os.write_entire_file(BASELINE_PATH, transmute([]byte)strings.to_string(b)); err != nil {
		fmt.eprintln("cannot write baseline:", err)
	}
}

// The machine the baseline was measured on, as `# machine <key>: <value>` comment lines (the docs
// site shows them above the benchmark tables).
write_machine :: proc(b: ^strings.Builder) {
	fmt.sbprintfln(b, "# machine cpu: %s", strings.trim_space(si.cpu_name()))
	if physical, logical, ok := si.cpu_core_count(); ok {
		fmt.sbprintfln(b, "# machine cores: %d cores, %d threads", physical, logical)
	}
	if total, _, _, _, ok := si.ram_stats(); ok {
		fmt.sbprintfln(b, "# machine ram: %.0f GiB", f64(total) / (1 << 30))
	}
	fmt.sbprintfln(b, "# machine build: Odin %s, -o:speed", ODIN_VERSION)
}

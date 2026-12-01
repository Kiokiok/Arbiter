/*
writ_fuzz: compiles and plays random and mutated content, looking for crashes, internal errors,
nondeterminism and runaway time.

	writ_fuzz <content dir> [--from seed] [--cases n] [--count defs]
	writ_fuzz <content dir> --replay <seed> <out dir>     writes that case's files

Each case is reproducible from its seed. Odd seeds generate content (writ_gen) and must compile
without a diagnostic; even seeds mutate the testbeds' files (bytes flipped, spans deleted,
duplicated or swapped, lines spliced from other files) and may fail to compile, but never with
an internal error. Whatever compiles is played twice from scratch, on a line board: spawns,
combat rounds, abilities of every kind on the candidates, previews (some applying statuses and
advancing turns inside), probabilities. Both plays must end in the same world.

The tool prints each case before running it, so a crash names its seed; `--replay` writes the
case's files to keep it as a regression case.
*/
package writ_fuzz

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:time"
import arb "../../arbiter"
import gen "../writ_gen"

Mode :: enum {
	Generate,
	Mutate,
}

Case :: struct {
	seed:    u64,
	mode:    Mode,
	files:   []gen.File,
	modules: []string,
}

Failure :: enum {
	None,
	Internal_Error,   // the compiler reported E0499: a bug
	Generated_Broken, // generated content did not compile cleanly: a generator or compiler bug
	Nondeterministic, // two plays of the same case ended differently
	Preview_Leak,     // a preview changed the world
	Too_Slow,
}

Result :: struct {
	failure:  Failure,
	compiled: bool,
	used:     int, // abilities used in the first play
	message:  string,
	took:     time.Duration,
}

TIME_LIMIT :: 20 * time.Second

@(private="file", rodata) GENERATED := [?]string{"gen"}
@(private="file", rodata) TESTBEDS := [?]string{"testbed_d20", "testbed_bands", "testbed_mod"}

// The testbeds' files, the source of the mutated cases.
load_base :: proc(content_dir: string, allocator := context.allocator) -> []gen.File {
	out := make([dynamic]gen.File, allocator)
	for module in ([]string{"testbed_d20", "testbed_bands", "testbed_mod"}) {
		disk := Disk{root = content_dir}
		p := disk_provider(&disk)
		paths, ok := p.list_files(p.user, module, allocator)
		if !ok {
			continue
		}
		for path in paths {
			data, read := p.read_file(p.user, path, allocator)
			if read {
				append(&out, gen.File{path, string(data)})
			}
		}
	}
	return out[:]
}

make_case :: proc(seed: u64, base: []gen.File, count: int, allocator := context.allocator) -> Case {
	context.allocator = allocator
	if seed % 2 == 1 || len(base) == 0 {
		return {seed = seed, mode = .Generate, files = gen.generate(seed, count, {natives = true}), modules = GENERATED[:]}
	}
	rng := seed
	files := slice.clone(base)
	for _ in 0 ..< 1 + below(&rng, 3) {
		i := below(&rng, len(files))
		files[i].text = mutate(&rng, files[i].text, files[below(&rng, len(files))].text)
	}
	return {seed = seed, mode = .Mutate, files = files, modules = TESTBEDS[:]}
}

run_case :: proc(c: Case) -> (r: Result) {
	start := time.now()
	defer r.took = time.since(start)
	hashes: [2]u64
	for play_index in 0 ..< 2 {
		hash, compiled, internal, diags, used, leak := compile_and_play(c)
		if leak != "" {
			return {failure = .Preview_Leak, compiled = true, message = leak}
		}
		if internal != "" {
			return {failure = .Internal_Error, message = internal}
		}
		if c.mode == .Generate && (!compiled || diags > 0) {
			return {failure = .Generated_Broken, message = fmt.tprintf("%d diagnostics", diags)}
		}
		r.compiled = compiled
		if play_index == 0 {
			r.used = used
		}
		hashes[play_index] = hash
	}
	if hashes[0] != hashes[1] {
		return {failure = .Nondeterministic, compiled = true, message = fmt.tprintf("world hashes %x and %x", hashes[0], hashes[1])}
	}
	if time.since(start) > TIME_LIMIT {
		r.failure = .Too_Slow
	}
	return
}

@(private="file")
compile_and_play :: proc(c: Case) -> (hash: u64, compiled: bool, internal: string, diags: int, used: int, leak: string) {
	b := new(Board)
	defer free(b)
	defer delete(b.at)
	defer delete(b.ents)
	sys := new(arb.System)
	defer free(sys)
	arb.init(sys, board_callbacks(b), seed = c.seed)
	defer arb.destroy(sys)
	sys.budgets.policy = .Return
	b.sys = sys
	arb.register_native(sys, "gen_bump", proc(n: arb.Number) -> arb.Number { return arb.number_add(n, arb.num(1)) }, {.Pure})

	files := Mem{files = c.files}
	result := arb.load_content(sys, mem_provider(&files), c.modules, context.temp_allocator)
	diags = len(result.diagnostics)
	for d in result.diagnostics {
		if d.code == .Internal_Error {
			internal = fmt.tprintf("%s: %s", d.path, d.message)
		}
	}
	if !result.ok {
		return
	}
	compiled = true
	used = play(sys, b, c.seed)
	return arb.world_hash(sys), true, internal, diags, used, b.preview_broken
}

// MARK: play

@(private="file")
play :: proc(sys: ^arb.System, b: ^Board, seed: u64) -> (used: int) {
	rng := seed ~ 0xA5A5A5A5
	defs := sys.defs
	n_templates := len(defs.templates)
	for i in 0 ..< 12 {
		t := arb.Template_Id(n_templates > 1 ? 1 + below(&rng, n_templates - 1) : 0)
		if e, err := arb.spawn(sys, t); err == .None {
			append(&b.ents, e)
			b.at[e] = i
		}
	}
	if len(b.ents) == 0 {
		return
	}
	// The game's turn loop: the combatants in spawn order, the content's time events if it
	// declares them (any module), and a second of its first clock per turn.
	beat := find_time(sys)
	b.time = beat
	combatants := b.ents[:min(len(b.ents), 8)]
	for e, i in combatants {
		arb.set_order(sys, e, i32(i - len(combatants)))
	}
	result := new(arb.Probability_Result)
	defer free(result)
	for turn in 0 ..< 24 {
		actor := combatants[turn % len(combatants)]
		if !arb.is_alive(sys, actor) {
			continue
		}
		emit_time(sys, beat.started, actor)
		used += int(act(sys, b, actor, &rng, turn, result))
		emit_time(sys, beat.ended, actor)
		if turn % len(combatants) == len(combatants) - 1 {
			emit_time(sys, beat.round_ended, {})
		}
		if beat.clock != 0 {
			arb.advance_clock(sys, beat.clock, arb.num(1))
		}
	}
	return
}

@(private="file")
Time :: struct {
	started, ended, round_ended: arb.Event_Id,
	clock:                       arb.Clock_Id,
}

@(private="file")
find_time :: proc(sys: ^arb.System) -> (time: Time) {
	for i in 1 ..< len(sys.defs.events) {
		name := arb.definition_name(sys, .Event, i)
		switch {
		case strings.has_suffix(name, "::Turn_Started"): time.started = arb.Event_Id(i)
		case strings.has_suffix(name, "::Turn_Ended"):   time.ended = arb.Event_Id(i)
		case strings.has_suffix(name, "::Round_Ended"):  time.round_ended = arb.Event_Id(i)
		}
	}
	if len(sys.defs.clocks) > 1 {
		time.clock = 1
	}
	return
}

// Emits a time event: with the actor if it takes one entity, with nothing if it takes nothing.
@(private="file")
emit_time :: proc(sys: ^arb.System, ev: arb.Event_Id, actor: arb.Entity) {
	if ev == 0 {
		return
	}
	if actor == {} {
		arb.emit_event(sys, ev)
	} else {
		arb.emit_event(sys, ev, arb.arg(actor))
	}
}

@(private="file")
act :: proc(sys: ^arb.System, board: ^Board, actor: arb.Entity, rng: ^u64, turn: int, result: ^arb.Probability_Result) -> bool {
	defs := sys.defs
	usable: [16]arb.Usable_Ability
	n, _ := arb.query_abilities(sys, actor, usable[:])
	for u in usable[:n] {
		if u.fail.reason != .None {
			continue
		}
		ab := defs.abilities[u.ability]
		args: [4]arb.Arg
		n_args := 0
		ok := true
		for t in defs.param_types[ab.params.first:][:ab.params.count] {
			#partial switch t {
			case .Number: args[n_args] = arb.arg(arb.num(2))
			case .Entity: args[n_args] = arb.arg(actor)
			case .Bool:   args[n_args] = arb.arg(true)
			case:         ok = false
			}
			n_args += 1
		}
		if !ok || n_args > len(args) {
			continue
		}
		targets := arb.Targets{}
		one: [1]arb.Entity
		if u.partial {
			options: [16]arb.Target_Option
			m, _, _ := arb.query_targets(sys, actor, u.ability, options[:], ..args[:n_args])
			found := false
			for o in options[:m] {
				if o.fail.reason == .None {
					one[0] = o.entity
					targets = {entities = o.entity != {} ? one[:] : nil, place = o.place}
					found = true
					break
				}
			}
			if !found {
				continue
			}
		}
		// Previews leave the world as it was: its hash before and after must match.
		before := arb.world_hash(sys)
		switch turn % 5 {
		case 1:
			arb.preview_ability(sys, actor, u.ability, targets, ..args[:n_args])
		case 2:
			arb.preview_probabilities(sys, result, {max_leaves = 32, samples = 16}, actor, u.ability, targets, ..args[:n_args])
		case 3:
			// A preview that applies a status, uses the ability and moves time on.
			if arb.preview_begin(sys) == .None {
				if len(defs.statuses) > 1 {
					arb.apply_status(sys, actor, arb.Status_Id(1 + below(rng, len(defs.statuses) - 1)), actor)
				}
				arb.use_ability(sys, actor, u.ability, targets, ..args[:n_args])
				emit_time(sys, board.time.ended, actor)
				emit_time(sys, board.time.round_ended, {})
				if board.time.clock != 0 {
					arb.advance_clock(sys, board.time.clock, arb.num(5))
				}
				arb.preview_end(sys)
			}
		}
		if arb.world_hash(sys) != before && board.preview_broken == "" {
			board.preview_broken = fmt.tprintf("a preview (kind %d) of %s changed the world", turn % 5, arb.ability_name(sys, u.ability))
		}
		return arb.use_ability(sys, actor, u.ability, targets, ..args[:n_args]).used
	}
	return false
}

// MARK: mutation

@(private="file")
next :: proc(s: ^u64) -> u64 {
	s^ += 0x9E3779B97F4A7C15
	z := s^
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

@(private="file")
below :: proc(s: ^u64, n: int) -> int {
	return n <= 0 ? 0 : int(next(s) % u64(n))
}

// One edit of `text`: a byte replaced, a span deleted, duplicated or swapped, or a line of
// `other` spliced in.
@(private="file")
mutate :: proc(rng: ^u64, text, other: string) -> string {
	chars := "(){}[]<>:=,.+-*/!&|#$@?\\\" \n\t09azAZ_"
	if len(text) == 0 {
		return text
	}
	b := strings.builder_make()
	at := below(rng, len(text))
	span := min(1 + below(rng, 24), len(text) - at)
	switch below(rng, 5) {
	case 0:
		strings.write_string(&b, text[:at])
		strings.write_byte(&b, chars[below(rng, len(chars))])
		strings.write_string(&b, text[at + 1:])
	case 1:
		strings.write_string(&b, text[:at])
		strings.write_string(&b, text[at + span:])
	case 2:
		strings.write_string(&b, text[:at + span])
		strings.write_string(&b, text[at:])
	case 3:
		other_at := below(rng, len(text))
		lo, hi := min(at, other_at), max(at, other_at)
		if hi < lo + span || hi + span > len(text) {
			return text
		}
		strings.write_string(&b, text[:lo])
		strings.write_string(&b, text[hi:hi + span])
		strings.write_string(&b, text[lo + span:hi])
		strings.write_string(&b, text[lo:lo + span])
		strings.write_string(&b, text[hi + span:])
	case:
		lines := strings.split_lines(other)
		strings.write_string(&b, text[:at])
		strings.write_string(&b, lines[below(rng, len(lines))])
		strings.write_byte(&b, '\n')
		strings.write_string(&b, text[at:])
	}
	return strings.to_string(b)
}

// MARK: the board: entities on a line, a place is a position on it

@(private="file")
Board :: struct {
	sys:  ^arb.System,
	at:   map[arb.Entity]int,
	ents: [dynamic]arb.Entity,
	preview_broken: string,
	time: Time,
}

@(private="file")
spot_x :: proc(b: ^Board, s: arb.Spot) -> int {
	return b.at[s.entity] if s.entity != {} else int(s.place % 64)
}

@(private="file")
board_callbacks :: proc(b: ^Board) -> arb.World_Callbacks {
	return {
		user = b,
		distance = proc(user: rawptr, x, y: arb.Spot, measure: arb.Tag_Id) -> arb.Number {
			b := (^Board)(user)
			return arb.num(i64(abs(spot_x(b, x) - spot_x(b, y))))
		},
		line_of_sight = proc(user: rawptr, x, y: arb.Spot, kind: arb.Tag_Id) -> bool {
			b := (^Board)(user)
			return (spot_x(b, x) + spot_x(b, y) + int(kind)) % 7 != 0 // some walls
		},
		place_of = proc(user: rawptr, e: arb.Entity) -> arb.Place {
			b := (^Board)(user)
			return arb.Place(b.at[e])
		},
		query_area = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int {
			b := (^Board)(user)
			reach := q.n_params > 0 ? arb.to_int(q.params[0]) : 1
			n := 0
			for e in b.ents {
				if arb.is_alive(b.sys, e) && abs(b.at[e] - int(q.place % 64)) <= int(reach) && n < len(out) {
					out[n] = e
					n += 1
				}
			}
			return n
		},
		candidate_entities = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Entity) -> int {
			b := (^Board)(user)
			return copy(out, b.ents[:])
		},
		candidate_places = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Place) -> int {
			n := 0
			for x in 0 ..< min(len(out), 16) {
				out[x] = arb.Place(x)
				n += 1
			}
			return n
		},
	}
}

// MARK: files

@(private="file")
Mem :: struct {
	files: []gen.File,
}

@(private="file")
mem_provider :: proc(m: ^Mem) -> arb.File_Provider {
	list :: proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
		m := (^Mem)(user)
		out := make([dynamic]string, 0, 8, allocator)
		for f in m.files {
			if strings.has_prefix(f.path, module) && len(f.path) > len(module) && f.path[len(module)] == '/' {
				append(&out, strings.clone(f.path, allocator))
			}
		}
		return out[:], len(out) > 0
	}
	read :: proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
		m := (^Mem)(user)
		for f in m.files {
			if f.path == path {
				return slice.clone(transmute([]byte)f.text, allocator), true
			}
		}
		return nil, false
	}
	return {user = m, list_files = list, read_file = read}
}

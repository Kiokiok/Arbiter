# Arbiter integration guide

Arbiter is a rules solver: the rules come from content written in Writ, a declarative language,
and the game asks the library what is allowed, what happens and what would happen. This guide
is how a game uses it: setting it up, loading the rules, running combat, answering its
questions about the board, asking the player, letting the AI think, extending it with Odin
code, saving, and supporting mods. It is written for the game's programmers.

Each chapter explains what the game does and points to the *API reference*
(`api-reference.md`) for every proc's details. Three complete programs run through it; each
builds with `-vet -strict-style` and runs from the repository root as is, loading the designer
guide's game, `content/tutorial` (Skirmish: knights, mages and scouts against goblins).

## 1. Setup and budgets

Everything the library keeps lives in one `System` struct: allocate it once, `init` it with the
callbacks through which it asks the game about the world, and keep it for the whole session.

```odin
sys := new(arb.System)                      // about 15 MiB at the default budgets
arb.init(sys, world_callbacks(&game), seed = 1234)
defer { arb.destroy(sys); free(sys) }
```

- **No allocation after setup.** Loading content and starting interactive mode allocate;
  combat, previews, the AI, saving and loading never do. A budget that runs out fails the
  action that needed it, cleanly: `.Budget_Exceeded`, logged, nothing half done (debug builds
  stop at it instead, to catch it in testing).
- **Budgets are compile-time constants**: `-define:ARBITER_MAX_ENTITIES=4096`. The defaults fit a
  large tactical game (2,048 entities, 64 combatants, 16,384 statuses); `size_report` shows what
  each costs in memory.
- **Sizing them:** `sys.budgets.high_water[b]` records the most each budget was used. Play a
  session as large as your game gets, read the marks, and size from them. A playtest of 2,000
  entities with battles of 64 used under 25% of every pool, and 1% or less of the per-action
  budgets (`tests/playtest_test.odin` reproduces it). Per-action marks are recorded in debug builds
  (`ARBITER_BUDGET_MARKS`).
- **Determinism:** the same content, seed, calls and answers give the same combat, down to the
  log. There is no time, no global state and no float in the rules; randomness comes from the
  seeded generator.

See *Setup* in the API reference.

## 2. Loading content

The library never opens files: the game gives it a `File_Provider`, two procs that list a
module's files and read one. Content is compiled from source at load, so the same path serves
development, shipping and mods.

```odin
result := arb.load_content(sys, provider, {"tutorial"}, context.allocator)
defer arb.compile_result_destroy(result, context.allocator)
for d in result.diagnostics {
    arb.write_diagnostic(os.to_stream(os.stderr), d)   // tutorial/rules.writ:12:5: error E0301: ...
}
if !result.ok { /* the previous content stays loaded */ }
```

- **Errors are complete:** one load reports every problem, with file, line, column, the
  source line and often a suggestion. Show them to designers as they are.
- **Load before spawning:** content loads into an empty world (it refuses while entities exist:
  save, load the content, load the save).
- **Names:** look up what the game refers to once, after loading:
  `arb.lookup_ability(sys, "tutorial::Strike")`. Names are qualified by module. Ids are small
  integers, valid until the next load.
- **Cost:** 5,000 definitions load in about 50 ms.

See *Loading content*.

## 3. The game loop

The game decides who acts and when; the library resolves everything that happens. A turn is
the game's: the content declares what a turn is (`Turn_Started :: event(entity: Entity)`), and
the game says when one starts and ends.

1. **The order:** the game decides who acts when. This program uses initiative (`roll_check`
   on the tutorial's `Initiative` check, then a sort); sides, a fixed order or anything else
   works the same way. Each character gets its place as an **order key** (`set_order`), so
   listeners of equal priority (two Counterspells) answer in turn order too.
2. **Each turn:** the game emits `Turn_Started(actor)` (the content refills its action, burns
   it...). The player or the AI picks an ability and targets; `use_ability` resolves it, with
   every check, roll, event and reaction. Then the game emits `Turn_Ended(actor)`: statuses
   counting the actor's turns count down.
3. **Each round:** after the last character, `Round_Ended()`.
4. The game reads what happened: **cues** (`poll_cues`) for effects and sounds, the **combat
   log** (`log_read`) for a feed or tooltips, and the world itself (`get`, `resource_get`,
   `has_tag`) for its interface.

The loop is the game's, so it can be anything: a character acting twice in a row, a whole side
then the other, phases, or no turns at all outside combat (then nothing counting turns counts
down). Real time is a clock instead (*Real time*, below).

**Choosing:** `query_abilities` lists what a character can do now (with the reason when it
cannot), `query_targets` the valid targets of one ability, and `preview_ability` what a use
would most likely do, without changing anything. That is enough for a simple AI.

The first program is a whole fight on a square grid, with that AI on both sides.

```odin
// Skirmish on a square grid: three heroes against four goblins, a simple AI on both sides.
package first_fight

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import arb "arbiter"

Cell :: [2]i32

Game :: struct {
	sys:      ^arb.System,
	entities: [dynamic]arb.Entity,
	pos:      map[arb.Entity]Cell,
	health:   arb.Resource_Id,
	heroes:   arb.Tag_Id,
	blast:    arb.Area_Id,
}

main :: proc() {
	game: Game
	game.pos = make(map[arb.Entity]Cell)

	sys := new(arb.System)
	defer free(sys)
	game.sys = sys
	arb.init(sys, world_callbacks(&game), seed = 7)
	defer arb.destroy(sys)

	files := Disk_Files{root = "content/"}
	result := arb.load_content(sys, disk_files(&files), {"tutorial"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	for d in result.diagnostics {
		arb.write_diagnostic(os.to_stream(os.stderr), d)
	}
	if !result.ok {
		os.exit(1)
	}

	game.health, _ = arb.lookup_resource(sys, "tutorial::health")
	game.heroes, _ = arb.lookup_tag(sys, "tutorial::side.heroes")
	game.blast, _  = arb.lookup_area(sys, "tutorial::Blast")
	initiative, _ := arb.lookup_check(sys, "tutorial::Initiative")
	turn_started, _ := arb.lookup_event(sys, "tutorial::Turn_Started")
	turn_ended, _ := arb.lookup_event(sys, "tutorial::Turn_Ended")
	round_ended, _ := arb.lookup_event(sys, "tutorial::Round_Ended")

	spawn_at :: proc(game: ^Game, name: string, at: Cell) {
		template, _ := arb.lookup_template(game.sys, name)
		e, _ := arb.spawn(game.sys, template)
		append(&game.entities, e)
		game.pos[e] = at
	}
	spawn_at(&game, "tutorial::knight", {0, 0})
	spawn_at(&game, "tutorial::mage", {-3, 0})
	spawn_at(&game, "tutorial::scout", {0, 1})
	for i in 0 ..< 4 {
		spawn_at(&game, "tutorial::goblin", {1, i32(i) - 1})
	}

	// The turn loop: initiative once, then turns in that order, round after round.
	cursor := arb.log_cursor(sys)
	order := roll_initiative(&game, initiative)
	fight: for round := 1; round <= 12; round += 1 {
		for actor in order {
			if !side_standing(&game, true) || !side_standing(&game, false) {
				break fight
			}
			if arb.resource_get(sys, actor, game.health).i <= 0 {
				continue // down: no turn
			}
			arb.emit_event(sys, turn_started, arb.arg(actor))
			take_turn(&game, actor)
			arb.emit_event(sys, turn_ended, arb.arg(actor))
			play_cues(&game)
			print_log(&game, &cursor)
		}
		arb.emit_event(sys, round_ended)
	}
	fmt.println(side_standing(&game, true) ? "the heroes win" : "the goblins win")
}

// Initiative: the content's check for each character, highest first, ties in spawn order. The
// order keys make equal listeners run in the same order.
roll_initiative :: proc(game: ^Game, check: arb.Check_Id) -> []arb.Entity {
	Roll :: struct {
		entity: arb.Entity,
		total:  i64,
	}
	rolls := make([]Roll, len(game.entities))
	for e, i in game.entities {
		r, _ := arb.roll_check(game.sys, check, e, {})
		rolls[i] = {e, r.results[0].i}
	}
	slice.stable_sort_by(rolls, proc(a, b: Roll) -> bool { return a.total > b.total })
	order := make([]arb.Entity, len(rolls))
	for r, i in rolls {
		order[i] = r.entity
		arb.set_order(game.sys, r.entity, i32(i))
	}
	return order
}

// Preview every usable ability on every valid target, and use the one that takes the most
// health from the other side (area abilities are left out, to keep it short). Previews use
// the mean roll, and a mean d20 misses a well-armored target: with nothing scoring, strike the
// first enemy in reach anyway (a real AI weighs chances, chapter 6).
take_turn :: proc(game: ^Game, actor: arb.Entity) {
	sys := game.sys
	best: struct { ability: arb.Ability_Id, target: arb.Entity, score: i64 }
	fallback: struct { ability: arb.Ability_Id, target: arb.Entity }
	usable: [16]arb.Usable_Ability
	n, _ := arb.query_abilities(sys, actor, usable[:])
	for u in usable[:n] {
		if u.fail.reason != .None {
			continue
		}
		options: [64]arb.Target_Option
		m, _, _ := arb.query_targets(sys, actor, u.ability, options[:])
		for o in options[:m] {
			if o.fail.reason != .None || o.entity == {} {
				continue
			}
			if fallback.ability == 0 && is_hero(game, o.entity) != is_hero(game, actor) {
				fallback = {u.ability, o.entity}
			}
			r := arb.preview_ability(sys, actor, u.ability, {entities = {o.entity}})
			score: i64
			for d in r.deltas[:r.n_deltas] {
				if d.kind == .Resource && arb.Resource_Id(d.id) == game.health {
					lost := arb.to_int(d.before) - arb.to_int(d.after)
					score += is_hero(game, d.entity) == is_hero(game, actor) ? -lost : lost
				}
			}
			if score > best.score {
				best = {u.ability, o.entity, score}
			}
		}
	}
	if best.ability == 0 {
		best.ability, best.target = fallback.ability, fallback.target
	}
	if best.ability != 0 {
		arb.use_ability(sys, actor, best.ability, {entities = {best.target}})
	}
}

play_cues :: proc(game: ^Game) {
	cues: [64]arb.Cue
	for {
		n, _ := arb.poll_cues(game.sys, cues[:])
		if n == 0 {
			break
		}
		for c in cues[:n] {
			if c.kind == .Custom {
				fmt.printfln("  [cue] %s %v", arb.cue_name(game.sys, c.cue), arb.to_int(c.value))
			}
		}
	}
}

print_log :: proc(game: ^Game, cursor: ^arb.Log_Cursor) {
	records: [256]arb.Log_Record
	for {
		n, _ := arb.log_read(game.sys, cursor, records[:])
		if n == 0 {
			break
		}
		arb.write_log(game.sys, os.to_stream(os.stdout), records[:n])
	}
}

is_hero :: proc(game: ^Game, e: arb.Entity) -> bool {
	return arb.has_tag(game.sys, e, game.heroes)
}

side_standing :: proc(game: ^Game, heroes: bool) -> bool {
	for e in game.entities {
		if is_hero(game, e) == heroes && arb.resource_get(game.sys, e, game.health).i > 0 {
			return true
		}
	}
	return false
}

// The board: a square grid, distance in steps (diagonals count one).
steps :: proc(p, q: Cell) -> arb.Number {
	return arb.num(i64(max(abs(p.x - q.x), abs(p.y - q.y))))
}

cell_place :: proc(c: Cell) -> arb.Place { return arb.Place(u64(u32(c.x)) | u64(u32(c.y)) << 32) }
place_cell :: proc(p: arb.Place) -> Cell { return {i32(u32(p)), i32(u32(p >> 32))} }

spot_cell :: proc(game: ^Game, s: arb.Spot) -> Cell {
	return game.pos[s.entity] if s.entity != {} else place_cell(s.place)
}

world_callbacks :: proc(game: ^Game) -> arb.World_Callbacks {
	return {
		user = game,
		distance = proc(user: rawptr, a, b: arb.Spot, measure: arb.Tag_Id) -> arb.Number {
			game := (^Game)(user)
			return steps(spot_cell(game, a), spot_cell(game, b))
		},
		line_of_sight = proc(user: rawptr, a, b: arb.Spot, kind: arb.Tag_Id) -> bool {
			return true // an open field
		},
		place_of = proc(user: rawptr, e: arb.Entity) -> arb.Place {
			game := (^Game)(user)
			return cell_place(game.pos[e])
		},
		query_area = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int {
			// A Blast of radius r: the square of cells within r steps of the place.
			game := (^Game)(user)
			n := 0
			for e in game.entities {
				if q.area == game.blast && n < len(out) && steps(game.pos[e], place_cell(q.place)).i <= q.params[0].i {
					out[n] = e
					n += 1
				}
			}
			return n
		},
		candidate_entities = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Entity) -> int {
			// Whoever is within range: a real game asks its spatial index.
			game := (^Game)(user)
			n := 0
			for e in game.entities {
				if q.range.i == 0 || steps(game.pos[q.caster], game.pos[e]).i <= q.range.i {
					if n < len(out) {
						out[n] = e
					}
					n += 1
				}
			}
			return n
		},
		decide = proc(user: rawptr, d: ^arb.Decision) -> bool {
			return true // every Dodge is taken (chapter 5 asks the player instead)
		},
	}
}

Disk_Files :: struct {
	root: string,
}

disk_files :: proc(d: ^Disk_Files) -> arb.File_Provider {
	list :: proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
		d := (^Disk_Files)(user)
		paths := make([dynamic]string, 0, 16, allocator)
		infos, _ := os.read_all_directory_by_path(strings.concatenate({d.root, module}, context.temp_allocator), context.temp_allocator)
		for info in infos {
			if strings.has_suffix(info.name, ".writ") {
				append(&paths, strings.concatenate({module, "/", info.name}, allocator))
			}
		}
		return paths[:], len(paths) > 0
	}
	read :: proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
		d := (^Disk_Files)(user)
		data, err := os.read_entire_file_from_path(strings.concatenate({d.root, path}, context.temp_allocator), allocator)
		return data, err == nil
	}
	return {user = d, list_files = list, read_file = read}
}
```

The knight's first turn, as it prints it (cues first, then the turn's log as a tree; `e1.1`
is the knight, `e4.1` a goblin). Its turn start refilled nothing: the knight had not acted yet.

```
  [cue] tutorial::fx.hit 7
#96 resource e1.1 tutorial::action 1 -> 0
#97 ability e1.1 tutorial::Strike -> e4.1
#98   check tutorial::Attack e1.1 vs e4.1
#99     d20 19
#100     result natural = 19
#101     result total = 23
#102     outcome Hit
#103   end
#104   event tutorial::Damaged (Before)
#105     tutorial::Damaged.amount 8 -> 7 (tutorial::Thick_Hide)
#106   end
#107   resource e4.1 tutorial::health 8 -> 1
#108 end
```

- **Cues** are for presentation only: nothing in the rules reads them, so skipping or batching
  them changes nothing. `Custom` cues are the content's own (`cue(target, fx.hit, amount)`);
  others mark ability uses and statuses starting and stopping (*Cues*).
- **The log** is a tree of records: ability uses, checks with their breakdowns, every event
  field a listener changed with its source, every resource change. `write_log` prints it as
  text; a game builds its own feed or tooltips from the records (*The combat log*).
- **Order keys** are optional. Without them, listeners of equal priority run in the order their
  statuses were applied: still deterministic, but whose Counterspell answers first then depends
  on who received it first, which can surprise designers.
- **Saving mid-fight:** the turn loop (the order, whose turn, the round) is the game's state and
  goes in the game's save next to `save_world`'s; the order keys are in the world's.

### Real time

A real-time game, or the parts of a game outside combat, advance a **clock** instead: the content
declares it (`Game_Time :: clock`) and times statuses on it (`duration = 3 of Game_Time`,
`every 1 of Game_Time { ... }`), and the game calls `advance_clock` every frame or fixed step.
Here the rules are inline, to keep it short:

```odin
// Real time: the game advances a clock; timed statuses end on time, and their every blocks
// tick by themselves.
package embers

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import arb "arbiter"

RULES :: `
Game_Time :: clock
health :: resource { max = 20 }

// 2 damage each second, for 3 seconds.
Embers :: status {
    duration = 3 of Game_Time
    every 1 of Game_Time {
        modify($health, -2)
    }
}
`

main :: proc() {
	sys := new(arb.System)
	defer free(sys)
	arb.init(sys, seed = 1)
	defer arb.destroy(sys)
	result := arb.load_content(sys, inline_rules(), {"game"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	if !result.ok {
		os.exit(1)
	}
	game_time, _ := arb.lookup_clock(sys, "game::Game_Time")
	embers, _ := arb.lookup_status(sys, "game::Embers")
	health, _ := arb.lookup_resource(sys, "game::health")

	a, _ := arb.spawn(sys)
	arb.apply_status(sys, a, embers)

	// A fixed step of 1/64 s for 5 seconds (binary fractions are exact in the library's numbers,
	// so a fixed step replays exactly).
	step := arb.num_ratio(1, 64)
	shown := arb.resource_get(sys, a, health)
	for _ in 0 ..< 5 * 64 {
		arb.advance_clock(sys, game_time, step)
		if hp := arb.resource_get(sys, a, health); hp != shown {
			fmt.printfln("%.2f s: health %d -> %d", arb.to_f32(arb.clock_now(sys, game_time)), arb.to_int(shown), arb.to_int(hp))
			shown = hp
		}
	}
	fmt.println("embers left:", arb.has_status(sys, a, embers))

	// A stall, or a fast-forward: one step of 5 s does the same as 320 small ones.
	b, _ := arb.spawn(sys)
	arb.apply_status(sys, b, embers)
	arb.advance_clock(sys, game_time, arb.num(5))
	fmt.println("after one step of 5 s:", arb.to_int(arb.resource_get(sys, b, health)))
}

// The rules as one in-memory module, `game`.
inline_rules :: proc() -> arb.File_Provider {
	list :: proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
		paths := make([]string, 2, allocator)
		paths[0], paths[1] = "game/module.writ", "game/rules.writ"
		return paths, module == "game"
	}
	read :: proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
		text := path == "game/module.writ" ? "module game\n" : RULES
		return slice.clone(transmute([]byte)text, allocator), true
	}
	return {list_files = list, read_file = read}
}
```

It prints:

```
1.00 s: health 20 -> 18
2.00 s: health 18 -> 16
3.00 s: health 16 -> 14
embers left: false
after one step of 5 s: 14
```

- **Everything due in a step runs in time order, each at its own time,** so how the game slices
  time does not change the result; at the same moment, every blocks run before the expiry (the
  third tick lands, then the embers die out).
- **Determinism:** a replay needs the same sequence of steps. A fixed step is the simplest; a
  variable frame time works too if the replay records it.
- **Several clocks** may coexist: game time that pauses, unscaled time, a slowed bubble. A game
  that pauses stops advancing that clock.
- **Mixing:** a tactical game can run turns in combat and a clock outside it; a status counts
  whichever its duration names.

## 4. World callbacks and boards

The library stores no positions and knows no geometry. When a rule needs the board, it asks
the game through `World_Callbacks`:

| Callback | Asked when |
|---|---|
| `distance(a, b, measure)` | a target is checked against `range`; the DSL calls `distance(...)` |
| `line_of_sight(a, b, kind)` | a target needs sight (the default); `sees(...)` in the DSL |
| `place_of(e)` | the DSL asks where an entity is (`place_of(caster)`) |
| `query_area(q, out)` | an area ability lands: who is inside |
| `candidate_entities(q, out)`, `candidate_places(q, out)` | `query_targets` lists the possible targets (an AI, the interface) |
| `decide(d)` | a reaction needs an answer at once (chapter 5) |

- **Spots and places:** `a` and `b` are `Spot`s, an entity or a place. A `Place` is the game's
  own 64-bit id for a position: a cell, a hex, a slot, a point. The library carries it around
  and compares it, nothing else.
- **Areas:** `Area_Query` gives the area (`area`, an `Area_Id` declared by the content), the
  caster, the place and the area's values (`params`, in declaration order). The game decides
  what a radius or a cone covers on its board.
- **Answers are checked:** counts are clamped, stale entities dropped, an entity reported
  twice is hit once. A wrong distance gives wrong rules, never a broken world.
- **The library never scans every entity** for content: candidates and areas are the game's,
  from whatever spatial index it has.
- **Callbacks must not change the world**: during a call the library is locked, and changes
  are refused.

The same content plays on any board. The second program casts the same `Fire_Burst` (radius
1, range 6) at the same place on three boards: a square grid, hexes, and free movement in
meters. Only the callbacks change, and with them who is inside.

```odin
// One Fire_Burst, three boards: the content is the same, the game answers differently.
package three_boards

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import arb "arbiter"

Board :: enum {
	Square, // cells (x, y); distance in steps, diagonals count one
	Hex,    // axial coordinates (q, r); distance in hex steps
	Free,   // centimeters (x, y); distance in meters
}

World :: struct {
	sys:      ^arb.System,
	board:    Board,
	entities: [dynamic]arb.Entity,
	pos:      map[arb.Entity][2]i64,
	places:   [dynamic][2]i64, // a place is an index into this table, plus one
}

main :: proc() {
	for board in Board {
		cast_on(board)
	}
}

cast_on :: proc(board: Board) {
	w := World{board = board, pos = make(map[arb.Entity][2]i64)}
	sys := new(arb.System)
	defer free(sys)
	w.sys = sys
	arb.init(sys, callbacks(&w), seed = 3)
	defer arb.destroy(sys)
	files := Disk_Files{root = "content/"}
	result := arb.load_content(sys, disk_files(&files), {"tutorial"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	if !result.ok {
		os.exit(1)
	}
	mage_t, _ := arb.lookup_template(sys, "tutorial::mage")
	goblin_t, _ := arb.lookup_template(sys, "tutorial::goblin")
	burst, _ := arb.lookup_ability(sys, "tutorial::Fire_Burst")
	health, _ := arb.lookup_resource(sys, "tutorial::health")

	// The same layout, written in each board's coordinates: a goblin at the center, one beside
	// it, one diagonally, one two away.
	layout: [4][2]i64
	center: [2]i64
	switch board {
	case .Square:
		center = {5, 0}
		layout = {{5, 0}, {6, 0}, {6, 1}, {7, 0}}
	case .Hex:
		center = {5, 0}
		layout = {{5, 0}, {6, 0}, {6, 1}, {7, 0}} // (6, 1) is two hex steps from (5, 0)
	case .Free:
		center = {500, 0}
		layout = {{500, 0}, {600, 0}, {600, 100}, {700, 0}} // the diagonal is 1.41 m away
	}
	mage, _ := arb.spawn(sys, mage_t)
	append(&w.entities, mage)
	w.pos[mage] = {0, 0}
	goblins: [4]arb.Entity
	for &g, i in goblins {
		g, _ = arb.spawn(sys, goblin_t)
		append(&w.entities, g)
		w.pos[g] = layout[i]
	}
	append(&w.places, center)
	r := arb.use_ability(sys, mage, burst, {place = arb.Place(len(w.places))})
	hit := 0
	for g in goblins {
		if arb.resource_get(sys, g, health).i < arb.resource_max(sys, g, health).i {
			hit += 1
		}
	}
	fmt.printfln("%v: used %v, %d of 4 goblins hit", board, r.used, hit)
}

// Distance between two positions, in the board's unit.
measure :: proc(w: ^World, p, q: [2]i64) -> arb.Number {
	d := p - q
	switch w.board {
	case .Square:
		return arb.num(max(abs(d.x), abs(d.y)))
	case .Hex:
		return arb.num((abs(d.x) + abs(d.y) + abs(d.x + d.y)) / 2)
	case .Free:
		cm := i64(math.round(math.sqrt(f64(d.x * d.x + d.y * d.y))))
		return arb.num_ratio(cm, 100) // exact, so the rules stay deterministic
	}
	return {}
}

spot_pos :: proc(w: ^World, s: arb.Spot) -> [2]i64 {
	return w.pos[s.entity] if s.entity != {} else w.places[int(s.place) - 1]
}

callbacks :: proc(w: ^World) -> arb.World_Callbacks {
	return {
		user = w,
		distance = proc(user: rawptr, a, b: arb.Spot, m: arb.Tag_Id) -> arb.Number {
			w := (^World)(user)
			return measure(w, spot_pos(w, a), spot_pos(w, b))
		},
		line_of_sight = proc(user: rawptr, a, b: arb.Spot, kind: arb.Tag_Id) -> bool {
			return true
		},
		query_area = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int {
			// Every area of this content is a Blast: whoever is within `radius` of the place.
			w := (^World)(user)
			center := w.places[int(q.place) - 1]
			n := 0
			for e in w.entities {
				if n < len(out) && measure(w, w.pos[e], center).i <= q.params[0].i {
					out[n] = e
					n += 1
				}
			}
			return n
		},
	}
}

Disk_Files :: struct {
	root: string,
}

disk_files :: proc(d: ^Disk_Files) -> arb.File_Provider {
	list :: proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
		d := (^Disk_Files)(user)
		paths := make([dynamic]string, 0, 16, allocator)
		infos, _ := os.read_all_directory_by_path(strings.concatenate({d.root, module}, context.temp_allocator), context.temp_allocator)
		for info in infos {
			if strings.has_suffix(info.name, ".writ") {
				append(&paths, strings.concatenate({module, "/", info.name}, allocator))
			}
		}
		return paths[:], len(paths) > 0
	}
	read :: proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
		d := (^Disk_Files)(user)
		data, err := os.read_entire_file_from_path(strings.concatenate({d.root, path}, context.temp_allocator), allocator)
		return data, err == nil
	}
	return {user = d, list_files = list, read_file = read}
}
```

It prints:

```
Square: used true, 3 of 4 goblins hit
Hex: used true, 2 of 4 goblins hit
Free: used true, 2 of 4 goblins hit
```

On squares a radius of 1 covers the eight cells around the place, the diagonal one included;
on hexes the "diagonal" goblin is two steps away; in free movement it is 1.41 m away.

- **Measures and sight kinds:** content can ask for a particular distance
  (`measure = measure.reach`) or kind of sight (`sight = vision.effect`); the callback receives
  the tag, and a board with one distance ignores it.
- **What else is geometric** (facing, flanking, pushing, paths) is a native (chapter 7).

See *World callbacks* and *Areas, places and boards* in the Writ reference.

## 5. Reactions: asking the player

A `react` listener (Skirmish's `Dodge`) interrupts an action to ask its owner. The answer
comes from, in order:

1. a **policy** set by the game: `set_reaction_policy(sys, e, .Always)` (or `.Never`), for
   an entity or one of its statuses; an AI-controlled side usually has one;
2. the **`decide` callback**, answered at once (the first program answers yes);
3. the **player**, in interactive mode;
4. otherwise no.

**Interactive mode** lets the player answer later, with the game still drawing frames. After
`begin_interactive`, actions run on a worker thread: a call that reaches a reaction returns
`.Awaiting_Decision`, `pending_decision` describes it (who, which status, the event's fields,
the cost), and `decide(sys, yes)` continues. Meanwhile reads work and changes are refused. The
answers give the same combat as the callback would have: only one thread ever runs the rules.

The third program, in chapter 8, asks the player whether the mage dodges.

## 6. AI

- **Queries:** `query_abilities` and `query_targets` give the options, each with the reason it
  is not usable (`Fail`): out of range, not enough action, filtered.
- **Previews:** `preview_ability` runs a use for real and undoes it, byte for byte, and reports
  what changed: health and attribute deltas, statuses applied or removed, entities that would
  appear or die. Dice can be the mean (fast: 50 previews in about 65 µs), random, minimum or
  maximum.
- **Probabilities:** `preview_probabilities` enumerates every roll of a use and returns the
  exact chance of each outcome, of each value and of each status (sampled when there are too
  many leaves). About 0.5 ms for an attack with damage dice.
- **Async jobs:** `run_async(sys, job, user)` runs an AI's thinking on the worker thread while
  the game keeps rendering; `async_done` or `async_wait` for the result. Previews inside a job
  are as exact as anywhere.
- **Hints:** content can attach `ai { key = value }` to abilities and statuses (a role, a
  threat, what a status is worth); the rules never read them. Agree on the keys with the
  designers.

See *Queries*, *Previews*, *Probabilities* and *Async AI jobs*.

## 7. Natives

A **native** is an Odin procedure the content calls as `@name(...)`: the game's rules the
language cannot say, often geometry (flanking, pushing, height) or the game's own systems
(inventory, quests). Register them before loading content.

- **Signature:** typed parameters (`Entity`, `Number`, `bool`, `Tag_Id`, `Status_Id`, ...) and
  at most one result; an optional first `sys: ^arb.System` to read or change the world through
  the ordinary API, which keeps previews, the log and events working.
- **Pure natives** (`{.Pure}`) only read; they can then be used in `filter`, `requires` and
  formulas.
- **Rules:** no state outside the library (a preview could not undo it), randomness only
  through `arb.roll` and the other draw procs, and nothing the main thread uses (natives run on
  the worker in interactive mode).

See *Native procedures*.

## 8. Saving, mods and everything else

- **Saving:** `save_world` writes the whole simulation at idle; `load_world` brings it back
  exactly: the game's handles stay valid and play continues as if nothing happened. About
  1 ms to save 2,000 entities.
- **One entity at a time:** `serialize_entity`, `unload_entity` and `deserialize_entity` move
  an entity out of the world and back (a character leaving the area, a dormant party member).
- **Mods** are modules too: a mod's manifest `depends` on the base game, and it adds
  declarations, replaces them (`override`) or adds to them (`extend`). The game loads the base
  modules and the player's mods in one `load_content`; errors name the mod's files.

The third program puts the last chapters together: a mod adds a healing goblin shaman whose
ability needs a native, the mage is asked whether to dodge, the AI thinks as an async job, and
the world is saved and loaded back.

```odin
// A mod with a native, a reaction the player answers, an async AI turn, a save and a load.
package everything_else

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import arb "arbiter"

// The mod: a goblin shaman that heals the hurt. "Hurt" is the game's rule (a native).
MOD_MANIFEST :: "module shaman\ndepends tutorial\n"
MOD_RULES :: `// Heal a hurt ally within 3: the game says who is hurt.
Mend :: ability {
    cost    { action = 1 }
    target  = single(range = 3)
    filter  = @is_hurt(target)
    resolve {
        modify(target.health, 3)
    }
}

shaman :: template {
    tags       { tutorial::side.monsters }
    attributes { max_health = 10 }
    statuses   { tutorial::Action_Economy }
    abilities  { tutorial::Strike, Mend }
}
`

Ids :: struct {
	health:     arb.Resource_Id,
	max_health: arb.Attribute_Id,
}
ids: Ids // looked up after loading; read by the native

is_hurt :: proc(sys: ^arb.System, e: arb.Entity) -> bool {
	return arb.resource_get(sys, e, ids.health).i < arb.get(sys, e, ids.max_health).i
}

main :: proc() {
	sys := new(arb.System)
	defer free(sys)
	// The smallest board: everyone is one step from everyone (range checks ask the game).
	board := arb.World_Callbacks{
		distance = proc(user: rawptr, a, b: arb.Spot, m: arb.Tag_Id) -> arb.Number { return arb.num(1) },
		line_of_sight = proc(user: rawptr, a, b: arb.Spot, kind: arb.Tag_Id) -> bool { return true },
	}
	arb.init(sys, board, seed = 11)
	defer arb.destroy(sys)

	// Natives first, then the content: the base game from disk, the mod from memory.
	arb.register_native(sys, "is_hurt", is_hurt, {.Pure})
	files := Mod_Files{root = "content/"}
	result := arb.load_content(sys, mod_files(&files), {"tutorial", "shaman"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	for d in result.diagnostics {
		arb.write_diagnostic(os.to_stream(os.stderr), d)
	}
	if !result.ok {
		os.exit(1)
	}
	ids.health, _ = arb.lookup_resource(sys, "tutorial::health")
	ids.max_health, _ = arb.lookup_attribute(sys, "tutorial::max_health")
	mage_t, _ := arb.lookup_template(sys, "tutorial::mage")
	goblin_t, _ := arb.lookup_template(sys, "tutorial::goblin")
	shaman_t, _ := arb.lookup_template(sys, "shaman::shaman")
	strike, _ := arb.lookup_ability(sys, "tutorial::Strike")
	mend, _ := arb.lookup_ability(sys, "shaman::Mend")
	mage, _ := arb.spawn(sys, mage_t)
	goblin, _ := arb.spawn(sys, goblin_t)
	shaman, _ := arb.spawn(sys, shaman_t)

	// Interactive mode: the player answers the mage's Dodge when it comes up.
	arb.begin_interactive(sys)
	defer arb.end_interactive(sys)
	action, _ := arb.lookup_resource(sys, "tutorial::action")
	asked := false
	for _ in 0 ..< 20 {
		arb.resource_set(sys, goblin, action, arb.num(1)) // no turn started: actions are not refilled
		r := arb.use_ability(sys, goblin, strike, {entities = {mage}})
		for r.err == .Awaiting_Decision {
			d := arb.pending_decision(sys)
			fmt.printfln("%s: dodge with %s? yes", arb.event_name(sys, d.event), arb.status_name(sys, d.status))
			asked = true
			r = arb.decide(sys, true).use
		}
		if asked {
			break // a miss never asks: strike again until one lands
		}
	}
	fmt.printfln("the mage has %v health", arb.to_int(arb.resource_get(sys, mage, ids.health)))

	// An async AI turn: the shaman looks for someone to heal while the game keeps drawing.
	Plan :: struct { shaman, ally: arb.Entity, mend: arb.Ability_Id, heals: bool }
	plan := Plan{shaman = shaman, ally = goblin, mend = mend}
	arb.resource_add(sys, goblin, ids.health, arb.num(-3)) // the goblin is hurt
	arb.run_async(sys, proc(sys: ^arb.System, user: rawptr) {
		p := (^Plan)(user)
		p.heals, _ = arb.can_use(sys, p.shaman, p.mend, {entities = {p.ally}})
	}, &plan)
	arb.async_wait(sys)
	fmt.printfln("the shaman %s", plan.heals ? "can mend the goblin" : "has no one to mend")
	if plan.heals {
		arb.use_ability(sys, shaman, mend, {entities = {goblin}})
	}

	// Save at idle, then load it back: the same world, the same handles.
	before := arb.world_hash(sys)
	buf := make([]byte, arb.save_size(sys))
	defer delete(buf)
	n, err := arb.save_world(sys, buf)
	if err != .None || arb.load_world(sys, buf[:n]) != .None || arb.world_hash(sys) != before {
		fmt.println("save and load did not round-trip")
		os.exit(1)
	}
	fmt.printfln("saved %d bytes and loaded them back; the goblin has %v health",
		n, arb.to_int(arb.resource_get(sys, goblin, ids.health)))
}

// Base modules from disk; the mod from memory (a real game reads the player's mod folder).
Mod_Files :: struct {
	root: string,
}

mod_files :: proc(d: ^Mod_Files) -> arb.File_Provider {
	list :: proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
		d := (^Mod_Files)(user)
		paths := make([dynamic]string, 0, 16, allocator)
		if module == "shaman" {
			append(&paths, strings.clone("shaman/module.writ", allocator), strings.clone("shaman/rules.writ", allocator))
			return paths[:], true
		}
		infos, _ := os.read_all_directory_by_path(strings.concatenate({d.root, module}, context.temp_allocator), context.temp_allocator)
		for info in infos {
			if strings.has_suffix(info.name, ".writ") {
				append(&paths, strings.concatenate({module, "/", info.name}, allocator))
			}
		}
		return paths[:], len(paths) > 0
	}
	read :: proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
		d := (^Mod_Files)(user)
		switch path {
		case "shaman/module.writ": return transmute([]byte)strings.clone(MOD_MANIFEST, allocator), true
		case "shaman/rules.writ":  return transmute([]byte)strings.clone(MOD_RULES, allocator), true
		}
		data, err := os.read_entire_file_from_path(strings.concatenate({d.root, path}, context.temp_allocator), allocator)
		return data, err == nil
	}
	return {user = d, list_files = list, read_file = read}
}
```

It prints:

```
tutorial::Damaged: dodge with tutorial::Dodge? yes
the mage has 10 health
the shaman can mend the goblin
saved 982 bytes and loaded them back; the goblin has 8 health
```

## 9. Testing content

- **Diagnostics:** `writ_check` prints a module's problems without starting the game
  (`build writ_check content tutorial`); run it on every content change.
- **Golden logs:** with a fixed seed and fixed choices a fight always gives the same log.
  Record a few fights as text files and compare on every change: any rules change shows up as
  a diff to review. The library's own tests do this (`tests/golden`).
- **World hashes:** `world_hash(sys)` sums the whole simulation; two runs that should agree
  can be compared in one number.
- **Fuzzing:** `writ_fuzz` generates and mutates content and plays it, to find what breaks the
  compiler or the rules; `writ_gen` generates large content sets to measure load times.
- **Budgets:** play the largest session the game will have and read the high-water marks
  (chapter 1).

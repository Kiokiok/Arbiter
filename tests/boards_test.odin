package arbiter_tests

import "core:math"
import "core:strings"
import "core:testing"
import arb "../arbiter"

/*
P11b: one content on five boards. The library sees places, areas, measures and sight kinds by
name; each board answers them in its own geometry:
- Grid:  square cells (x, y) with a height z. Distance: steps (Chebyshev, the default),
         `measure.walk` (steps + climb), `measure.reach` (the larger of steps and height).
- Hex:   axial (q, r). Distance: hex steps.
- Tri:   triangles (a, b, c), a + b + c in {1, 2}. Distance: |da| + |db| + |dc|.
- Free:  centimeters (x, y). Distance: straight line, in meters.
- Slots: ranks of a formation (rank, lane). Distance: ranks apart; a Burst is one rank.
*/

@(private="file")
Board_Kind :: enum {
	Grid,
	Hex,
	Tri,
	Free,
	Slots,
}

@(private="file")
Cell :: [3]i32

@(private="file")
Board :: struct {
	kind:     Board_Kind,
	sys:      ^arb.System,
	at:       map[arb.Entity]Cell,
	placed:   [dynamic]arb.Entity,
	covered:  [dynamic]arb.Entity, // behind cover: not seen from any place
	measures: [dynamic]arb.Tag_Id,
	kinds:    [dynamic]arb.Tag_Id,
	extra_places: int,             // candidate places beyond the entities' own (truncation)
	burst:    arb.Area_Id,
}

// Places pack the cell: 16 bits per coordinate, offset so negatives fit.
@(private="file")
cell_place :: proc(c: Cell) -> arb.Place {
	return arb.Place(u64(u16(c.x + 32768)) | u64(u16(c.y + 32768)) << 16 | u64(u16(c.z + 32768)) << 32)
}

@(private="file")
place_cell :: proc(p: arb.Place) -> Cell {
	return {i32(u16(p)) - 32768, i32(u16(p >> 16)) - 32768, i32(u16(p >> 32)) - 32768}
}

@(private="file")
spot_cell :: proc(b: ^Board, s: arb.Spot) -> Cell {
	return b.at[s.entity] if s.entity != {} else place_cell(s.place)
}

@(private="file")
board_distance :: proc(b: ^Board, x, y: Cell, measure: arb.Tag_Id) -> arb.Number {
	d := x - y
	switch b.kind {
	case .Grid:
		steps := max(abs(d.x), abs(d.y))
		switch arb.tag_name(b.sys, measure) {
		case "board::measure.walk":  return arb.num(i64(steps + abs(d.z)))
		case "board::measure.reach": return arb.num(i64(max(steps, abs(d.z))))
		}
		return arb.num(i64(steps))
	case .Hex:
		return arb.num(i64((abs(d.x) + abs(d.y) + abs(d.x + d.y)) / 2))
	case .Tri:
		return arb.num(i64(abs(d.x) + abs(d.y) + abs(d.z)))
	case .Free:
		return arb.num_from_f64(math.sqrt(f64(d.x) * f64(d.x) + f64(d.y) * f64(d.y)) / 100)
	case .Slots:
		return arb.num(i64(abs(d.x)))
	}
	return {}
}

@(private="file")
board_callbacks :: proc(b: ^Board) -> arb.World_Callbacks {
	return {
		user = b,
		distance = proc(user: rawptr, x, y: arb.Spot, measure: arb.Tag_Id) -> arb.Number {
			b := (^Board)(user)
			append(&b.measures, measure)
			return board_distance(b, spot_cell(b, x), spot_cell(b, y), measure)
		},
		line_of_sight = proc(user: rawptr, x, y: arb.Spot, kind: arb.Tag_Id) -> bool {
			b := (^Board)(user)
			append(&b.kinds, kind)
			for e in b.covered {
				if (x.entity == {} && y.entity == e) || (y.entity == {} && x.entity == e) {
					return false
				}
			}
			return true
		},
		place_of = proc(user: rawptr, e: arb.Entity) -> arb.Place {
			b := (^Board)(user)
			return cell_place(b.at[e])
		},
		query_area = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int {
			b := (^Board)(user)
			n := 0
			center := place_cell(q.place)
			for e in b.placed {
				if !arb.is_alive(b.sys, e) || q.area != b.burst {
					continue
				}
				c := b.at[e]
				inside := board_distance(b, c, center, 0).i <= q.params[0].i
				if b.kind == .Slots {
					inside = c.x == center.x && arb.num(i64(abs(c.y - center.y))).i <= q.params[0].i // one rank
				}
				if inside && n < len(out) {
					out[n] = e
					n += 1
				}
			}
			return n
		},
		candidate_entities = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Entity) -> int {
			b := (^Board)(user)
			n := 0
			for e in b.placed {
				if arb.is_alive(b.sys, e) && (q.range.i == 0 || board_distance(b, b.at[q.caster], b.at[e], q.measure).i <= q.range.i) {
					if n < len(out) {
						out[n] = e
					}
					n += 1
				}
			}
			return n
		},
		candidate_places = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Place) -> int {
			b := (^Board)(user)
			n := 0
			for e in b.placed {
				if arb.is_alive(b.sys, e) {
					if n < len(out) {
						out[n] = cell_place(b.at[e])
					}
					n += 1
				}
			}
			for i in 0 ..< b.extra_places {
				if n < len(out) {
					out[n] = cell_place({100 + i32(i), 0, 0})
				}
				n += 1
			}
			return n
		},
	}
}

// @move(entity, place): the game moves it on its board (not in previews: the board is the game's).
@(private="file")
board_move :: proc(sys: ^arb.System, e: arb.Entity, p: arb.Place) {
	if arb.in_preview(sys) {
		return
	}
	b := (^Board)(sys.callbacks.user)
	b.at[e] = place_cell(p)
}

@(private="file")
BOARD_SOURCE :: `
Stat    :: pipeline { flat: sum, result = base + flat }
level   :: attribute { pipeline = Stat, base = 1 }
hp      :: resource { max = 20 }
action  :: resource { max = 1 }
side    :: tag { a, b }
measure :: tag { walk, reach }
vision  :: tag { effect }

Burst :: area(radius)

Turn_Started :: event(entity: Entity)
Turn_Ended   :: event(entity: Entity)
Round_Ended  :: event()
Economy :: passive {
    on after Turn_Started when [ev.entity == owner] { set($action, 1) }
}

deal :: effect(t: Entity, n: Number) {
    modify(t.hp, -n)
}

Strike :: ability {
    cost   { action = 1 }
    target = single(range = 1)
    filter = target != caster && target.hp > 0
    resolve { deal(target, 4) }
}

Spear :: ability {
    cost   { action = 1 }
    target = single(range = 2, measure = measure.reach)
    filter = target != caster && target.hp > 0
    resolve { deal(target, 3) }
}

Shoot :: ability {
    cost   { action = 1 }
    target = single(range = 3 + $level, sight = vision.effect)
    filter = target != caster && target.hp > 0
    resolve { deal(target, 2) }
}

Blast :: ability {
    cost   { action = 1 }
    target = Burst(radius = 1, range = 3, cover = true)
    filter = target != caster
    resolve {
        for t in targets {
            deal(t, 3)
        }
    }
}

Leap :: ability {
    cost   { action = 1 }
    target = place(range = 2, measure = measure.walk)
    filter = place != place_of(caster)
    resolve { @move(caster, place) }
}

fighter :: template { statuses { Economy }, abilities { Strike, Spear, Shoot, Blast, Leap } }
`

// Cells at distance 0, 1, 2 and 4 along a line, on each board (and `near` 1 from `mid`).
@(private="file")
line_cells :: proc(k: Board_Kind) -> [4]Cell {
	switch k {
	case .Grid:  return {{0, 0, 0}, {1, 0, 0}, {2, 0, 0}, {4, 0, 0}}
	case .Hex:   return {{0, 0, 0}, {1, 0, 0}, {2, 0, 0}, {4, 0, 0}}
	case .Tri:   return {{0, 0, 1}, {1, 0, 1}, {1, 0, 0}, {2, 0, -1}}
	case .Free:  return {{0, 0, 0}, {100, 0, 0}, {200, 0, 0}, {400, 0, 0}}
	case .Slots: return {{0, 0, 0}, {1, 0, 0}, {2, 0, 0}, {4, 0, 0}}
	}
	return {}
}

@(private="file")
new_board :: proc(t: ^testing.T, b: ^Board, kind: Board_Kind) -> (^arb.System, bool) {
	b.kind = kind
	sys := new_system(seed = 3)
	b.sys = sys
	b.at = make(map[arb.Entity]Cell)
	sys.callbacks = board_callbacks(b)
	testing.expect_value(t, arb.register_native(sys, "move", board_move), arb.Error.None)
	if !load_source_module(t, sys, "board", BOARD_SOURCE) {
		return sys, false
	}
	b.burst, _ = arb.lookup_area(sys, "board::Burst")
	return sys, true
}

@(private="file")
free_board :: proc(b: ^Board) {
	delete(b.at)
	delete(b.placed)
	delete(b.covered)
	delete(b.measures)
	delete(b.kinds)
}

@(private="file")
put :: proc(t: ^testing.T, sys: ^arb.System, b: ^Board, c: Cell) -> arb.Entity {
	e := spawn_ok(t, sys, templ(t, sys, "board::fighter"))
	b.at[e] = c
	append(&b.placed, e)
	return e
}

@(test)
test_boards_targeting :: proc(t: ^testing.T) {
	for kind in Board_Kind {
		b: Board
		defer free_board(&b)
		sys, ok := new_board(t, &b, kind)
		defer free_system(sys)
		if !ok {
			return
		}
		cells := line_cells(kind)
		caster, near, mid, far := put(t, sys, &b, cells[0]), put(t, sys, &b, cells[1]), put(t, sys, &b, cells[2]), put(t, sys, &b, cells[3])
		ab :: proc(t: ^testing.T, sys: ^arb.System, name: string) -> arb.Ability_Id {
			return ability(t, sys, strings.concatenate({"board::", name}, context.temp_allocator))
		}
		reason :: proc(sys: ^arb.System, caster: arb.Entity, a: arb.Ability_Id, targets: arb.Targets) -> arb.Fail_Reason {
			_, fail := arb.can_use(sys, caster, a, targets)
			return fail.reason
		}
		strike, spear, shoot, blast, leap := ab(t, sys, "Strike"), ab(t, sys, "Spear"), ab(t, sys, "Shoot"), ab(t, sys, "Blast"), ab(t, sys, "Leap")

		// Ranges, by the board's default measure.
		testing.expectf(t, reason(sys, caster, strike, {entities = {near}}) == .None, "%v: strike near", kind)
		testing.expectf(t, reason(sys, caster, strike, {entities = {mid}}) == .Out_Of_Range, "%v: strike mid", kind)
		testing.expectf(t, reason(sys, caster, spear, {entities = {mid}}) == .None, "%v: spear mid", kind)
		testing.expectf(t, reason(sys, caster, spear, {entities = {far}}) == .Out_Of_Range, "%v: spear far", kind)
		// `range = 3 + $level`: 4 at level 1, so `far` (4 away) is in range.
		testing.expectf(t, reason(sys, caster, shoot, {entities = {far}}) == .None, "%v: shoot far", kind)

		// The measure and the sight kind reach the game.
		clear(&b.measures)
		clear(&b.kinds)
		reason(sys, caster, spear, {entities = {mid}})
		reason(sys, caster, shoot, {entities = {far}})
		testing.expectf(t, slice_contains(b.measures[:], tag(t, sys, "board::measure.reach")), "%v: measure", kind)
		testing.expectf(t, slice_contains(b.kinds[:], tag(t, sys, "board::vision.effect")), "%v: sight kind", kind)

		// An area at `near`'s place; `mid` is behind cover from it.
		hp := res(t, sys, "board::hp")
		append(&b.covered, mid)
		r := arb.use_ability(sys, caster, blast, {place = cell_place(cells[1])})
		testing.expectf(t, r.used, "%v: blast %v", kind, r)
		testing.expectf(t, arb.resource_get(sys, near, hp) == arb.num(17), "%v: near hit", kind)
		testing.expectf(t, arb.resource_get(sys, mid, hp) == arb.num(20), "%v: mid behind cover", kind)
		testing.expectf(t, arb.resource_get(sys, caster, hp) == arb.num(20), "%v: caster filtered", kind)
		testing.expectf(t, arb.resource_get(sys, far, hp) == arb.num(20), "%v: far outside", kind)
		clear(&b.covered)
		if kind != .Slots { // a Burst on the slot board is one rank: `mid` is never inside
			arb.resource_set(sys, caster, res(t, sys, "board::action"), arb.num(1))
			arb.use_ability(sys, caster, blast, {place = cell_place(cells[1])})
			testing.expectf(t, arb.resource_get(sys, mid, hp) == arb.num(17), "%v: mid without cover", kind)
		}
		testing.expectf(t, reason(sys, caster, blast, {place = cell_place(cells[3] * 2)}) == .Out_Of_Range, "%v: blast too far", kind)

		// A place target: the native moves the caster there.
		arb.resource_set(sys, caster, res(t, sys, "board::action"), arb.num(1))
		testing.expectf(t, reason(sys, caster, leap, {place = cell_place(cells[0])}) == .Filtered, "%v: leap in place", kind)
		testing.expectf(t, reason(sys, caster, leap, {place = cell_place(cells[3])}) == .Out_Of_Range, "%v: leap far", kind)
		r = arb.use_ability(sys, caster, leap, {place = cell_place(cells[2])})
		testing.expectf(t, r.used, "%v: leap %v", kind, r)
		testing.expectf(t, b.at[caster] == cells[2], "%v: moved to %v", kind, b.at[caster])
	}
}

// Height on the grid: the default measure ignores it, `reach` does not, `walk` adds the climb.
@(test)
test_boards_grid_height :: proc(t: ^testing.T) {
	b: Board
	defer free_board(&b)
	sys, ok := new_board(t, &b, .Grid)
	defer free_system(sys)
	if !ok {
		return
	}
	caster := put(t, sys, &b, {0, 0, 0})
	ledge := put(t, sys, &b, {1, 0, 3}) // one step away, three up
	_, fail := arb.can_use(sys, caster, ability(t, sys, "board::Strike"), {entities = {ledge}})
	testing.expect_value(t, fail.reason, arb.Fail_Reason.None)
	_, fail = arb.can_use(sys, caster, ability(t, sys, "board::Spear"), {entities = {ledge}})
	testing.expect_value(t, fail.reason, arb.Fail_Reason.Out_Of_Range)
	_, fail = arb.can_use(sys, caster, ability(t, sys, "board::Leap"), {place = cell_place({1, 0, 3})})
	testing.expect_value(t, fail.reason, arb.Fail_Reason.Out_Of_Range) // walk: 1 + 3
	_, fail = arb.can_use(sys, caster, ability(t, sys, "board::Leap"), {place = cell_place({1, 0, 1})})
	testing.expect_value(t, fail.reason, arb.Fail_Reason.None)          // walk: 1 + 1
}

// Candidates come from the game: entities within range outside combat, places for place and
// area targets; more than fit is reported.
@(test)
test_boards_candidates :: proc(t: ^testing.T) {
	b: Board
	defer free_board(&b)
	sys, ok := new_board(t, &b, .Hex)
	defer free_system(sys)
	if !ok {
		return
	}
	cells := line_cells(.Hex)
	caster, near := put(t, sys, &b, cells[0]), put(t, sys, &b, cells[1])
	put(t, sys, &b, cells[2])
	put(t, sys, &b, cells[3])
	options: [8]arb.Target_Option
	n, total, cut := arb.query_targets(sys, caster, ability(t, sys, "board::Strike"), options[:])
	testing.expect(t, n == 2 && total == 2 && !cut) // within range 1: the caster and `near`
	testing.expect(t, options[0].entity == caster && options[0].fail.reason == .Filtered)
	testing.expect(t, options[1].entity == near && options[1].fail.reason == .None)

	n, total, cut = arb.query_targets(sys, caster, ability(t, sys, "board::Leap"), options[:])
	testing.expect(t, n == 4 && total == 4 && !cut)
	for o in options[:n] {
		testing.expect(t, o.entity == {} && o.place != 0)
	}
	testing.expect_value(t, options[0].fail.reason, arb.Fail_Reason.Filtered)     // where the caster stands
	testing.expect_value(t, options[1].fail.reason, arb.Fail_Reason.None)
	testing.expect_value(t, options[3].fail.reason, arb.Fail_Reason.Out_Of_Range)

	// The game proposes more than the library takes: the rest is left out, and said so.
	b.extra_places = arb.MAX_CANDIDATES
	big: [512]arb.Target_Option
	n, total, cut = arb.query_targets(sys, caster, ability(t, sys, "board::Blast"), big[:])
	testing.expect(t, n == arb.MAX_CANDIDATES && total == arb.MAX_CANDIDATES && cut)
	n, total, cut = arb.query_targets(sys, caster, ability(t, sys, "board::Blast"), options[:])
	testing.expect(t, n == len(options) && total == arb.MAX_CANDIDATES && cut)
}

// The dummy AI fights on three boards; inline and async give the same fight.
@(test)
test_boards_ai :: proc(t: ^testing.T) {
	for kind in ([]Board_Kind{.Grid, .Hex, .Slots}) {
		hashes: [2]u64
		logs: [2]string
		for async, i in ([]bool{false, true}) {
			b: Board
			sys, ok := new_board(t, &b, kind)
			if !ok {
				free_board(&b)
				free_system(sys)
				return
			}
			a, bt := tag(t, sys, "board::side.a"), tag(t, sys, "board::side.b")
			cells := line_cells(kind)
			us := []arb.Entity{put(t, sys, &b, cells[0]), put(t, sys, &b, cells[1])}
			them := []arb.Entity{put(t, sys, &b, cells[2]), put(t, sys, &b, cells[3])}
			for e in us {
				arb.add_tag(sys, e, a)
			}
			for e in them {
				arb.add_tag(sys, e, bt)
			}
			ai := Dummy_AI{health = res(t, sys, "board::hp"), down_at = arb.num(0), sides = {a, bt}, result = new_result()}
			cursor := arb.log_cursor(sys)
			all := []arb.Entity{us[0], us[1], them[0], them[1]}
			actions := ai_fight(t, sys, &ai, all, "board", "", 4, async) // no initiative: the order given
			testing.expectf(t, actions >= 4, "%v: %d actions", kind, actions)
			arb.end_interactive(sys)
			hashes[i] = arb.world_hash(sys)
			logs[i] = strings.clone(log_text(sys, cursor), context.temp_allocator)
			free(ai.result)
			free_board(&b)
			free_system(sys)
		}
		testing.expectf(t, hashes[0] == hashes[1], "%v: async differs", kind)
		testing.expectf(t, logs[0] == logs[1], "%v: logs differ", kind)
		testing.expectf(t, strings.contains(logs[0], "board::"), "%v: something happened", kind)
	}
}

@(private="file")
slice_contains :: proc(xs: []arb.Tag_Id, x: arb.Tag_Id) -> bool {
	for y in xs {
		if y == x {
			return true
		}
	}
	return false
}

@(private="file")
load_source_module :: proc(t: ^testing.T, sys: ^arb.System, module, source: string, loc := #caller_location) -> bool {
	files := make(map[string]string, context.temp_allocator)
	files[strings.concatenate({module, "/module.writ"}, context.temp_allocator)] = strings.concatenate({"module ", module, "\n"}, context.temp_allocator)
	files[strings.concatenate({module, "/main.writ"}, context.temp_allocator)] = source
	result := compile_files(sys, files, {module})
	defer arb.compile_result_destroy(result, context.allocator)
	testing.expect(t, result.ok, diagnostics_text(result.diagnostics, context.temp_allocator), loc = loc)
	return result.ok
}

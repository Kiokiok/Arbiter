#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Using abilities.

	ok, fail := arb.can_use(sys, wizard, fire_bolt, {entities = {goblin}})
	result := arb.use_ability(sys, wizard, fire_bolt, {entities = {goblin}})

`can_use` checks without changing anything: the caster, the ability's arguments, the targets
(count, range and line of sight through World_Callbacks, the `filter`), `requires`, and the
costs. `use_ability` runs the same checks, then:

	1. pays the costs
	2. emits Ability_Used (before): a listener may cancel it, e.g. a counterspell; the costs stay paid
	3. runs `resolve`
	4. emits Ability_Used (after)

Targets come from the game: entities for `single` and `multi`, a place for `place` and areas.
Area targets are the entities the game's `query_area` reports, sorted by spawn order so the
result does not depend on the order the game returns them, then filtered. An area that contains
nobody is still used. `self` needs no targets.

While a callback runs, the game must not change the library: those calls fail with
`.Invalid_State`.
*/

MAX_TARGETS    :: #config(ARBITER_MAX_TARGETS, 64)      // targets of one ability use
TARGET_SCRATCH :: #config(ARBITER_TARGET_SCRATCH, 1024) // target lists of nested uses

/*
A place on the game's board, in the game's own terms: a packed (x, y, z) on a grid, (q, r) on
hexes, a slot on a board, an index into the game's table of coordinates in free range. The
library only compares places and hands them back to the game.
*/
Place :: distinct u64

// An entity, or a place when `entity` is zero: what the geometry callbacks compare.
Spot :: struct {
	entity: Entity,
	place:  Place,
}

@(private="package")
spot_of :: proc {spot_of_entity, spot_of_place}
@(private="package")
spot_of_entity :: #force_inline proc "contextless" (e: Entity) -> Spot { return {entity = e} }
@(private="package")
spot_of_place  :: #force_inline proc "contextless" (p: Place) -> Spot  { return {place = p} }

Targets :: struct {
	entities: []Entity, // single, multi
	place:    Place,    // place targets; the place of an area
}

MAX_AREA_PARAMS :: 8

// What `query_area` answers: the entities inside `area` (its parameters in declaration order)
// at `place`, used by `caster` (cones and lines start at the caster).
Area_Query :: struct {
	area:     Area_Id,
	caster:   Entity,
	place:    Place,
	params:   [MAX_AREA_PARAMS]Number,
	n_params: int,
}

// What `candidate_entities` and `candidate_places` answer: where `caster` might use `ability`,
// within `range` by `measure` (0: unlimited). Candidates are checked like `can_use` afterwards,
// so the game may propose more than fit.
Candidate_Query :: struct {
	caster:  Entity,
	ability: Ability_Id,
	kind:    Target_Kind,
	range:   Number,
	measure: Tag_Id,
}

Fail_Reason :: enum u8 {
	None,
	Not_Loaded,
	Unknown_Ability,
	Invalid_Caster,   // stale, or being destroyed
	Invalid_State,    // called from inside a world callback
	Wrong_Arguments,  // the ability's parameters do not match
	Target_Count,     // single: one target; multi: 1..count; self and areas: none
	Invalid_Target,   // a stale or pending-destroy entity (`target` is its index)
	Duplicate_Target,
	Out_Of_Range,     // `target` is its index (-1: the area's point)
	No_Line_Of_Sight,
	Filtered,         // the ability's `filter` refused this target
	No_World,         // range, sight or areas need a World_Callbacks function the game did not set
	Requirements,     // `requires` is false
	Not_Enough,       // `resource` is the one that is short
	Too_Many_Targets, // the target scratch is full (ARBITER_TARGET_SCRATCH)
	Dormant,          // the caster, or `target` (its index), is dormant (set_dormant)
}

Fail :: struct {
	reason:   Fail_Reason,
	target:   int,         // index in Targets.entities, when about one target
	resource: Resource_Id, // .Not_Enough
}

Use_Result :: struct {
	used:      bool, // resolve ran
	cancelled: bool, // a listener cancelled it after the costs were paid
	fail:      Fail, // why it could not be used (nothing changed)
	err:       Error,
}

can_use :: proc(sys: ^System, caster: Entity, ability: Ability_Id, targets: Targets, args: ..Arg) -> (bool, Fail) {
	mark := sys.target_top
	defer sys.target_top = mark
	root := action_begin(sys)
	defer action_end(sys, root)
	_, fail := prepare_use(sys, caster, ability, targets, args)
	return fail.reason == .None, fail
}

use_ability :: proc(sys: ^System, caster: Entity, ability: Ability_Id, targets: Targets, args: ..Arg) -> (result: Use_Result) {
	if err := lock_error(sys); err != .None {
		result.fail = {reason = .Invalid_State}
		result.err = err
		return
	}
	if on_worker_needed(sys) {
		return use_on_worker(sys, caster, ability, targets, args)
	}
	mark := sys.target_top
	defer sys.target_top = mark
	root := action_begin(sys)
	defer action_end(sys, root)
	events := sys.queue_len
	defer flush_events(sys, events)

	call: Use_Call
	call, result.fail = prepare_use(sys, caster, ability, targets, args)
	if result.fail.reason != .None {
		return
	}
	defs := sys.defs
	ab := defs.abilities[ability]
	for cost in defs.ability_costs[ab.costs.first:][:ab.costs.count] {
		amount := ability_value(sys, cost.value, call.args[:call.n])
		resource_add(sys, caster, cost.resource, number_neg(amount.num))
	}

	first := call.args[1].ent
	count := list_count(call.args[2])
	log_push(sys, {kind = .Ability_Used, entity = caster, id = u32(ability), old = transmute(i64)first, new = i64(count)})

	// Every cue until Ability_Finished belongs to this use, with the caster as source.
	sys.next_use += 1
	outer := sys.cue_ctx
	sys.cue_ctx = {use = sys.next_use, source = caster}
	defer sys.cue_ctx = outer
	defer log_push(sys, {kind = .Scope_End, aux = u16(Log_Scope.Ability), id = u32(ability)})
	use_cue := Cue{ability = ability, entity = caster, target = first, count = i32(count), place = targets.place}
	use_cue.kind = .Ability_Started
	push_cue(sys, use_cue)

	level := ab.level != 0 ? ability_value(sys, ab.level, call.args[:call.n]).num : Number{}
	payload := [6]Value{{ent = caster}, {id = u32(ability)}, {ent = first}, {num = num(i64(count))}, {num = level}, {}}
	limit := sys.next_seq
	dispatch(sys, Event_Id(Lifecycle_Event.Ability_Used), payload[:], .Before, limit)
	if payload[5].b {
		log_push(sys, {kind = .Ability_Cancelled, entity = caster, id = u32(ability)})
		use_cue.kind = .Ability_Cancelled
		push_cue(sys, use_cue)
		result.cancelled = true
		return
	}
	_, result.err = vm_run(sys, &sys.vm, &sys.rng, code_view(defs), ab.resolve, nil, call.args[:call.n])
	result.used = true
	dispatch(sys, Event_Id(Lifecycle_Event.Ability_Used), payload[:], .After, limit)
	use_cue.kind = .Ability_Finished
	push_cue(sys, use_cue)
	if result.err == .None && sys.action.aborted {
		result.err = .Budget_Exceeded
	}
	return
}

/*
`Rebuke_Strike<owner, ev.source>()` in DSL code: a nested use, with everything `use_ability`
does (checks, costs, Ability_Used, its own cue group). One that cannot be used logs why and does
nothing else. Nested uses count towards the event depth limit, which bounds uses that trigger
each other through listeners.
*/
@(private="package")
use_op :: proc(sys: ^System, ins: Instr, r: [^]Value) {
	defs := sys.defs
	ability := Ability_Id(instr_bx(ins))
	a := int(instr_a(ins))
	caster := r[a].ent
	targets: [MAX_TARGETS]Entity
	n := 0
	place: Place
	#partial switch defs.abilities[ability].target {
	case .Place, .Area:
		place = Place(r[a + 1].raw) // `Smite_Ground<caster, place>()`: the checker made it a Place
	case:
		if instr_op(ins) == .Use_List {
			n = min(list_count(r[a + 1]), MAX_TARGETS)
			for i in 0 ..< n {
				targets[i] = list_get(sys, r[a + 1], num(i64(i)))
			}
		} else if r[a + 1].ent != {} {
			targets[0] = r[a + 1].ent
			n = 1
		}
	}
	ab := defs.abilities[ability]
	types := defs.param_types[ab.params.first:][:ab.params.count]
	args: [MAX_EFFECT_PARAMS]Arg
	for t, i in types {
		args[i] = {t, r[a + 2 + i]}
	}
	act := &sys.action
	if act.event_depth >= MAX_EVENT_DEPTH {
		action_abort(sys, .Event_Depth)
		return
	}
	act.event_depth += 1
	budget_note(&sys.budgets, .Event_Depth, act.event_depth)
	result := use_ability(sys, caster, ability, {entities = targets[:n], place = place}, ..args[:len(types)])
	act.event_depth -= 1
	if result.fail.reason != .None {
		log_push(sys, {kind = .Use_Failed, entity = caster, id = u32(ability), aux = u16(result.fail.reason)})
	}
}

@(private="file")
Use_Call :: struct {
	args: [MAX_EFFECT_PARAMS]Value, // caster, target, targets, params...
	n:    int,
}

// Every check of can_use. The target list is left on the target scratch (the caller resets it).
@(private="file")
prepare_use :: proc(sys: ^System, caster: Entity, ability: Ability_Id, targets: Targets, args: []Arg) -> (call: Use_Call, fail: Fail) {
	fail.target = -1
	defs := sys.defs
	switch {
	case defs == nil:
		fail.reason = .Not_Loaded
		return
	case sys.in_callback:
		fail.reason = .Invalid_State
		return
	case ability == 0 || int(ability) >= len(defs.abilities):
		fail.reason = .Unknown_Ability
		return
	}
	data, alive := hm.get(&sys.entities, caster)
	if !alive || .Pending_Destroy in data.flags {
		fail.reason = .Invalid_Caster
		return
	}
	if .Dormant in data.flags {
		fail.reason = .Dormant
		return
	}
	ab := defs.abilities[ability]
	types := defs.param_types[ab.params.first:][:ab.params.count]
	if len(args) != len(types) {
		fail.reason = .Wrong_Arguments
		return
	}
	call.args[0] = {ent = caster}
	call.args[2] = list_value(sys.target_top, 0)
	for a, i in args {
		if a.type != types[i] || a.type == .List {
			fail.reason = .Wrong_Arguments
			return
		}
		call.args[ABILITY_PARAMS + i] = a.value
	}
	call.n = ABILITY_PARAMS + len(args)
	// range, count and the area's values read the caster and the parameters: no target yet.
	range := ability_number(sys, ab.range, call.args[:call.n])

	// Targets, into the scratch list.
	start := sys.target_top
	switch ab.target {
	case .Self:
		if len(targets.entities) != 0 {
			fail.reason = .Target_Count
			return
		}
		if !push_target(sys, caster) {
			fail.reason = .Too_Many_Targets
			return
		}
	case .Single, .Multi:
		most := 1
		if ab.target == .Multi {
			most = int(clamp(number_floor(ability_number(sys, ab.count, call.args[:call.n])), 1, MAX_TARGETS))
		}
		if len(targets.entities) < 1 || len(targets.entities) > most {
			fail.reason = .Target_Count
			return
		}
		for t, i in targets.entities {
			fail.target = i
			td, ok := hm.get(&sys.entities, t)
			if !ok || .Pending_Destroy in td.flags {
				fail.reason = .Invalid_Target
				return
			}
			if .Dormant in td.flags {
				fail.reason = .Dormant
				return
			}
			for other in targets.entities[:i] {
				if other == t {
					fail.reason = .Duplicate_Target
					return
				}
			}
			if fail.reason = reach(sys, ab, range, caster, spot_of(t)); fail.reason != .None {
				return
			}
			call.args[1] = {ent = t}
			call.args[2] = list_value(start, sys.target_top - start)
			if ab.filter != 0 && !ability_value(sys, ab.filter, call.args[:call.n]).b {
				fail.reason = .Filtered
				return
			}
			if !push_target(sys, t) {
				fail.reason = .Too_Many_Targets
				return
			}
		}
		fail.target = -1
	case .Place:
		if len(targets.entities) != 0 {
			fail.reason = .Target_Count
			return
		}
		if fail.reason = reach(sys, ab, range, caster, spot_of(targets.place)); fail.reason != .None {
			return
		}
		call.args[3] = {raw = u64(targets.place)}
		if ab.filter != 0 && !ability_value(sys, ab.filter, call.args[:call.n]).b {
			fail.reason = .Filtered // a place filter: `target` is zero, `place` bound
			return
		}
	case .Area:
		if len(targets.entities) != 0 {
			fail.reason = .Target_Count
			return
		}
		if fail.reason = reach(sys, ab, range, caster, spot_of(targets.place)); fail.reason != .None {
			return
		}
		q := Area_Query{area = ab.area, caster = caster, place = targets.place, n_params = int(ab.area_args.count)}
		for v, i in defs.ability_values[ab.area_args.first:][:ab.area_args.count] {
			q.params[i] = ability_number(sys, v, call.args[:call.n])
		}
		call.args[3] = {raw = u64(targets.place)}
		found: [MAX_TARGETS]Entity
		n, has := world_query_area(sys, q, found[:])
		if !has {
			fail.reason = .No_World
			return
		}
		inside := found[:n]
		sort_by_spawn(sys, inside)
		for t, i in inside {
			td, ok := hm.get(&sys.entities, t)
			if !ok || td.flags & INACTIVE != {} || (i > 0 && inside[i - 1] == t) {
				continue // stale, inactive, or reported twice by the game
			}
			if ab.cover {
				if seen, known := world_line_of_sight(sys, spot_of(targets.place), spot_of(t), ab.sight_kind); known && !seen {
					continue // behind cover from the area's place
				}
			}
			call.args[1] = {ent = t}
			call.args[2] = list_value(start, sys.target_top - start)
			if ab.filter != 0 && !ability_value(sys, ab.filter, call.args[:call.n]).b {
				continue
			}
			if !push_target(sys, t) {
				fail.reason = .Too_Many_Targets
				return
			}
		}
	}
	count := sys.target_top - start
	call.args[1] = {ent = count > 0 ? sys.target_buf[start] : {}}
	call.args[2] = list_value(start, count)
	call.args[3] = {raw = u64(targets.place)}

	if ab.requires != 0 && !ability_value(sys, ab.requires, call.args[:call.n]).b {
		fail.reason = .Requirements
		return
	}
	for cost in defs.ability_costs[ab.costs.first:][:ab.costs.count] {
		need := ability_value(sys, cost.value, call.args[:call.n])
		if resource_get(sys, caster, cost.resource).i < need.num.i {
			fail.reason = .Not_Enough
			fail.resource = cost.resource
			return
		}
	}
	return
}

/*
can_use without targets (query_abilities): the caster, `requires` and the costs with no target
(`target` is zero, `targets` empty), or the whole check for `self`. `partial`: targets or
arguments are still to be checked, so a full can_use may still refuse.
*/
@(private="package")
check_untargeted :: proc(sys: ^System, caster: Entity, ability: Ability_Id) -> (fail: Fail, partial: bool) {
	mark := sys.target_top
	defer sys.target_top = mark
	root := action_begin(sys)
	defer action_end(sys, root)
	fail.target = -1
	defs := sys.defs
	data, alive := hm.get(&sys.entities, caster)
	switch {
	case sys.in_callback:
		fail.reason = .Invalid_State
		return
	case !alive || .Pending_Destroy in data.flags:
		fail.reason = .Invalid_Caster
		return
	case .Dormant in data.flags:
		fail.reason = .Dormant
		return
	}
	ab := defs.abilities[ability]
	if ab.params.count > 0 {
		return fail, true // requires and costs may read the arguments
	}
	if ab.target == .Self {
		_, fail = prepare_use(sys, caster, ability, {}, nil)
		return fail, false
	}
	args := [ABILITY_PARAMS]Value{{ent = caster}, {}, list_value(sys.target_top, 0), {}}
	if ab.requires != 0 && !ability_value(sys, ab.requires, args[:]).b {
		fail.reason = .Requirements
		return
	}
	for cost in defs.ability_costs[ab.costs.first:][:ab.costs.count] {
		if resource_get(sys, caster, cost.resource).i < ability_value(sys, cost.value, args[:]).num.i {
			fail.reason = .Not_Enough
			fail.resource = cost.resource
			return
		}
	}
	return fail, true
}

@(private="file")
push_target :: proc(sys: ^System, e: Entity) -> bool {
	if sys.target_top >= TARGET_SCRATCH {
		budget_fail(&sys.budgets, .Targets)
		return false
	}
	sys.target_buf[sys.target_top] = e
	sys.target_top += 1
	budget_note(&sys.budgets, .Targets, sys.target_top)
	return true
}

// Insertion sort by creation sequence: at most MAX_TARGETS entities.
@(private="file")
sort_by_spawn :: proc(sys: ^System, es: []Entity) {
	seq :: proc(sys: ^System, e: Entity) -> u32 {
		d, ok := hm.get(&sys.entities, e)
		return d.seq if ok else max(u32)
	}
	for i in 1 ..< len(es) {
		x := es[i]
		sx := seq(sys, x)
		j := i
		for j > 0 && seq(sys, es[j - 1]) > sx {
			es[j] = es[j - 1]
			j -= 1
		}
		es[j] = x
	}
}

// An ability proc (requires, filter, cost) -> its value. They do not change the world.
@(private="file")
ability_value :: proc(sys: ^System, p: Proc_Id, args: []Value) -> Value {
	v, _ := vm_run(sys, &sys.vm, &sys.rng, code_view(sys.defs), p, nil, args)
	return v
}

// The range of `ability` used by `caster` with `args` (0: unlimited; a mismatched argument: 0).
@(private="package")
ability_range :: proc(sys: ^System, caster: Entity, ability: Ability_Id, args: []Arg) -> Number {
	defs := sys.defs
	ab := defs.abilities[ability]
	if ab.range.proc_ == 0 {
		return ab.range.value
	}
	types := defs.param_types[ab.params.first:][:ab.params.count]
	if len(args) != len(types) {
		return {}
	}
	values: [MAX_EFFECT_PARAMS]Value
	values[0] = {ent = caster}
	values[2] = list_value(sys.target_top, 0)
	for a, i in args {
		values[ABILITY_PARAMS + i] = a.value
	}
	root := action_begin(sys)
	defer action_end(sys, root)
	return ability_number(sys, ab.range, values[:ABILITY_PARAMS + len(args)])
}

@(private="package")
ability_number :: #force_inline proc(sys: ^System, v: Ability_Value, args: []Value) -> Number {
	return v.proc_ == 0 ? v.value : ability_value(sys, v.proc_, args).num
}

// The range and sight checks from the caster to a target, a place or an area's place.
@(private="file")
reach :: proc(sys: ^System, ab: Ability_Def, range: Number, caster: Entity, to: Spot) -> Fail_Reason {
	if range.i > 0 {
		d, has := world_distance(sys, spot_of(caster), to, ab.measure)
		if !has {
			return .No_World
		}
		if d.i > range.i {
			return .Out_Of_Range
		}
	}
	if ab.sight && to.entity != caster {
		seen, has := world_line_of_sight(sys, spot_of(caster), to, ab.sight_kind)
		if has && !seen {
			return .No_Line_Of_Sight
		}
	}
	return .None
}

// MARK: lists

// A list value: entities [offset, offset + count) of the target scratch.
@(private="package")
list_value :: #force_inline proc "contextless" (offset, count: int) -> Value {
	return Value{raw = u64(u32(offset)) | u64(u32(count)) << 32}
}

@(private="package")
list_count :: #force_inline proc "contextless" (v: Value) -> int {
	return int(u32(v.raw >> 32))
}

// Entity `index` of list `v`; zero outside it. Bounds are checked: lists are runtime values.
@(private="package")
list_get :: proc "contextless" (sys: ^System, v: Value, index: Number) -> Entity {
	offset, count := int(u32(v.raw)), list_count(v)
	i := number_floor(index)
	if i < 0 || i >= i64(count) || offset + count > TARGET_SCRATCH {
		return {}
	}
	return sys.target_buf[offset + int(i)]
}

// MARK: world callbacks

// `distance(a, b [, measure])`, `sees(a, b [, kind])` and `place_of(e)` in DSL code. Without
// the callback (headless tests) everyone is next to everyone and visible, and every entity is at
// place 0; a stale entity is at distance 0, not seen and nowhere.
@(private="package")
dsl_distance :: proc(sys: ^System, a, b: Spot, measure: Tag_Id) -> Number {
	if !spot_alive(sys, a) || !spot_alive(sys, b) {
		return {}
	}
	d, _ := world_distance(sys, a, b, measure)
	return d
}

@(private="package")
dsl_sees :: proc(sys: ^System, a, b: Spot, kind: Tag_Id) -> bool {
	if !spot_alive(sys, a) || !spot_alive(sys, b) {
		return false
	}
	seen, _ := world_line_of_sight(sys, a, b, kind)
	return seen
}

@(private="package")
dsl_place_of :: proc(sys: ^System, e: Entity) -> Place {
	cb := sys.callbacks
	if cb.place_of == nil || !is_alive(sys, e) {
		return 0
	}
	sys.in_callback = true
	defer sys.in_callback = false
	return cb.place_of(cb.user, e)
}

@(private="file")
spot_alive :: #force_inline proc(sys: ^System, s: Spot) -> bool {
	return s.entity == {} || is_alive(sys, s.entity)
}

// Whether `ability` has tag `t` or a tag below it (`spell` for `spell.evocation`).
ability_has_tag :: proc(sys: ^System, ability: Ability_Id, t: Tag_Id) -> bool {
	defs := sys.defs
	if defs == nil || ability == 0 || int(ability) >= len(defs.abilities) || t == 0 {
		return false
	}
	ab := defs.abilities[ability]
	for own in defs.ability_tags[ab.tags.first:][:ab.tags.count] {
		for x := own; x != 0; x = defs.tags[x].parent {
			if x == t {
				return true
			}
		}
	}
	return false
}

// Callbacks run with `in_callback` set: the game cannot change the library from inside them.
@(private="file")
world_distance :: proc(sys: ^System, a, b: Spot, measure: Tag_Id) -> (Number, bool) {
	cb := sys.callbacks
	if cb.distance == nil {
		return {}, false
	}
	sys.in_callback = true
	defer sys.in_callback = false
	return cb.distance(cb.user, a, b, measure), true
}

@(private="file")
world_line_of_sight :: proc(sys: ^System, a, b: Spot, kind: Tag_Id) -> (bool, bool) {
	cb := sys.callbacks
	if cb.line_of_sight == nil {
		return true, false
	}
	sys.in_callback = true
	defer sys.in_callback = false
	return cb.line_of_sight(cb.user, a, b, kind), true
}

@(private="file")
world_query_area :: proc(sys: ^System, q: Area_Query, out: []Entity) -> (int, bool) {
	cb := sys.callbacks
	if cb.query_area == nil {
		return 0, false
	}
	sys.in_callback = true
	defer sys.in_callback = false
	return clamp(cb.query_area(cb.user, q, out), 0, len(out)), true
}

// Candidates from the game; `n` may exceed len(out) (the rest is left out). -1: no callback.
@(private="package")
world_candidates :: proc(sys: ^System, q: Candidate_Query, entities: []Entity, places: []Place) -> int {
	cb := sys.callbacks
	sys.in_callback = true
	defer sys.in_callback = false
	if entities != nil {
		return cb.candidate_entities == nil ? -1 : max(cb.candidate_entities(cb.user, q, entities), 0)
	}
	return cb.candidate_places == nil ? -1 : max(cb.candidate_places(cb.user, q, places), 0)
}

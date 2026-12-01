#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Queries for the UI and the AI: what an entity can do, on whom, what it has. They change nothing,
allocate nothing, and write into the caller's slices: each returns how many entries it wrote and
how many there are, so a short slice can be retried with a longer one.

	usable: [16]arb.Usable_Ability
	n, _ := arb.query_abilities(sys, wizard, usable[:])
	for u in usable[:n] {
	    if u.fail.reason == .None { ... a button for u.ability, targets from query_targets ... }
	}
*/

// One ability of an entity, with what `can_use` says without targets.
Usable_Ability :: struct {
	ability: Ability_Id,
	fail:    Fail, // .None: usable as far as checked (the caster, `requires`, costs)
	partial: bool, // targets (or the ability's arguments) are still to check
}

// The abilities `e` has (grants.odin), in order of first grant, each checked without targets.
query_abilities :: proc(sys: ^System, e: Entity, out: []Usable_Ability) -> (written, total: int) {
	debug_read(sys)
	if sys.defs == nil || !is_alive(sys, e) {
		return 0, 0
	}
	n := int(sys.grant_count[e.idx])
	for i in 0 ..< min(n, len(out)) {
		ability := sys.grants[e.idx][i].ability
		fail, partial := check_untargeted(sys, e, ability)
		out[i] = {ability, fail, partial}
		written += 1
	}
	return written, n
}

Target_Option :: struct {
	entity: Entity, // single and multi
	place:  Place,  // place targets and areas
	fail:   Fail,   // can_use's answer with this one as the only target
}

MAX_CANDIDATES :: #config(ARBITER_MAX_CANDIDATES, 256) // candidates the game proposes per query

/*
The candidate targets of an ability, each checked like `can_use` with it as the only target:
- `single`, `multi`: the combatants in turn order during combat; otherwise the entities the
  game's `candidate_entities` proposes (none without it: the library never goes over every
  entity). Inactive entities are not candidates.
- `place`, areas: the places the game's `candidate_places` proposes.
- `self`: none.
`truncated`: the game proposed more than ARBITER_MAX_CANDIDATES, or `out` was too small.
*/
query_targets :: proc(sys: ^System, caster: Entity, ability: Ability_Id, out: []Target_Option, args: ..Arg) -> (written, total: int, truncated: bool) {
	debug_read(sys)
	defs := sys.defs
	if !ability_valid(defs, ability) {
		return
	}
	ab := defs.abilities[ability]
	consider :: proc(sys: ^System, caster: Entity, ability: Ability_Id, t: Entity, p: Place, out: []Target_Option, written, total: ^int, args: []Arg) {
		if t != {} {
			if data, ok := hm.get(&sys.entities, t); !ok || data.flags & INACTIVE != {} {
				return
			}
		}
		if total^ < len(out) {
			targets := Targets{place = p}
			one := [1]Entity{t}
			if t != {} {
				targets.entities = one[:]
			}
			_, fail := can_use(sys, caster, ability, targets, ..args)
			out[total^] = {t, p, fail}
			written^ += 1
		}
		total^ += 1
	}
	q := Candidate_Query{caster = caster, ability = ability, kind = ab.target, measure = ab.measure}
	#partial switch ab.target {
	case .Single, .Multi:
		q.range = ability_range(sys, caster, ability, args)
		found: [MAX_CANDIDATES]Entity
		n := world_candidates(sys, q, found[:], nil)
		truncated = n > len(found)
		for t in found[:clamp(n, 0, len(found))] {
			if t != {} { // a zero entity from the game is no candidate
				consider(sys, caster, ability, t, 0, out, &written, &total, args)
			}
		}
	case .Place, .Area:
		q.range = ability_range(sys, caster, ability, args)
		found: [MAX_CANDIDATES]Place
		n := world_candidates(sys, q, nil, found[:])
		truncated = n > len(found)
		for p in found[:clamp(n, 0, len(found))] {
			consider(sys, caster, ability, {}, p, out, &written, &total, args)
		}
	}
	truncated ||= total > written
	return
}

Status_Entry :: struct {
	status:    Status_Id,
	instance:  Status_Inst,
	stacks:    int,
	remaining: int,    // turns or rounds left (0 when permanent)
	permanent: bool,
	source:    Entity, // may be stale
}

// The status instances on `e` (passives included), in the order they were applied.
query_statuses :: proc(sys: ^System, e: Entity, out: []Status_Entry) -> (written, total: int) {
	debug_read(sys)
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return 0, 0
	}
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		if total < len(out) {
			permanent := sys.defs.statuses[st.def].duration_kind == .Permanent
			out[total] = {st.def, st.handle, int(st.stacks), permanent ? 0 : int(st.remaining), permanent, st.source}
			written += 1
		}
		total += 1
	}
	return
}

Resource_Entry :: struct {
	resource: Resource_Id,
	value:    Number,
	min:      Number,
	max:      Number, // max(i32) when unbounded
	bounded:  bool,
}

// Every resource of `e`, in declaration order.
query_resources :: proc(sys: ^System, e: Entity, out: []Resource_Entry) -> (written, total: int) {
	debug_read(sys)
	defs := sys.defs
	data, ok := hm.get(&sys.entities, e)
	if !ok || defs == nil {
		return 0, 0
	}
	total = len(defs.resources) - 1
	for r in 1 ..< min(len(defs.resources), len(out) + 1) {
		res := Resource_Id(r)
		out[written] = {res, num(sys.resources[e.idx][r]), num(i64(defs.resources[r].min)), num(max(resource_max_value(sys, data, res), i64(defs.resources[r].min))), defs.resources[r].max != 0}
		written += 1
	}
	return
}

// The `ai { }` hints of an ability (`kind = .Ability`) or a status (`.Status`), in source order.
query_ai_hints :: proc(sys: ^System, kind: Def_Kind, id: int, out: []AI_Hint) -> (written, total: int) {
	hints := ai_hints(sys, kind, id)
	return copy(out, hints), len(hints)
}

// One hint by key (see `lookup_hint_key`); false if that definition does not give it.
ai_hint :: proc(sys: ^System, kind: Def_Kind, id: int, key: Hint_Key) -> (AI_Hint, bool) {
	for h in ai_hints(sys, kind, id) {
		if h.key == key {
			return h, true
		}
	}
	return {}, false
}

@(private="file")
ai_hints :: proc(sys: ^System, kind: Def_Kind, id: int) -> []AI_Hint {
	defs := sys.defs
	if defs == nil || id <= 0 {
		return nil
	}
	r: Def_Range
	#partial switch kind {
	case .Ability:
		if id >= len(defs.abilities) {
			return nil
		}
		r = defs.abilities[id].hints
	case .Status:
		if id >= len(defs.statuses) {
			return nil
		}
		r = defs.statuses[id].hints
	case:
		return nil
	}
	return defs.hints[r.first:][:r.count]
}

#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Resources: whole-number pools (hp, actions, spell slots) with a min (fixed) and a max (an
expression over self's attributes, or unbounded).

The stored value is always within [min, max]: writes clamp, and when an attribute that a max
reads changes, the resource is re-clamped immediately (`attribute_changed`). So a resource
never depends on when it is read, and a lowered max that rises again does not refill it.
Every change raises Resource_Changed (entity, resource, old, new), delivered when the operation
is done. Refills are listeners on the game's events, e.g. `on Turn_Started(entity = owner) { set(owner.action, 1) }`.
*/

resource_get :: proc(sys: ^System, e: Entity, r: Resource_Id) -> Number {
	_, ok := hm.get(&sys.entities, e)
	if !ok || !resource_valid(sys.defs, r) {
		return {}
	}
	return num(sys.resources[e.idx][r])
}

// Its min (`min = -10`; 0 when not declared). A constant today; an entity is taken so a min
// formula can come later without an API change.
resource_min :: proc(sys: ^System, e: Entity, r: Resource_Id) -> Number {
	if !hm.is_valid(sys.entities, e) || !resource_valid(sys.defs, r) {
		return {}
	}
	return num(i64(sys.defs.resources[r].min))
}

resource_max :: proc(sys: ^System, e: Entity, r: Resource_Id) -> Number {
	data, ok := hm.get(&sys.entities, e)
	if !ok || !resource_valid(sys.defs, r) {
		return {}
	}
	return num(max(resource_max_value(sys, data, r), i64(sys.defs.resources[r].min))) // below min: min
}

// Sets the value, rounded down and clamped to [min, max].
resource_set :: proc(sys: ^System, e: Entity, r: Resource_Id, value: Number) -> Error {
	if err := lock_error(sys); err != .None {
		return err
	}
	mark := sys.queue_len
	defer flush_events(sys, mark)
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return .Invalid_Handle
	}
	if !resource_valid(sys.defs, r) {
		return .Invalid_Argument
	}
	resource_write(sys, data, r, resource_clamped(sys, data, r, number_floor(value)))
	return .None
}

// Adds `delta` (negative to spend), clamped. Returns the new value.
resource_add :: proc(sys: ^System, e: Entity, r: Resource_Id, delta: Number) -> (Number, Error) {
	if err := lock_error(sys); err != .None {
		return {}, err
	}
	mark := sys.queue_len
	defer flush_events(sys, mark)
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return {}, .Invalid_Handle
	}
	if !resource_valid(sys.defs, r) {
		return {}, .Invalid_Argument
	}
	current := num(sys.resources[e.idx][r])
	value := resource_clamped(sys, data, r, number_floor(number_add(current, delta)))
	resource_write(sys, data, r, value)
	return num(value), .None
}

// MARK: internal

@(private="package")
resource_valid :: #force_inline proc "contextless" (defs: ^Defs, r: Resource_Id) -> bool {
	return defs != nil && r > 0 && int(r) < len(defs.resources)
}

@(private="package")
resource_max_value :: proc(sys: ^System, data: ^Entity_Data, r: Resource_Id) -> i64 {
	defs := sys.defs
	def := defs.resources[r]
	if def.max == 0 {
		return i64(max(i32))
	}
	for d in def_list(defs, def.deps) {
		ensure_clean(sys, data, Attribute_Id(d))
	}
	ctx := Eval_Ctx{row = &sys.attr_cached[data.handle.idx], index = num(def.member)}
	v, err := vm_run(sys, &sys.vm, &sys.rng, code_view(defs), def.max, &ctx, nil)
	if err != .None {
		return i64(max(i32))
	}
	return clamp(number_floor(v.num), i64(min(i32)), i64(max(i32)))
}

// `value` clamped to [min, max]; if max < min, the result is min.
@(private="package")
resource_clamped :: proc(sys: ^System, data: ^Entity_Data, r: Resource_Id, value: i64) -> i32 {
	lo := i64(sys.defs.resources[r].min)
	hi := resource_max_value(sys, data, r)
	return i32(max(lo, min(value, hi)))
}

@(private="package")
resource_reclamp :: proc(sys: ^System, data: ^Entity_Data, r: Resource_Id) {
	current := sys.resources[data.handle.idx][r]
	resource_write(sys, data, r, resource_clamped(sys, data, r, i64(current)))
}

@(private="file")
resource_write :: proc(sys: ^System, data: ^Entity_Data, r: Resource_Id, value: i32) {
	idx := data.handle.idx
	old := sys.resources[idx][r]
	if old == value || !journal(sys, .Resource, data.handle, u16(r), old) {
		return
	}
	sys.resources[idx][r] = value
	log_push(sys, {kind = .Resource_Set, entity = data.handle, id = u32(r), old = num(old).i, new = num(value).i})
	queue_event(sys, .Resource_Changed, sys.next_seq, {ent = data.handle}, {id = u32(r)}, {num = num(old)}, {num = num(value)})
}

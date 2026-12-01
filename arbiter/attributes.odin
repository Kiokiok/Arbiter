#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Attribute values.

Each entity keeps, per attribute, a stored base (`attr_base`) and a cached final value
(`attr_cached`) with a dirty bit. Changes (base, modifiers) only mark the attribute and its
dependents dirty; the final value is recomputed when read:

	ensure_clean(a): recompute every dirty attribute a depends on (in evaluation order), then a.

The recompute proc of an attribute computes its base (stored or derived), runs the pipeline's
result over the folded buckets, and clamps to min/max.
*/

// Final value of attribute `a`. 0 for a stale entity or an invalid attribute.
// The clean case inline, one call only when the attribute is dirty. Indices are proven: `e.idx`
// by the handle check, `a` by `attribute_valid` (and `defs_verify`: at most MAX_ATTRIBUTES).
get :: proc(sys: ^System, e: Entity, a: Attribute_Id) -> Number #no_bounds_check {
	data, ok := hm.get(&sys.entities, e)
	defs := sys.defs
	if !ok || !attribute_valid(defs, a) {
		return {}
	}
	if is_dirty(sys, e.idx, a) {
		ensure_clean(sys, data, a)
	}
	return from_storage(sys.attr_cached[e.idx][a], defs.attributes[a].storage)
}

// Several attributes of one entity after one handle check (P12c, lever g): `out[i]` is
// `get(e, attrs[i])` for i < min(len(attrs), len(out)); an invalid id reads 0. A stale entity
// reads 0 everywhere and returns false.
get_many :: proc(sys: ^System, e: Entity, attrs: []Attribute_Id, out: []Number) -> bool #no_bounds_check {
	n := min(len(attrs), len(out))
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		for &v in out[:n] {
			v = {}
		}
		return false
	}
	defs := sys.defs
	row := &sys.attr_cached[e.idx]
	for a, i in attrs[:n] {
		if !attribute_valid(defs, a) {
			out[i] = {}
			continue
		}
		if is_dirty(sys, e.idx, a) {
			ensure_clean(sys, data, a)
		}
		out[i] = from_storage(row[a], defs.attributes[a].storage)
	}
	return true
}

get_int :: proc(sys: ^System, e: Entity, a: Attribute_Id) -> i64 {
	return to_int(get(sys, e, a))
}

// Display only.
get_f32 :: proc(sys: ^System, e: Entity, a: Attribute_Id) -> f32 {
	return to_f32(get(sys, e, a))
}

// The stored base of `a` (a derived attribute has none: 0).
get_base :: proc(sys: ^System, e: Entity, a: Attribute_Id) -> Number {
	_, ok := hm.get(&sys.entities, e)
	if !ok || !attribute_valid(sys.defs, a) {
		return {}
	}
	return from_storage(sys.attr_base[e.idx][a], sys.defs.attributes[a].storage)
}

// Sets the stored base of `a`, rounded to the attribute's storage. Derived attributes have no
// base: `.Invalid_Argument`.
set_base :: proc(sys: ^System, e: Entity, a: Attribute_Id, value: Number) -> Error {
	if err := lock_error(sys); err != .None {
		return err
	}
	mark := sys.queue_len // a changed max re-clamps resources: Resource_Changed
	defer flush_events(sys, mark)
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return .Invalid_Handle
	}
	defs := sys.defs
	if !attribute_valid(defs, a) || defs.attributes[a].derived {
		return .Invalid_Argument
	}
	def := defs.attributes[a]
	stored, _ := to_storage(value, def.storage, def.rounding)
	old := sys.attr_base[e.idx][a]
	if stored == old {
		return .None
	}
	if !journal(sys, .Base, e, u16(a), old) {
		return .Budget_Exceeded
	}
	sys.attr_base[e.idx][a] = stored
	log_push(sys, {kind = .Base_Set, entity = e, id = u32(a),
		old = from_storage(old, def.storage).i, new = from_storage(stored, def.storage).i})
	attribute_changed(sys, data, a)
	return .None
}

// Recomputes every dirty attribute of every entity. Afterwards, reads change nothing.
settle :: proc(sys: ^System) {
	defs := sys.defs
	if defs == nil {
		return
	}
	it := hm.iterator_make(&sys.entities)
	for data, _ in hm.iterate(&it) {
		for a in 1 ..< len(defs.attributes) {
			ensure_clean(sys, data, Attribute_Id(a))
		}
	}
}

// MARK: modifiers

/*
Adds a modifier to bucket `bucket` of attribute `a` (see `lookup_bucket`). Statuses add their
modifiers through the same path (P3b); this is the low-level entry point for code that manages
its own sources.
*/
add_modifier :: proc(sys: ^System, e: Entity, a: Attribute_Id, bucket: u8, value: Number) -> (Modifier_Inst, Error) {
	if err := lock_error(sys); err != .None {
		return {}, err
	}
	mark := sys.queue_len // a changed max re-clamps resources: Resource_Changed
	defer flush_events(sys, mark)
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return {}, .Invalid_Handle
	}
	defs := sys.defs
	if !attribute_valid(defs, a) || u32(bucket) >= defs.pipelines[defs.attributes[a].pipeline].buckets.count {
		return {}, .Invalid_Argument
	}
	if !preview_room(sys, slot_room(Modifier_Data) + NODE_ROOM, SLOT_ENTRIES + NODE_ENTRIES + 2) {
		return {}, .Budget_Exceeded
	}
	h, added := p_add(sys, &sys.modifiers, Modifier_Data{attribute = a, bucket = bucket, owner = e, value = value})
	if !added {
		return {}, budget_fail(&sys.budgets, .Modifier_Inst)
	}
	sys.modifier_count += 1
	budget_note(&sys.budgets, .Modifier_Inst, sys.modifier_count)

	m := hm.get(&sys.modifiers, h)
	p_push_back(sys, sys.mod_attr_links[:], &sys.attr_mods[e.idx][a], m)
	log_push(sys, {kind = .Modifier_Added, entity = e, id = u32(a), old = i64(bucket), new = value.i})
	attribute_changed(sys, data, a)
	return h, .None
}

remove_modifier :: proc(sys: ^System, h: Modifier_Inst) -> bool {
	if lock_error(sys) != .None {
		return false
	}
	mark := sys.queue_len // a changed max re-clamps resources: Resource_Changed
	defer flush_events(sys, mark)
	m, ok := hm.get(&sys.modifiers, h)
	if !ok {
		return false
	}
	if !preview_room(sys, slot_room(Modifier_Data) + NODE_ROOM, SLOT_ENTRIES + NODE_ENTRIES + 2) {
		return false
	}
	data := hm.get(&sys.entities, m.owner) // modifiers never outlive their entity
	a := m.attribute
	p_remove(sys, sys.mod_attr_links[:], &sys.attr_mods[m.owner.idx][a], m)
	log_push(sys, {kind = .Modifier_Removed, entity = m.owner, id = u32(a), old = i64(m.bucket), new = m.value.i})
	p_free(sys, &sys.modifiers, h)
	sys.modifier_count -= 1
	attribute_changed(sys, data, a)
	return true
}

// MARK: internal

@(private="package")
attribute_valid :: #force_inline proc "contextless" (defs: ^Defs, a: Attribute_Id) -> bool {
	return defs != nil && a > 0 && int(a) < len(defs.attributes)
}

@(private="package")
is_dirty :: #force_inline proc "contextless" (sys: ^System, idx: u32, a: Attribute_Id) -> bool #no_bounds_check {
	return sys.attr_dirty[idx][a >> 6] & (1 << (u64(a) & 63)) != 0
}

@(private="package")
set_dirty :: #force_inline proc "contextless" (sys: ^System, idx: u32, a: Attribute_Id) #no_bounds_check {
	sys.attr_dirty[idx][a >> 6] |= 1 << (u64(a) & 63)
}

@(private="file")
clear_dirty :: #force_inline proc "contextless" (sys: ^System, idx: u32, a: Attribute_Id) #no_bounds_check {
	sys.attr_dirty[idx][a >> 6] &~= 1 << (u64(a) & 63)
}

// `a` changed: it and everything derived from it are dirty, and resource maxima that read it
// are re-clamped now, so resource values never depend on when anyone reads them.
// The procs below index rows and definition lists without bounds checks: entity slots come
// from valid handles, attribute ids are checked at the API boundary, and every list they
// follow passed `verify_defs` at load.

@(private="package")
attribute_changed :: proc(sys: ^System, data: ^Entity_Data, a: Attribute_Id) #no_bounds_check {
	defs := sys.defs
	idx := data.handle.idx
	if sys.preview_depth > 0 {
		journal(sys, .Changed, data.handle, u16(a), 0) // the caches it dirties are dirtied again after
	}
	set_dirty(sys, idx, a)
	def := defs.attributes[a]
	for d in def_list(defs, def.dependents) {
		set_dirty(sys, idx, Attribute_Id(d))
	}
	for r in def_list(defs, def.resources) {
		resource_reclamp(sys, data, Resource_Id(r))
	}
}

@(private="package")
ensure_clean :: proc(sys: ^System, data: ^Entity_Data, a: Attribute_Id) #no_bounds_check {
	idx := data.handle.idx
	if !is_dirty(sys, idx, a) {
		return
	}
	defs := sys.defs
	// Dependencies come in evaluation order, so each recompute only reads clean values.
	for d in def_list(defs, defs.attributes[a].deps) {
		if is_dirty(sys, idx, Attribute_Id(d)) {
			recompute(sys, data, Attribute_Id(d))
		}
	}
	recompute(sys, data, a)
}

@(private="file")
recompute :: proc(sys: ^System, data: ^Entity_Data, a: Attribute_Id) #no_bounds_check {
	defs := sys.defs
	idx := data.handle.idx
	def := defs.attributes[a]
	clear_dirty(sys, idx, a)

	// Only the pipeline's buckets are initialised: the verifier keeps procs from reading others.
	ctx: Eval_Ctx = ---
	ctx.row = &sys.attr_cached[idx]
	ctx.base = from_storage(sys.attr_base[idx][a], def.storage)
	// No modifiers (the common case): the folded proc, which reads no bucket.
	if def.recompute_empty != 0 && ilist_empty(sys.attr_mods[idx][a]) {
		result, err := vm_run(sys, &sys.vm, &sys.rng, code_view(defs), def.recompute_empty, &ctx, nil)
		if err == .None {
			sys.attr_cached[idx][a], _ = to_storage(result.num, def.storage, def.rounding)
		}
		return
	}
	pipeline := defs.pipelines[def.pipeline]
	ops := defs.buckets[pipeline.buckets.first:][:pipeline.buckets.count]
	for b, i in ops {
		ctx.buckets[i] = b.op == .Product ? num(1) : {}
		ctx.counts[i] = 0
	}
	it := ilist_iterator(&sys.modifiers, sys.mod_attr_links[:], sys.attr_mods[idx][a])
	for m in ilist_next(&it) {
		b := m.bucket
		value := modifier_value(sys, data, m) // live modifiers read the owner's clean row
		first := ctx.counts[b] == 0
		if ctx.counts[b] < max(u16) {
			ctx.counts[b] += 1
		}
		switch ops[b].op {
		case .Sum:     ctx.buckets[b] = number_add(ctx.buckets[b], value)
		case .Product: ctx.buckets[b] = number_mul(ctx.buckets[b], value)
		case .Max:     ctx.buckets[b] = value if first || value.i > ctx.buckets[b].i else ctx.buckets[b]
		case .Min:     ctx.buckets[b] = value if first || value.i < ctx.buckets[b].i else ctx.buckets[b]
		case .Last:    ctx.buckets[b] = value
		}
	}

	result, err := vm_run(sys, &sys.vm, &sys.rng, code_view(defs), def.recompute, &ctx, nil)
	if err != .None {
		return // keep the previous value; the budget overflow is counted
	}
	sys.attr_cached[idx][a], _ = to_storage(result.num, def.storage, def.rounding)
}

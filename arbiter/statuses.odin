#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Status instances. With `instances = .Per_Source` (the default) an entity holds one instance of a
status per source; with `.Shared`, one in total. Applying a status again follows the stacking
policy within the instance it belongs to (so with .Per_Source, another source gets its own).
Queries over several instances: has_status = any, stacks = sum, remaining = longest.

An instance grants its tags, modifiers and listeners while it exists. Apply-time modifier values (and the
duration and power) are evaluated with (owner, source, stacks); live modifiers are re-evaluated
on every recompute. `ends_with = source.Anchor` (or owner.Anchor): applying needs an instance of
Anchor on that entity, otherwise nothing happens (`.Missing_Anchor`, logged); the instance joins
it, and ends when it ends. A .Shared instance taken over by a new source joins the new source's
anchor.

Durations tick in the turn scheduler (turns.odin): turns(n) on the owner's turns, rounds(n)
at the end of each round.
*/

Status_Data :: struct {
	handle:      Status_Inst, // required by handle_map
	def:         Status_Id,
	stacks:      u16,
	remaining:   i32, // turns, rounds or occurrences left (counted durations)
	expires:     Number, // timed durations: the clock time it ends at
	seq:         u32,
	owner:       Entity,
	source:      Entity, // may be stale: the source can be destroyed first
	power:       Number,
	anchor:      Status_Inst, // the anchor instance this one is linked to (zero: none)
	mods:        Modifier_List, // granted modifiers (mod_status_links)
	linked:      Status_List,   // instances linked to this one (status_anchor_links)
	listeners:   Listener_List, // granted listeners (listener_status_links)
}

Status_End :: enum u8 {
	Removed,
	Expired,
	Replaced,
	Owner_Destroyed, // nothing else to undo: the entity's rows are reset on the next spawn
	Unloaded,        // the same, quietly: unloaded (no log records, no events)
}

// Applies `def` to `target` (or re-applies it: see Stacking). `source` may be zero.
apply_status :: proc(sys: ^System, target: Entity, def: Status_Id, source: Entity = {}) -> (Status_Inst, Error) {
	if err := lock_error(sys); err != .None {
		return {}, err
	}
	mark := sys.queue_len
	defer flush_events(sys, mark)
	return apply_status_internal(sys, target, def, source)
}

// apply_status without delivering the lifecycle events it raises (the caller does).
@(private="package")
apply_status_internal :: proc(sys: ^System, target: Entity, def: Status_Id, source: Entity) -> (Status_Inst, Error) {
	data, ok := hm.get(&sys.entities, target)
	if !ok {
		return {}, .Invalid_Handle
	}
	defs := sys.defs
	if defs == nil || def == 0 || int(def) >= len(defs.statuses) {
		return {}, .Invalid_Argument
	}
	sd := &defs.statuses[def]
	// The anchor is checked first: a refused application changes nothing.
	anchor: Status_Inst
	if sd.anchor != 0 {
		holder := sd.anchor_holder == .Source ? source : target
		if h, alive := hm.get(&sys.entities, holder); alive {
			if a := find_status(sys, h, sd.anchor); a != nil {
				anchor = a.handle
			}
		}
		if anchor == {} {
			log_push(sys, {kind = .Status_Refused, entity = target, id = u32(def)})
			return {}, .Missing_Anchor
		}
	}
	if existing := find_instance(sys, data, def, source, sd.instances); existing != nil {
		#partial switch sd.stacking {
		case .Refresh, .Extend, .Stack: // changed in place
			if !status_room(sys, sd) {
				return {}, .Budget_Exceeded
			}
			touch(sys, existing, size_of(Status_Data))
			note_status(sys, target, def)
		}
		switch sd.stacking {
		case .Ignore:
			return existing.handle, .None
		case .Refresh:
			set_source(sys, existing, source)
			relink(sys, existing, anchor)
			existing.remaining = status_duration(sys, sd, existing)
			if sd.duration_kind == .Timed {
				existing.expires = number_add(sys.clocks[sd.clock].now, status_time(sys, sd, existing))
				start_timers(sys, existing, sd, false)
			}
			log_status(sys, .Status_Changed, existing)
			regrant_modifiers(sys, data, existing)
			return existing.handle, .None
		case .Extend:
			existing.remaining += status_duration(sys, sd, existing)
			if sd.duration_kind == .Timed {
				existing.expires = number_add(existing.expires, status_time(sys, sd, existing))
				start_timers(sys, existing, sd, false)
			}
			log_status(sys, .Status_Changed, existing)
			return existing.handle, .None
		case .Stack:
			set_source(sys, existing, source)
			relink(sys, existing, anchor)
			if existing.stacks < sd.max_stacks {
				existing.stacks += 1
			}
			existing.remaining = status_duration(sys, sd, existing)
			if sd.duration_kind == .Timed {
				existing.expires = number_add(sys.clocks[sd.clock].now, status_time(sys, sd, existing))
				start_timers(sys, existing, sd, false)
			}
			log_status(sys, .Status_Changed, existing)
			regrant_modifiers(sys, data, existing)
			return existing.handle, .None
		case .Replace:
			if !end_status(sys, existing, .Replaced) {
				return {}, .Budget_Exceeded
			}
		case .Replace_If_Stronger:
			power := status_value(sys, sd.power, target, source, 1)
			if power.i < existing.power.i {
				return existing.handle, .None
			}
			if !end_status(sys, existing, .Replaced) {
				return {}, .Budget_Exceeded
			}
		}
	}

	if !status_room(sys, sd) {
		return {}, .Budget_Exceeded
	}
	h, added := p_add(sys, &sys.statuses, Status_Data{def = def, stacks = 1, seq = sys.next_seq, owner = target, source = source})
	if !added {
		return {}, budget_fail(&sys.budgets, .Status_Inst)
	}
	sys.next_seq += 1
	sys.status_count += 1
	budget_note(&sys.budgets, .Status_Inst, sys.status_count)

	st := hm.get(&sys.statuses, h)
	note_status(sys, target, def)
	p_push_back(sys, sys.status_owner_links[:], &data.statuses, st)
	if src, alive := hm.get(&sys.entities, source); alive {
		p_push_back(sys, sys.status_source_links[:], &src.sourced, st)
	}
	relink(sys, st, anchor) // the anchor may have ended with a replaced instance: re-checked inside
	for tag in defs.status_tags[sd.tags.first:][:sd.tags.count] {
		if tagged, over := tag_ref_add(sys, target.idx, tag); !tagged {
			budget_fail(&sys.budgets, over)
		} else {
			journal(sys, .Tag_Add, target, u16(tag), 0)
		}
	}
	for ab in defs.status_abilities[sd.abilities.first:][:sd.abilities.count] {
		if !grant_add(sys, target.idx, ab) {
			budget_fail(&sys.budgets, .Entity_Abilities)
		} else {
			journal(sys, .Grant, target, u16(ab), 0)
		}
	}
	if sd.power != 0 {
		st.power = status_value(sys, sd.power, target, source, 1)
	}
	st.remaining = status_duration(sys, sd, st)
	if sd.duration_kind == .Timed {
		st.expires = number_add(sys.clocks[sd.clock].now, status_time(sys, sd, st))
	}
	start_timers(sys, st, sd, true)
	log_status(sys, .Status_Applied, st)
	grant_modifiers(sys, data, st)
	if sd.listeners.count > 0 {
		grant_listeners(sys, data, st)
	}
	queue_event(sys, .Status_Applied, st.seq, {ent = target}, {id = u32(def)}, {ent = source}) // not its own listeners
	status_cue(sys, .Status_Started, st)
	return h, .None
}

// Removes every instance of `def` from `e`. False if `e` has none.
remove_status :: proc(sys: ^System, e: Entity, def: Status_Id) -> bool {
	if lock_error(sys) != .None {
		return false
	}
	mark := sys.queue_len
	defer flush_events(sys, mark)
	data, ok := hm.get(&sys.entities, e)
	if !ok || !status_def_valid(sys.defs, def) {
		return false
	}
	removed := false
	for st := find_status(sys, data, def); st != nil; st = find_status(sys, data, def) {
		if !end_status(sys, st, .Removed) {
			break // no room in the preview
		}
		removed = true
	}
	return removed
}

// Removes the instance of `def` that `source` applied (zero: the one applied without a source).
// For a .Shared status, the instance is removed if its current source is `source`.
remove_status_from :: proc(sys: ^System, e: Entity, def: Status_Id, source: Entity) -> bool {
	if lock_error(sys) != .None {
		return false
	}
	mark := sys.queue_len
	defer flush_events(sys, mark)
	data, ok := hm.get(&sys.entities, e)
	if !ok || !status_def_valid(sys.defs, def) {
		return false
	}
	st := find_instance(sys, data, def, source, .Per_Source)
	if st == nil {
		return false
	}
	return end_status(sys, st, .Removed)
}

has_status :: proc(sys: ^System, e: Entity, def: Status_Id) -> bool {
	data, ok := hm.get(&sys.entities, e)
	return ok && status_def_valid(sys.defs, def) && find_status(sys, data, def) != nil
}

// Stacks of `def` on `e`, summed over its instances; 0 if it has none.
status_stacks :: proc(sys: ^System, e: Entity, def: Status_Id) -> int {
	data, ok := hm.get(&sys.entities, e)
	if !ok || !status_def_valid(sys.defs, def) {
		return 0
	}
	total := 0
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		if st.def == def {
			total += int(st.stacks)
		}
	}
	return total
}

// Turns or rounds left of `def` on `e`: the longest of its instances (0 if none or permanent).
status_remaining :: proc(sys: ^System, e: Entity, def: Status_Id) -> int {
	data, ok := hm.get(&sys.entities, e)
	if !ok || !status_def_valid(sys.defs, def) || sys.defs.statuses[def].duration_kind == .Permanent {
		return 0
	}
	longest := 0
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		if st.def == def {
			longest = max(longest, int(st.remaining))
		}
	}
	return longest
}

// Number of instances of `def` on `e` (several with .Per_Source).
status_instance_count :: proc(sys: ^System, e: Entity, def: Status_Id) -> int {
	data, ok := hm.get(&sys.entities, e)
	if !ok || !status_def_valid(sys.defs, def) {
		return 0
	}
	n := 0
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		if st.def == def {
			n += 1
		}
	}
	return n
}

// MARK: breakdown

// One modifier of an attribute, as the final value sees it.
Contribution :: struct {
	bucket: u8,
	value:  Number,      // live modifiers: evaluated now
	status: Status_Id,   // the status that granted it; 0 for API modifiers
	source: Status_Inst,
}

// The modifiers of attribute `a` of `e`, in the order the pipeline folds them. Returns how many
// were written (at most len(out)) and the total count.
breakdown :: proc(sys: ^System, e: Entity, a: Attribute_Id, out: []Contribution) -> (written, total: int) {
	data, ok := hm.get(&sys.entities, e)
	if !ok || !attribute_valid(sys.defs, a) {
		return 0, 0
	}
	ensure_clean(sys, data, a) // live modifiers read clean dependencies
	it := ilist_iterator(&sys.modifiers, sys.mod_attr_links[:], sys.attr_mods[e.idx][a])
	for m in ilist_next(&it) {
		if total < len(out) {
			c := Contribution{bucket = m.bucket, value = modifier_value(sys, data, m), source = m.source}
			if st, live := hm.get(&sys.statuses, m.source); live {
				c.status = st.def
			}
			out[total] = c
			written += 1
		}
		total += 1
	}
	return
}

// MARK: internal

@(private="package")
status_def_valid :: #force_inline proc "contextless" (defs: ^Defs, def: Status_Id) -> bool {
	return defs != nil && def > 0 && int(def) < len(defs.statuses)
}

// The instance a new application of `def` by `source` belongs to.
@(private="package")
find_instance :: proc(sys: ^System, data: ^Entity_Data, def: Status_Id, source: Entity, instances: Status_Instances) -> ^Status_Data {
	if instances == .Shared {
		return find_status(sys, data, def)
	}
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		if st.def == def && st.source == source {
			return st
		}
	}
	return nil
}

// Any instance of `def` (the first applied).
@(private="package")
find_status :: proc(sys: ^System, data: ^Entity_Data, def: Status_Id) -> ^Status_Data {
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		if st.def == def {
			return st
		}
	}
	return nil
}

// Ends an instance: its links first, then its listeners, modifiers and tags, then the instance.
// Raises Status_Removed (delivered by the caller's flush), except when the owner is destroyed.
// False only in a preview without room for it (and for the instances linked to it): nothing
// changed.
@(private="package")
end_status :: proc(sys: ^System, st: ^Status_Data, why: Status_End) -> bool {
	if sys.preview_depth > 0 && !end_room_ok(sys, st) {
		return false
	}
	end_status_now(sys, st, why)
	return true
}

@(private="file")
end_room_ok :: proc(sys: ^System, st: ^Status_Data) -> bool {
	bytes, entries := end_room(sys, st)
	return preview_room(sys, bytes, entries)
}

// The room `end_status` needs: the instance and everything linked to it.
@(private="file")
end_room :: proc(sys: ^System, st: ^Status_Data) -> (bytes, entries: int) {
	bytes, entries = status_room_size(sys.defs, &sys.defs.statuses[st.def])
	it := ilist_iterator(&sys.statuses, sys.status_anchor_links[:], st.linked)
	for member in ilist_next(&it) {
		b, n := end_room(sys, member)
		bytes += b
		entries += n
	}
	return
}

// Room for applying, changing or ending one instance of `sd` in a preview (a generous bound).
@(private="package")
status_room :: #force_inline proc(sys: ^System, sd: ^Status_Def) -> bool {
	return sys.preview_depth == 0 || status_room_slow(sys, sd)
}

@(private="file")
status_room_slow :: proc(sys: ^System, sd: ^Status_Def) -> bool {
	bytes, entries := status_room_size(sys.defs, sd)
	return preview_room(sys, bytes, entries)
}

@(private="file")
status_room_size :: proc "contextless" (defs: ^Defs, sd: ^Status_Def) -> (bytes, entries: int) {
	mods, listeners := int(sd.modifiers.count), int(sd.listeners.count)
	// The instance (touched, added or freed), its three list nodes moved twice (relink, a new
	// source); each modifier removed and granted again (regrant); each listener granted or revoked.
	bytes = size_of(Status_Data) + slot_room(Status_Data) + 6 * NODE_ROOM +
		mods * 2 * (slot_room(Modifier_Data) + 2 * NODE_ROOM) +
		listeners * (slot_room(Listener_Data) + 2 * NODE_ROOM)
	entries = 2 + SLOT_ENTRIES + 6 * NODE_ENTRIES +
		mods * 2 * (SLOT_ENTRIES + 2 * NODE_ENTRIES + 1) +
		listeners * (SLOT_ENTRIES + 2 * NODE_ENTRIES) +
		int(sd.tags.count) + int(sd.abilities.count) + 2
	// Clock timers: an expiry and each every block.
	timers := int(sd.everies.count) + (sd.duration_kind == .Timed ? 1 : 0)
	bytes += timers * TIMER_ROOM
	entries += timers * TIMER_ENTRIES
	return
}

@(private="file")
end_status_now :: proc(sys: ^System, st: ^Status_Data, why: Status_End) {
	// Linked instances go with their anchor (anchor chains are acyclic and at most 16 deep).
	gone := why == .Owner_Destroyed || why == .Unloaded // the owner's rows are reset later
	for !ilist_empty(st.linked) {
		member := ilist_first(&sys.statuses, st.linked)
		member_why := why
		switch {
		case why == .Unloaded && member.owner == st.owner: // leaves with it
		case gone:                                         member_why = .Removed
		}
		end_status_now(sys, member, member_why)
	}
	note_status(sys, st.owner, st.def)
	owner, owner_alive := hm.get(&sys.entities, st.owner)
	if !ilist_empty(st.listeners) {
		revoke_listeners(sys, st, owner if owner_alive else nil)
	}
	for !ilist_empty(st.mods) {
		m := ilist_first(&sys.modifiers, st.mods)
		if !gone {
			log_status_modifier(sys, .Modifier_Removed, st, m)
		}
		p_remove(sys, sys.mod_status_links[:], &st.mods, m)
		p_remove(sys, sys.mod_attr_links[:], &sys.attr_mods[m.owner.idx][m.attribute], m)
		a := m.attribute
		p_free(sys, &sys.modifiers, m.handle)
		sys.modifier_count -= 1
		if !gone && owner_alive {
			attribute_changed(sys, owner, a)
		}
	}
	defs := sys.defs
	sd := defs.statuses[st.def]
	if !gone && owner_alive {
		if sys.preview_depth == 0 {
			for tag in defs.status_tags[sd.tags.first:][:sd.tags.count] {
				tag_ref_remove(sys, st.owner.idx, tag)
			}
			for ab in defs.status_abilities[sd.abilities.first:][:sd.abilities.count] {
				grant_remove(sys, st.owner.idx, ab)
			}
		} else {
			// Journaled only when there was something to remove (an add may have failed).
			for tag in defs.status_tags[sd.tags.first:][:sd.tags.count] {
				if tag_own(sys, st.owner.idx, tag) > 0 {
					tag_ref_remove(sys, st.owner.idx, tag)
					journal(sys, .Tag_Remove, st.owner, u16(tag), 0)
				}
			}
			for ab in defs.status_abilities[sd.abilities.first:][:sd.abilities.count] {
				if grant_find(sys, st.owner.idx, ab) >= 0 {
					at := grant_remove(sys, st.owner.idx, ab)
					journal(sys, .Revoke, st.owner, u16(ab), i32(at))
				}
			}
		}
		p_remove(sys, sys.status_owner_links[:], &owner.statuses, st)
	}
	if src, alive := hm.get(&sys.entities, st.source); alive {
		p_remove(sys, sys.status_source_links[:], &src.sourced, st)
	}
	if anchor, linked := hm.get(&sys.statuses, st.anchor); linked {
		p_remove(sys, sys.status_anchor_links[:], &anchor.linked, st)
	}
	status_cue(sys, .Status_Stopped, st)
	if !gone {
		log_push(sys, {kind = why == .Expired ? .Status_Expired : .Status_Removed, entity = st.owner, id = u32(st.def)})
		queue_event(sys, .Status_Removed, sys.next_seq, {ent = st.owner}, {id = u32(st.def)}, {ent = st.source})
	}
	p_free(sys, &sys.statuses, st.handle)
	sys.status_count -= 1
}

// The statuses `data`'s entity applied to other entities, copied (into `status_buf`, free
// whenever an entity is destroyed or unloaded: never during a duration tick).
@(private="package")
snapshot_sourced :: proc(sys: ^System, data: ^Entity_Data) -> []Status_Inst {
	base := sys.status_top
	n := base
	it := ilist_iterator(&sys.statuses, sys.status_source_links[:], data.sourced)
	for st in ilist_next(&it) {
		if st.owner != data.handle && n < len(sys.status_buf) {
			sys.status_buf[n] = st.handle
			n += 1
		}
	}
	return sys.status_buf[base:n]
}

// Snapshots that may nest (a duration tick, and a preview's tick inside one of its callbacks)
// take the top of `status_buf`; `release_statuses` gives it back.
@(private="package")
snapshot_push :: proc(sys: ^System, data: ^Entity_Data) -> []Status_Inst {
	base := sys.status_top
	n := base
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		if n < len(sys.status_buf) {
			sys.status_buf[n] = st.handle
			n += 1
		}
	}
	sys.status_top = n
	return sys.status_buf[base:n]
}

// The source of these instances is gone (destroyed or unloaded): Source_Lost for each one still
// alive, which runs its `on source_lost` hook and any Source_Lost listener. Their `source` stays
// the stale handle.
@(private="package")
raise_source_lost :: proc(sys: ^System, lost: []Status_Inst) {
	if len(lost) == 0 || sys.defs.events[Lifecycle_Event.Source_Lost].listeners == 0 {
		return
	}
	outer := sys.lost_instance
	defer sys.lost_instance = outer
	for h in lost {
		st, alive := hm.get(&sys.statuses, h)
		if !alive {
			continue // ended with its source (linked), or by an earlier hook
		}
		sys.lost_instance = h
		raise_event(sys, .Source_Lost, {ent = st.owner}, {id = u32(st.def)}, {ent = st.source})
	}
}

// Joins `st` to anchor instance `anchor` (zero: none), leaving its previous anchor.
@(private="package")
relink :: proc(sys: ^System, st: ^Status_Data, anchor: Status_Inst) {
	if st.anchor == anchor {
		return
	}
	if old, linked := hm.get(&sys.statuses, st.anchor); linked {
		p_remove(sys, sys.status_anchor_links[:], &old.linked, st)
	}
	st.anchor = {}
	if a, alive := hm.get(&sys.statuses, anchor); alive {
		st.anchor = anchor
		p_push_back(sys, sys.status_anchor_links[:], &a.linked, st)
	}
}

@(private="package")
set_source :: proc(sys: ^System, st: ^Status_Data, source: Entity) {
	if st.source == source {
		return
	}
	if src, alive := hm.get(&sys.entities, st.source); alive {
		p_remove(sys, sys.status_source_links[:], &src.sourced, st)
	}
	st.source = source
	if src, alive := hm.get(&sys.entities, source); alive {
		p_push_back(sys, sys.status_source_links[:], &src.sourced, st)
	}
}

// A timed status's length on its clock (`N of Clock`), at least the smallest step.
@(private="file")
status_time :: proc(sys: ^System, sd: ^Status_Def, st: ^Status_Data) -> Number {
	n := status_value(sys, sd.duration, st.owner, st.source, int(st.stacks))
	return n if n.i > 0 else Number{i = 1}
}

@(private="file")
status_duration :: proc(sys: ^System, sd: ^Status_Def, st: ^Status_Data) -> i32 {
	if sd.duration_kind == .Permanent {
		return 0
	}
	n := number_floor(status_value(sys, sd.duration, st.owner, st.source, int(st.stacks)))
	return i32(clamp(n, 1, i64(max(i32)))) // at least one tick
}

// Runs an apply-time status proc (owner, source, stacks) -> Number.
@(private="package")
status_value :: proc(sys: ^System, p: Proc_Id, owner, source: Entity, stacks: int) -> Number {
	if p == 0 {
		return {}
	}
	args := [STATUS_PARAMS]Value{{ent = owner}, {ent = source}, {num = num(stacks)}}
	v, _ := vm_run(sys, &sys.vm, &sys.rng, code_view(sys.defs), p, nil, args[:])
	return v.num
}

@(private="package")
grant_modifiers :: proc(sys: ^System, owner: ^Entity_Data, st: ^Status_Data) {
	defs := sys.defs
	sd := defs.statuses[st.def]
	for sm in defs.status_modifiers[sd.modifiers.first:][:sd.modifiers.count] {
		m := Modifier_Data{attribute = sm.attribute, bucket = sm.bucket, owner = st.owner, source = st.handle}
		if sm.live {
			m.live = sm.value
		} else {
			m.value = status_value(sys, sm.value, st.owner, st.source, int(st.stacks))
		}
		h, added := p_add(sys, &sys.modifiers, m)
		if !added {
			budget_fail(&sys.budgets, .Modifier_Inst)
			continue
		}
		sys.modifier_count += 1
		budget_note(&sys.budgets, .Modifier_Inst, sys.modifier_count)
		mod := hm.get(&sys.modifiers, h)
		p_push_back(sys, sys.mod_attr_links[:], &sys.attr_mods[st.owner.idx][sm.attribute], mod)
		p_push_back(sys, sys.mod_status_links[:], &st.mods, mod)
		log_status_modifier(sys, .Modifier_Added, st, mod)
		attribute_changed(sys, owner, sm.attribute)
	}
}

// Stacks or source changed: re-evaluate the instance's modifiers.
@(private="file")
regrant_modifiers :: proc(sys: ^System, owner: ^Entity_Data, st: ^Status_Data) {
	for !ilist_empty(st.mods) {
		m := ilist_first(&sys.modifiers, st.mods)
		log_status_modifier(sys, .Modifier_Removed, st, m)
		p_remove(sys, sys.mod_status_links[:], &st.mods, m)
		p_remove(sys, sys.mod_attr_links[:], &sys.attr_mods[m.owner.idx][m.attribute], m)
		a := m.attribute
		p_free(sys, &sys.modifiers, m.handle)
		sys.modifier_count -= 1
		attribute_changed(sys, owner, a)
	}
	grant_modifiers(sys, owner, st)
}

// A modifier's current value: live ones are evaluated now against the owner's clean row.
@(private="package")
modifier_value :: proc(sys: ^System, owner: ^Entity_Data, m: ^Modifier_Data) -> Number {
	if m.live == 0 {
		return m.value
	}
	ctx: Eval_Ctx = ---
	ctx.row = &sys.attr_cached[owner.handle.idx]
	v, _ := vm_run(sys, &sys.vm, &sys.rng, code_view(sys.defs), m.live, &ctx, nil)
	return v.num
}

// A modifier granted by a status: `aux` names the status; live modifiers log no value.
@(private="file")
log_status_modifier :: proc(sys: ^System, kind: Log_Kind, st: ^Status_Data, m: ^Modifier_Data) {
	log_push(sys, {kind = kind, entity = st.owner, id = u32(m.attribute), old = i64(m.bucket), new = m.value.i,
		aux = u16(st.def), live = m.live != 0})
}

@(private="file")
log_status :: proc(sys: ^System, kind: Log_Kind, st: ^Status_Data) {
	log_push(sys, {kind = kind, entity = st.owner, id = u32(st.def), old = i64(st.stacks), new = i64(st.remaining)})
}

// One occurrence of a counted duration's event (its listener, events.odin): at 0 the instance expires.
@(private="package")
tick_status :: proc(sys: ^System, st: ^Status_Data) {
	sd := &sys.defs.statuses[st.def]
	if !status_room(sys, sd) {
		return
	}
	touch(sys, st, size_of(Status_Data))
	note_status(sys, st.owner, st.def)
	st.remaining -= 1
	if st.remaining <= 0 {
		end_status(sys, st, .Expired)
	}
}


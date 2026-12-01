#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

Entity_Flag :: enum u8 {
	Pending_Destroy,
	Dormant,
}

// Entities whose listeners do not run and which cannot be targeted.
@(private="package")
INACTIVE :: bit_set[Entity_Flag; u8]{.Pending_Destroy, .Dormant}

Entity_Data :: struct {
	handle:      Entity, // required by handle_map
	template:    Template_Id,
	flags:       bit_set[Entity_Flag; u8],
	order_key:   i32, // listener order between entities (set_order); 0 by default
	seq:         u32, // creation sequence: deterministic ordering, list rebuild on load
	statuses:    Status_List, // status_owner_links
	sourced:     Status_List, // status_source_links: statuses this entity applied to others
	listeners:   Listener_List, // subject listeners it owns (listener_event_links)
	policy:      Reaction_Policy, // for reactions without a policy of their own
	n_policies:  u8,
	policies:    [MAX_POLICIES]Policy_Override,
}

/*
Creates an entity from `template` (0: the blank template, every attribute at its default base).
Cost: one handle-map slot, a copy of the template's base row, its tags, and its resources
(explicit values, or their max). Entity_Spawned (and Status_Applied for template statuses) is
delivered once the entity is complete.
*/
spawn :: proc(sys: ^System, template: Template_Id = 0) -> (Entity, Error) {
	if err := lock_error(sys); err != .None {
		return {}, err
	}
	defs := sys.defs
	if defs == nil {
		return {}, .Not_Loaded
	}
	if int(template) >= len(defs.templates) {
		return {}, .Invalid_Argument
	}
	if in_preview(sys) {
		preview_intent(sys, {kind = .Spawn, template = template}) // a summon: nothing is created
		return {}, .None
	}
	root := action_begin(sys)
	defer action_end(sys, root)
	mark := sys.queue_len
	defer flush_events(sys, mark)
	if int(template) >= len(defs.templates) {
		return {}, .Invalid_Argument
	}
	e, added := hm.add(&sys.entities, Entity_Data{template = template, seq = sys.next_seq})
	if !added {
		return {}, budget_fail(&sys.budgets, .Entities)
	}
	check_generation(e)
	sys.next_seq += 1
	sys.entity_count += 1
	budget_note(&sys.budgets, .Entities, sys.entity_count)

	data := hm.get(&sys.entities, e)
	idx := e.idx
	t := defs.templates[template]
	n := len(defs.attributes)
	copy(sys.attr_base[idx][:n], defs.template_rows[t.row:][:n])
	sys.attr_dirty[idx] = {}
	for a in 1 ..< n {
		set_dirty(sys, idx, Attribute_Id(a))
	}

	for &l in sys.attr_mods[idx][:n] {
		l = {}
	}
	sys.tag_table[idx] = {}
	sys.tag_bits[idx] = {}
	for tag in defs.template_tags[t.tags.first:][:t.tags.count] {
		tag_ref_add(sys, idx, tag)
	}
	sys.grant_count[idx] = 0
	for ab in defs.template_abilities[t.abilities.first:][:t.abilities.count] {
		grant_add(sys, idx, ab)
	}

	log_push(sys, {kind = .Entity_Spawned, entity = e, id = u32(template)})

	// Template statuses (passives) before resources, so resources start full at the max they
	// grant. The entity is their source.
	for st in defs.template_statuses[t.statuses.first:][:t.statuses.count] {
		apply_status_internal(sys, e, st, e)
	}

	// Resources: explicit template values first, then everything else starts full.
	sys.resources[idx] = {}
	explicit := defs.template_resources[t.resources.first:][:t.resources.count]
	for r in 1 ..< len(defs.resources) {
		value := i64(max(i32))
		for v in explicit {
			if int(v.resource) == r {
				value = i64(v.value)
			}
		}
		sys.resources[idx][r] = resource_clamped(sys, data, Resource_Id(r), value)
	}
	queue_event(sys, .Entity_Spawned, data.seq, {ent = e}) // not its own template passives
	return e, .None
}

// Spawns up to len(out) entities; returns how many were created (fewer only on error).
spawn_batch :: proc(sys: ^System, template: Template_Id, out: []Entity) -> (int, Error) {
	for &e, i in out {
		err: Error
		e, err = spawn(sys, template)
		if err != .None {
			return i, err
		}
	}
	return len(out), .None
}

/*
Removes `e` and everything it owns: its statuses (with whatever is linked to them, even on other
entities), its listeners and modifiers. Statuses it applied to others keep
running with a stale source. A stale handle does nothing.

During an action (from DSL code or a listener), the entity is only marked `.Pending_Destroy`:
its listeners stop running, and it is destroyed when the action ends. Entity_Destroyed is
delivered while it still exists, before anything is removed.
*/
destroy_entity :: proc(sys: ^System, e: Entity) -> bool {
	if lock_error(sys) != .None {
		return false
	}
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return false
	}
	if in_preview(sys) {
		if .Pending_Destroy not_in data.flags {
			preview_intent(sys, {kind = .Destroy, entity = e})
		}
		return true
	}
	if sys.action.depth > 0 {
		if .Pending_Destroy not_in data.flags {
			data.flags += {.Pending_Destroy}
			sys.pending_destroy[sys.pending_count] = e
			sys.pending_count += 1
		}
		return true
	}
	root := action_begin(sys)
	defer action_end(sys, root)
	destroy_now(sys, e)
	return true
}

// Whether `e` is waiting to be destroyed at the end of the current action.
is_pending_destroy :: proc(sys: ^System, e: Entity) -> bool {
	data, ok := hm.get(&sys.entities, e)
	return ok && .Pending_Destroy in data.flags
}

@(private="package")
destroy_now :: proc(sys: ^System, e: Entity) {
	if _, ok := hm.get(&sys.entities, e); !ok {
		return
	}
	mark := sys.queue_len
	defer flush_events(sys, mark)
	raise_event(sys, .Entity_Destroyed, {ent = e})
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return
	}
	data.flags += {.Pending_Destroy} // no more listeners while it is taken apart
	lost := snapshot_sourced(sys, data)
	for !ilist_empty(data.statuses) {
		st := ilist_first(&sys.statuses, data.statuses)
		ilist_remove(sys.status_owner_links[:], &data.statuses, st)
		end_status(sys, st, .Owner_Destroyed)
	}
	// Statuses it applied to others: forget the list (it dies with this entity); their stale
	// `source` handles make every later unlink a no-op.
	data.sourced = {}
	remove_api_modifiers(sys, e)
	log_push(sys, {kind = .Entity_Destroyed, entity = e})
	hm.remove(&sys.entities, e)
	sys.entity_count -= 1
	raise_source_lost(sys, lost)
}

/*
Dormant entities keep their state but take no part: their listeners (and reactions) do not run,
they cannot be targeted or use abilities (`Fail_Reason.Dormant`).
For entities loaded but far away.
*/
set_dormant :: proc(sys: ^System, e: Entity, dormant: bool) -> Error {
	if err := structural_error(sys); err != .None {
		return err
	}
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return .Invalid_Handle
	}
	if dormant == (.Dormant in data.flags) {
		return .None
	}
	if dormant {
		data.flags += {.Dormant}
	} else {
		data.flags -= {.Dormant}
	}
	log_push(sys, {kind = .Entity_Dormant, entity = e, new = i64(dormant)})
	return .None
}

is_dormant :: proc(sys: ^System, e: Entity) -> bool {
	data, ok := hm.get(&sys.entities, e)
	return ok && .Dormant in data.flags
}

// Debug builds stop if an entity generation wraps (it would let a stale handle alias a new
// entity). 32-bit generations: not in practice.
@(private="package")
check_generation :: #force_inline proc(e: Entity) {
	when ODIN_DEBUG {
		assert(e.gen != 0, "arbiter: an entity handle generation wrapped")
	}
}

is_alive :: proc(sys: ^System, e: Entity) -> bool {
	_, ok := hm.get(&sys.entities, e)
	return ok
}

entity_template :: proc(sys: ^System, e: Entity) -> Template_Id {
	data, ok := hm.get(&sys.entities, e)
	return data.template if ok else 0
}

entity_count :: proc(sys: ^System) -> int {
	return sys.entity_count
}

/*
Sets `e`'s order key: listeners of one event and one priority run in ascending key order, then
in the order their statuses were applied. A game with initiative sets the keys from it (each
round, if it changes); a game that never sets them gets application order, which can surprise
designers: whose Counterspell cancels a spell then depends on who received it first.
*/
set_order :: proc(sys: ^System, e: Entity, key: i32) -> Error {
	if err := structural_error(sys); err != .None {
		return err
	}
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return .Invalid_Handle
	}
	data.order_key = key
	return .None
}

// `e`'s order key (0 when never set, or for a stale entity).
order_of :: proc(sys: ^System, e: Entity) -> i32 {
	data, ok := hm.get(&sys.entities, e)
	return data.order_key if ok else 0
}


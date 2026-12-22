#+vet unused shadowing style explicit-allocators
package arbiter

import "core:encoding/endian"
import hm "core:container/handle_map"

/*
Entity serialization: an entity's state written to bytes and read back into an entity, at a
cost that depends only on the entity. With `unload_entity`, an entity can leave the simulation
and come back later as it was.

	n, _ := arb.serialize_entity(sys, npc, buf[:])    // read only
	arb.unload_entity(sys, npc)                       // quiet removal
	...
	npc, _ = arb.deserialize_entity(sys, buf[:n])     // a new handle, the same state

**Saved as is:** base attributes, resources, tags and ability grants (those its statuses give
are left out: they come back with the statuses), reaction policies, the dormant flag, modifiers
added through the API, and each status with its stacks, remaining duration, power, source and
the values of its fixed modifiers (not evaluated again). **Rebuilt from the definitions:** status
listeners, live modifiers, and status tags and abilities. Definitions are referred to by stable
id; one no longer loaded is dropped with a warning record (`Definition_Dropped`). A missing
template fails the deserialization. Its order key is (`set_order`).

**Across the boundary:** a status linked to another entity's anchor is not serialized (it ends
when the entity is unloaded). A status whose source is another entity keeps that handle: when
deserialized it is reconnected if the source is still alive (32-bit generations never alias),
otherwise its `on source_lost` runs then.

The format is little-endian and versioned (SERIAL_VERSION), documented byte by byte in
docs/04-serialization-format.md; P10's save writes entities with it.
*/

SERIAL_MAGIC   :: u32(0x4542_5241) // "ARBE"
SERIAL_VERSION :: u16(1)

// Record modes (the byte after the version): an entity on its own, or one entity of a save.
@(private="package")
MODE_STREAM :: u8(0)
@(private="package")
MODE_SAVE   :: u8(1)

// The bytes `serialize_entity` needs for `e` (0 for a stale handle).
serialized_size :: proc(sys: ^System, e: Entity) -> int {
	debug_read(sys)
	data, ok := hm.get(&sys.entities, e)
	if !ok || sys.defs == nil {
		return 0
	}
	w: Byte_Writer
	write_entity(sys, &w, data, false)
	return w.pos
}

/*
Writes `e`'s state into `out`; returns the bytes written. Changes nothing. `.Invalid_Argument`
(with the size needed) when `out` is too short.
*/
serialize_entity :: proc(sys: ^System, e: Entity, out: []byte) -> (int, Error) {
	debug_read(sys)
	data, ok := hm.get(&sys.entities, e)
	switch {
	case sys.defs == nil: return 0, .Not_Loaded
	case !ok:             return 0, .Invalid_Handle
	}
	w := Byte_Writer{buf = out}
	write_entity(sys, &w, data, false)
	if w.pos > len(out) {
		return w.pos, .Invalid_Argument
	}
	return w.pos, .None
}

/*
Removes `e` quietly, as if it had never been there: no DSL runs for it, no events about it, and
its statuses end without their on-removed effects. Statuses linked to its anchors on other
entities end normally (with events); statuses it applied to others keep running with a stale
source and their `on source_lost` runs. Refused during an action and in
previews (`.Invalid_State`).
*/
unload_entity :: proc(sys: ^System, e: Entity) -> Error {
	if err := structural_error(sys); err != .None {
		return err
	}
	if sys.action.depth > 0 {
		return .Invalid_State
	}
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return .Invalid_Handle
	}
	root := action_begin(sys)
	defer action_end(sys, root)
	mark := sys.queue_len
	defer flush_events(sys, mark)

	data.flags += {.Pending_Destroy} // its listeners stop now
	lost := snapshot_sourced(sys, data)
	// Its anchors' linked statuses on other entities end normally.
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		members := ilist_iterator(&sys.statuses, sys.status_anchor_links[:], st.linked)
		for member in ilist_next(&members) {
			if member.owner != e {
				end_status(sys, member, .Removed)
			}
		}
	}
	for !ilist_empty(data.statuses) {
		st := ilist_first(&sys.statuses, data.statuses)
		ilist_remove(sys.status_owner_links[:], &data.statuses, st)
		end_status(sys, st, .Unloaded)
	}
	data.sourced = {}
	remove_api_modifiers(sys, e)
	log_push(sys, {kind = .Entity_Unloaded, entity = e})
	hm.remove(&sys.entities, e)
	sys.entity_count -= 1
	raise_source_lost(sys, lost)
	return .None
}

/*
Creates an entity from what `serialize_entity` wrote, with a new handle. No Entity_Spawned or
Status_Applied: it comes back as it was. `.Invalid_Argument` for data that is not a serialized entity
(or is truncated), or whose template is no longer loaded; nothing is created then. Refused
during an action and in previews (`.Invalid_State`).
*/
deserialize_entity :: proc(sys: ^System, data: []byte) -> (Entity, Error) {
	if err := structural_error(sys); err != .None {
		return {}, err
	}
	if sys.defs == nil {
		return {}, .Not_Loaded
	}
	if sys.action.depth > 0 {
		return {}, .Invalid_State
	}
	check := Byte_Reader{buf = data}
	if !read_entity(sys, &check, nil, nil) {
		return {}, .Invalid_Argument
	}
	root := action_begin(sys)
	defer action_end(sys, root)
	mark := sys.queue_len
	defer flush_events(sys, mark)
	r := Byte_Reader{buf = data}
	imp: Deserialized
	read_entity(sys, &r, &imp, nil)
	if imp.err != .None {
		return {}, imp.err
	}
	raise_source_lost(sys, sys.status_buf[imp.n_statuses:][:imp.n_lost])
	return imp.e, .None
}

// MARK: internal

@(private="package")
remove_api_modifiers :: proc(sys: ^System, e: Entity) {
	for &mods in sys.attr_mods[e.idx][:len(sys.defs.attributes)] {
		it := ilist_iterator(&sys.modifiers, sys.mod_attr_links[:], mods)
		for m in ilist_next(&it) {
			hm.remove(&sys.modifiers, m.handle)
			sys.modifier_count -= 1
		}
		mods = {}
	}
}

@(private="package")
Byte_Writer :: struct {
	buf: []byte, // may be shorter than what is written: `pos` still counts
	pos: int,
}

@(private="package")
put :: proc(w: ^Byte_Writer, $T: typeid, v: T) {
	if w.pos + size_of(T) <= len(w.buf) {
		b := w.buf[w.pos:]
		when T == u8 || T == i8 {
			b[0] = u8(v)
		} else when T == u16 {
			endian.put_u16(b, .Little, v)
		} else when T == i16 {
			endian.put_i16(b, .Little, v)
		} else when T == u32 {
			endian.put_u32(b, .Little, v)
		} else when T == i32 {
			endian.put_i32(b, .Little, v)
		} else when T == u64 {
			endian.put_u64(b, .Little, v)
		} else when T == i64 {
			endian.put_i64(b, .Little, v)
		} else {
			#panic("put: unsupported type")
		}
	}
	w.pos += size_of(T)
}

@(private="package")
Byte_Reader :: struct {
	buf: []byte,
	pos: int,
	bad: bool, // read past the end
}

@(private="package")
take :: proc(r: ^Byte_Reader, $T: typeid) -> T {
	if r.bad || r.pos + size_of(T) > len(r.buf) {
		r.bad = true
		return 0
	}
	b := r.buf[r.pos:]
	r.pos += size_of(T)
	when T == u8 {
		return b[0]
	} else when T == u16 {
		v, _ := endian.get_u16(b, .Little)
		return v
	} else when T == i16 {
		v, _ := endian.get_i16(b, .Little)
		return v
	} else when T == u32 {
		v, _ := endian.get_u32(b, .Little)
		return v
	} else when T == i32 {
		v, _ := endian.get_i32(b, .Little)
		return v
	} else when T == u64 {
		v, _ := endian.get_u64(b, .Little)
		return v
	} else when T == i64 {
		v, _ := endian.get_i64(b, .Little)
		return v
	} else {
		#panic("take: unsupported type")
	}
}

@(private="file")
SOURCE_NONE  :: u8(0)
@(private="file")
SOURCE_SELF  :: u8(1)
@(private="file")
SOURCE_OTHER :: u8(2)
@(private="file")
SOURCE_LOST  :: u8(3) // already gone when serialized: its on source_lost has run
@(private="file")
NO_STATUS    :: i16(-1) // a modifier added through the API; a status without anchor

// A status leaves with its entity unless it is linked to another entity's anchor; a save keeps
// them all.
@(private="file")
serialized :: proc(sys: ^System, st: ^Status_Data, save: bool) -> bool {
	anchor, linked := hm.get(&sys.statuses, st.anchor)
	return save || !linked || anchor.owner == st.owner
}

// The position of instance `h` among the serialized statuses of `data` (NO_STATUS: not one).
@(private="file")
status_position :: proc(sys: ^System, data: ^Entity_Data, h: Status_Inst, save: bool) -> i16 {
	n := i16(0)
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		if !serialized(sys, st, save) {
			continue
		}
		if st.handle == h {
			return n
		}
		n += 1
	}
	return NO_STATUS
}

@(private="package")
stable_of :: #force_inline proc(defs: ^Defs, kind: Def_Kind, index: int) -> u64 {
	return u64(defs.stable_ids[kind][index])
}

// Any handle as 64 bits: the slot in the low half, the generation in the high half.
@(private="package")
handle_bits :: #force_inline proc "contextless" (h: $H) -> u64 {
	return u64(h.idx) | u64(h.gen) << 32
}

@(private="package")
handle_from :: #force_inline proc "contextless" ($H: typeid, v: u64) -> H {
	return H{idx = auto_cast u32(v), gen = auto_cast (v >> 32)}
}

// A save's pool layouts, to check the handles of its records before anything changes.
@(private="package")
Save_Pools :: struct {
	data:  []byte,
	gens:  [3]int, // offset of each pool's generations (slot 1 first): entities, statuses, modifiers
	used:  [3]u32, // each pool's used length (slot 0 included)
}

// Whether slot `bits` exists in pool `p` of the save with that generation.
@(private="package")
save_slot_ok :: proc(sp: ^Save_Pools, p: int, bits: u64) -> bool {
	idx, gen := u32(bits), u32(bits >> 32)
	if idx == 0 || idx >= sp.used[p] {
		return false
	}
	r := Byte_Reader{buf = sp.data, pos = sp.gens[p] + 4 * int(idx - 1)}
	return take(&r, u32) == gen && !r.bad
}

// Puts `item` in slot `h` of a pool restored by load_world (the slot must be free, with that
// generation).
@(private="package")
place :: proc(m: ^$M/hm.Static_Handle_Map($N, $T, $H), h: H, item: T) -> (^T, bool) {
	if h.idx == 0 || u32(h.idx) >= m.used_len {
		return nil, false
	}
	slot := &m.items[h.idx]
	if slot.handle.idx != 0 || slot.handle.gen != h.gen {
		return nil, false
	}
	slot^ = item
	slot.handle = h
	return slot, true
}

@(private="package")
write_entity :: proc(sys: ^System, w: ^Byte_Writer, data: ^Entity_Data, save: bool) {
	defs := sys.defs
	idx := data.handle.idx
	put(w, u32, SERIAL_MAGIC)
	put(w, u16, SERIAL_VERSION)
	put(w, u8, save ? MODE_SAVE : MODE_STREAM)
	put(w, u8, 0)
	put(w, u64, stable_of(defs, .Template, int(data.template)))
	put(w, u64, transmute(u64)data.handle)
	if save {
		put(w, u32, data.seq)
	}
	put(w, u8, .Dormant in data.flags ? 1 : 0)
	put(w, u8, u8(data.policy))
	put(w, u8, data.n_policies)
	for p in data.policies[:data.n_policies] {
		put(w, u64, stable_of(defs, .Status, int(p.status)))
		put(w, u8, u8(p.policy))
	}
	put(w, i32, data.order_key)

	n_bases := 0
	for a in 1 ..< len(defs.attributes) {
		n_bases += int(!defs.attributes[a].derived)
	}
	put(w, u16, u16(n_bases))
	for a in 1 ..< len(defs.attributes) {
		if !defs.attributes[a].derived {
			put(w, u64, stable_of(defs, .Attribute, a))
			put(w, u8, u8(defs.attributes[a].storage))
			put(w, i32, sys.attr_base[idx][a])
		}
	}
	put(w, u16, u16(len(defs.resources) - 1))
	for r in 1 ..< len(defs.resources) {
		put(w, u64, stable_of(defs, .Resource, r))
		put(w, i32, sys.resources[idx][r])
	}

	// Tags and grants without those of its statuses (they come back with them).
	own: [MAX_TAGS]i32
	for entry in sys.tag_table[idx] {
		own[entry.tag] = i32(entry.own)
	}
	grants: [MAX_ENTITY_ABILITIES]Ability_Grant
	n_grants := int(sys.grant_count[idx])
	copy(grants[:], sys.grants[idx][:n_grants])
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		sd := defs.statuses[st.def]
		for tag in defs.status_tags[sd.tags.first:][:sd.tags.count] {
			own[tag] -= 1
		}
		for ab in defs.status_abilities[sd.abilities.first:][:sd.abilities.count] {
			for &g in grants[:n_grants] {
				if g.ability == ab {
					g.count -= 1
				}
			}
		}
	}
	n_tags := 0
	for t in 1 ..< len(defs.tags) {
		n_tags += int(own[t] > 0)
	}
	put(w, u16, u16(n_tags))
	for t in 1 ..< len(defs.tags) {
		if own[t] > 0 {
			put(w, u64, stable_of(defs, .Tag, t))
			put(w, u8, u8(own[t]))
		}
	}
	n_own_grants := 0
	for g in grants[:n_grants] {
		n_own_grants += int(g.count > 0)
	}
	put(w, u8, u8(n_own_grants))
	for g in grants[:n_grants] {
		if g.count > 0 {
			put(w, u64, stable_of(defs, .Ability, int(g.ability)))
			put(w, u16, g.count)
		}
	}

	n_statuses := 0
	it = ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		n_statuses += int(serialized(sys, st, save))
	}
	put(w, u16, u16(n_statuses))
	it = ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		if !serialized(sys, st, save) {
			continue
		}
		put(w, u64, stable_of(defs, .Status, int(st.def)))
		put(w, u16, st.stacks)
		put(w, i32, st.remaining)
		put(w, i64, st.power.i)
		put(w, i64, st.expires.i)
		switch {
		case st.source == {}:                         put(w, u8, SOURCE_NONE)
		case st.source == data.handle:                put(w, u8, SOURCE_SELF)
		case hm.is_valid(sys.entities, st.source):    put(w, u8, SOURCE_OTHER)
		case:                                         put(w, u8, SOURCE_LOST)
		}
		put(w, u64, st.source == data.handle ? 0 : transmute(u64)st.source)
		put(w, i16, save ? NO_STATUS : status_position(sys, data, st.anchor, false)) // a save links anchors on its own
		if save {
			put(w, u64, handle_bits(st.handle))
			put(w, u32, st.seq)
			first_listener: u32
			if !ilist_empty(st.listeners) {
				first_listener = ilist_first(&sys.listeners, st.listeners).seq
			}
			put(w, u32, first_listener)
		}
	}

	// Modifiers in each attribute's order (which `last` buckets depend on).
	n_mods := 0
	for a in 1 ..< len(defs.attributes) {
		mods := ilist_iterator(&sys.modifiers, sys.mod_attr_links[:], sys.attr_mods[idx][a])
		for m in ilist_next(&mods) {
			n_mods += int(m.source == {} || status_position(sys, data, m.source, save) != NO_STATUS)
		}
	}
	put(w, u16, u16(n_mods))
	for a in 1 ..< len(defs.attributes) {
		mods := ilist_iterator(&sys.modifiers, sys.mod_attr_links[:], sys.attr_mods[idx][a])
		for m in ilist_next(&mods) {
			origin := m.source == {} ? NO_STATUS : status_position(sys, data, m.source, save)
			if m.source != {} && origin == NO_STATUS {
				continue
			}
			put(w, u64, stable_of(defs, .Attribute, a))
			put(w, u64, u64(defs.bucket_ids[defs.pipelines[defs.attributes[a].pipeline].buckets.first + u32(m.bucket)]))
			put(w, u8, m.live != 0 ? 1 : 0)
			put(w, i64, m.value.i)
			put(w, i16, origin)
			if save {
				put(w, u64, handle_bits(m.handle))
			}
		}
	}
}

// What a deserialization created. Scratch: `status_buf[:n_statuses]` maps serialized statuses to new
// instances (zero: dropped); the instances that lost their source follow them.
@(private="package")
Deserialized :: struct {
	e:          Entity,
	err:        Error,
	n_statuses: int,
	n_lost:     int,
}

/*
Reads a serialized entity. With `imp == nil` it only validates (no side effects); otherwise it
creates the entity. Returns false for malformed data or (streaming) a template no longer loaded.
With `save` (a record of a save, read by load_world), the entity, its statuses and modifiers go
back to their own slots with their own `seq`s, a missing template only warns, and links between
statuses are left to the save's link section.
*/
@(private="package")
read_entity :: proc(sys: ^System, r: ^Byte_Reader, imp: ^Deserialized, save: ^Save_Pools) -> bool {
	defs := sys.defs
	apply := imp != nil
	magic := take(r, u32)
	version := take(r, u16)
	mode := take(r, u8)
	if magic != SERIAL_MAGIC {
		return false
	}
	if version != SERIAL_VERSION || mode != (save != nil ? MODE_SAVE : MODE_STREAM) {
		return false
	}
	take(r, u8)
	template_id := Stable_Id(take(r, u64))
	template: u32
	template_missing := false
	if template_id != 0 {
		found: bool
		if template, found = stable_index(defs, .Template, template_id); !found {
			if save == nil {
				return false
			}
			template_missing = true // a save keeps the entity, without its template
		}
	}
	handle_raw := take(r, u64) // a save's identity; informative otherwise
	saved_seq: u32
	if save != nil {
		saved_seq = take(r, u32)
		if !save_slot_ok(save, 0, handle_raw) {
			return false
		}
	}
	flags := take(r, u8)
	policy := take(r, u8)
	n_policies := take(r, u8)
	if r.bad || policy > u8(max(Reaction_Policy)) || int(n_policies) > MAX_POLICIES {
		return false
	}

	e: Entity
	data: ^Entity_Data
	idx: u32
	if apply {
		if save != nil {
			e = transmute(Entity)handle_raw
			placed, ok := place(&sys.entities, e, Entity_Data{template = Template_Id(template), seq = saved_seq})
			if !ok {
				imp.err = .Invalid_Argument
				return true
			}
			data = placed
			if template_missing {
				log_push(sys, {kind = .Definition_Dropped, entity = e, aux = u16(Def_Kind.Template), old = cast(i64)template_id})
			}
		} else {
			added: bool
			e, added = hm.add(&sys.entities, Entity_Data{template = Template_Id(template), seq = sys.next_seq})
			if !added {
				imp.err = budget_fail(&sys.budgets, .Entities)
				return true
			}
			check_generation(e)
			sys.next_seq += 1
			data = hm.get(&sys.entities, e)
		}
		sys.entity_count += 1
		budget_note(&sys.budgets, .Entities, sys.entity_count)
		imp.e = e
		idx = e.idx
		if flags & 1 != 0 {
			data.flags += {.Dormant}
		}
		data.policy = Reaction_Policy(policy)
		n := len(defs.attributes)
		copy(sys.attr_base[idx][:n], defs.template_rows[defs.templates[template].row:][:n])
		for &l in sys.attr_mods[idx][:n] {
			l = {}
		}
		sys.tag_table[idx] = {}
		sys.tag_bits[idx] = {}
		sys.grants[idx] = {}
		sys.grant_count[idx] = 0
		sys.resources[idx] = {}
		for a in 1 ..< n { // modifiers evaluated below may read them
			set_dirty(sys, idx, Attribute_Id(a))
		}
	}
	dropped :: proc(sys: ^System, e: Entity, kind: Def_Kind, id: u64) {
		log_push(sys, {kind = .Definition_Dropped, entity = e, aux = u16(kind), old = cast(i64)id})
	}
	lookup :: proc(sys: ^System, apply: bool, e: Entity, kind: Def_Kind, id: u64) -> (u32, bool) {
		index, found := stable_index(sys.defs, kind, Stable_Id(id))
		if !found && apply {
			dropped(sys, e, kind, id)
		}
		return index, found
	}

	for _ in 0 ..< n_policies {
		id := take(r, u64)
		p := take(r, u8)
		if p > u8(max(Reaction_Policy)) {
			return false
		}
		if st, found := lookup(sys, apply, e, .Status, id); found && apply {
			data.policies[data.n_policies] = {Status_Id(st), Reaction_Policy(p)}
			data.n_policies += 1
		}
	}
	order_key := take(r, i32)
	if apply {
		data.order_key = order_key
	}
	// Counts are read before their loops: a range bound is evaluated on every iteration.
	n_bases := take(r, u16)
	for _ in 0 ..< n_bases {
		id := take(r, u64)
		storage := take(r, u8)
		base := take(r, i32)
		if storage > u8(max(Storage_Kind)) {
			return false
		}
		if a, found := lookup(sys, apply, e, .Attribute, id); found && apply && !defs.attributes[a].derived {
			// Stored as it was: converted if the attribute's precision changed since.
			ad := defs.attributes[a]
			if Storage_Kind(storage) != ad.storage {
				base, _ = to_storage(from_storage(base, Storage_Kind(storage)), ad.storage, ad.rounding)
			}
			sys.attr_base[idx][a] = base
		}
	}
	// Resources: applied last (their max depends on the statuses); unlisted ones start full.
	saved: [MAX_RESOURCES]i64
	for &v in saved {
		v = i64(max(i32))
	}
	n_resources := take(r, u16)
	for _ in 0 ..< n_resources {
		id := take(r, u64)
		value := take(r, i32)
		if res, found := lookup(sys, apply, e, .Resource, id); found {
			saved[res] = i64(value)
		}
	}
	n_tags := take(r, u16)
	for _ in 0 ..< n_tags {
		id := take(r, u64)
		count := take(r, u8)
		if t, found := lookup(sys, apply, e, .Tag, id); found && apply {
			for _ in 0 ..< count {
				if ok, over := tag_ref_add(sys, idx, Tag_Id(t)); !ok {
					budget_fail(&sys.budgets, over)
				}
			}
		}
	}
	n_grants := take(r, u8)
	for _ in 0 ..< n_grants {
		id := take(r, u64)
		count := take(r, u16)
		if ab, found := lookup(sys, apply, e, .Ability, id); found && apply {
			for _ in 0 ..< count {
				if !grant_add(sys, idx, Ability_Id(ab)) {
					budget_fail(&sys.budgets, .Entity_Abilities)
				}
			}
		}
	}

	n_statuses := int(take(r, u16))
	if 2 * n_statuses > MAX_STATUS_INST { // the scratch holds the new instances, then the lost ones
		return false
	}
	statuses_at := r.pos
	for i in 0 ..< n_statuses {
		id := take(r, u64)
		stacks := take(r, u16)
		remaining := take(r, i32)
		power := Number{i = take(r, i64)}
		expires := Number{i = take(r, i64)}
		source_kind := take(r, u8)
		source := transmute(Entity)take(r, u64)
		anchor := take(r, i16)
		if source_kind > SOURCE_LOST || int(anchor) >= n_statuses || anchor < NO_STATUS {
			return false
		}
		status_raw: u64
		status_seq, listener_seq: u32
		if save != nil {
			status_raw = take(r, u64)
			status_seq = take(r, u32)
			listener_seq = take(r, u32)
			if !save_slot_ok(save, 1, status_raw) {
				return false
			}
		}
		if !apply {
			continue
		}
		sys.status_buf[i] = {}
		def, found := lookup(sys, apply, e, .Status, id)
		if !found || r.bad {
			continue
		}
		sd := &defs.statuses[def]
		switch source_kind {
		case SOURCE_NONE: source = {}
		case SOURCE_SELF: source = e
		}
		item := Status_Data{def = Status_Id(def), owner = e, source = source, seq = sys.next_seq, power = power,
			stacks = clamp(stacks, 1, max(sd.max_stacks, 1)), remaining = sd.duration_kind == .Permanent ? 0 : max(remaining, 1), expires = expires}
		st: ^Status_Data
		if save != nil {
			item.seq = status_seq
			ok: bool
			if st, ok = place(&sys.statuses, handle_from(Status_Inst, status_raw), item); !ok {
				imp.err = .Invalid_Argument
				return true
			}
		} else {
			h, added := hm.add(&sys.statuses, item)
			if !added {
				budget_fail(&sys.budgets, .Status_Inst)
				continue
			}
			sys.next_seq += 1
			st = hm.get(&sys.statuses, h)
		}
		sys.status_count += 1
		budget_note(&sys.budgets, .Status_Inst, sys.status_count)
		sys.status_buf[i] = st.handle
		h := st.handle
		ilist_push_back(sys.status_owner_links[:], &data.statuses, st)
		if source_kind == SOURCE_OTHER && save == nil { // a save links sources in its link section
			if src, alive := hm.get(&sys.entities, source); alive {
				ilist_push_back(sys.status_source_links[:], &src.sourced, st)
			} else {
				sys.status_buf[n_statuses + imp.n_lost] = h // its source is gone
				imp.n_lost += 1
			}
		}
		for tag in defs.status_tags[sd.tags.first:][:sd.tags.count] {
			if ok, over := tag_ref_add(sys, idx, tag); !ok {
				budget_fail(&sys.budgets, over)
			}
		}
		for ab in defs.status_abilities[sd.abilities.first:][:sd.abilities.count] {
			if !grant_add(sys, idx, ab) {
				budget_fail(&sys.budgets, .Entity_Abilities)
			}
		}
		if sd.listeners.count > 0 {
			if save != nil { // the listeners' own seqs (load_world restores next_seq afterwards)
				sys.next_seq = listener_seq
			}
			grant_listeners(sys, data, st)
		}
		if save == nil { // a save restores the clocks' timers as they were
			start_timers(sys, st, sd, true) // the expiry keeps its time; every blocks start again
		}
	}
	if apply && save == nil {
		imp.n_statuses = n_statuses
		// Anchors, now that every instance exists (an anchor may come after its member).
		end := r.pos
		r.pos = statuses_at
		for i in 0 ..< n_statuses {
			r.pos += 8 + 2 + 4 + 8 + 8 + 1 + 8 // the fields before the anchor
			anchor := take(r, i16)
			if st, alive := hm.get(&sys.statuses, sys.status_buf[i]); alive && anchor != NO_STATUS {
				relink(sys, st, sys.status_buf[anchor])
			}
		}
		r.pos = end
	}

	// Modifiers in their saved order. A status's saved modifier takes the place of the next
	// definition modifier with the same attribute, bucket and kind; definition modifiers left
	// over (the content changed) are evaluated now.
	n_mods := take(r, u16)
	for _ in 0 ..< n_mods {
		id := take(r, u64)
		bucket_id := take(r, u64)
		live := take(r, u8) != 0
		value := Number{i = take(r, i64)}
		origin := take(r, i16)
		if origin < NO_STATUS || int(origin) >= n_statuses {
			return false
		}
		modifier_raw: u64
		if save != nil {
			modifier_raw = take(r, u64)
			if !save_slot_ok(save, 2, modifier_raw) {
				return false
			}
		}
		a, found := lookup(sys, apply, e, .Attribute, id)
		if !apply || !found || r.bad {
			continue
		}
		bucket, has_bucket := find_bucket(defs, Attribute_Id(a), Stable_Id(bucket_id))
		if !has_bucket {
			log_push(sys, {kind = .Definition_Dropped, entity = e, aux = u16(Def_Kind.Pipeline), id = a, old = cast(i64)bucket_id})
			continue
		}
		m := Modifier_Data{attribute = Attribute_Id(a), bucket = bucket, owner = e, value = value}
		st: ^Status_Data
		if origin != NO_STATUS {
			ok: bool
			if st, ok = hm.get(&sys.statuses, sys.status_buf[origin]); !ok {
				continue // its status was dropped
			}
			sm, has := next_definition_modifier(sys, st, Attribute_Id(a), bucket, live)
			if !has {
				continue
			}
			m.source = st.handle
			if live {
				m.live = sm.value
			}
		}
		if save != nil {
			placed, ok := place(&sys.modifiers, handle_from(Modifier_Inst, modifier_raw), m)
			if !ok {
				imp.err = .Invalid_Argument
				return true
			}
			link_modifier(sys, placed, st)
		} else {
			add_restored_modifier(sys, m, st)
		}
	}
	if !apply {
		return !r.bad && r.pos == len(r.buf)
	}
	for i in 0 ..< n_statuses {
		st, alive := hm.get(&sys.statuses, sys.status_buf[i])
		if !alive {
			continue
		}
		sd := defs.statuses[st.def]
		for sm in defs.status_modifiers[sd.modifiers.first:][:sd.modifiers.count] {
			if _, missing := next_definition_modifier(sys, st, sm.attribute, sm.bucket, sm.live); missing {
				m := Modifier_Data{attribute = sm.attribute, bucket = sm.bucket, owner = e, source = st.handle}
				if sm.live {
					m.live = sm.value
				} else {
					m.value = status_value(sys, sm.value, e, st.source, int(st.stacks))
				}
				add_restored_modifier(sys, m, st)
			}
		}
	}
	for a in 1 ..< len(defs.attributes) {
		set_dirty(sys, idx, Attribute_Id(a))
	}
	for res in 1 ..< len(defs.resources) {
		sys.resources[idx][res] = resource_clamped(sys, data, Resource_Id(res), saved[res])
	}
	if save != nil {
		return true // a load is silent: no log record, no cues (the game reads the world it loaded)
	}
	log_push(sys, {kind = .Entity_Deserialized, entity = e, id = template})
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		status_cue(sys, .Status_Started, st)
	}
	return true
}

// The next modifier of `st`'s definition with this attribute, bucket and kind that has no
// instance yet (false: all of them have one).
@(private="file")
next_definition_modifier :: proc(sys: ^System, st: ^Status_Data, a: Attribute_Id, bucket: u8, live: bool) -> (Status_Modifier, bool) {
	defs := sys.defs
	have := 0
	mods := ilist_iterator(&sys.modifiers, sys.mod_status_links[:], st.mods)
	for m in ilist_next(&mods) {
		have += int(m.attribute == a && m.bucket == bucket && (m.live != 0) == live)
	}
	sd := defs.statuses[st.def]
	for sm in defs.status_modifiers[sd.modifiers.first:][:sd.modifiers.count] {
		if sm.attribute == a && sm.bucket == bucket && sm.live == live {
			if have == 0 {
				return sm, true
			}
			have -= 1
		}
	}
	return {}, false
}

// The bucket of `a`'s pipeline whose name has stable id `id` (buckets are stored by name, so a
// pipeline's buckets may be reordered or `a` given another pipeline).
@(private="file")
find_bucket :: proc(defs: ^Defs, a: Attribute_Id, id: Stable_Id) -> (u8, bool) {
	p := defs.pipelines[defs.attributes[a].pipeline]
	for b, i in defs.bucket_ids[p.buckets.first:][:p.buckets.count] {
		if b == id {
			return u8(i), true
		}
	}
	return 0, false
}

@(private="file")
add_restored_modifier :: proc(sys: ^System, m: Modifier_Data, st: ^Status_Data) {
	h, added := hm.add(&sys.modifiers, m)
	if !added {
		budget_fail(&sys.budgets, .Modifier_Inst)
		return
	}
	link_modifier(sys, hm.get(&sys.modifiers, h), st)
}

@(private="file")
link_modifier :: proc(sys: ^System, mod: ^Modifier_Data, st: ^Status_Data) {
	sys.modifier_count += 1
	budget_note(&sys.budgets, .Modifier_Inst, sys.modifier_count)
	ilist_push_back(sys.mod_attr_links[:], &sys.attr_mods[mod.owner.idx][mod.attribute], mod)
	if st != nil {
		ilist_push_back(sys.mod_status_links[:], &st.mods, mod)
	}
}

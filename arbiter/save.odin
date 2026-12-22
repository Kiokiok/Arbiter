#+vet unused shadowing style explicit-allocators
package arbiter

import "core:hash"
import "core:mem"
import hm "core:container/handle_map"

/*
Save and load: the whole simulation, at idle, and back exactly.

	n, _ := arb.save_world(sys, buf[:])      // arb.save_size(sys) bytes
	...
	err := arb.load_world(sys, buf[:n])      // the same world: handles, order, RNG, clocks

Handles are restored exactly (entities, status instances, modifiers, and each pool's free slots
with their generations), so the game's own references stay valid and the next handle after
loading is the one it would have been. Play continues as if the save never happened, down to the
log's line numbers. A load replaces the world, never the content, natives, callbacks or the
interactive worker.

Layout (little-endian):

	header   "ARBS", SAVE_VERSION, the stable-id key, the content fingerprint
	world    RNG, next_seq, next_use, the log's and cues' counters
	pools    entities, statuses, modifiers: used length, each slot's generation, the free list
	entities count, then each one's record (serialize.odin, save mode), length first
	links    per entity, the statuses it applied to others in order; per anchor, its linked
	         statuses in order (neither list is always in seq order)
	clocks   the timer sequence; per clock its stable id, time and timers in heap order
*/

SAVE_MAGIC   :: u32(0x5342_5241) // "ARBS"
SAVE_VERSION :: u16(1)

// The bytes `save_world` needs now.
save_size :: proc(sys: ^System) -> int {
	if sys.defs == nil {
		return 0
	}
	w: Byte_Writer
	write_save(sys, &w)
	return w.pos
}

/*
Writes the whole simulation into `out`; returns the bytes written. Only at idle (`.Invalid_State`
inside an action, a preview, a world callback, while a decision is pending; `.Busy` during an
async job). `.Invalid_Argument` (with the size needed) when `out` is too short. Cues the game has
not polled are not saved.
*/
save_world :: proc(sys: ^System, out: []byte) -> (int, Error) {
	if err := idle_error(sys); err != .None {
		return 0, err
	}
	w := Byte_Writer{buf = out}
	write_save(sys, &w)
	if w.pos > len(out) {
		return w.pos, .Invalid_Argument
	}
	return w.pos, .None
}

/*
Replaces the world with a save: entities, statuses, modifiers, clocks, the RNG and the counters.
Only at idle, like save_world. The whole save is checked first: for malformed data, a save from
another version or another stable-id key, nothing changes (`.Invalid_Argument`). Definitions no
longer loaded are dropped with a warning record (`Definition_Dropped`); an entity whose template
is gone is kept without one. Nothing else is logged and no cues are raised: the game rebuilds
its presentation from the world it loaded.
*/
load_world :: proc(sys: ^System, data: []byte) -> Error {
	if err := idle_error(sys); err != .None {
		return err
	}
	if sys.defs == nil {
		return .Not_Loaded
	}
	sp: Save_Pools
	if !read_save(sys, data, &sp, false) {
		return .Invalid_Argument
	}
	reset_world(sys)
	if !read_save(sys, data, &sp, true) {
		reset_world(sys) // only a save inconsistent with itself gets here
		return .Invalid_Argument
	}
	return .None
}

// Whether `data` is a save made with the content loaded now (the same definitions: no warning
// to expect). False for anything that is not a save.
save_content_matches :: proc(sys: ^System, data: []byte) -> bool {
	if sys.defs == nil {
		return false
	}
	r := Byte_Reader{buf = data}
	fingerprint, ok := read_header(&r)
	return ok && fingerprint == content_fingerprint(sys.defs)
}

// MARK: internal

@(private="file")
idle_error :: proc(sys: ^System) -> Error {
	if err := structural_error(sys); err != .None {
		return err
	}
	if sys.action.depth > 0 || sys.native_depth > 0 || sys.queue_len > 0 || sys.pending_count > 0 {
		return .Invalid_State
	}
	return .None
}

// A hash of every loaded definition's stable id, kind by kind.
@(private="file")
content_fingerprint :: proc(defs: ^Defs) -> u64 {
	h := u64(0xcbf29ce484222325)
	for kind in Def_Kind {
		for e in defs.stable[kind] {
			v := [2]u64{u64(kind), u64(e.id)}
			h = hash.fnv64a(mem.ptr_to_bytes(&v), h)
		}
	}
	return h
}

@(private="file")
write_save :: proc(sys: ^System, w: ^Byte_Writer) {
	defs := sys.defs
	put(w, u32, SAVE_MAGIC)
	put(w, u16, SAVE_VERSION)
	put(w, u16, 0)
	put(w, u8, u8(len(STABLE_ID_KEY)))
	for c in transmute([]u8)string(STABLE_ID_KEY) {
		put(w, u8, c)
	}
	put(w, u64, content_fingerprint(defs))

	// World.
	for v in sys.rng.state.s {
		put(w, u64, v)
	}
	put(w, u32, sys.next_seq)
	put(w, u32, sys.next_use)
	put(w, u64, sys.log.next)
	put(w, u64, sys.cue_next)

	write_pool(w, &sys.entities)
	write_pool(w, &sys.statuses)
	write_pool(w, &sys.modifiers)

	put(w, u32, u32(sys.entity_count))
	it := hm.iterator_make(&sys.entities)
	for data, _ in hm.iterate(&it) {
		at := w.pos
		put(w, u32, 0) // the record's length, written once known
		write_entity(sys, w, data, true)
		patch_u32(w, at, u32(w.pos - at - 4))
	}

	// Links: the lists whose order is not always seq order.
	it = hm.iterator_make(&sys.entities)
	for data, _ in hm.iterate(&it) {
		put(w, u64, transmute(u64)data.handle)
		put(w, u32, u32(ilist_len(sys.status_source_links[:], data.sourced)))
		src := ilist_iterator(&sys.statuses, sys.status_source_links[:], data.sourced)
		for st in ilist_next(&src) {
			put(w, u64, handle_bits(st.handle))
		}
	}
	n_anchors := 0
	sts := hm.iterator_make(&sys.statuses)
	for st, _ in hm.iterate(&sts) {
		n_anchors += int(!ilist_empty(st.linked))
	}
	put(w, u32, u32(n_anchors))
	sts = hm.iterator_make(&sys.statuses)
	for st, _ in hm.iterate(&sts) {
		if ilist_empty(st.linked) {
			continue
		}
		put(w, u64, handle_bits(st.handle))
		put(w, u32, u32(ilist_len(sys.status_anchor_links[:], st.linked)))
		members := ilist_iterator(&sys.statuses, sys.status_anchor_links[:], st.linked)
		for m in ilist_next(&members) {
			put(w, u64, handle_bits(m.handle))
		}
	}

	// Clocks: each one's time and pending timers, as they are (the heap's order included).
	put(w, u32, sys.timer_seq)
	put(w, u16, u16(max(len(defs.clocks) - 1, 0)))
	for i in 1 ..< len(defs.clocks) {
		c := &sys.clocks[i]
		put(w, u64, stable_of(defs, .Clock, i))
		put(w, i64, c.now.i)
		put(w, u32, u32(c.n))
		for t in c.heap[:c.n] {
			put(w, i64, t.due.i)
			put(w, u32, t.seq)
			put(w, u64, handle_bits(t.status))
			put(w, u16, t.what)
		}
	}
}

@(private="file")
patch_u32 :: proc(w: ^Byte_Writer, at: int, v: u32) {
	if at + 4 <= len(w.buf) {
		end := w.pos
		w.pos = at
		put(w, u32, v)
		w.pos = end
	}
}

// A pool's layout: its used length, each slot's generation, and the free list in order.
@(private="file")
write_pool :: proc(w: ^Byte_Writer, m: ^$M/hm.Static_Handle_Map($N, $T, $H)) {
	used := max(m.used_len, 1)
	put(w, u32, used)
	for i in 1 ..< used {
		put(w, u32, u32(m.items[i].handle.gen))
	}
	put(w, u32, m.unused_len)
	for i := m.next_unused; i != 0; i = m.unused_items[i] {
		put(w, u32, i)
	}
}

// Reads a pool's layout: with `apply`, into `m` (emptied by `reset_world`); otherwise only checked, noting where
// its generations are for the records' checks.
@(private="file")
read_pool :: proc(r: ^Byte_Reader, sp: ^Save_Pools, p: int, m: ^$M/hm.Static_Handle_Map($N, $T, $H), apply: bool) -> bool {
	used := take(r, u32)
	if used < 1 || uint(used) > N {
		return false
	}
	sp.used[p] = used
	sp.gens[p] = r.pos
	for i in 1 ..< used {
		gen := take(r, u32)
		if u64(gen) > u64(max(type_of(m.items[0].handle.gen))) {
			return false
		}
		if apply {
			m.items[i].handle.idx = 0 // a free slot until a record claims it
			m.items[i].handle.gen = auto_cast gen
		}
	}
	n_free := take(r, u32)
	if n_free >= used {
		return false
	}
	prev := u32(0)
	for k in 0 ..< n_free {
		i := take(r, u32)
		if i == 0 || i >= used {
			return false
		}
		if apply {
			if k == 0 {
				m.next_unused = i
			} else {
				m.unused_items[prev] = i
			}
		}
		prev = i
	}
	if apply {
		m.unused_items[prev] = 0 // the list's end (slot 0 when it is empty)
		m.used_len = used
		m.unused_len = n_free
	}
	return !r.bad
}

// The header; false for anything but a save of this version with this stable-id key.
@(private="file")
read_header :: proc(r: ^Byte_Reader) -> (fingerprint: u64, ok: bool) {
	if take(r, u32) != SAVE_MAGIC || take(r, u16) != SAVE_VERSION {
		return
	}
	take(r, u16)
	key := STABLE_ID_KEY
	if int(take(r, u8)) != len(key) {
		return
	}
	for i in 0 ..< len(key) {
		if take(r, u8) != key[i] {
			return
		}
	}
	fingerprint = take(r, u64)
	return fingerprint, !r.bad
}

/*
Reads a save: without `apply`, checks it all (nothing changes); with it, into a world reset by
`reset_world`. A save that passed the check can only fail to apply if it is inconsistent with
itself (two records claiming one slot).
*/
@(private="file")
read_save :: proc(sys: ^System, data: []byte, sp: ^Save_Pools, apply: bool) -> bool {
	r := Byte_Reader{buf = data}
	if _, ok := read_header(&r); !ok {
		return false
	}
	sp.data = data

	rng: [4]u64
	for &v in rng {
		v = take(&r, u64)
	}
	next_seq := take(&r, u32)
	next_use := take(&r, u32)
	log_next := take(&r, u64)
	cue_next := take(&r, u64)
	if r.bad {
		return false
	}
	if apply { // before the records: warnings they log follow the saved log
		sys.log.next = log_next
		sys.log_first = log_next
		sys.cue_next = cue_next
		sys.cue_read = cue_next
	}

	if !read_pool(&r, sp, 0, &sys.entities, apply) ||
	   !read_pool(&r, sp, 1, &sys.statuses, apply) ||
	   !read_pool(&r, sp, 2, &sys.modifiers, apply) {
		return false
	}

	n_entities := int(take(&r, u32))
	if n_entities >= int(sp.used[0]) {
		return false
	}
	for _ in 0 ..< n_entities {
		size := int(take(&r, u32))
		if r.bad || size > len(data) - r.pos {
			return false
		}
		record := Byte_Reader{buf = data[r.pos:][:size]}
		imp: Deserialized
		if !read_entity(sys, &record, apply ? &imp : nil, sp) || (!apply && record.pos != size) || imp.err != .None {
			return false
		}
		r.pos += size
	}

	// Links.
	for _ in 0 ..< n_entities {
		e := transmute(Entity)take(&r, u64)
		n := int(take(&r, u32))
		if r.bad || n > MAX_STATUS_INST {
			return false
		}
		src, src_alive := hm.get(&sys.entities, e)
		for _ in 0 ..< n {
			h := handle_from(Status_Inst, take(&r, u64))
			if !apply || !src_alive {
				continue
			}
			if st, alive := hm.get(&sys.statuses, h); alive && st.source == e {
				ilist_push_back(sys.status_source_links[:], &src.sourced, st)
			}
		}
	}
	n_anchors := int(take(&r, u32))
	if r.bad || n_anchors > MAX_STATUS_INST {
		return false
	}
	for _ in 0 ..< n_anchors {
		anchor_h := handle_from(Status_Inst, take(&r, u64))
		n := int(take(&r, u32))
		if r.bad || n > MAX_STATUS_INST {
			return false
		}
		anchor, anchor_alive := hm.get(&sys.statuses, anchor_h)
		for _ in 0 ..< n {
			h := handle_from(Status_Inst, take(&r, u64))
			if !apply || !anchor_alive {
				continue // a dropped anchor: its members stay unlinked
			}
			if member, alive := hm.get(&sys.statuses, h); alive {
				member.anchor = anchor_h
				ilist_push_back(sys.status_anchor_links[:], &anchor.linked, member)
			}
		}
	}
	if !read_clocks(sys, &r, apply) || r.bad || r.pos != len(data) {
		return false
	}
	if !apply {
		return true
	}

	// The world around the entities.
	sys.rng.state.s = rng
	sys.next_seq = next_seq
	sys.next_use = next_use
	return true
}

/*
Empties the world (everything `init` resets) and keeps what belongs to the game: the loaded
content, natives, callbacks, the interactive worker, the budgets' policy, the instruction budget.

Only counters and list heads: zeroing all of `System` costs far more than loading a small save.
What stays behind is never read: pool slots past `used_len`, entity rows (`spawn` and
`read_entity` reset theirs), links of unlinked items, scratch above its top. A new `System`
field with state goes here too (test_load_into_used_world compares them).
*/
@(private="file")
reset_world :: proc(sys: ^System) {
	reset_pool(&sys.entities)
	reset_pool(&sys.statuses)
	reset_pool(&sys.modifiers)
	reset_pool(&sys.listeners)
	sys.entity_count = 0
	sys.status_count = 0
	sys.modifier_count = 0
	sys.listener_count = 0
	sys.event_lists = {}

	sys.vm.top = 0
	sys.vm.stats = {}
	mem.arena_init(&sys.action_arena, sys.action_buf[:])

	p := &sys.preview
	p.journal_top, p.image_top, p.log_top, p.cue_top = 0, 0, 0, 0
	p.log_lost, p.open_count = 0, 0
	p.n_intents, p.n_reactions, p.n_leaf_outcomes = 0, 0, 0
	p.truncated = false
	sys.preview_depth = 0
	sys.dice = .Random

	sys.log.next, sys.log_first, sys.log.open_count = 0, 0, 0
	sys.cue_next, sys.cue_read = 0, 0
	sys.cue_ctx = {}

	sys.action = {}
	sys.status_top = 0
	sys.queue_len = 0
	sys.dispatch_top = 0
	sys.pending_count = 0
	sys.target_top = 0
	sys.tape_top = 0
	sys.lost_instance = {}
	sys.in_callback = false
	sys.native_depth = 0
	sys.on_worker = false
	sys.suspended = false
	sys.check_run = nil
	sys.deciding = nil
	sys.check_depth = 0

	for &c in sys.clocks {
		c.now = {}
		c.n = 0
	}
	sys.timer_seq = 0
	sys.next_seq = 0
	sys.next_use = 0
	sys.rng = {}
	sys.budgets = {policy = sys.budgets.policy}
}

@(private="file")
reset_pool :: proc(m: ^$M/hm.Static_Handle_Map($N, $T, $H)) {
	m.used_len = 0
	m.unused_len = 0
	m.next_unused = 0
}

// The clocks of a save; a clock the content no longer declares is dropped with its timers.
@(private="file")
read_clocks :: proc(sys: ^System, r: ^Byte_Reader, apply: bool) -> bool {
	timer_seq := take(r, u32)
	n_clocks := int(take(r, u16))
	if r.bad || n_clocks > MAX_CLOCKS {
		return false
	}
	if apply {
		sys.timer_seq = timer_seq
	}
	for _ in 0 ..< n_clocks {
		id := Stable_Id(take(r, u64))
		now := Number{i = take(r, i64)}
		n := int(take(r, u32))
		if r.bad || n > MAX_TIMERS {
			return false
		}
		index, found := stable_index(sys.defs, .Clock, id)
		c := &sys.clocks[index] if apply && found else nil
		if c != nil {
			c.now = now
			c.n = i32(n)
		}
		for i in 0 ..< n {
			t := Timer{due = Number{i = take(r, i64)}, seq = take(r, u32), status = handle_from(Status_Inst, take(r, u64)), what = take(r, u16)}
			if c != nil {
				c.heap[i] = t
			}
		}
	}
	return !r.bad
}


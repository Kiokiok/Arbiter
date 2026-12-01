#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"
import "core:mem"

/*
Previews: what would happen, without it happening.

	arb.preview_begin(sys)
	arb.use_ability(sys, wizard, fire_bolt, {entities = {goblin}})
	hp := arb.resource_get(sys, goblin, hp)               // the previewed value
	arb.write_check_breakdown(sys, w, arb.preview_log(sys)) // the check, before it happens
	arb.preview_end(sys)                                    // everything as it was

Between `preview_begin` and `preview_end` the real rules run on the real world: listeners,
filters and checks see previewed values exactly as in a real use. Every write is journaled (its
old value first) and undone at `preview_end`, latest first:

- **Performed and undone:** attribute bases, resources, tags, ability grants; statuses applied,
  stacked, removed and expired, with their modifiers, listeners and links; `add_modifier`,
  `remove_modifier`; `advance_clock` (expiries, every blocks) and counted durations. Scalars are journaled with their old
  value; everything else is saved as a **byte image** before its first write (a pool slot, a
  list node or head, a clock's heap) and copied back, latest first. The handle maps' own
  counters, the pool counts, the sequence counters, the RNG and the budgets are saved at
  `preview_begin`. So after `preview_end` the world is the same byte for byte (attribute caches
  aside: they are marked dirty, and read the same), and the next handles are the same.
- **Recorded as intent, not performed:** `spawn` (the caller gets a zero entity) and destroying
  entities; `preview_intents` lists them.
- **Refused** (`.Invalid_State`): `set_order`, `set_dormant`, `set_reaction_policy`, serializing, saving, `load_content`,
  `begin_interactive`.
- **Room:** byte images go into ARBITER_PREVIEW_IMAGES bytes. An operation that might not fit is not
  started: the action is aborted and the preview marked truncated.
- **Log and cues** go to the preview's own buffers (`preview_log`, `preview_cues`): the game's
  log and cue cursors see nothing.
- **Dice** come from the preview's own RNG (gameplay draws are untouched), or are fixed by
  `Dice_Mode`: every die at its minimum, mean or maximum.
- **Reactions** never ask anyone: a policy answers, otherwise the preview's assumption
  (`accept_reactions`, decline by default). `preview_reactions` lists every reaction that could
  have triggered.

Previews nest: a preview inside a preview is undone by its own `preview_end`, and sees what the
outer one changed (depth-first lookahead). One chain at a time, at most MAX_PREVIEW_DEPTH deep.

A preview may begin while an action waits for a decision (interactive mode), or from inside a
world callback such as `decide` (an AI weighing a reaction): it runs on the calling thread, past
the lock, and the paused action's state is saved and restored around it.
*/

MAX_PREVIEW_DEPTH     :: #config(ARBITER_MAX_PREVIEW_DEPTH, 8)
PREVIEW_JOURNAL       :: #config(ARBITER_PREVIEW_JOURNAL, 16384) // undo entries of the preview chain
PREVIEW_LOG           :: #config(ARBITER_PREVIEW_LOG, 8192)      // log records of the preview chain
PREVIEW_CUES          :: #config(ARBITER_PREVIEW_CUES, 512)
PREVIEW_IMAGES        :: #config(ARBITER_PREVIEW_IMAGES, 256 * 1024) // byte images of the preview chain
MAX_PREVIEW_INTENTS   :: #config(ARBITER_MAX_PREVIEW_INTENTS, 256)
MAX_PREVIEW_REACTIONS :: #config(ARBITER_MAX_PREVIEW_REACTIONS, 64)

Dice_Mode :: enum u8 {
	Random, // the preview's RNG
	Min,    // every die at 1, `range` at its low end, `chance(p)` only when p is 1
	Mean,   // dice and `range` at their exact mean (fractional), `chance(p)` when p >= 1/2
	Max,    // every die at its sides, `range` at its high end, `chance(p)` when p > 0
}
// `pick(...)` outside .Random takes the heaviest option (the first, on ties).

// How draws are made now: a Dice_Mode, or .Path while preview_probabilities forces them.
@(private="package")
Draw_Mode :: enum u8 {
	Random,
	Min,
	Mean,
	Max,
	Path, // probability.odin
}
#assert(int(Draw_Mode.Max) == int(Dice_Mode.Max))

Preview_Options :: struct {
	dice:             Dice_Mode,
	seed:             u64,  // .Random: the RNG seed; 0: derived from the log position and depth
	accept_reactions: bool, // the answer to reactions without a policy (false: decline)
	instructions:     int,  // instruction budget per action inside the preview; 0: the system's
}

Intent_Kind :: enum u8 {
	Spawn,   // template (a summon): nothing is created
	Destroy, // entity
}

Preview_Intent :: struct {
	kind:     Intent_Kind,
	template: Template_Id,
	entity:   Entity,
}

Preview_Reaction :: struct {
	reactor:   Entity,
	status:    Status_Id,
	reaction:  Reaction_Id,
	event:     Event_Id,
	accepted:  bool,
	by_policy: bool, // answered by the reactor's policy (otherwise by the assumption)
}

@(private="package")
Journal_Kind :: enum u8 {
	Base,       // old: the stored base
	Resource,   // old: the value
	Tag_Add,    // undo: tag_ref_remove
	Tag_Remove, // undo: tag_ref_add
	Grant,      // undo: grant_remove
	Revoke,     // undo: grant_insert at `old`, or one more grant when old < 0
	Image,      // `e` holds the address, `old` the size; the bytes are on top of `image_bytes`
	Changed,    // attribute `id` of `e` changed (modifiers): undo marks it and its dependents dirty
	Status,     // status `id` of `e` changed: a marker for results, nothing to undo
}

@(private="package")
Journal_Entry :: struct {
	e:    Entity,
	old:  i32,
	id:   u16, // attribute, resource, tag, ability or status
	kind: Journal_Kind,
}

// The counters of a handle map, which its `add` and `remove` change besides the slots.
@(private="package")
Map_Counters :: struct {
	used_len, unused_len, next_unused: u32,
}

// What a preview saved when it began, and where its share of the buffers starts.
@(private="package")
Preview_Frame :: struct {
	opts:      Preview_Options,
	journal:   int,
	log:       int,
	cues:      int,
	intents:   int,
	reactions: int,

	rng:                Rng,
	action:             Action,
	instruction_budget: int,
	check_run:          ^Check_Run,
	deciding:           ^Check_Run,
	check_depth:        int,
	cue_ctx:            Cue_Context,
	pending_count:      int,
	queue_len:          int,
	next_seq:           u32,
	next_use:           u32,
	dice:               Draw_Mode,
	in_callback:        bool,
	suspended:          bool,
	maps:               [3]Map_Counters, // statuses, modifiers, listeners
	status_count:       int,
	modifier_count:     int,
	listener_count:     int,
	status_top:         int,
}

@(private="package")
Preview_State :: struct {
	frames:      [MAX_PREVIEW_DEPTH]Preview_Frame,
	journal:     [PREVIEW_JOURNAL]Journal_Entry,
	journal_top: int,
	image_bytes: [PREVIEW_IMAGES]u8,
	image_top:   int,
	log:         [PREVIEW_LOG]Log_Record,
	log_top:     int,
	log_lost:    int,
	open_at:     [64]int,
	open_count:  int,
	cues:        [PREVIEW_CUES]Cue,
	cue_top:     int,
	intents:     [MAX_PREVIEW_INTENTS]Preview_Intent,
	n_intents:   int,
	reactions:   [MAX_PREVIEW_REACTIONS]Preview_Reaction,
	n_reactions: int,
	truncated:   bool, // an intent, reaction or cue did not fit

	// preview_probabilities (probability.odin)
	path:          Draw_Path,
	pools:         [POOL_CACHE]Pool_Chances,
	pool_next:     int,
	pool_scratch:  [MAX_POOL_SUPPORT]f64,
	leaf_outcomes: [MAX_LEAF_OUTCOMES]Leaf_Outcome,
	n_leaf_outcomes: int,
}

/*
Starts a preview (nested inside the current one, if any). `.Busy` during an async job on another
thread; `.Budget_Exceeded` past MAX_PREVIEW_DEPTH; `.Not_Loaded` before content.
*/
preview_begin :: proc(sys: ^System, opts: Preview_Options = {}) -> Error {
	if busy(sys) {
		return .Busy
	}
	if sys.defs == nil {
		return .Not_Loaded
	}
	p := &sys.preview
	if sys.preview_depth >= MAX_PREVIEW_DEPTH {
		return budget_fail(&sys.budgets, .Preview_Depth)
	}
	f := &p.frames[sys.preview_depth]
	f^ = {
		opts      = opts,
		journal   = p.journal_top,
		log       = p.log_top,
		cues      = p.cue_top,
		intents   = p.n_intents,
		reactions = p.n_reactions,

		rng                = sys.rng,
		action             = sys.action,
		instruction_budget = sys.instruction_budget,
		check_run          = sys.check_run,
		deciding           = sys.deciding,
		check_depth        = sys.check_depth,
		cue_ctx            = sys.cue_ctx,
		pending_count      = sys.pending_count,
		queue_len          = sys.queue_len,
		next_seq           = sys.next_seq,
		next_use           = sys.next_use,
		dice               = sys.dice,
		in_callback        = sys.in_callback,
		suspended          = sys.suspended,
		maps               = {map_counters(&sys.statuses), map_counters(&sys.modifiers), map_counters(&sys.listeners)},
		status_count       = sys.status_count,
		modifier_count     = sys.modifier_count,
		listener_count     = sys.listener_count,
		status_top         = sys.status_top,
	}
	sys.preview_depth += 1
	budget_note(&sys.budgets, .Preview_Depth, sys.preview_depth)
	if sys.preview_depth == 1 {
		p.truncated = false
		p.log_lost = 0
	}

	// A fresh context: whatever was in progress (a paused action, a callback) is below us.
	sys.action = {}
	sys.check_run = nil
	sys.deciding = nil
	sys.check_depth = 0
	sys.cue_ctx = {}
	sys.pending_count = 0
	sys.in_callback = false
	sys.suspended = false
	sys.dice = Draw_Mode(opts.dice)
	if opts.instructions > 0 {
		sys.instruction_budget = opts.instructions
	}
	seed := opts.seed
	if seed == 0 {
		seed = (sys.log.next + 1) * 0x9E3779B97F4A7C15 ~ u64(sys.preview_depth)
	}
	rng_seed(&sys.rng, seed)
	return .None
}

// Undoes everything since the matching `preview_begin`. Does nothing outside a preview.
preview_end :: proc(sys: ^System) {
	p := &sys.preview
	if sys.preview_depth == 0 || busy(sys) {
		return
	}
	f := &p.frames[sys.preview_depth - 1]
	rollback(sys, f.journal)
	p.log_top = f.log
	p.cue_top = f.cues
	p.n_intents = f.intents
	p.n_reactions = f.reactions
	p.open_count = 0

	sys.rng = f.rng
	sys.action = f.action
	sys.instruction_budget = f.instruction_budget
	sys.check_run = f.check_run
	sys.deciding = f.deciding
	sys.check_depth = f.check_depth
	sys.cue_ctx = f.cue_ctx
	sys.pending_count = f.pending_count
	sys.queue_len = f.queue_len
	sys.next_seq = f.next_seq
	sys.next_use = f.next_use
	sys.dice = f.dice
	sys.in_callback = f.in_callback
	sys.suspended = f.suspended
	set_map_counters(&sys.statuses, f.maps[0])
	set_map_counters(&sys.modifiers, f.maps[1])
	set_map_counters(&sys.listeners, f.maps[2])
	sys.status_count = f.status_count
	sys.modifier_count = f.modifier_count
	sys.listener_count = f.listener_count
	sys.status_top = f.status_top
	sys.preview_depth -= 1
}

@(private="file")
map_counters :: proc "contextless" (m: ^$H) -> Map_Counters {
	return {m.used_len, m.unused_len, m.next_unused}
}

@(private="file")
set_map_counters :: proc "contextless" (m: ^$H, c: Map_Counters) {
	m.used_len, m.unused_len, m.next_unused = c.used_len, c.unused_len, c.next_unused
}

preview_depth :: proc(sys: ^System) -> int {
	return sys.preview_depth
}

// The log records of the current preview (nested previews included while they run).
preview_log :: proc(sys: ^System) -> []Log_Record {
	p := &sys.preview
	if sys.preview_depth == 0 {
		return nil
	}
	return p.log[p.frames[sys.preview_depth - 1].log:p.log_top]
}

preview_cues :: proc(sys: ^System) -> []Cue {
	p := &sys.preview
	if sys.preview_depth == 0 {
		return nil
	}
	return p.cues[p.frames[sys.preview_depth - 1].cues:p.cue_top]
}

preview_intents :: proc(sys: ^System) -> []Preview_Intent {
	p := &sys.preview
	if sys.preview_depth == 0 {
		return nil
	}
	return p.intents[p.frames[sys.preview_depth - 1].intents:p.n_intents]
}

preview_reactions :: proc(sys: ^System) -> []Preview_Reaction {
	p := &sys.preview
	if sys.preview_depth == 0 {
		return nil
	}
	return p.reactions[p.frames[sys.preview_depth - 1].reactions:p.n_reactions]
}

// Whether something of the preview chain was dropped (log records, cues, intents, reactions).
preview_truncated :: proc(sys: ^System) -> bool {
	return sys.preview.truncated || sys.preview.log_lost > 0
}

// MARK: preview_ability

MAX_PREVIEW_DELTAS        :: #config(ARBITER_MAX_PREVIEW_DELTAS, 64)
MAX_PREVIEW_STATUS_DELTAS :: #config(ARBITER_MAX_PREVIEW_STATUS_DELTAS, 32)

Delta_Kind :: enum u8 {
	Attribute, // the final value (bases changed, or attributes derived from them)
	Resource,
}

Preview_Delta :: struct {
	entity: Entity,
	kind:   Delta_Kind,
	id:     u16, // Attribute_Id or Resource_Id
	before: Number,
	after:  Number,
}

// A status of an entity the use changed: applied (stacks 0 before), removed (0 after), or
// stacked, refreshed or ticked. Summed over its instances; `remaining` is the longest.
Status_Delta :: struct {
	entity:           Entity,
	status:           Status_Id,
	before_stacks:    int,
	after_stacks:     int,
	before_remaining: int,
	after_remaining:  int,
}

/*
The result of `preview_ability`. P7a: one run (mean dice by default). Deltas are per (entity,
attribute or resource), in the order they were first changed; resources the caster spent are
among them.
*/
Preview_Result :: struct {
	use:         Use_Result, // as use_ability would return it
	err:         Error,      // the preview itself: .Busy, .Not_Loaded, .Budget_Exceeded (depth)
	deltas:      [MAX_PREVIEW_DELTAS]Preview_Delta,
	n_deltas:    int,
	statuses:    [MAX_PREVIEW_STATUS_DELTAS]Status_Delta,
	n_statuses:  int,
	intents:     [MAX_PREVIEW_INTENTS]Preview_Intent,
	n_intents:   int,
	reactions:   [MAX_PREVIEW_REACTIONS]Preview_Reaction,
	n_reactions: int,
	truncated:   bool, // something did not fit (deltas, intents, reactions, log)
}

// What `use_ability` would do, undone. `opts.dice` defaults to .Mean here.
preview_ability :: proc(sys: ^System, caster: Entity, ability: Ability_Id, targets: Targets, args: ..Arg) -> (result: Preview_Result) {
	return preview_ability_with(sys, {dice = .Mean}, caster, ability, targets, ..args)
}

preview_ability_with :: proc(sys: ^System, opts: Preview_Options, caster: Entity, ability: Ability_Id, targets: Targets, args: ..Arg) -> (result: Preview_Result) {
	if result.err = preview_begin(sys, opts); result.err != .None {
		return
	}
	result.use = use_ability(sys, caster, ability, targets, ..args)
	collect_result(sys, &result)
	preview_end(sys)
	finish_deltas(sys, &result)
	return
}

// Before rollback: what changed, with its current (previewed) value. Attribute deltas cover the
// changed bases and everything derived from them.
@(private="file")
collect_result :: proc(sys: ^System, r: ^Preview_Result) {
	p := &sys.preview
	f := p.frames[sys.preview_depth - 1]
	defs := sys.defs
	add :: proc(sys: ^System, r: ^Preview_Result, e: Entity, kind: Delta_Kind, id: u16) {
		for d in r.deltas[:r.n_deltas] {
			if d.entity == e && d.kind == kind && d.id == id {
				return
			}
		}
		if r.n_deltas >= MAX_PREVIEW_DELTAS {
			r.truncated = true
			return
		}
		after := kind == .Attribute ? get(sys, e, Attribute_Id(id)) : resource_get(sys, e, Resource_Id(id))
		r.deltas[r.n_deltas] = {entity = e, kind = kind, id = id, after = after}
		r.n_deltas += 1
	}
	add_status :: proc(sys: ^System, r: ^Preview_Result, e: Entity, def: Status_Id) {
		for d in r.statuses[:r.n_statuses] {
			if d.entity == e && d.status == def {
				return
			}
		}
		if r.n_statuses >= MAX_PREVIEW_STATUS_DELTAS {
			r.truncated = true
			return
		}
		r.statuses[r.n_statuses] = {entity = e, status = def,
			after_stacks = status_stacks(sys, e, def), after_remaining = status_remaining(sys, e, def)}
		r.n_statuses += 1
	}
	for j in p.journal[f.journal:p.journal_top] {
		#partial switch j.kind {
		case .Base, .Changed:
			add(sys, r, j.e, .Attribute, j.id)
			for d in def_list(defs, defs.attributes[j.id].dependents) {
				add(sys, r, j.e, .Attribute, d)
			}
		case .Resource:
			add(sys, r, j.e, .Resource, j.id)
		case .Status:
			add_status(sys, r, j.e, Status_Id(j.id))
		}
	}
	intents := preview_intents(sys)
	r.n_intents = copy(r.intents[:], intents)
	reactions := preview_reactions(sys)
	r.n_reactions = copy(r.reactions[:], reactions)
	r.truncated ||= preview_truncated(sys) || len(intents) > r.n_intents || len(reactions) > r.n_reactions
}

// After rollback: the values before, and only what actually changed.
@(private="file")
finish_deltas :: proc(sys: ^System, r: ^Preview_Result) {
	n := 0
	for d in r.deltas[:r.n_deltas] {
		d := d
		d.before = d.kind == .Attribute ? get(sys, d.entity, Attribute_Id(d.id)) : resource_get(sys, d.entity, Resource_Id(d.id))
		if d.before != d.after {
			r.deltas[n] = d
			n += 1
		}
	}
	r.n_deltas = n
	n = 0
	for d in r.statuses[:r.n_statuses] {
		d := d
		d.before_stacks = status_stacks(sys, d.entity, d.status)
		d.before_remaining = status_remaining(sys, d.entity, d.status)
		if d.before_stacks != d.after_stacks || d.before_remaining != d.after_remaining {
			r.statuses[n] = d
			n += 1
		}
	}
	r.n_statuses = n
}

// MARK: journal


// Records the old value before a write. False (outside nothing changes) when the journal is
// full: the write must not happen, and the action is aborted.
@(private="package")
journal :: #force_inline proc(sys: ^System, kind: Journal_Kind, e: Entity, id: u16, old: i32) -> bool {
	if sys.preview_depth == 0 {
		return true
	}
	return journal_push(sys, {e = e, old = old, id = id, kind = kind})
}

@(private="file")
journal_push :: proc(sys: ^System, j: Journal_Entry) -> bool {
	p := &sys.preview
	if p.journal_top >= PREVIEW_JOURNAL {
		p.truncated = true
		action_abort(sys, .Preview_Journal)
		return false
	}
	p.journal[p.journal_top] = j
	p.journal_top += 1
	budget_note(&sys.budgets, .Preview_Journal, p.journal_top)
	return true
}

@(private="file")
rollback :: proc(sys: ^System, to: int) {
	p := &sys.preview
	defs := sys.defs
	for i := p.journal_top - 1; i >= to; i -= 1 {
		j := p.journal[i]
		idx := j.e.idx
		switch j.kind {
		case .Base:
			sys.attr_base[idx][j.id] = j.old
			set_dirty(sys, idx, Attribute_Id(j.id))
			for d in def_list(defs, defs.attributes[j.id].dependents) {
				set_dirty(sys, idx, Attribute_Id(d))
			}
		case .Resource:
			sys.resources[idx][j.id] = j.old
		case .Tag_Add:
			tag_ref_remove(sys, idx, Tag_Id(j.id))
		case .Tag_Remove:
			tag_ref_add(sys, idx, Tag_Id(j.id))
		case .Grant:
			grant_remove(sys, idx, Ability_Id(j.id))
		case .Revoke:
			if j.old < 0 {
				grant_add(sys, idx, Ability_Id(j.id))
			} else {
				grant_insert(sys, idx, Ability_Id(j.id), int(j.old))
			}
		case .Image:
			size := int(j.old)
			p.image_top -= size
			mem.copy(transmute(rawptr)j.e, &p.image_bytes[p.image_top], size)
		case .Changed:
			set_dirty(sys, idx, Attribute_Id(j.id))
			for d in def_list(defs, defs.attributes[j.id].dependents) {
				set_dirty(sys, idx, Attribute_Id(d))
			}
		case .Status:
		}
	}
	p.journal_top = to
}

// MARK: byte images

/*
Structural writes in a preview (statuses, modifiers, listeners, their lists, clock timers)
save the bytes they are about to change. An operation first asks for room for everything it may
save (`preview_room`): if there is none, it does not start, so a preview never stops halfway
through a change. Every procedure below does nothing outside a preview.
*/

// Room for `bytes` of images and `entries` journal entries, or the action is aborted (false).
@(private="package")
preview_room :: proc(sys: ^System, bytes, entries: int) -> bool {
	if sys.preview_depth == 0 {
		return true
	}
	p := &sys.preview
	if p.image_top + bytes <= PREVIEW_IMAGES && p.journal_top + entries <= PREVIEW_JOURNAL {
		return true
	}
	p.truncated = true
	action_abort(sys, p.image_top + bytes > PREVIEW_IMAGES ? .Preview_Images : .Preview_Journal)
	return false
}

// Saves `size` bytes at `addr` before they change. The caller made room (`preview_room`).
@(private="package")
touch :: #force_inline proc(sys: ^System, addr: rawptr, size: int) {
	if sys.preview_depth > 0 {
		touch_slow(sys, addr, size)
	}
}

@(private="file")
touch_slow :: proc(sys: ^System, addr: rawptr, size: int) {
	p := &sys.preview
	ensure(p.image_top + size <= PREVIEW_IMAGES && p.journal_top < PREVIEW_JOURNAL, "arbiter: preview image room was not reserved")
	mem.copy(&p.image_bytes[p.image_top], addr, size)
	p.image_top += size
	budget_note(&sys.budgets, .Preview_Images, p.image_top)
	p.journal[p.journal_top] = {e = transmute(Entity)addr, old = i32(size), kind = .Image}
	p.journal_top += 1
	budget_note(&sys.budgets, .Preview_Journal, p.journal_top)
}

// Worst cases of the wrappers below, for `preview_room`.
@(private="package") NODE_ROOM :: 4 * size_of(Link(u32)) // a list head and three links
@(private="package") NODE_ENTRIES :: 4

@(private="package")
slot_room :: #force_inline proc "contextless" ($T: typeid) -> int {
	return 2 * size_of(T) + size_of(u32) // the slot, the sentinel slot, the free-list entry
}
@(private="package") SLOT_ENTRIES :: 3

@(private="package")
p_push_back :: #force_inline proc(sys: ^System, links: []Link($I), l: ^Index_List(I), item: ^$T) {
	if sys.preview_depth > 0 {
		touch(sys, l, size_of(Index_List(I)))
		if l.tail != 0 {
			touch(sys, &links[l.tail], size_of(Link(I)))
		}
		touch(sys, &links[index_of(item, I)], size_of(Link(I)))
	}
	ilist_push_back(links, l, item)
}

@(private="package")
p_remove :: #force_inline proc(sys: ^System, links: []Link($I), l: ^Index_List(I), item: ^$T) {
	if sys.preview_depth > 0 {
		n := links[index_of(item, I)]
		touch(sys, l, size_of(Index_List(I)))
		if n.prev != 0 {
			touch(sys, &links[n.prev], size_of(Link(I)))
		}
		if n.next != 0 {
			touch(sys, &links[n.next], size_of(Link(I)))
		}
	}
	ilist_remove(links, l, item)
}

// hm.add, saving the slot it fills (the map's counters are saved by the frame).
@(private="package")
p_add :: #force_inline proc(sys: ^System, m: ^$H/hm.Static_Handle_Map($N, $T, $Handle_Type), item: T) -> (Handle_Type, bool) {
	if sys.preview_depth > 0 {
		if i := m.next_unused; i != 0 {
			touch(sys, &m.items[i], size_of(T))
			touch(sys, &m.unused_items[i], size_of(u32))
		} else {
			if m.used_len == 0 {
				touch(sys, &m.items[0], size_of(T))
			}
			if int(m.used_len) < len(m.items) {
				touch(sys, &m.items[m.used_len], size_of(T))
			}
		}
	}
	return hm.add(m, item)
}

@(private="package")
p_free :: #force_inline proc(sys: ^System, m: ^$H/hm.Static_Handle_Map($N, $T, $Handle_Type), h: Handle_Type) {
	if sys.preview_depth > 0 && h.idx > 0 && u32(h.idx) < m.used_len {
		touch(sys, &m.items[h.idx], size_of(T))
		touch(sys, &m.unused_items[h.idx], size_of(u32))
	}
	hm.remove(m, h)
}

// A marker that status `def` of `e` changed (results read it).
@(private="package")
note_status :: #force_inline proc(sys: ^System, e: Entity, def: Status_Id) {
	if sys.preview_depth > 0 {
		journal(sys, .Status, e, u16(def), 0)
	}
}

// MARK: intents, reactions, log and cues

@(private="package")
preview_intent :: proc(sys: ^System, intent: Preview_Intent) {
	p := &sys.preview
	if p.n_intents >= MAX_PREVIEW_INTENTS {
		p.truncated = true
		return
	}
	p.intents[p.n_intents] = intent
	p.n_intents += 1
}

// A reaction in a preview: the policy's answer, or the assumption. Listed either way.
@(private="package")
preview_reaction :: proc(sys: ^System, d: ^Decision, policy: Reaction_Policy) -> bool {
	p := &sys.preview
	accept := p.frames[sys.preview_depth - 1].opts.accept_reactions
	if policy != .Ask {
		accept = policy == .Always
	}
	if p.n_reactions < MAX_PREVIEW_REACTIONS {
		p.reactions[p.n_reactions] = {d.reactor, d.status, d.reaction, d.event, accept, policy != .Ask}
		p.n_reactions += 1
	} else {
		p.truncated = true
	}
	return accept
}

@(private="package")
preview_log_push :: proc(sys: ^System, r: Log_Record) {
	p := &sys.preview
	if sys.dice == .Path && !p.path.replay {
		return // a leaf of preview_probabilities: nobody reads its log
	}
	if p.log_top >= PREVIEW_LOG {
		p.log_lost += 1
		return
	}
	r := r
	r.seq = u64(p.log_top)
	p.log[p.log_top] = r
	p.log_top += 1
}

@(private="package")
preview_open_scope :: proc(sys: ^System, begin: Log_Record) {
	p := &sys.preview
	if sys.dice == .Path && !p.path.replay {
		return
	}
	if p.open_count < len(p.open_at) {
		p.open_at[p.open_count] = p.log_top
	}
	p.open_count += 1
	preview_log_push(sys, begin)
}

@(private="package")
preview_close_scope :: proc(sys: ^System, end: Log_Record) {
	p := &sys.preview
	if sys.dice == .Path && !p.path.replay {
		return
	}
	p.open_count = max(p.open_count - 1, 0)
	if p.open_count < len(p.open_at) && p.log_top == p.open_at[p.open_count] + 1 {
		p.log_top -= 1
		return
	}
	preview_log_push(sys, end)
}

@(private="package")
preview_cue :: proc(sys: ^System, c: Cue) {
	p := &sys.preview
	if sys.dice == .Path && !p.path.replay {
		return
	}
	if p.cue_top >= PREVIEW_CUES {
		p.truncated = true
		return
	}
	c := c
	c.seq = u64(p.cue_top)
	p.cues[p.cue_top] = c
	p.cue_top += 1
}

// MARK: fixed dice

@(private="file") ONE  :: i64(1) << NUMBER_FRACTION_BITS
@(private="file") HALF :: ONE / 2

// roll(NdS) outside Dice_Mode.Random.
@(private="package")
fixed_roll :: proc "contextless" (mode: Draw_Mode, d: Dice) -> Number {
	if d.count < 1 || d.sides < 1 {
		return {}
	}
	n, s := i64(d.count), i64(d.sides)
	#partial switch mode {
	case .Min: return num(n)
	case .Max: return num(n * s)
	}
	return Number{i = n * (s + 1) * (HALF)} // n(s+1)/2, exact in Q.16
}

// range(lo, hi) outside Dice_Mode.Random.
@(private="package")
fixed_range :: proc "contextless" (mode: Draw_Mode, lo, hi: i64) -> Number {
	#partial switch mode {
	case .Min: return num(lo)
	case .Max: return num(hi)
	}
	return Number{i = (lo + hi) * (HALF)}
}

@(private="package")
fixed_chance :: proc "contextless" (mode: Draw_Mode, p: Number) -> bool {
	#partial switch mode {
	case .Min: return p.i >= ONE // only a certainty
	case .Max: return p.i > 0
	}
	return p.i >= HALF
}

@(private="package")
fixed_pick :: proc "contextless" (weights: []Value) -> i64 {
	best, pick := i64(0), i64(0)
	for w, i in weights {
		if w.num.i > best {
			best, pick = w.num.i, i64(i + 1)
		}
	}
	return pick
}

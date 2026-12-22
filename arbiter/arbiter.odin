#+vet unused shadowing style explicit-allocators
/*
Arbiter: a rules solver for games.

A rules-agnostic ability system driven by Writ, its content language.
All runtime memory lives inside `System`, whose size is fixed at compile time by the
budgets below. Override any budget when building, e.g. `-define:ARBITER_MAX_ENTITIES=4096`.
*/
package arbiter

import "core:mem"
import "core:mem/virtual"
import "core:reflect"
import hm "core:container/handle_map"

// MARK: budgets

MAX_ENTITIES      :: #config(ARBITER_MAX_ENTITIES,      2048)
MAX_ATTRIBUTES    :: #config(ARBITER_MAX_ATTRIBUTES,    128)   // reserved row stride (mods, hot reload)
MAX_RESOURCES     :: #config(ARBITER_MAX_RESOURCES,     64)
MAX_TAGS          :: #config(ARBITER_MAX_TAGS,          1024)
MAX_STATUS_INST   :: #config(ARBITER_MAX_STATUS_INST,   16384)
MAX_MODIFIER_INST :: #config(ARBITER_MAX_MODIFIER_INST, 65535)
MAX_LISTENER_INST :: #config(ARBITER_MAX_LISTENER_INST, 16384)
VM_STACK_SLOTS    :: #config(ARBITER_VM_STACK_SLOTS,    16384)
ACTION_SCRATCH    :: #config(ARBITER_ACTION_SCRATCH,    1 << 20)
LOG_RING_BYTES    :: #config(ARBITER_LOG_RING_BYTES,    1 << 20)
CUE_RING          :: #config(ARBITER_CUE_RING,          4096)
DEF_ARENA_RESERVE :: #config(ARBITER_DEF_ARENA_RESERVE, 32 << 20)
COMPILE_RESERVE   :: #config(ARBITER_COMPILE_RESERVE,   256 << 20)  // address space only

// Assert on budget overflow (dev) or return `.Budget_Exceeded` (ship).
BUDGET_ASSERT     :: #config(ARBITER_BUDGET_ASSERT, ODIN_DEBUG)

#assert(MAX_ATTRIBUTES % 64 == 0, "MAX_ATTRIBUTES must be a multiple of 64 (dirty bit words)")
#assert(MAX_TAGS % 64 == 0,       "MAX_TAGS must be a multiple of 64 (tag bit words)")

// MARK: system

Error :: enum u8 {
	None,
	Budget_Exceeded,
	Invalid_Handle,   // a stale or zero handle: the call did nothing
	Invalid_Argument, // e.g. setting the base of a derived attribute
	Not_Loaded,       // no content loaded yet
	Missing_Anchor,   // a status with `ends_with` applied without its anchor: not applied
	Invalid_State,    // called from inside a world callback, or while a decision is pending: the library cannot change now
	Awaiting_Decision, // interactive mode: the action waits for `decide` (resolver.odin)
	Busy,              // an async job runs on the worker: the library belongs to it (resolver.odin)
}

/*
The game's board. The library stores no positions and knows no geometry: places are the game's
own ids (`Place`), areas, measures and sight kinds are names from the content, and abilities ask
through these. They run with the library locked (calls that change it fail with
`.Invalid_State`). Any may be nil: abilities that need a missing one fail with `.No_World`.
Lists are written into `out`, a buffer of the library's; return how many there are (more than
len(out): the rest is left out, and queries say so).
*/
World_Callbacks :: struct {
	user:               rawptr,
	distance:           proc(user: rawptr, a, b: Spot, measure: Tag_Id) -> Number,
	line_of_sight:      proc(user: rawptr, a, b: Spot, kind: Tag_Id) -> bool,
	place_of:           proc(user: rawptr, e: Entity) -> Place,
	query_area:         proc(user: rawptr, q: Area_Query, out: []Entity) -> int,
	candidate_entities: proc(user: rawptr, q: Candidate_Query, out: []Entity) -> int,
	candidate_places:   proc(user: rawptr, q: Candidate_Query, out: []Place) -> int,
	// Answers a reaction (reactions.odin) at once. Without it, interactive mode waits for the
	// game's `decide`, and anything else declines.
	decide:         proc(user: rawptr, d: ^Decision) -> bool,
}

// Large (~tens of MiB): allocate it once, e.g. `new(arb.System, allocator)` or as a global.
System :: struct {
	// Index 0 of every handle map is a sentinel, hence the `+ 1`.
	entities:  hm.Static_Handle_Map(MAX_ENTITIES + 1,      Entity_Data,   Entity),
	statuses:  hm.Static_Handle_Map(MAX_STATUS_INST + 1,   Status_Data,   Status_Inst),
	modifiers: hm.Static_Handle_Map(MAX_MODIFIER_INST + 1, Modifier_Data, Modifier_Inst),
	listeners: hm.Static_Handle_Map(MAX_LISTENER_INST + 1, Listener_Data, Listener_Inst),

	// List links of each pool, by item index (index_list.odin).
	mod_attr_links:   [MAX_MODIFIER_INST + 1]Modifier_Link, // in attr_mods[owner][attribute]
	mod_status_links: [MAX_MODIFIER_INST + 1]Modifier_Link, // in Status_Data.mods
	status_owner_links:  [MAX_STATUS_INST + 1]Status_Link, // in the owner's Entity_Data.statuses
	status_source_links: [MAX_STATUS_INST + 1]Status_Link, // in the source's Entity_Data.sourced
	status_anchor_links: [MAX_STATUS_INST + 1]Status_Link, // in the anchor's Status_Data.linked
	listener_event_links:  [MAX_LISTENER_INST + 1]Listener_Link, // in event_lists[event], or the owner's Entity_Data.listeners
	listener_status_links: [MAX_LISTENER_INST + 1]Listener_Link, // in Status_Data.listeners

	// Per-entity rows, indexed by the entity handle's `idx`.
	attr_base:   [MAX_ENTITIES + 1][MAX_ATTRIBUTES]i32,
	attr_cached: [MAX_ENTITIES + 1][MAX_ATTRIBUTES]i32,
	attr_dirty:  [MAX_ENTITIES + 1][MAX_ATTRIBUTES / 64]u64,
	attr_mods:   [MAX_ENTITIES + 1][MAX_ATTRIBUTES]Modifier_List, // modifiers of each attribute (mod_attr_links)
	tag_table:   [MAX_ENTITIES + 1]Tag_Table, // tags held, sorted by id, with their counts (tags.odin)
	tag_bits:    [MAX_ENTITIES + 1][MAX_TAGS / 64]u64,
	resources:   [MAX_ENTITIES + 1][MAX_RESOURCES]i32, // current values, always within [min, max]
	grants:      [MAX_ENTITIES + 1][MAX_ENTITY_ABILITIES]Ability_Grant, // grants.odin
	grant_count: [MAX_ENTITIES + 1]u8,

	vm: VM,

	preview: Preview_State, // preview.odin

	action_buf:   [ACTION_SCRATCH]byte,
	action_arena: mem.Arena,

	log: Log,

	status_buf: [MAX_STATUS_INST]Status_Inst, // statuses of one entity, while they are walked
	status_top: int,                          // in use below this (walks nest inside previews)

	// Events (events.odin).
	action:          Action,
	event_lists:     [MAX_EVENTS]Listener_List, // global listeners of each event (listener_event_links)
	event_queue:     [EVENT_QUEUE]Queued_Event,
	queue_len:       int,
	dispatch_buf:    [DISPATCH_SCRATCH]Dispatch_Entry,
	dispatch_top:    int,
	pending_destroy: [MAX_ENTITIES]Entity, // destroys requested during the current action
	pending_count:   int,
	lost_instance:   Status_Inst, // Source_Lost being dispatched: the instance whose hook runs

	// Abilities (abilities.odin).
	target_buf:  [TARGET_SCRATCH]Entity, // target lists of the uses in progress
	target_top:  int,
	cues:        [CUE_RING]Cue,
	cue_next:    u64,
	cue_read:    u64,
	cue_ctx:     Cue_Context, // filled into cues raised now (cues.odin)
	next_use:    u32,         // ability use ids, for cue grouping
	in_callback: bool, // a World_Callbacks function is running
	// Hot checks of every write and draw, kept with the lock flags (preview.odin).
	preview_depth: int,       // previews in progress
	dice:          Draw_Mode, // how draws are made now: .Random outside previews

	// Native procedures (natives.odin), kept across loads.
	natives:          [MAX_NATIVES]Native,
	n_natives:        int,
	native_names:     [NATIVE_NAME_BYTES]u8,
	native_names_len: int,
	native_depth:     int, // natives running now

	// Interactive mode (resolver.odin).
	resolver:  ^Resolver,
	on_worker: bool, // this code runs on the resolver's worker, inside a job
	suspended: bool, // the job waits for a decision: the library is locked

	// Checks (checks.odin).
	check_run:   ^Check_Run, // the check whose body is running (its draws are taped)
	deciding:    ^Check_Run, // the check whose decided-listeners are running (retry)
	check_depth: int,        // checks in progress: draws are logged
	tape:        [DRAW_TAPE]i64,
	tape_top:    int,

	rng:       Rng,
	budgets:   Budget_Tracker,
	callbacks: World_Callbacks,

	instruction_budget: int, // per action; starts at INSTRUCTION_BUDGET

	// Clocks (clocks.odin): each content clock's time and pending timers.
	clocks:    [MAX_CLOCKS]Clock_State,
	timer_seq: u32,
	testing_no_fold:    bool, // testing only: load content without load-time folding (tests/fold_test.odin)

	entity_count:   int,
	modifier_count: int,
	status_count:   int,
	listener_count: int,
	next_seq:       u32, // creation sequence for entities and instances

	// Loaded content. `defs` points into `def_arena`; nil until `load_content` succeeds.
	defs:      ^Defs,
	def_arena: virtual.Arena,

	log_first: u64, // the oldest log record of this world: a load leaves the replaced world's in the ring
}

// Resets `sys` completely. `sys` must be zeroed memory (e.g. from `new`) or a system
// that was initialised before, in which case its loaded content is released.
init :: proc(sys: ^System, callbacks: World_Callbacks = {}, seed: u64 = 0) -> Error {
	if sys.native_depth > 0 {
		return .Invalid_State
	}
	destroy(sys)
	mem.zero_item(sys)

	sys.callbacks = callbacks
	sys.budgets.policy = BUDGET_ASSERT ? .Assert : .Return

	mem.arena_init(&sys.action_arena, sys.action_buf[:])

	sys.instruction_budget = INSTRUCTION_BUDGET
	rng_seed(&sys.rng, seed)
	return .None
}

// Releases the memory reserved outside `System` (the definition arena, the interactive worker).
destroy :: proc(sys: ^System) {
	if sys.native_depth > 0 {
		return
	}
	end_interactive(sys)
	if sys.def_arena.curr_block != nil {
		virtual.arena_destroy(&sys.def_arena)
	}
	sys.defs = nil
}

// MARK: size report

Size_Entry :: struct {
	name:  string,
	bytes: int,
}

// Byte size of each `System` field, in declaration order.
size_report :: proc(out: []Size_Entry) -> []Size_Entry {
	fields := reflect.struct_fields_zipped(System)
	n := min(len(out), len(fields))
	for i in 0 ..< n {
		out[i] = {fields[i].name, fields[i].type.size}
	}
	return out[:n]
}

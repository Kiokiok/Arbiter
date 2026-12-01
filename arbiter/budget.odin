#+vet unused shadowing style explicit-allocators
package arbiter

import "core:fmt"

Budget :: enum u8 {
	Entities,
	Status_Inst,
	Modifier_Inst,
	Listener_Inst,
	Preview_Depth,    // nested previews
	Preview_Journal,  // undo entries of the preview chain
	VM_Stack,
	Action_Scratch,
	Log_Ring,
	Cue_Ring,
	Def_Arena,
	Compile_Arena,
	Instructions,
	Tag_Refs,      // simultaneous adds of one tag on one entity
	Event_Depth,      // nested dispatches in one action
	Listener_Calls,   // listener runs in one action
	Event_Queue,      // lifecycle events waiting for delivery
	Dispatch_Scratch, // listener snapshots of nested dispatches
	Targets,          // target lists of ability uses in progress
	Draw_Tape,        // random draws of the checks in progress
	Policies,         // reactions with their own policy, per entity
	Entity_Abilities, // distinct abilities granted to one entity
	Natives,          // registered native procedures
	Preview_Images,   // bytes saved by the preview chain before its writes
	Entity_Tags,      // distinct tags held by one entity, ancestors included
	Timers,           // pending expiries and everies of one clock
}

@(rodata)
BUDGET_CAPACITY := [Budget]int {
	.Entities        = MAX_ENTITIES,
	.Status_Inst     = MAX_STATUS_INST,
	.Modifier_Inst   = MAX_MODIFIER_INST,
	.Listener_Inst   = MAX_LISTENER_INST,
	.Preview_Depth   = MAX_PREVIEW_DEPTH,
	.Preview_Journal = PREVIEW_JOURNAL,
	.VM_Stack        = VM_STACK_SLOTS,
	.Action_Scratch  = ACTION_SCRATCH,
	.Log_Ring        = LOG_RING_BYTES,
	.Cue_Ring        = CUE_RING,
	.Def_Arena       = DEF_ARENA_RESERVE,
	.Compile_Arena   = COMPILE_RESERVE,
	.Instructions    = INSTRUCTION_BUDGET,
	.Tag_Refs        = 255,
	.Event_Depth      = MAX_EVENT_DEPTH,
	.Listener_Calls   = MAX_LISTENER_CALLS,
	.Event_Queue      = EVENT_QUEUE,
	.Dispatch_Scratch = DISPATCH_SCRATCH,
	.Targets          = TARGET_SCRATCH,
	.Draw_Tape        = DRAW_TAPE,
	.Policies         = MAX_POLICIES,
	.Entity_Abilities = MAX_ENTITY_ABILITIES,
	.Natives          = MAX_NATIVES,
	.Preview_Images   = PREVIEW_IMAGES,
	.Entity_Tags      = MAX_ENTITY_TAGS,
	.Timers           = MAX_TIMERS,
}

// Per-action high-water marks (instructions, listener calls, action scratch), noted when each
// action ends. On in debug builds; -define:ARBITER_BUDGET_MARKS=true in others.
BUDGET_MARKS :: #config(ARBITER_BUDGET_MARKS, ODIN_DEBUG)

Budget_Policy :: enum u8 {
	Assert, // dev: stop at the overflow, naming the budget
	Return, // ship: return `.Budget_Exceeded` and keep running
}

Budget_Tracker :: struct {
	high_water: [Budget]int,
	overflows:  [Budget]u32,
	policy:     Budget_Policy,
}

// Records current usage; call after every allocation from a budgeted resource.
budget_note :: proc "contextless" (t: ^Budget_Tracker, b: Budget, used: int) {
	t.high_water[b] = max(t.high_water[b], used)
}

// Reports an overflow of `b`. Returns `.Budget_Exceeded` under the `.Return` policy.
// The overflow is logged once the combat log exists (P2); until then it is only counted.
budget_fail :: proc(t: ^Budget_Tracker, b: Budget, loc := #caller_location) -> Error {
	t.overflows[b] += 1
	if t.policy == .Assert {
		fmt.panicf("arbiter: budget %v exceeded (capacity %d, high water %d)",
			b, BUDGET_CAPACITY[b], t.high_water[b], loc = loc)
	}
	return .Budget_Exceeded
}

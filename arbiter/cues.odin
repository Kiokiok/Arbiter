#+vet unused shadowing style explicit-allocators
package arbiter

/*
Cues: presentation events for the game (VFX, audio, UI). Nothing in the rules listens to them.
The game reads them with `poll_cues`, oldest first.

- **Ability uses** are bracketed by Ability_Started (after the costs are paid) and
  Ability_Finished, or Ability_Cancelled when a listener cancels the use. Every cue raised
  while an ability is being used carries that use's id in `use`, so the game can sequence a cast:
  the cast animation, then the projectile and impacts (Custom cues), then the end.
- **Cue names** are declared in content (`fx :: cue { fire { cast, hit } }`) and resolved by the
  game with `lookup_cue`; `cue_count` / `cue_name` list them all.
- **Custom cues** come from `cue(entity, name)` or `cue(entity, name, value)` in DSL code. `source`
  is filled in: the caster during an ability, the owner inside a status's listener.
- **Statuses with `cue = name`** raise Status_Started when an instance is applied and
  Status_Stopped when it ends for any reason, with the instance in `status` to pair them (a
  looping effect such as flames).
*/

Cue_Kind :: enum u8 {
	Ability_Started,   // entity = source = caster; target, count, point: the targets
	Ability_Cancelled, // a before-listener of Ability_Used cancelled it
	Ability_Finished,  // resolve and the after-listeners are done
	Custom,            // cue(entity, name [, value])
	Status_Started,    // a status with `cue = name` was applied: entity = owner, source = its source
	Status_Stopped,    // ...and ended (removed, replaced, expired, or its owner destroyed)
}

Cue :: struct {
	seq:     u64,
	kind:    Cue_Kind,
	cue:     Cue_Id,      // Custom, Status_*: which cue (see lookup_cue)
	ability: Ability_Id,
	use:     u32,         // the ability use this belongs to (0: none); one id per use_ability
	entity:  Entity,      // where it plays
	source:  Entity,      // who caused it
	target:  Entity,      // Ability_*: the first target
	count:   i32,         // Ability_*: number of targets
	value:   Number,      // Custom: the value given, e.g. damage dealt
	place:   Place,       // Ability_*: the place the game gave (place targets, areas)
	status:  Status_Inst, // Status_*: the instance, to pair Started with Stopped
}

// The cues since the last poll, oldest first; `lost` counts those overwritten unread.
poll_cues :: proc(sys: ^System, out: []Cue) -> (n: int, lost: u64) {
	next := sys.cue_next
	oldest := next - min(next, CUE_RING)
	if sys.cue_read < oldest {
		lost = oldest - sys.cue_read
		sys.cue_read = oldest
	}
	for sys.cue_read < next && n < len(out) {
		out[n] = sys.cues[sys.cue_read % CUE_RING]
		n += 1
		sys.cue_read += 1
	}
	return
}

// What the runtime fills into every cue raised now (the ability use, its source).
@(private="package")
Cue_Context :: struct {
	use:    u32,
	source: Entity,
}

// Raises a cue; `use` (and `source`, if zero) come from the current context.
@(private="package")
push_cue :: proc(sys: ^System, c: Cue) {
	c := c
	c.use = sys.cue_ctx.use
	if c.source == {} {
		c.source = sys.cue_ctx.source
	}
	if in_preview(sys) {
		preview_cue(sys, c)
		return
	}
	c.seq = sys.cue_next
	sys.cues[sys.cue_next % CUE_RING] = c
	sys.cue_next += 1
	budget_note(&sys.budgets, .Cue_Ring, int(min(sys.cue_next - sys.cue_read, CUE_RING)))
}

// `cue(entity, tag, value)`. Out of line: world_op cases stay one call each (see perf-notes).
@(private="package")
custom_cue :: #force_no_inline proc(sys: ^System, e: Entity, cue: Cue_Id, value: Number) {
	push_cue(sys, {kind = .Custom, entity = e, cue = cue, value = value})
}

// Status_Started / Status_Stopped for statuses that declare a cue.
@(private="package")
status_cue :: proc(sys: ^System, kind: Cue_Kind, st: ^Status_Data) {
	if cue := sys.defs.statuses[st.def].cue; cue != 0 {
		push_cue(sys, {kind = kind, cue = cue, entity = st.owner, source = st.source, status = st.handle})
	}
}

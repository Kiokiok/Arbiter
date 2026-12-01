#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Events, dispatch and actions.

**Actions.** Every top-level call that runs DSL code (an effect, `advance`, an event flush, a
VM run started from Odin) is an action. All VM runs nested in it share one instruction budget,
plus a cap on listener invocations and an event depth limit, so event-driven recursion cannot
do unbounded work. Hitting a limit aborts the action: effects already applied are kept, the abort
is logged once, and every run still in progress returns. Destroys requested during an action
happen when it ends.

**Dispatch.** `dispatch` collects the listeners of one event and phase into a snapshot (global
listeners, plus the subject listeners of the entities named in the payload), sorts it (band,
priority, owner's order key, seq), then runs each listener whose instance is still alive. A listener only
hears events raised after it was granted: every event carries a `limit` (the creation sequence
when it was raised, or when the operation raising it began), and listeners with a later `seq`
are skipped. So a status does not hear its own Status_Applied, nor an entity's template
passives its Entity_Spawned. A before-listener that sets `cancelled` stops the
remaining before-listeners, the emit body and the after-listeners.

**Lifecycle events** raised inside the library (status applied or removed, resource changed,
entity spawned) are queued and delivered when the operation that raised them has finished: at
the end of the VM instruction or API call. Nothing is iterating library state at that point,
so listeners may change anything.
*/

MAX_EVENTS          :: #config(ARBITER_MAX_EVENTS,          1024)  // event declarations
MAX_EVENT_DEPTH     :: #config(ARBITER_MAX_EVENT_DEPTH,     32)    // nested dispatches
MAX_LISTENER_CALLS  :: #config(ARBITER_MAX_LISTENER_CALLS,  10_000) // listener runs per action
EVENT_QUEUE         :: #config(ARBITER_EVENT_QUEUE,         1024)  // lifecycle events waiting for delivery
DISPATCH_SCRATCH    :: #config(ARBITER_DISPATCH_SCRATCH,    4096)  // listener snapshots of nested dispatches

Action :: struct {
	depth:          int,
	remaining:      int,  // instructions left, shared by every VM run of the action
	listener_calls: int,
	event_depth:    int,
	aborted:        bool,
}

@(private="package")
Queued_Event :: struct {
	event:   Event_Id,
	count:   u8,
	limit:   u32, // only listeners granted before this sequence hear it
	payload: [MAX_EVENT_FIELDS + 1]Value,
}

@(private="package")
Dispatch_Entry :: struct {
	listener: Listener_Inst,
	band:     u8,
	order:    i32, // the owner's order key (set_order)
	seq:      u32,
}

// The payload of an event after its listeners ran (see `emit_event`).
Event_Result :: struct {
	cancelled: bool,
	fields:    [MAX_EVENT_FIELDS]Value,
}

/*
Emits event `id` from Odin: before-listeners, then (unless one cancelled) after-listeners.
Arguments are the event's fields in declaration order, typed like `run_effect` arguments.
*/
emit_event :: proc(sys: ^System, id: Event_Id, args: ..Arg) -> (result: Event_Result, err: Error) {
	if e := lock_error(sys); e != .None {
		return {}, e
	}
	defs := sys.defs
	if defs == nil {
		return {}, .Not_Loaded
	}
	if id == 0 || int(id) >= len(defs.events) {
		return {}, .Invalid_Argument
	}
	if on_worker_needed(sys) {
		res := job_on_worker(sys, {kind = .Emit_Event, event = id}, args)
		return res.event, res.err
	}
	ev := defs.events[id]
	fields := defs.event_fields[ev.fields.first:][:ev.fields.count]
	if len(args) != len(fields) {
		return {}, .Invalid_Argument
	}
	payload: [MAX_EVENT_FIELDS + 1]Value
	for a, i in args {
		if a.type != fields[i].type {
			return {}, .Invalid_Argument
		}
		payload[i] = a.value
	}
	n := len(fields) + 1
	root := action_begin(sys)
	defer action_end(sys, root)
	mark := sys.queue_len
	defer flush_events(sys, mark)

	limit := sys.next_seq
	dispatch(sys, id, payload[:n], .Before, limit)
	result.cancelled = payload[n - 1].b
	if !result.cancelled {
		dispatch(sys, id, payload[:n], .After, limit)
	}
	copy(result.fields[:], payload[:n - 1])
	if sys.action.aborted {
		err = .Budget_Exceeded
	}
	return
}

// MARK: actions

@(private="package")
action_begin :: #force_inline proc "contextless" (sys: ^System) -> (root: bool) {
	act := &sys.action
	if act.depth == 0 {
		act^ = {remaining = sys.instruction_budget}
		root = true
	}
	act.depth += 1
	return
}

@(private="package")
action_end :: #force_inline proc(sys: ^System, root: bool) {
	act := &sys.action
	act.depth -= 1
	if root {
		used := sys.instruction_budget - max(act.remaining, 0)
		sys.vm.stats.instructions += u64(used)
		// High-water marks of the per-action budgets: about 1 ns an action, so only where
		// budgets are being sized (debug builds by default; perf-notes, experiment 26).
		when BUDGET_MARKS {
			budget_note(&sys.budgets, .Instructions, used)
			budget_note(&sys.budgets, .Listener_Calls, act.listener_calls)
			budget_note(&sys.budgets, .Action_Scratch, sys.action_arena.peak_used)
		}
		if sys.pending_count > 0 {
			run_pending_destroys(sys)
		}
	}
}

// The outermost action ended: run the destroys it deferred, each one an action of its own.
@(private="file")
run_pending_destroys :: proc(sys: ^System) {
	act := &sys.action
	for i := 0; i < sys.pending_count; i += 1 {
		e := sys.pending_destroy[i]
		act^ = {depth = 1, remaining = sys.instruction_budget}
		destroy_now(sys, e)
		act.depth = 0
		sys.vm.stats.instructions += u64(sys.instruction_budget - max(act.remaining, 0))
	}
	sys.pending_count = 0
}

// Aborts the current action because budget `b` ran out.
@(private="package")
action_abort :: proc(sys: ^System, b: Budget) -> Error {
	act := &sys.action
	if !act.aborted {
		act.aborted = true
		log_push(sys, {kind = .Action_Aborted, id = u32(b)})
	}
	return budget_fail(&sys.budgets, b)
}

// MARK: lifecycle events

// Queues a lifecycle event raised inside the library; `flush_events` delivers it to the
// listeners granted before `limit` (a creation sequence, see `dispatch`).
@(private="package")
queue_event :: #force_inline proc(sys: ^System, ev: Lifecycle_Event, limit: u32, values: ..Value) {
	if sys.defs.events[ev].listeners != 0 {
		queue_event_slow(sys, ev, limit, values)
	}
}

@(private="file")
queue_event_slow :: proc(sys: ^System, ev: Lifecycle_Event, limit: u32, values: []Value) {
	if sys.queue_len >= EVENT_QUEUE {
		action_abort(sys, .Event_Queue)
		return
	}
	q := &sys.event_queue[sys.queue_len]
	sys.queue_len += 1
	budget_note(&sys.budgets, .Event_Queue, sys.queue_len)
	q.event = Event_Id(ev)
	q.limit = limit
	q.count = u8(len(values) + 1)
	copy(q.payload[:], values)
	q.payload[len(values)] = {}
}

// Delivers the events queued since `mark`, in order. Events raised by their listeners are
// delivered by the operations that raised them, before the next queued event.
@(private="package")
flush_events :: #force_inline proc(sys: ^System, mark: int) {
	if sys.queue_len > mark {
		flush_events_slow(sys, mark)
	}
}

@(private="file")
flush_events_slow :: proc(sys: ^System, mark: int) {
	root := action_begin(sys)
	defer action_end(sys, root)
	for i := mark; i < sys.queue_len; i += 1 {
		q := sys.event_queue[i]
		dispatch(sys, q.event, q.payload[:q.count], .Before, q.limit)
		dispatch(sys, q.event, q.payload[:q.count], .After, q.limit)
	}
	sys.queue_len = mark
}

// Raises a lifecycle event now (both phases): only at points where nothing is iterating
// library state.
@(private="package")
raise_event :: proc(sys: ^System, ev: Lifecycle_Event, values: ..Value) {
	if sys.defs.events[ev].listeners == 0 {
		return
	}
	payload: [MAX_EVENT_FIELDS + 1]Value
	copy(payload[:], values)
	n := len(values) + 1
	root := action_begin(sys)
	defer action_end(sys, root)
	limit := sys.next_seq
	dispatch(sys, Event_Id(ev), payload[:n], .Before, limit)
	dispatch(sys, Event_Id(ev), payload[:n], .After, limit)
}

// MARK: dispatch

// `run`: a check's decided phase (see checks.odin). Before- and decided-listeners' changes to the
// payload are logged with their source.
@(private="package")
dispatch :: proc(sys: ^System, ev: Event_Id, payload: []Value, phase: Listener_Phase, limit: u32, run: ^Check_Run = nil) {
	defs := sys.defs
	def := defs.events[ev]
	if def.phase_listeners[phase] == 0 {
		return
	}
	root := action_begin(sys)
	defer action_end(sys, root)
	act := &sys.action
	if act.aborted {
		return
	}
	if act.event_depth >= MAX_EVENT_DEPTH {
		action_abort(sys, .Event_Depth)
		return
	}
	act.event_depth += 1
	defer act.event_depth -= 1
	budget_note(&sys.budgets, .Event_Depth, act.event_depth)
	mark := sys.dispatch_top
	defer sys.dispatch_top = mark

	it := ilist_iterator(&sys.listeners, sys.listener_event_links[:], sys.event_lists[ev])
	for l in ilist_next(&it) {
		if l.seq < limit && !collect(sys, l, phase) {
			return
		}
	}
	for f in def.subjects {
		data, ok := hm.get(&sys.entities, payload[f].ent)
		if !ok {
			continue
		}
		sub := ilist_iterator(&sys.listeners, sys.listener_event_links[:], data.listeners)
		for l in ilist_next(&sub) {
			if ld := defs.listeners[l.def]; ld.event == ev && int(ld.subject) == f && l.seq < limit && !collect(sys, l, phase) {
				return
			}
		}
	}

	budget_note(&sys.budgets, .Dispatch_Scratch, sys.dispatch_top)
	entries := sys.dispatch_buf[mark:sys.dispatch_top]
	for i in 1 ..< len(entries) {
		x := entries[i]
		j := i
		for j > 0 && entry_before(x, entries[j - 1]) {
			entries[j] = entries[j - 1]
			j -= 1
		}
		entries[j] = x
	}
	cancelled := &payload[len(payload) - 1]
	// Event scopes are lazy (log.odin): opened before the first listener runs, kept only if
	// something was logged inside.
	scoped := def.check == 0 // checks log their own scope
	if scoped {
		open_scope(sys, {kind = .Scope_Begin, aux = u16(Log_Scope.Event), id = u32(ev), new = i64(phase)})
	}
	snapshot: [MAX_EVENT_FIELDS + 1]Value = ---
	writes := phase != .After
	for entry in entries {
		if phase == .Before && cancelled.b {
			break
		}
		if writes {
			copy(snapshot[:], payload)
		}
		owner, src := run_listener(sys, entry.listener, payload, phase)
		if src == 0 {
			continue
		}
		if writes {
			for i in 0 ..< len(payload) {
				if payload[i].raw != snapshot[i].raw {
					// The last slot is `cancelled`: CANCELLED_FIELD names it.
					field := i == len(payload) - 1 ? CANCELLED_FIELD : u16(i)
					log_push(sys, {kind = .Field_Changed, entity = owner, id = u32(ev) << 16 | u32(src), aux = field,
						old = i64(snapshot[i].raw), new = i64(payload[i].raw)})
				}
			}
		}
		if run != nil {
			check_listener_done(sys, run, entry.listener, snapshot[:len(payload)])
		}
		if act.aborted {
			break
		}
	}
	if scoped {
		close_scope(sys, {kind = .Scope_End, aux = u16(Log_Scope.Event), id = u32(ev)})
	}
}

@(private="file")
collect :: proc(sys: ^System, l: ^Listener_Data, phase: Listener_Phase) -> bool {
	ld := sys.defs.listeners[l.def]
	if ld.phase != phase || (ld.instance_only && l.status != sys.lost_instance) {
		return true
	}
	owner, ok := hm.get(&sys.entities, l.owner)
	if !ok || owner.flags & INACTIVE != {} {
		return true
	}
	if sys.dispatch_top >= DISPATCH_SCRATCH {
		action_abort(sys, .Dispatch_Scratch)
		return false
	}
	sys.dispatch_buf[sys.dispatch_top] = Dispatch_Entry{
		listener = l.handle,
		band     = ld.band,
		order    = owner.order_key,
		seq      = l.seq,
	}
	sys.dispatch_top += 1
	return true
}

@(private="file")
entry_before :: #force_inline proc "contextless" (a, b: Dispatch_Entry) -> bool {
	if a.band != b.band {
		return a.band < b.band
	}
	if a.order != b.order {
		return a.order < b.order
	}
	return a.seq < b.seq
}

// Runs one listener; returns its owner and its status (0: it did not run or did not match).
@(private="file")
run_listener :: proc(sys: ^System, h: Listener_Inst, payload: []Value, phase: Listener_Phase) -> (Entity, Status_Id) {
	l, ok := hm.get(&sys.listeners, h)
	if !ok {
		return {}, 0
	}
	st, alive := hm.get(&sys.statuses, l.status)
	if !alive {
		return {}, 0
	}
	if owner, live := hm.get(&sys.entities, l.owner); !live || owner.flags & INACTIVE != {} {
		return {}, 0
	}
	act := &sys.action
	if act.listener_calls >= MAX_LISTENER_CALLS {
		action_abort(sys, .Listener_Calls)
		return {}, 0
	}
	act.listener_calls += 1
	defs := sys.defs
	ld := defs.listeners[l.def]
	if ld.tick { // a counted duration: no body to run, and nothing of its own to log
		tick_status(sys, st)
		return {}, 0
	}

	args: [LISTENER_PARAMS + MAX_EVENT_FIELDS + 1]Value = ---
	args[0] = {ent = st.owner}
	args[1] = {ent = st.source}
	args[2] = {num = num(i64(st.stacks))}
	args[3] = instance_value(st.handle)
	copy(args[LISTENER_PARAMS:], payload)
	n := LISTENER_PARAMS + len(payload)
	status := st.def
	owner := st.owner
	base := sys.vm.top
	outer := sys.cue_ctx
	sys.cue_ctx.source = st.owner // cues from a listener come from its owner (same ability use)
	matched, err := vm_run(sys, &sys.vm, &sys.rng, code_view(defs), ld.body, nil, args[:n])
	sys.cue_ctx = outer
	if err == .None && !matched.b {
		return {}, 0 // its filter did not match: as if it had not run
	}
	// Before-listeners change the payload in their parameter registers (the checker allows
	// writes to `mut` fields and `cancelled` only).
	if phase != .After && err == .None {
		copy(payload, sys.vm.stack[base + LISTENER_PARAMS:][:len(payload)])
	}
	return owner, status
}

// A status instance handle in a VM value (the listener's hidden 4th parameter).
@(private="package")
instance_value :: #force_inline proc "contextless" (h: Status_Inst) -> Value {
	v := Value{}
	(^Status_Inst)(&v)^ = h
	return v
}

@(private="package")
value_instance :: #force_inline proc "contextless" (v: Value) -> Status_Inst {
	v := v
	return (^Status_Inst)(&v)^
}

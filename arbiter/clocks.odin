#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Clocks (P13): continuous time, declared by content (`Game_Time :: clock`) and moved forward by
the game (`advance_clock`). Its unit is the game's (seconds, ticks).

- `duration = 1.5 of Game_Time` stores the instance's expiry; `every 1 of Game_Time { ... }`
  runs its body each period after the status was applied.
- Each clock keeps a min-heap of timers (due time, then everies before expiries at the same
  time, then creation order), so a step touches only what is due. A timer whose instance ended
  or whose expiry moved (a refresh) is skipped when popped; a full heap drops those first.
- Everything due in one step runs in that order, each at its own time (`clock_now` reads it),
  so how the game slices `dt` does not change the result, except for rules that read the clock.
*/

MAX_CLOCKS :: #config(ARBITER_MAX_CLOCKS, 4)
MAX_TIMERS :: #config(ARBITER_MAX_TIMERS, 4096) // pending expiries and everies, per clock

@(private="package")
Timer :: struct {
	due:    Number,
	seq:    u32,
	status: Status_Inst,
	what:   u16, // 0: the instance's expiry; k: its status's every block k - 1
}

@(private="package")
Clock_State :: struct {
	now:  Number,
	n:    i32,
	heap: [MAX_TIMERS]Timer,
}

// Heap order: earlier due first; at the same time everies before the expiry (a damage over time
// still ticks at its last moment), then the order the timers were made.
@(private="file")
timer_before :: #force_inline proc "contextless" (a, b: Timer) -> bool {
	if a.due.i != b.due.i {
		return a.due.i < b.due.i
	}
	if (a.what == 0) != (b.what == 0) {
		return a.what != 0
	}
	return a.seq < b.seq
}

// Preview room for one push or pop (the slots a sift moves, and the header).
@(private="package")
TIMER_ROOM :: (TIMER_DEPTH + 1) * size_of(Timer) + 16
@(private="package")
TIMER_ENTRIES :: TIMER_DEPTH + 2
@(private="file")
TIMER_DEPTH :: 13 // ceil(log2(MAX_TIMERS)) at the default: deep enough for the room estimate

#assert(MAX_TIMERS <= 1 << TIMER_DEPTH, "raise TIMER_DEPTH with ARBITER_MAX_TIMERS")

@(private="file")
touch_clock :: #force_inline proc(sys: ^System, c: ^Clock_State) {
	touch(sys, c, 16) // now, n
}

@(private="file")
set_slot :: #force_inline proc(sys: ^System, c: ^Clock_State, i: i32, t: Timer) {
	touch(sys, &c.heap[i], size_of(Timer))
	c.heap[i] = t
}

// Adds a timer; false (counted) when the clock's heap is full even without stale timers.
@(private="package")
timer_push :: proc(sys: ^System, clock: Clock_Id, t: Timer) -> bool {
	c := &sys.clocks[clock]
	if int(c.n) >= MAX_TIMERS && (sys.preview_depth > 0 || !drop_stale(sys, clock)) {
		budget_fail(&sys.budgets, .Timers)
		return false
	}
	t := t
	t.seq = sys.timer_seq
	touch(sys, &sys.timer_seq, size_of(sys.timer_seq))
	sys.timer_seq += 1
	touch_clock(sys, c)
	i := c.n
	c.n += 1
	for i > 0 {
		parent := (i - 1) / 2
		if !timer_before(t, c.heap[parent]) {
			break
		}
		set_slot(sys, c, i, c.heap[parent])
		i = parent
	}
	set_slot(sys, c, i, t)
	budget_note(&sys.budgets, .Timers, int(c.n))
	return true
}

@(private="file")
timer_pop :: proc(sys: ^System, c: ^Clock_State) -> Timer {
	top := c.heap[0]
	touch_clock(sys, c)
	c.n -= 1
	if c.n == 0 {
		return top
	}
	last := c.heap[c.n]
	i := i32(0)
	for {
		child := 2 * i + 1
		if child >= c.n {
			break
		}
		if child + 1 < c.n && timer_before(c.heap[child + 1], c.heap[child]) {
			child += 1
		}
		if !timer_before(c.heap[child], last) {
			break
		}
		set_slot(sys, c, i, c.heap[child])
		i = child
	}
	set_slot(sys, c, i, last)
	return top
}

// Whether a popped timer still means something: its instance alive, and an expiry not moved.
@(private="file")
timer_live :: proc(sys: ^System, t: Timer) -> (^Status_Data, bool) {
	st, alive := hm.get(&sys.statuses, t.status)
	if !alive || (t.what == 0 && st.expires != t.due) || u32(t.what) > sys.defs.statuses[st.def].everies.count {
		return nil, false
	}
	return st, true
}

// Rebuilds a full heap without its stale timers (outside previews). False if none were stale.
@(private="file")
drop_stale :: proc(sys: ^System, clock: Clock_Id) -> bool {
	c := &sys.clocks[clock]
	kept := i32(0)
	for i in 0 ..< c.n {
		if _, live := timer_live(sys, c.heap[i]); live {
			c.heap[kept] = c.heap[i]
			kept += 1
		}
	}
	if kept == c.n {
		return false
	}
	c.n = kept
	for i := c.n / 2 - 1; i >= 0; i -= 1 { // heapify
		j := i
		for {
			child := 2 * j + 1
			if child >= c.n {
				break
			}
			if child + 1 < c.n && timer_before(c.heap[child + 1], c.heap[child]) {
				child += 1
			}
			if !timer_before(c.heap[child], c.heap[j]) {
				break
			}
			c.heap[j], c.heap[child] = c.heap[child], c.heap[j]
			j = child
		}
	}
	return true
}

/*
Moves `clock` forward by `dt` (a non-negative Number, in the clock's unit): statuses whose time
is up expire, and every block due runs, in due order, each at its own time. One action.
`.Invalid_Argument` for an unknown clock or a negative step.
*/
advance_clock :: proc(sys: ^System, clock: Clock_Id, dt: Number) -> Error {
	if err := lock_error(sys); err != .None {
		return err
	}
	defs := sys.defs
	if defs == nil {
		return .Not_Loaded
	}
	if clock == 0 || int(clock) >= len(defs.clocks) || dt.i < 0 {
		return .Invalid_Argument
	}
	if on_worker_needed(sys) {
		return job_on_worker(sys, {kind = .Advance_Clock, clock = clock, dt = dt}, nil).err
	}
	c := &sys.clocks[clock]
	target := number_add(c.now, dt)
	root := action_begin(sys)
	defer action_end(sys, root)
	for c.n > 0 && c.heap[0].due.i <= target.i && !sys.action.aborted {
		if !preview_room(sys, TIMER_ROOM * 2, TIMER_ENTRIES * 2) {
			return .Budget_Exceeded
		}
		t := timer_pop(sys, c)
		touch_clock(sys, c)
		c.now = t.due
		st, live := timer_live(sys, t)
		if !live {
			continue
		}
		mark := sys.queue_len
		if t.what == 0 {
			end_status(sys, st, .Expired)
		} else {
			run_every(sys, st, int(t.what) - 1, t.due)
		}
		flush_events(sys, mark)
	}
	touch_clock(sys, c)
	c.now = target
	if sys.action.aborted {
		return .Budget_Exceeded
	}
	return .None
}

// The clock's time: 0 until it is advanced (and within `advance_clock`, the time of what runs).
clock_now :: proc(sys: ^System, clock: Clock_Id) -> Number {
	if sys.defs == nil || clock == 0 || int(clock) >= len(sys.defs.clocks) {
		return {}
	}
	return sys.clocks[clock].now
}

// The time left on the longest instance of a timed status (`duration = N of Clock`); 0 if none.
status_time_left :: proc(sys: ^System, e: Entity, def: Status_Id) -> Number {
	data, ok := hm.get(&sys.entities, e)
	if !ok || !status_def_valid(sys.defs, def) || sys.defs.statuses[def].duration_kind != .Timed {
		return {}
	}
	now := sys.clocks[sys.defs.statuses[def].clock].now
	longest: Number
	it := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
	for st in ilist_next(&it) {
		if st.def == def {
			left := number_sub(st.expires, now)
			if left.i > longest.i {
				longest = left
			}
		}
	}
	return longest
}

// MARK: statuses

// Starts or moves an instance's timers: its expiry (timed), and on apply its every blocks.
@(private="package")
start_timers :: proc(sys: ^System, st: ^Status_Data, sd: ^Status_Def, applied: bool) {
	defs := sys.defs
	if sd.duration_kind == .Timed {
		timer_push(sys, sd.clock, {due = st.expires, status = st.handle})
	}
	if !applied {
		return
	}
	for ev, k in defs.status_everies[sd.everies.first:][:sd.everies.count] {
		period := status_value(sys, ev.period, st.owner, st.source, int(st.stacks))
		if period.i > 0 {
			timer_push(sys, ev.clock, {due = number_add(sys.clocks[ev.clock].now, period), status = st.handle, what = u16(k + 1)})
		}
	}
}

// Runs an instance's every block `k` due at `due`, then schedules the next one.
@(private="file")
run_every :: proc(sys: ^System, st: ^Status_Data, k: int, due: Number) {
	defs := sys.defs
	sd := &defs.statuses[st.def]
	ev := defs.status_everies[sd.everies.first + u32(k)]
	h, owner, source := st.handle, st.owner, st.source
	args := [LISTENER_PARAMS]Value{{ent = owner}, {ent = source}, {num = num(i64(st.stacks))}, instance_value(h)}
	outer := sys.cue_ctx
	sys.cue_ctx.source = owner
	vm_run(sys, &sys.vm, &sys.rng, code_view(defs), ev.body, nil, args[:])
	sys.cue_ctx = outer
	if st2, alive := hm.get(&sys.statuses, h); alive {
		period := status_value(sys, ev.period, st2.owner, st2.source, int(st2.stacks))
		if period.i > 0 {
			timer_push(sys, ev.clock, {due = number_add(due, period), status = h, what = u16(k + 1)})
		}
	}
}

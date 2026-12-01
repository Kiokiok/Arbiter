#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Running checks (see dsl_check_check.odin for the language side).

A check runs as:

	before    its event, before phase: listeners change factors (each change is logged)
	body      runs with the payload; every random draw goes on the check's draw tape
	decided   listeners see the results and the outcome. After each one:
	            - a factor it changed: the body runs again, replaying the tape (same draws)
	            - retry(): the body runs again with fresh draws (once per listener)
	            - ev.outcome it set: the outcome is forced from now on
	after     read-only reactions

The payload lives in the caller's registers (Check instruction): actor, opponent, parameters,
factors, results, outcome, then `cancelled` and the hidden limit slot like every emit.
Checks nest (a listener may run a check); each has its own stretch of the draw tape.
*/

MAX_PICK      :: 64                                // options of one pick(...)
DRAW_TAPE     :: #config(ARBITER_DRAW_TAPE, 4096)       // draws of the checks in progress
MAX_RETRIERS  :: 32                                // listeners that may retry one check

@(private="package")
Check_Run :: struct {
	check:      Check_Id,
	event:      Event_Id,
	payload:    []Value,
	tape_start: int,
	tape_end:   int,
	tape_pos:   int,
	replay:     bool, // the body is running again on the same draws
	retry:      bool, // set by retry() during a decided-listener
	forced:     bool,
	outcome:    Value, // the forced outcome
	retriers:   [MAX_RETRIERS]Listener_Inst,
	n_retriers: int,
}

@(private="package")
run_check :: proc(sys: ^System, ev: Event_Id, payload: []Value, limit_slot: ^Value) {
	defs := sys.defs
	ci := defs.events[ev].check
	cd := defs.checks[ci]
	run := Check_Run{check = ci, event = ev, payload = payload}
	sys.check_depth += 1
	defer sys.check_depth -= 1

	log_push(sys, {kind = .Scope_Begin, aux = u16(Log_Scope.Check), id = u32(ci), entity = payload[0].ent, old = transmute(i64)payload[1].ent})
	limit := sys.next_seq
	limit_slot^ = Value{id = limit}
	dispatch(sys, ev, payload, .Before, limit)

	run.tape_start = sys.tape_top
	run.tape_end = sys.tape_top
	run_check_body(sys, &run, cd, fresh = true)
	deciding := sys.deciding
	sys.deciding = &run // retry() in a decided-listener means this check
	dispatch(sys, ev, payload, .Decided, limit, &run)
	sys.deciding = deciding

	for r in 0 ..< int(cd.n_results) {
		slot := cd.first_result + u8(r)
		log_push(sys, {kind = .Check_Result, id = u32(ci), aux = u16(slot), new = payload[slot].num.i})
	}
	outcome_slot := cd.first_result + cd.n_results
	log_push(sys, {kind = .Check_Outcome, id = u32(ci), new = i64(payload[outcome_slot].id), live = run.forced})
	if sys.dice == .Path {
		leaf_outcome(sys, ci, payload[outcome_slot].id)
	}
	dispatch(sys, ev, payload, .After, limit)
	sys.tape_top = run.tape_start
	log_push(sys, {kind = .Scope_End, aux = u16(Log_Scope.Check), id = u32(ci)})
}

// Runs the body on the payload; results and the outcome come back into it.
@(private="file")
run_check_body :: proc(sys: ^System, run: ^Check_Run, cd: Check_Def, fresh: bool) {
	if fresh {
		run.tape_end = run.tape_start
		sys.tape_top = run.tape_start
	}
	run.replay = !fresh
	run.tape_pos = run.tape_start
	n := int(cd.first_result + cd.n_results) + 1
	base := sys.vm.top
	saved := sys.check_run
	sys.check_run = run
	_, err := vm_run(sys, &sys.vm, &sys.rng, code_view(sys.defs), cd.body, nil, run.payload[:n])
	sys.check_run = saved
	run.replay = false
	if err != .None {
		return
	}
	first := int(cd.first_result)
	copy(run.payload[first:n], sys.vm.stack[base + first:][:n - first])
	if run.forced {
		run.payload[n - 1] = run.outcome
	}
}

// After each listener of a check's decided phase: replay, retry, or force (see the top).
@(private="package")
check_listener_done :: proc(sys: ^System, run: ^Check_Run, l: Listener_Inst, before: []Value) {
	cd := sys.defs.checks[run.check]
	outcome_slot := int(cd.first_result + cd.n_results)
	payload := run.payload
	if payload[outcome_slot].raw != before[outcome_slot].raw {
		run.forced = true
		run.outcome = payload[outcome_slot]
	}
	factors_changed := false
	for i in int(cd.first_factor) ..< int(cd.first_result) {
		factors_changed ||= payload[i].raw != before[i].raw
	}
	retry := run.retry
	run.retry = false
	if retry {
		for r in run.retriers[:run.n_retriers] {
			retry &&= r != l // once per listener
		}
	}
	switch {
	case retry && run.n_retriers < MAX_RETRIERS:
		run.retriers[run.n_retriers] = l
		run.n_retriers += 1
		log_push(sys, {kind = .Check_Retry, id = u32(run.check), aux = u16(listener_status(sys, l))})
		run.forced = false
		run_check_body(sys, run, cd, fresh = true)
	case factors_changed:
		run_check_body(sys, run, cd, fresh = false)
	}
}

@(private="file")
listener_status :: proc(sys: ^System, l: Listener_Inst) -> Status_Id {
	ld, ok := hm.get(&sys.listeners, l)
	if !ok {
		return 0
	}
	st, alive := hm.get(&sys.statuses, ld.status)
	return st.def if alive else 0
}

// MARK: draws

// A uniform draw in [lo, hi]. While a check's body runs (`check_run`), it goes on the draw tape
// (or comes from it, when the body runs again on the same draws). Listeners' draws are not taped.
@(private="package")
draw :: proc(sys: ^System, lo, hi: i64) -> (value: i64, fresh: bool) {
	if v, replayed := tape_replay(sys); replayed {
		return clamp(v, lo, hi), false
	}
	v := rng_range(&sys.rng, lo, hi)
	tape_record(sys, v)
	return v, true
}

// The next draw of a check body running again on the same draws (see `draw`).
@(private="package")
tape_replay :: proc(sys: ^System) -> (i64, bool) {
	run := sys.check_run
	if run == nil || !run.replay || run.tape_pos >= run.tape_end {
		return 0, false
	}
	v := sys.tape[run.tape_pos]
	run.tape_pos += 1
	return v, true
}

// A fresh draw of a check body goes on its tape (nothing outside a body).
@(private="package")
tape_record :: proc(sys: ^System, v: i64) {
	run := sys.check_run
	if run == nil {
		return
	}
	if run.tape_end < DRAW_TAPE {
		sys.tape[run.tape_end] = v
		run.tape_end += 1
		run.tape_pos = run.tape_end
		sys.tape_top = run.tape_end
		budget_note(&sys.budgets, .Draw_Tape, run.tape_end)
	} else {
		action_abort(sys, .Draw_Tape) // an unrecorded draw could not be replayed: the action stops
	}
}

// Dice inside a check: each die drawn (and logged) on its own. RNG spec step 4: a pool is its
// dice in order, so this draws exactly what rng_sum_dice would.
@(private="package")
checked_roll :: proc(sys: ^System, d: Dice) -> i64 {
	if d.count < 1 || d.sides < 1 {
		return 0
	}
	total: i64
	for _ in 0 ..< d.count {
		v, fresh := draw(sys, 1, i64(d.sides))
		if fresh {
			log_push(sys, {kind = .Draw, aux = u16(Draw_Kind.Die), old = i64(d.sides), new = v})
		}
		total += v
	}
	return total
}

@(private="package")
checked_range :: proc(sys: ^System, lo, hi: i64) -> i64 {
	v, fresh := draw(sys, lo, hi)
	if fresh {
		log_push(sys, {kind = .Draw, aux = u16(Draw_Kind.Range), old = hi - lo, new = v})
	}
	return v
}

// chance(p), RNG spec step 5: x = rng_range(0, 65535); true when x < p in 1/65536 units
// (p clamped to [0, 1]: chance(0) is never, chance(1) always).
@(private="package")
draw_chance_value :: proc(sys: ^System, p: Number) -> bool {
	if sys.dice != .Random {
		return sys.dice == .Path ? path_chance(sys, p) : fixed_chance(sys.dice, p)
	}
	threshold := clamp(p.i, 0, 65536)
	x, fresh := draw(sys, 0, 65535)
	result := x < threshold
	if fresh && sys.check_depth > 0 {
		log_push(sys, {kind = .Draw, aux = u16(Draw_Kind.Chance), old = threshold, new = i64(result)})
	}
	return result
}

// pick(w1, ..., wn), RNG spec step 6: weights below 0 count as 0; with W the sum of the raw
// (Q16.16) weights, x = rng_range(0, W - 1) and the result is the first i with
// w1 + ... + wi > x, from 1 to n. All weights 0: 0, and nothing is drawn.
@(private="package")
draw_pick_value :: proc(sys: ^System, weights: []Value) -> i64 {
	if sys.dice != .Random {
		return sys.dice == .Path ? path_pick(sys, weights) : fixed_pick(weights)
	}
	total: i64
	for w in weights {
		total += max(w.num.i, 0)
	}
	if total <= 0 {
		return 0
	}
	x, fresh := draw(sys, 0, total - 1)
	pick: i64
	acc: i64
	for w, i in weights {
		acc += max(w.num.i, 0)
		if acc > x {
			pick = i64(i + 1)
			break
		}
	}
	if fresh && sys.check_depth > 0 {
		log_push(sys, {kind = .Draw, aux = u16(Draw_Kind.Pick), old = i64(len(weights)), new = pick})
	}
	return pick
}

Draw_Kind :: enum u8 {
	Die,    // old: sides; new: the face
	Range,  // old: hi - lo; new: the value
	Chance, // old: p in 1/65536; new: 1 or 0
	Pick,   // old: options; new: the one picked (1..n)
	Pool,   // a pool drawn as its total (preview_probabilities): old: count << 32 | sides; new: the total
}

Log_Scope :: enum u8 {
	Ability,
	Check,
	Event,
}

// What `roll_check` gives back: the outcome (1..n, named by `check_outcome_name`) and the results.
Check_Result :: struct {
	outcome:   int,
	results:   [MAX_EVENT_FIELDS]Number, // in the order of the check's `-> (...)`
	n_results: int,
}

/*
Rolls check `id` from Odin, as `Initiative(e)` does in content: its listeners run (before,
decided, after) and its draws come from the system's RNG. `opponent` may be {} for a check
without one; `args` are its parameters, in order (adjustable values start at 0). One action.
`.Invalid_Argument` for an unknown check, or parameters that do not match it.
*/
roll_check :: proc(sys: ^System, id: Check_Id, actor, opponent: Entity, args: ..Arg) -> (result: Check_Result, err: Error) {
	if e := lock_error(sys); e != .None {
		return {}, e
	}
	defs := sys.defs
	if defs == nil {
		return {}, .Not_Loaded
	}
	if id == 0 || int(id) >= len(defs.checks) {
		return {}, .Invalid_Argument
	}
	if on_worker_needed(sys) {
		job := Job{kind = .Roll_Check, check = id, caster = actor, n_targets = 1}
		job.targets[0] = opponent
		res := job_on_worker(sys, job, args)
		return res.check, res.err
	}
	cd := defs.checks[id]
	ev := defs.events[cd.event]
	fields := defs.event_fields[ev.fields.first:][:ev.fields.count]
	if len(args) != int(cd.n_params) {
		return {}, .Invalid_Argument
	}
	payload: [MAX_EVENT_FIELDS + 2]Value // the fields, `cancelled` and the limit slot
	payload[0] = Value{ent = actor}
	payload[1] = Value{ent = opponent}
	for a, i in args {
		if a.type != fields[CHECK_FIXED + i].type {
			return {}, .Invalid_Argument
		}
		payload[CHECK_FIXED + i] = a.value
	}
	n := len(fields) + 1
	root := action_begin(sys)
	defer action_end(sys, root)
	mark := sys.queue_len
	defer flush_events(sys, mark)
	run_check(sys, cd.event, payload[:n], &payload[n])
	result.outcome = int(payload[cd.first_result + cd.n_results].id)
	result.n_results = int(cd.n_results)
	for r in 0 ..< result.n_results {
		result.results[r] = payload[int(cd.first_result) + r].num
	}
	if sys.action.aborted {
		err = .Budget_Exceeded
	}
	return
}

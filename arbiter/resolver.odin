#+vet unused shadowing style explicit-allocators
package arbiter

import "core:mem"
import "core:sync"
import "core:thread"

/*
Interactive mode: resolution that can wait for the player.

	arb.begin_interactive(sys)
	r := arb.use_ability(sys, wizard, fire_bolt, {entities = {goblin}})
	for r.err == .Awaiting_Decision {
	    d := arb.pending_decision(sys)      // e.g. "Counterspell? (cleric, reaction + slot 3)"
	    ... show it, frames go by, the player answers ...
	    r = arb.decide(sys, yes).use
	}

In interactive mode `use_ability`, `advance`, `run_effect` and `emit_event` run their action on
a library worker thread while the calling thread waits. When a reaction needs the player's
answer (no policy, no `decide` callback), the worker stops where it is and the call returns
`.Awaiting_Decision`. `decide` hands control back: the action continues on the same native
stack, so everything in progress (budgets, target lists, a check's draws, log scopes, cue
groups) is exactly as it was. Only one thread ever runs, so results do not depend on timing.

While a decision is pending, the library is locked: calls that change it return
`.Invalid_State`. Reading (attributes, resources, the log, cues) works. Other entry points,
and everything outside interactive mode, never suspend: there an unanswered reaction is a no.

The worker's native stack is the platform's default thread stack (core:thread sets no size),
the same as a main thread's.

**Async jobs.** The same worker runs game code while the game's main thread keeps rendering:

	arb.run_async(sys, plan_turn, &ai)   // plan_turn(sys, user) runs any number of previews
	for !arb.async_done(sys) { draw_frame() }

While a job runs, the library belongs to it: calls from any other thread that can fail return
`.Busy`, and reads (`get`, `resource_get`, ...) assert in debug builds. A reaction that needs an
answer inside a job is declined (nobody can be asked), unless a policy or a preview answers it.
*/

Resolution :: struct {
	err:   Error,        // .Awaiting_Decision: call `decide` (or `abort_pending`)
	use:   Use_Result,   // use_ability
	event: Event_Result, // emit_event
	check: Check_Result, // roll_check
}

@(private="package")
Job_Kind :: enum u8 {
	Use_Ability,
	Roll_Check,
	Run_Effect,
	Emit_Event,
	Async,
	Advance_Clock,
}

// Game code run by `run_async` on the worker thread.
Async_Proc :: proc(sys: ^System, user: rawptr)

// A copy of an entry point's arguments: the caller's stack is gone while the job waits.
@(private="package")
Job :: struct {
	kind:      Job_Kind,
	caster:    Entity,
	ability:   Ability_Id,
	effect:    Effect_Id,
	event:     Event_Id,
	check:     Check_Id,
	place:     Place,
	targets:   [MAX_TARGETS]Entity,
	n_targets: int,
	args:      [max(MAX_EFFECT_PARAMS, MAX_EVENT_FIELDS)]Arg,
	n_args:    int,
	async:     Async_Proc,
	user:      rawptr,
	clock:     Clock_Id,
	dt:        Number,
}

@(private="package")
Resolver :: struct {
	sys:       ^System,
	thread:    ^thread.Thread,
	to_worker: sync.Sema,
	to_caller: sync.Sema,
	job:       Job,
	result:    Resolution,
	decision:  Decision,
	answer:    bool,
	running:   bool, // a job is in progress (maybe parked)
	parked:    bool, // waiting for `decide`
	aborting:  bool, // abort_pending: every further decision is no
	quit:      bool,
	allocator: mem.Allocator,
	worker_id: int,  // the worker's thread id (busy)
	async:     bool, // the current or finished job came from run_async (caller thread only)
	async_running: bool, // atomic: an async job is running
}

// Starts the worker thread. Allocates once (the thread and its state); call it at setup.
begin_interactive :: proc(sys: ^System, allocator := context.allocator) -> Error {
	if err := structural_error(sys); err != .None {
		return err
	}
	if sys.action.depth > 0 || sys.native_depth > 0 {
		return .Invalid_State
	}
	if sys.resolver != nil {
		return .None
	}
	r, err := new(Resolver, allocator)
	if err != nil {
		return .Budget_Exceeded
	}
	r.sys = sys
	r.allocator = allocator
	t := thread.create(worker)
	if t == nil {
		free(r, allocator)
		return .Budget_Exceeded
	}
	t.data = r
	t.init_context = context
	r.thread = t
	r.worker_id = t.id
	sys.resolver = r
	thread.start(t)
	return .None
}

// Stops the worker. A pending decision is declined and its action finished first.
end_interactive :: proc(sys: ^System) {
	r := sys.resolver
	if r == nil || sync.current_thread_id() == r.worker_id || sys.native_depth > 0 {
		return
	}
	async_wait(sys)
	if r.parked {
		abort_pending(sys)
	}
	r.quit = true
	sync.sema_post(&r.to_worker)
	thread.join(r.thread)
	thread.destroy(r.thread)
	sys.resolver = nil
	free(r, r.allocator)
}

is_interactive :: proc(sys: ^System) -> bool {
	return sys.resolver != nil
}

// The decision the suspended action waits for; nil when none is pending.
pending_decision :: proc(sys: ^System) -> ^Decision {
	r := sys.resolver
	if r == nil || !r.parked {
		return nil
	}
	return &r.decision
}

// Answers the pending decision and continues the action until it ends or asks again.
decide :: proc(sys: ^System, accept: bool) -> Resolution {
	r := sys.resolver
	if r == nil || !r.parked || sys.in_callback {
		return {err = .Invalid_State}
	}
	r.answer = accept
	return handoff(sys)
}

// Declines the pending decision and every later one of the same action, then finishes it.
abort_pending :: proc(sys: ^System) -> Resolution {
	r := sys.resolver
	if r == nil || !r.parked || sys.in_callback {
		return {err = .Invalid_State}
	}
	r.aborting = true
	r.answer = false
	return handoff(sys)
}

// MARK: async jobs

/*
Runs `job(sys, user)` on the worker thread and returns at once; `async_done` / `async_wait` tell
when it is over. Starts the worker if interactive mode is off (allocating it, see
`begin_interactive`). `.Invalid_State` inside an action, a preview, a callback, or while a job
or a decision is in progress.
*/
run_async :: proc(sys: ^System, job: Async_Proc, user: rawptr = nil, allocator := context.allocator) -> Error {
	if err := structural_error(sys); err != .None {
		return err
	}
	if job == nil {
		return .Invalid_Argument
	}
	if sys.action.depth > 0 || sys.on_worker || (sys.resolver != nil && (sys.resolver.running || sys.resolver.async)) {
		return .Invalid_State
	}
	if sys.resolver == nil {
		begin_interactive(sys, allocator) or_return
	}
	r := sys.resolver
	r.job = {kind = .Async, async = job, user = user}
	r.result = {}
	r.running = true
	r.aborting = false
	r.async = true
	sync.atomic_store(&r.async_running, true)
	sync.sema_post(&r.to_worker)
	return .None
}

// Whether the async job is over (true when there is none). Never blocks.
async_done :: proc(sys: ^System) -> bool {
	r := sys.resolver
	if r == nil || !r.async {
		return true
	}
	if sync.atomic_load(&r.async_running) {
		return false
	}
	sync.sema_wait(&r.to_caller) // posted right after the flag: returns at once
	r.async = false
	return true
}

// Blocks until the async job is over (returns at once when there is none).
async_wait :: proc(sys: ^System) {
	r := sys.resolver
	if r == nil || !r.async {
		return
	}
	sync.sema_wait(&r.to_caller)
	r.async = false
}

// An async job runs and this is not its thread.
@(private="package")
busy :: #force_inline proc "contextless" (sys: ^System) -> bool {
	r := sys.resolver
	return r != nil && sync.atomic_load(&r.async_running) && sync.current_thread_id() != r.worker_id
}

// Why the library cannot change now (.None: it can).
@(private="package")
lock_error :: #force_inline proc "contextless" (sys: ^System) -> Error {
	if busy(sys) {
		return .Busy
	}
	if sys.in_callback || sys.suspended {
		return .Invalid_State
	}
	return .None
}

// lock_error, and calls a preview refuses (they create or remove library objects).
@(private="package")
structural_error :: #force_inline proc "contextless" (sys: ^System) -> Error {
	if err := lock_error(sys); err != .None {
		return err
	}
	return .Invalid_State if sys.preview_depth > 0 else .None
}

// Reads during another thread's async job see a world in motion.
@(private="package")
debug_read :: #force_inline proc(sys: ^System, loc := #caller_location) {
	when ODIN_DEBUG {
		assert(!busy(sys), "arbiter: read from another thread while an async job runs", loc)
	}
}

// MARK: internal

// Whether an entry point runs its action on the worker: interactive, called by the game (not
// from inside an action, nor from the worker).
@(private="package")
on_worker_needed :: #force_inline proc "contextless" (sys: ^System) -> bool {
	return sys.resolver != nil && !sys.on_worker && sys.action.depth == 0 && sys.preview_depth == 0
}

// The entry points' detour through the worker, out of line: their frames stay small.
@(private="package")
use_on_worker :: #force_no_inline proc(sys: ^System, caster: Entity, ability: Ability_Id, targets: Targets, args: []Arg) -> Use_Result {
	job := Job{kind = .Use_Ability, caster = caster, ability = ability, place = targets.place}
	switch {
	case len(targets.entities) > len(job.targets): return {fail = {reason = .Target_Count, target = -1}}
	case len(args) > len(job.args):                return {fail = {reason = .Wrong_Arguments, target = -1}}
	}
	job.n_targets = copy(job.targets[:], targets.entities)
	res := job_on_worker(sys, job, args)
	if res.err == .Awaiting_Decision {
		return {err = .Awaiting_Decision}
	}
	return res.use
}

@(private="package")
job_on_worker :: #force_no_inline proc(sys: ^System, job: Job, args: []Arg) -> Resolution {
	if len(args) > len(job.args) {
		return {err = .Invalid_Argument}
	}
	job := job
	job.n_args = copy(job.args[:], args)
	return run_job(sys, job)
}

// Runs `job` on the worker; returns when it ends or waits for a decision.
@(private="file")
run_job :: proc(sys: ^System, job: Job) -> Resolution {
	r := sys.resolver
	r.job = job
	r.result = {}
	r.running = true
	r.aborting = false
	return handoff(sys)
}

@(private="file")
handoff :: proc(sys: ^System) -> Resolution {
	r := sys.resolver
	sync.sema_post(&r.to_worker)
	sync.sema_wait(&r.to_caller)
	if r.parked {
		return {err = .Awaiting_Decision}
	}
	return r.result
}

// On the worker, at a decision nobody else answered: wait for `decide`.
@(private="package")
suspend_for :: proc(sys: ^System, d: ^Decision) -> bool {
	r := sys.resolver
	if r == nil || r.aborting || r.job.kind == .Async {
		return false
	}
	r.decision = d^
	r.parked = true
	sys.suspended = true
	sys.on_worker = false
	sync.sema_post(&r.to_caller)
	sync.sema_wait(&r.to_worker)
	sys.on_worker = true
	sys.suspended = false
	r.parked = false
	return r.answer
}

@(private="file")
worker :: proc(t: ^thread.Thread) {
	r := (^Resolver)(t.data)
	sys := r.sys
	for {
		sync.sema_wait(&r.to_worker)
		if r.quit {
			return
		}
		sys.on_worker = true
		run_job_now(sys, &r.job, &r.result)
		sys.on_worker = false
		r.running = false
		if r.job.kind == .Async {
			sync.atomic_store(&r.async_running, false)
		}
		sync.sema_post(&r.to_caller)
	}
}

@(private="file")
run_job_now :: proc(sys: ^System, job: ^Job, out: ^Resolution) {
	args := job.args[:job.n_args]
	switch job.kind {
	case .Use_Ability:
		out.use = use_ability(sys, job.caster, job.ability, {entities = job.targets[:job.n_targets], place = job.place}, ..args)
		out.err = out.use.err
	case .Roll_Check:
		out.check, out.err = roll_check(sys, job.check, job.caster, job.targets[0], ..args)
	case .Run_Effect:
		out.err = run_effect(sys, job.effect, ..args)
	case .Emit_Event:
		out.event, out.err = emit_event(sys, job.event, ..args)
	case .Async:
		job.async(sys, job.user)
	case .Advance_Clock:
		out.err = advance_clock(sys, job.clock, job.dt)
	}
}



#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

// Instructions one action may execute, over all its VM runs. Each rolled die also costs one.
INSTRUCTION_BUDGET :: #config(ARBITER_INSTRUCTION_BUDGET, 1_000_000)

VM :: struct {
	stack: [VM_STACK_SLOTS]Value,
	top:   int, // slots in use by runs in progress; a nested run starts here
	stats: VM_Stats,
}

// Cumulative counters, for profiling and benchmarks.
VM_Stats :: struct {
	runs:         u64,
	instructions: u64, // charged: proc lengths, taken backward jumps, rolled dice (per action)
}

// What context opcodes read. Built by the runtime for attribute and resource procs; nil for
// formulas and effects (verify_proc guarantees such procs contain no context opcodes).
@(private="package")
Eval_Ctx :: struct {
	row:     ^[MAX_ATTRIBUTES]i32, // self's cached attribute values (all dependencies clean)
	base:    Number,
	buckets: [MAX_BUCKETS]Number,
	counts:  [MAX_BUCKETS]u16,
	index:   Number,
}

// The code a VM run reads: the loaded definitions, or the compiler's scratch buffers when it
// folds constants at load time.
@(private="package")
Code_View :: struct {
	code:   []Instr,
	consts: []Value,
	procs:  []Proc_Def,
}

@(private="package")
code_view :: #force_inline proc "contextless" (defs: ^Defs) -> Code_View {
	return Code_View{defs.code, defs.consts, defs.procs}
}

@(private="file")
Frame :: struct {
	code: []Instr,
	pc:   int,
	base: int,
	ret:  u8, // the caller's register receiving the result
}

/*
Runs proc `entry` with `args` in its first registers. Every proc passed `verify_proc`
(registers, constants, jumps, calls, context reads and world ids in range; call depth and
stack need bounded), so nothing here is bounds-checked.

Runs nest: an effect reading an attribute can trigger a recompute, which runs the VM again
above the current frames (`vm.top`), and an emit runs listeners the same way. The stack the
deepest static combination needs is checked at load; events nest dynamically, so the guard below
is checked on every run. Every run belongs to an action (events.odin): nested runs share its
instruction budget, and once it is aborted every run returns.
*/
@(private="package")
vm_run :: proc(sys: ^System, vm: ^VM, rng: ^Rng, view: Code_View, entry: Proc_Id, ctx: ^Eval_Ctx, args: []Value) -> (result: Value, err: Error) #no_bounds_check {
	p := view.procs[entry]
	when ODIN_DEBUG {
		assert(p.ctx == .None || ctx != nil)
	}
	act := &sys.action
	root := act.depth == 0
	if root {
		act^ = {remaining = sys.instruction_budget}
	} else if act.aborted {
		return {}, .Budget_Exceeded
	}
	base := vm.top
	if base + int(p.stack) > VM_STACK_SLOTS {
		act.depth += 1
		err = action_abort(sys, .VM_Stack)
		action_end(sys, root)
		return
	}
	act.depth += 1
	vm.top = base + int(p.stack)
	for a, i in args {
		vm.stack[base + i] = a
	}
	vm.stats.runs += 1
	result, err, act.remaining = vm_exec(sys, vm, rng, view, p, base, ctx, act.remaining)
	vm.top = base
	action_end(sys, root)
	return
}

// The interpreter loop. Returns the instructions left in the action.
@(private="file")
vm_exec :: proc(sys: ^System, vm: ^VM, rng: ^Rng, view: Code_View, p: Proc_Def, base: int, ctx: ^Eval_Ctx, budget_left: int) -> (result: Value, err: Error, left: int) #no_bounds_check {
	act := &sys.action
	// Charged up front: straight-line code runs at most `p.len` instructions. Calls charge the
	// callee's length, backward jumps (loops) the loop body, rolls each die.
	remaining := budget_left - int(p.len)
	if remaining < 0 {
		return {}, action_abort(sys, .Instructions), remaining
	}
	base := base

	frames: [MAX_FRAMES]Frame = ---
	depth := 0
	r := ([^]Value)(&vm.stack[base])
	code := view.code[p.entry:][:p.len]
	pc := 0

	for {
		ins := code[pc]
		pc += 1
		a := instr_a(ins)

		switch instr_op(ins) {
		case .Ret:
			v := r[a]
			if depth == 0 {
				return v, .None, remaining
			}
			depth -= 1
			f := frames[depth]
			code, pc, base = f.code, f.pc, f.base
			r = ([^]Value)(&vm.stack[base])
			r[f.ret] = v
		case .Call:
			callee := view.procs[instr_bx(ins)]
			remaining -= int(callee.len)
			if remaining < 0 {
				return {}, action_abort(sys, .Instructions), remaining
			}
			frames[depth] = Frame{code, pc, base, a}
			depth += 1
			base += int(a)
			r = ([^]Value)(&vm.stack[base])
			code = view.code[callee.entry:][:callee.len]
			pc = 0
		case .Loadk:
			r[a] = view.consts[instr_bx(ins)]
		case .Move:
			r[a] = r[instr_b(ins)]
		case .Add:
			r[a] = Value{num = number_add(r[instr_b(ins)].num, r[instr_c(ins)].num)}
		case .Sub:
			r[a] = Value{num = number_sub(r[instr_b(ins)].num, r[instr_c(ins)].num)}
		case .Mul:
			r[a] = Value{num = number_mul(r[instr_b(ins)].num, r[instr_c(ins)].num)}
		case .Div:
			r[a] = Value{num = number_div(r[instr_b(ins)].num, r[instr_c(ins)].num)}
		case .Neg:
			r[a] = Value{num = number_neg(r[instr_b(ins)].num)}
		case .Min:
			x, y := r[instr_b(ins)].num, r[instr_c(ins)].num
			r[a] = Value{num = x.i <= y.i ? x : y}
		case .Max:
			x, y := r[instr_b(ins)].num, r[instr_c(ins)].num
			r[a] = Value{num = x.i >= y.i ? x : y}
		case .Abs:
			x := r[instr_b(ins)].num
			r[a] = Value{num = x.i < 0 ? number_neg(x) : x}
		case .Floor:
			r[a] = Value{num = num(number_floor(r[instr_b(ins)].num))}
		case .List_Len:
			r[a] = Value{num = num(i64(list_count(r[instr_b(ins)])))}
		case .List_Get:
			r[a] = Value{ent = list_get(sys, r[instr_b(ins)], r[instr_c(ins)].num)}
		case .Addk:
			r[a] = Value{num = number_add(r[a].num, view.consts[instr_bx(ins)].num)}
		case .Subk:
			r[a] = Value{num = number_sub(r[a].num, view.consts[instr_bx(ins)].num)}
		case .Mulk:
			r[a] = Value{num = number_mul(r[a].num, view.consts[instr_bx(ins)].num)}
		case .Divk:
			r[a] = Value{num = number_div(r[a].num, view.consts[instr_bx(ins)].num)}
		case .Divm:
			k := ([^]Value)(&view.consts[instr_bx(ins)])
			r[a] = Value{num = number_div_magic(r[a].num, k[0].num, div_magic_from_consts(k))}
		case .Ltk:
			r[a] = Value{b = r[a].num.i < view.consts[instr_bx(ins)].num.i}
		case .Lek:
			r[a] = Value{b = r[a].num.i <= view.consts[instr_bx(ins)].num.i}
		case .Gtk:
			r[a] = Value{b = view.consts[instr_bx(ins)].num.i < r[a].num.i}
		case .Gek:
			r[a] = Value{b = view.consts[instr_bx(ins)].num.i <= r[a].num.i}
		case .Eqk:
			r[a] = Value{b = r[a].raw == view.consts[instr_bx(ins)].raw}
		case .Nek:
			r[a] = Value{b = r[a].raw != view.consts[instr_bx(ins)].raw}
		case .Lt:
			r[a] = Value{b = r[instr_b(ins)].num.i < r[instr_c(ins)].num.i}
		case .Le:
			r[a] = Value{b = r[instr_b(ins)].num.i <= r[instr_c(ins)].num.i}
		case .Eq:
			r[a] = Value{b = r[instr_b(ins)].raw == r[instr_c(ins)].raw}
		case .Ne:
			r[a] = Value{b = r[instr_b(ins)].raw != r[instr_c(ins)].raw}
		case .Not:
			r[a] = Value{b = !r[instr_b(ins)].b}
		case .Jmp:
			if !take_jump(&pc, instr_sbx(ins), &remaining) {
				return {}, action_abort(sys, .Instructions), remaining
			}
		case .Jmpf:
			if !r[a].b && !take_jump(&pc, instr_sbx(ins), &remaining) {
				return {}, action_abort(sys, .Instructions), remaining
			}
		case .Jmpt:
			if r[a].b && !take_jump(&pc, instr_sbx(ins), &remaining) {
				return {}, action_abort(sys, .Instructions), remaining
			}
		case .Dice:
			count := clamp(number_floor(r[instr_b(ins)].num), 0, MAX_DICE_COUNT)
			sides := clamp(number_floor(r[instr_c(ins)].num), 0, MAX_DICE_SIDES)
			r[a] = Value{dice = {i32(count), i32(sides)}}
		case .Range:
			lo := number_floor(r[instr_b(ins)].num)
			hi := number_floor(r[instr_c(ins)].num)
			if lo > hi {
				lo, hi = hi, lo
			}
			if sys.dice != .Random {
				r[a] = Value{num = sys.dice == .Path ? num(path_range(sys, lo, hi)) : fixed_range(sys.dice, lo, hi)}
			} else {
				v := sys.check_depth > 0 ? checked_range(sys, lo, hi) : rng_range(rng, lo, hi)
				r[a] = Value{num = num(v)}
			}
		case .Base:
			r[a] = Value{num = ctx.base}
		case .Bucket:
			r[a] = Value{num = ctx.buckets[instr_bx(ins)]}
		case .Has_Bucket:
			r[a] = Value{b = ctx.counts[instr_bx(ins)] > 0}
		case .Self_Attr_Int:
			r[a] = Value{num = num(ctx.row[instr_bx(ins)])}
		case .Self_Attr_Frac:
			r[a] = Value{num = Number{i = i64(ctx.row[instr_bx(ins)])}}
		case .Index:
			r[a] = Value{num = ctx.index}
		case .Roll:
			d := r[instr_b(ins)].dice
			remaining -= int(max(d.count, 0))
			if remaining < 0 {
				return {}, action_abort(sys, .Instructions), remaining
			}
			if sys.dice != .Random {
				r[a] = Value{num = sys.dice == .Path ? num(path_roll(sys, d)) : fixed_roll(sys.dice, d)}
			} else {
				v := sys.check_depth > 0 ? checked_roll(sys, d) : roll_dice(rng, d)
				r[a] = Value{num = num(v)}
			}

		// World access goes through one out-of-line helper, keeping the hot loop small. It may run
		// nested VM runs (recomputes, listeners), which draw on the same budget.
		case .Get_Attr, .Get_Res, .Has_Tag, .Set_Base, .Add_Base, .Set_Res, .Add_Res, .Add_Tag, .Remove_Tag,
		     .Has_Status, .Stacks, .Apply_Status, .Remove_Status, .Remove_Status_From,
		     .Emit, .Emit_After, .End_Self, .Destroy, .Cue, .Check, .Retry, .Chance, .Pick,
		     .Distance, .Sees, .Ability_Tag, .React, .Use, .Use_List, .Has_Ability, .Grant_Ability, .Revoke_Ability, .Native, .Place_Of:
			act.remaining = remaining
			world_op(sys, ins, r)
			remaining = act.remaining
			if act.aborted {
				return {}, .Budget_Exceeded, remaining
			}
		}
	}
}

// World access through the runtime API, which validates handles and ids: safe on any value.
// Lifecycle events the instruction raised are delivered when it is done.
@(private="file")
world_op :: #force_no_inline proc(sys: ^System, ins: Instr, r: [^]Value) #no_bounds_check {
	a, b, c := instr_a(ins), instr_b(ins), instr_c(ins)
	mark := sys.queue_len
	#partial switch instr_op(ins) {
	case .Get_Attr:
		r[a] = Value{num = get(sys, r[b].ent, Attribute_Id(c))}
	case .Get_Res:
		r[a] = Value{num = resource_get(sys, r[b].ent, Resource_Id(c))}
	case .Has_Tag:
		r[a] = Value{b = has_tag(sys, r[b].ent, r[c].tag)}
	case .Set_Base:
		set_base(sys, r[b].ent, Attribute_Id(c), r[a].num)
	case .Add_Base:
		e, attr := r[b].ent, Attribute_Id(c)
		set_base(sys, e, attr, number_add(get_base(sys, e, attr), r[a].num))
	case .Set_Res:
		resource_set(sys, r[b].ent, Resource_Id(c), r[a].num)
	case .Add_Res:
		resource_add(sys, r[b].ent, Resource_Id(c), r[a].num)
	case .Add_Tag:
		add_tag(sys, r[b].ent, r[a].tag)
	case .Remove_Tag:
		remove_tag(sys, r[b].ent, r[a].tag)
	case .Has_Status:
		r[a] = Value{b = has_status(sys, r[b].ent, Status_Id(r[c].id))}
	case .Stacks:
		r[a] = Value{num = num(status_stacks(sys, r[b].ent, Status_Id(r[c].id)))}
	case .Apply_Status:
		apply_status(sys, r[a].ent, Status_Id(r[b].id), r[c].ent)
	case .Remove_Status:
		remove_status(sys, r[a].ent, Status_Id(r[b].id))
	case .Remove_Status_From:
		remove_status_from(sys, r[a].ent, Status_Id(r[b].id), r[c].ent)
	case .Emit, .Emit_After:
		emit_op(sys, ins, r)
	case .End_Self:
		if st, alive := hm.get(&sys.statuses, value_instance(r[a])); alive {
			end_status(sys, st, .Removed)
		}
	case .Destroy:
		destroy_entity(sys, r[a].ent)
	case .Cue:
		custom_cue(sys, r[a].ent, Cue_Id(r[b].id), r[c].num)
	case .Check:
		check_op(sys, ins, r)
	case .Retry:
		if sys.deciding != nil {
			sys.deciding.retry = true
		}
	case .Chance:
		r[a] = Value{b = draw_chance_value(sys, r[b].num)}
	case .Pick:
		r[a] = Value{num = num(draw_pick_value(sys, r[b:][:c]))}
	case .Distance, .Sees:
		x := c & 1 != 0 ? spot_of(Place(r[b].raw)) : spot_of(r[b].ent)
		y := c & 2 != 0 ? spot_of(Place(r[b + 1].raw)) : spot_of(r[b + 1].ent)
		if instr_op(ins) == .Distance {
			r[a] = Value{num = dsl_distance(sys, x, y, r[b + 2].tag)}
		} else {
			r[a] = Value{b = dsl_sees(sys, x, y, r[b + 2].tag)}
		}
	case .Place_Of:
		r[a] = Value{raw = u64(dsl_place_of(sys, r[b].ent))}
	case .Ability_Tag:
		r[a] = Value{b = ability_has_tag(sys, Ability_Id(r[b].id), r[c].tag)}
	case .React:
		id := Reaction_Id(instr_bx(ins))
		n := int(sys.defs.reactions[id].costs.count)
		r[a] = Value{b = ask_reaction(sys, id, r, r[a:][:n])}
	case .Use, .Use_List:
		use_op(sys, ins, r)
	case .Has_Ability:
		r[a] = Value{b = has_ability(sys, r[b].ent, Ability_Id(r[c].id))}
	case .Grant_Ability:
		grant_ability(sys, r[b].ent, Ability_Id(r[a].id))
	case .Revoke_Ability:
		revoke_ability(sys, r[b].ent, Ability_Id(r[a].id))
	case .Native:
		native_op(sys, ins, r)
	}
	flush_events(sys, mark)
}

// A backward jump re-runs the instructions between its target and itself: charge them.
@(private="file")
take_jump :: #force_inline proc "contextless" (pc: ^int, offset: i16, remaining: ^int) -> bool {
	if offset < 0 {
		remaining^ += int(offset)
		if remaining^ < 0 {
			return false
		}
	}
	pc^ += int(offset)
	return true
}

@(private="package")
roll_dice :: proc(rng: ^Rng, d: Dice) -> i64 {
	if d.count < 1 || d.sides < 1 {
		return 0
	}
	return rng_sum_dice(rng, i64(d.count), i64(d.sides))
}

// Check: the payload is the event's fields plus `cancelled`; the limit slot follows.
@(private="file")
check_op :: #force_no_inline proc(sys: ^System, ins: Instr, r: [^]Value) #no_bounds_check {
	ev := Event_Id(instr_bx(ins))
	a := int(instr_a(ins))
	size := int(sys.defs.events[ev].fields.count) + 1
	run_check(sys, ev, r[a:][:size], &r[a + size])
}

// Emit / Emit_After. The register after the payload keeps the event's listener limit for its
// after phase. Nothing to do for an event without listeners.
@(private="file")
emit_op :: #force_no_inline proc(sys: ^System, ins: Instr, r: [^]Value) #no_bounds_check {
	def := &sys.defs.events[instr_bx(ins)]
	if def.listeners == 0 {
		return
	}
	ev := Event_Id(instr_bx(ins))
	a := int(instr_a(ins))
	size := int(def.fields.count) + 1
	if instr_op(ins) == .Emit {
		r[a + size] = Value{id = sys.next_seq}
		dispatch(sys, ev, r[a:][:size], .Before, r[a + size].id)
	} else {
		dispatch(sys, ev, r[a:][:size], .After, r[a + size].id)
	}
}

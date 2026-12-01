#+vet unused shadowing style explicit-allocators
package arbiter

/*
Running DSL effects from Odin.

	hit, _ := arb.lookup_effect(sys, "testbed_d20::deal_damage")
	arb.run_effect(sys, hit, arb.arg(goblin), arb.arg(arb.num(7)))

Arguments carry their type, which is checked against the effect's parameters. An effect
changes the world through the same API as Odin code (rounding, clamping, logging), and a
stale entity argument makes its changes no-ops.
*/

Arg :: struct {
	type:  Value_Type,
	value: Value,
}

arg :: proc {
	arg_entity,
	arg_number,
	arg_bool,
	arg_tag,
	arg_dice,
}

arg_entity :: proc "contextless" (e: Entity) -> Arg { return {.Entity, Value{ent = e}} }
arg_number :: proc "contextless" (n: Number) -> Arg { return {.Number, Value{num = n}} }
arg_bool   :: proc "contextless" (b: bool) -> Arg   { return {.Bool, Value{b = b}} }
arg_tag    :: proc "contextless" (t: Tag_Id) -> Arg { return {.Tag, Value{tag = t}} }
arg_dice   :: proc "contextless" (d: Dice) -> Arg   { return {.Dice, Value{dice = d}} }

// Runs effect `id`. `.Invalid_Argument` if the arguments do not match its parameters;
// `.Budget_Exceeded` if it ran out of instructions or stack (effects applied so far remain).
run_effect :: proc(sys: ^System, id: Effect_Id, args: ..Arg) -> Error {
	defs := sys.defs
	if defs == nil {
		return .Not_Loaded
	}
	if err := lock_error(sys); err != .None {
		return err
	}
	if id == 0 || int(id) >= len(defs.effects) {
		return .Invalid_Argument
	}
	if on_worker_needed(sys) {
		return job_on_worker(sys, {kind = .Run_Effect, effect = id}, args).err
	}
	e := defs.effects[id]
	types := defs.param_types[e.params.first:][:e.params.count]
	if len(args) != len(types) {
		return .Invalid_Argument
	}
	values: [MAX_EFFECT_PARAMS]Value
	for a, i in args {
		if a.type != types[i] || a.type == .List { // lists only come from ability targets
			return .Invalid_Argument
		}
		values[i] = a.value
	}
	_, err := vm_run(sys, &sys.vm, &sys.rng, code_view(defs), e.body, nil, values[:len(args)])
	return err
}

effect_param_count :: proc(sys: ^System, id: Effect_Id) -> int {
	if sys.defs == nil || id == 0 || int(id) >= len(sys.defs.effects) {
		return 0
	}
	return int(sys.defs.effects[id].params.count)
}

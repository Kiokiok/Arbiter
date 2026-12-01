#+vet unused shadowing style explicit-allocators
package arbiter

NATIVE_IMPURE :: u8(0x80)

Verify_Error :: enum u8 {
	None,
	Empty_Proc,         // no instructions, or no registers
	Proc_Out_Of_Code,   // entry/len outside the code array
	Too_Many_Registers, // more than VM_STACK_SLOTS
	Bad_Opcode,
	Bad_Register,       // operand register >= num_regs
	Bad_Constant,       // constant index >= len(consts)
	Bad_Jump,           // jump target outside the proc
	No_Final_Return,    // the last instruction is not `Ret`, so pc could run off the end
	Bad_Context,        // a context opcode in a proc whose Proc_Ctx does not provide it
	Bad_Bucket,         // bucket index >= the pipeline's bucket count
	Bad_Attribute,      // attribute index outside the attribute table
	Bad_Resource,       // resource index outside the resource table
	Bad_Call,           // unknown callee, arguments outside the frame, or a callee that is not shallower
	Bad_Stack,          // stack need or call depth inconsistent or over the limits
	Not_An_Effect,      // a world write or effect call outside an effect
	Bad_Event,          // unknown event, or a payload outside the frame
}

/*
Checks that `p` cannot index outside its registers, the constant pool or its own code. The VM
loop runs without bounds checks, so every proc is verified at load: a codegen bug becomes a
load error instead of memory corruption. Returns the failing instruction index on error.
*/
// `event_sizes[e]`: registers an emit of event e uses (fields, cancelled, limit); 0 is "none".
// `reaction_sizes[r]`: cost registers of reaction r.
// `ability_sizes[a]`: registers a use of ability a takes (caster, target, parameters).
// `native_sizes[n]`: parameters of native n, plus NATIVE_IMPURE if it may change the world.
verify_proc :: proc "contextless" (code: []Instr, consts: []Value, procs: []Proc_Def, p: Proc_Def, attribute_count, resource_count: int, event_sizes: []u8 = nil, reaction_sizes: []u8 = nil, ability_sizes: []u8 = nil, native_sizes: []u8 = nil) -> (err: Verify_Error, at: int) {
	if p.len == 0 || p.num_regs == 0 {
		return .Empty_Proc, 0
	}
	if int(p.entry) + int(p.len) > len(code) {
		return .Proc_Out_Of_Code, 0
	}
	if int(p.num_regs) > VM_STACK_SLOTS {
		return .Too_Many_Registers, 0
	}
	if int(p.buckets) > MAX_BUCKETS || attribute_count > MAX_ATTRIBUTES || resource_count > MAX_RESOURCES {
		return .Bad_Bucket, 0
	}
	// The frame (num_regs) fits the stack need; depth 1 means no calls.
	if p.stack < u32(p.num_regs) || p.stack > VM_STACK_SLOTS || p.depth < 1 || int(p.depth) > MAX_FRAMES || int(p.params) > int(p.num_regs) {
		return .Bad_Stack, 0
	}
	body := code[p.entry:][:p.len]
	n := int(p.num_regs)
	reg_ok :: #force_inline proc "contextless" (r: u8, n: int) -> bool { return int(r) < n }

	for ins, pc in body {
		raw_op := u32(ins) & 0xff
		if raw_op > u32(max(Opcode)) {
			return .Bad_Opcode, pc
		}
		a, b, c := instr_a(ins), instr_b(ins), instr_c(ins)
		ok := true
		switch Opcode(raw_op) {
		case .Ret:
			ok = reg_ok(a, n)
		case .Divm:
			// Three constants, and the magic must be the divisor's (recomputed).
			bx := int(instr_bx(ins))
			if bx + 2 >= len(consts) {
				return .Bad_Constant, pc
			}
			mg, has := div_magic(consts[bx].num)
			if !has || div_magic_consts(consts[bx].num, mg) != {consts[bx], consts[bx + 1], consts[bx + 2]} {
				return .Bad_Constant, pc
			}
			ok = reg_ok(a, n)
		case .Loadk, .Addk, .Subk, .Mulk, .Divk, .Ltk, .Lek, .Gtk, .Gek, .Eqk, .Nek:
			if int(instr_bx(ins)) >= len(consts) {
				return .Bad_Constant, pc
			}
			ok = reg_ok(a, n)
		case .Move, .Neg, .Abs, .Floor, .Not, .Roll, .List_Len:
			ok = reg_ok(a, n) && reg_ok(b, n)
		case .Add, .Sub, .Mul, .Div, .Min, .Max, .Lt, .Le, .Eq, .Ne, .Dice, .Range, .List_Get:
			ok = reg_ok(a, n) && reg_ok(b, n) && reg_ok(c, n)
		case .Base, .Index:
			want: Proc_Ctx = Opcode(raw_op) == .Base ? .Attribute : .Resource
			if p.ctx != want {
				return .Bad_Context, pc
			}
			ok = reg_ok(a, n)
		case .Bucket, .Has_Bucket:
			if p.ctx != .Attribute {
				return .Bad_Context, pc
			}
			if int(instr_bx(ins)) >= int(p.buckets) {
				return .Bad_Bucket, pc
			}
			ok = reg_ok(a, n)
		case .Self_Attr_Int, .Self_Attr_Frac:
			if p.ctx == .None {
				return .Bad_Context, pc
			}
			if bx := int(instr_bx(ins)); bx == 0 || bx >= attribute_count {
				return .Bad_Attribute, pc
			}
			ok = reg_ok(a, n)
		case .Call:
			callee_index := int(instr_bx(ins))
			if callee_index == 0 || callee_index >= len(procs) {
				return .Bad_Call, pc
			}
			callee := procs[callee_index]
			// Arguments inside the caller's frame; the callee's whole need inside the caller's;
			// strictly shallower, so call chains cannot loop.
			if callee.ctx != .None || int(a) + int(callee.params) > n || u32(a) + callee.stack > p.stack || callee.depth >= p.depth {
				return .Bad_Call, pc
			}
			if .Effect in callee.flags && .Effect not_in p.flags {
				return .Not_An_Effect, pc
			}
		case .Has_Status, .Stacks, .Ability_Tag, .Has_Ability:
			if p.ctx != .None {
				return .Bad_Context, pc
			}
			ok = reg_ok(a, n) && reg_ok(b, n) && reg_ok(c, n)
		case .Distance, .Sees:
			if p.ctx != .None {
				return .Bad_Context, pc
			}
			ok = reg_ok(a, n) && int(b) + 2 < n && c <= 3
		case .Place_Of:
			if p.ctx != .None {
				return .Bad_Context, pc
			}
			ok = reg_ok(a, n) && reg_ok(b, n)
		case .Apply_Status, .Remove_Status, .Remove_Status_From:
			if .Effect not_in p.flags || p.ctx != .None {
				return .Not_An_Effect, pc
			}
			ok = reg_ok(a, n) && reg_ok(b, n) && reg_ok(c, n)
		case .Check:
			if .Effect not_in p.flags || p.ctx != .None {
				return .Not_An_Effect, pc
			}
			ev := int(instr_bx(ins))
			if ev == 0 || ev >= len(event_sizes) || int(a) + int(event_sizes[ev]) > n {
				return .Bad_Event, pc
			}
		case .Retry:
			if .Listener not_in p.flags {
				return .Not_An_Effect, pc
			}
		case .React:
			id := int(instr_bx(ins))
			if .Listener not_in p.flags || int(p.params) < LISTENER_PARAMS || id == 0 || id >= len(reaction_sizes) {
				return .Not_An_Effect, pc
			}
			ok = int(a) + max(int(reaction_sizes[id]), 1) <= n
		case .Use, .Use_List:
			id := int(instr_bx(ins))
			if .Effect not_in p.flags || p.ctx != .None || id == 0 || id >= len(ability_sizes) {
				return .Not_An_Effect, pc
			}
			ok = int(a) + int(ability_sizes[id]) <= n
		case .Native:
			id := int(instr_bx(ins))
			if p.ctx != .None || id >= len(native_sizes) || (native_sizes[id] & NATIVE_IMPURE != 0 && .Effect not_in p.flags) {
				return .Not_An_Effect, pc
			}
			ok = int(a) + max(int(native_sizes[id] &~ NATIVE_IMPURE), 1) <= n
		case .Chance:
			ok = reg_ok(a, n) && reg_ok(b, n)
		case .Pick:
			ok = reg_ok(a, n) && c >= 1 && int(b) + int(c) <= n
		case .Emit, .Emit_After:
			if .Effect not_in p.flags || p.ctx != .None {
				return .Not_An_Effect, pc
			}
			ev := int(instr_bx(ins))
			if ev == 0 || ev >= len(event_sizes) || int(a) + int(event_sizes[ev]) > n {
				return .Bad_Event, pc
			}
		case .End_Self:
			if .Listener not_in p.flags || int(p.params) < LISTENER_PARAMS || int(a) != LISTENER_PARAMS - 1 {
				return .Not_An_Effect, pc
			}
		case .Destroy:
			if .Effect not_in p.flags || p.ctx != .None {
				return .Not_An_Effect, pc
			}
			ok = reg_ok(a, n)
		case .Cue:
			if .Effect not_in p.flags || p.ctx != .None {
				return .Not_An_Effect, pc
			}
			ok = reg_ok(a, n) && reg_ok(b, n) && reg_ok(c, n)
		case .Get_Attr, .Get_Res, .Has_Tag:
			if p.ctx != .None {
				return .Bad_Context, pc
			}
			op := Opcode(raw_op)
			switch {
			case op == .Get_Attr && (c == 0 || int(c) >= attribute_count): return .Bad_Attribute, pc
			case op == .Get_Res && (c == 0 || int(c) >= resource_count):   return .Bad_Resource, pc
			}
			ok = reg_ok(a, n) && reg_ok(b, n) && (op != .Has_Tag || reg_ok(c, n))
		case .Set_Base, .Add_Base, .Set_Res, .Add_Res, .Add_Tag, .Remove_Tag, .Grant_Ability, .Revoke_Ability:
			if .Effect not_in p.flags || p.ctx != .None {
				return .Not_An_Effect, pc
			}
			op := Opcode(raw_op)
			switch {
			case (op == .Set_Base || op == .Add_Base) && (c == 0 || int(c) >= attribute_count): return .Bad_Attribute, pc
			case (op == .Set_Res || op == .Add_Res) && (c == 0 || int(c) >= resource_count):     return .Bad_Resource, pc
			}
			ok = reg_ok(a, n) && reg_ok(b, n)
		case .Jmp, .Jmpf, .Jmpt:
			target := pc + 1 + int(instr_sbx(ins))
			if target < 0 || target >= len(body) {
				return .Bad_Jump, pc
			}
			ok = Opcode(raw_op) == .Jmp || reg_ok(a, n)
		}
		if !ok {
			return .Bad_Register, pc
		}
	}
	if instr_op(body[len(body) - 1]) != .Ret {
		return .No_Final_Return, len(body) - 1
	}
	return .None, 0
}

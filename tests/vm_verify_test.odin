package arbiter_tests

import "core:testing"
import arb "../arbiter"

@(test)
test_verify_rejects_bad_bytecode :: proc(t: ^testing.T) {
	consts := []arb.Value{{}, {}}
	Case :: struct {
		code:    []arb.Instr,
		regs:    u16,
		want:    arb.Verify_Error,
		entry:   u32,
		ctx:     arb.Proc_Ctx,
		buckets: u8,
		stack:   u32, // 0: = regs
		depth:   u8,  // 0: 1
		flags:   arb.Proc_Flags,
	}
	ret0 := arb.encode_abc(.Ret, 0, 0, 0)
	// Callees: 1 = a proc with one parameter, 2 = an effect, 3 = a proc needing 2 stack slots.
	procs := []arb.Proc_Def{
		{},
		{entry = 0, len = 1, num_regs = 1, stack = 1, depth = 1, params = 1},
		{entry = 0, len = 1, num_regs = 1, stack = 1, depth = 1, params = 0, flags = {.Effect}},
		{entry = 0, len = 1, num_regs = 1, stack = 2, depth = 1, params = 1},
	}
	cases := []Case{
		{code = {}, regs = 1, want = .Empty_Proc},
		{code = {ret0}, regs = 0, want = .Empty_Proc},
		{code = {ret0}, regs = 1, want = .Proc_Out_Of_Code, entry = 1},
		{code = {ret0}, regs = arb.VM_STACK_SLOTS + 1, want = .Too_Many_Registers},
		{code = {arb.Instr(0xEE), ret0}, regs = 1, want = .Bad_Opcode},
		{code = {arb.encode_abc(.Ret, 1, 0, 0)}, regs = 1, want = .Bad_Register},
		{code = {arb.encode_abc(.Add, 0, 0, 3), ret0}, regs = 2, want = .Bad_Register},
		{code = {arb.encode_abc(.Neg, 0, 5, 0), ret0}, regs = 2, want = .Bad_Register},
		{code = {arb.encode_abc(.Jmpf, 4, 0, 0), ret0}, regs = 2, want = .Bad_Register},
		{code = {arb.encode_abx(.Loadk, 0, 2), ret0}, regs = 1, want = .Bad_Constant},
		{code = {arb.encode_asbx(.Jmp, 0, 5), ret0}, regs = 1, want = .Bad_Jump},
		{code = {arb.encode_asbx(.Jmp, 0, -2), ret0}, regs = 1, want = .Bad_Jump},
		{code = {arb.encode_abx(.Loadk, 0, 1)}, regs = 1, want = .No_Final_Return},
		// Stack need and depth.
		{code = {ret0}, regs = 2, stack = 1, want = .Bad_Stack},
		{code = {ret0}, regs = 1, stack = arb.VM_STACK_SLOTS + 1, want = .Bad_Stack},
		{code = {ret0}, regs = 1, depth = arb.MAX_FRAMES + 1, want = .Bad_Stack},
		// Context opcodes: only where the proc's context provides them (3 attributes: ids 1, 2).
		{code = {arb.encode_abx(.Base, 0, 0), ret0}, regs = 1, want = .Bad_Context},
		{code = {arb.encode_abx(.Base, 0, 0), ret0}, regs = 1, want = .Bad_Context, ctx = .Resource},
		{code = {arb.encode_abx(.Index, 0, 0), ret0}, regs = 1, want = .Bad_Context, ctx = .Attribute},
		{code = {arb.encode_abx(.Bucket, 0, 0), ret0}, regs = 1, want = .Bad_Context, ctx = .Resource},
		{code = {arb.encode_abx(.Bucket, 0, 2), ret0}, regs = 1, want = .Bad_Bucket, ctx = .Attribute, buckets = 2},
		{code = {arb.encode_abx(.Has_Bucket, 0, 5), ret0}, regs = 1, want = .Bad_Bucket, ctx = .Attribute, buckets = 2},
		{code = {arb.encode_abx(.Self_Attr_Int, 0, 1), ret0}, regs = 1, want = .Bad_Context},
		{code = {arb.encode_abx(.Self_Attr_Int, 0, 3), ret0}, regs = 1, want = .Bad_Attribute, ctx = .Attribute},
		{code = {arb.encode_abx(.Self_Attr_Frac, 0, 0), ret0}, regs = 1, want = .Bad_Attribute, ctx = .Resource},
		{code = {arb.encode_abx(.Self_Attr_Int, 0, 2), ret0}, regs = 1, want = .None, ctx = .Resource},
		{code = {arb.encode_abx(.Bucket, 0, 1), ret0}, regs = 1, want = .None, ctx = .Attribute, buckets = 2},
		// Calls: a known callee, arguments inside the frame, room for its stack, strictly shallower.
		{code = {arb.encode_abx(.Call, 0, 0), ret0}, regs = 1, depth = 2, stack = 2, want = .Bad_Call},
		{code = {arb.encode_abx(.Call, 0, 9), ret0}, regs = 1, depth = 2, stack = 2, want = .Bad_Call},
		{code = {arb.encode_abx(.Call, 1, 1), ret0}, regs = 1, depth = 2, stack = 3, want = .Bad_Call}, // argument r1 outside
		{code = {arb.encode_abx(.Call, 1, 3), ret0}, regs = 2, depth = 2, stack = 2, want = .Bad_Call}, // r1 + callee stack 2 > 2
		{code = {arb.encode_abx(.Call, 1, 3), ret0}, regs = 2, depth = 2, stack = 3, want = .None},
		{code = {arb.encode_abx(.Call, 0, 1), ret0}, regs = 1, depth = 1, want = .Bad_Call},            // callee not shallower
		{code = {arb.encode_abx(.Call, 0, 2), ret0}, regs = 1, depth = 2, want = .Not_An_Effect},       // effect from a formula
		{code = {arb.encode_abx(.Call, 0, 2), ret0}, regs = 1, depth = 2, flags = {.Effect}, want = .None},
		{code = {arb.encode_abx(.Call, 0, 1), ret0}, regs = 1, depth = 2, want = .None},
		// World access: valid ids, reads anywhere outside attribute contexts, writes only in effects.
		{code = {arb.encode_abc(.Get_Attr, 0, 0, 0), ret0}, regs = 1, want = .Bad_Attribute},
		{code = {arb.encode_abc(.Get_Res, 0, 0, 3), ret0}, regs = 1, want = .Bad_Resource},
		{code = {arb.encode_abc(.Get_Attr, 0, 0, 1), ret0}, regs = 1, ctx = .Attribute, want = .Bad_Context},
		{code = {arb.encode_abc(.Has_Tag, 0, 0, 4), ret0}, regs = 1, want = .Bad_Register},
		{code = {arb.encode_abc(.Set_Res, 0, 0, 1), ret0}, regs = 1, want = .Not_An_Effect},
		{code = {arb.encode_abc(.Add_Tag, 0, 0, 0), ret0}, regs = 1, want = .Not_An_Effect},
		{code = {arb.encode_abc(.Add_Base, 0, 0, 5), ret0}, regs = 1, flags = {.Effect}, want = .Bad_Attribute},
		{code = {arb.encode_abc(.Set_Base, 0, 0, 2), ret0}, regs = 1, flags = {.Effect}, want = .None},
		{code = {arb.encode_abc(.Get_Res, 0, 0, 2), ret0}, regs = 1, want = .None},
	}
	for c, i in cases {
		p := arb.Proc_Def{entry = c.entry, len = u32(len(c.code)) - min(c.entry, u32(len(c.code))), num_regs = c.regs,
			ctx = c.ctx, buckets = c.buckets, stack = c.stack, depth = c.depth, flags = c.flags}
		if p.stack == 0 {
			p.stack = u32(c.regs)
		}
		if p.depth == 0 {
			p.depth = 1
		}
		if c.want == .Proc_Out_Of_Code {
			p.len = 1
		}
		err, _ := arb.verify_proc(c.code, consts, procs, p, 3, 3)
		testing.expectf(t, err == c.want, "case %d: got %v, want %v", i, err, c.want)
	}

	// A valid proc with a backward jump target inside the proc.
	ok_code := []arb.Instr{arb.encode_abx(.Loadk, 0, 1), arb.encode_asbx(.Jmpt, 0, 0), ret0}
	err, _ := arb.verify_proc(ok_code, consts, procs, {len = 3, num_regs = 1, stack = 1, depth = 1}, 0, 0)
	testing.expect_value(t, err, arb.Verify_Error.None)
}

// Everything the compiler emits passes the verifier (load would fail otherwise; this also
// checks the loaded tables directly).
@(test)
test_loaded_code_verifies :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	disk := Disk_Files{root = CONTENT_DIR}
	result := arb.load_content(sys, disk_provider(&disk), {"testbed_d20", "testbed_bands"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	testing.expect(t, result.ok)
	if !result.ok {
		return
	}
	defs := sys.defs
	sizes := make([]u8, len(defs.events), context.temp_allocator)
	for e, i in defs.events {
		sizes[i] = i == 0 ? 0 : u8(e.fields.count + 2)
	}
	reactions := make([]u8, len(defs.reactions), context.temp_allocator)
	for r, i in defs.reactions {
		reactions[i] = u8(r.costs.count)
	}
	abilities := make([]u8, len(defs.abilities), context.temp_allocator)
	for a, i in defs.abilities {
		abilities[i] = i == 0 ? 0 : u8(2 + a.params.count)
	}
	for p in defs.procs[1:] {
		err, at := arb.verify_proc(defs.code, defs.consts, defs.procs, p, len(defs.attributes), len(defs.resources), sizes, reactions, abilities)
		testing.expectf(t, err == .None, "%v at %d", err, at)
	}
}

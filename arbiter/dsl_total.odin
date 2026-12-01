#+vet unused shadowing style explicit-allocators
package arbiter

import "core:slice"

/*
Totality: every proc's worst-case stack need and call depth, computed over the call graph
(a DAG: effect recursion is E0314, formula cycles E0302).

	stack(p) = max(num_regs(p), max over each `Call` at register a: a + stack(callee))
	depth(p) = 1 + max depth(callee)

Both are checked against VM_STACK_SLOTS and MAX_FRAMES, including the worst nesting at runtime:
an effect whose world access triggers an attribute or resource proc above its own frames.
*/
@(private="package")
Frame_Visit :: struct {
	index: int,
	pc:    int,
}

@(private="package")
compute_frames :: proc(c: ^Compiler, g: ^Codegen) -> bool {
	n := len(g.procs)
	// Reused across calls (each const fold runs this): 0 = new, 1 = in progress, 2 = done.
	if c.frame_state.allocator.procedure == nil {
		c.frame_state = make([dynamic]u8, 0, 64, c.alloc)
		c.frame_stack = make([dynamic]Frame_Visit, 0, 16, c.alloc)
	}
	resize(&c.frame_state, n)
	state := c.frame_state[:]
	slice.zero(state)
	clear(&c.frame_stack)
	stack := &c.frame_stack

	for start in 1 ..< n {
		if state[start] != 0 {
			continue
		}
		append(stack, Frame_Visit{start, 0})
		state[start] = 1
		walk: for len(stack) > 0 {
			top := &stack[len(stack) - 1]
			p := g.procs[top.index]
			body := g.code[p.entry:][:p.len]
			for top.pc < len(body) {
				ins := body[top.pc]
				top.pc += 1
				if instr_op(ins) != .Call {
					continue
				}
				callee := int(instr_bx(ins))
				switch state[callee] {
				case 0:
					state[callee] = 1
					append(stack, Frame_Visit{callee, 0})
					continue walk
				case 1:
					report(c, .Internal_Error, g.proc_spans[top.index], "internal compiler error: call cycle reached codegen; please report this")
					return false
				}
			}
			// All callees are done: fold their needs into this proc.
			need := u32(p.num_regs)
			depth := 1
			for ins in body {
				if instr_op(ins) == .Call {
					callee := g.procs[instr_bx(ins)]
					need = max(need, u32(instr_a(ins)) + callee.stack)
					depth = max(depth, int(callee.depth) + 1)
				}
			}
			g.procs[top.index].stack = need
			g.procs[top.index].depth = u8(min(depth, 255))
			state[top.index] = 2
			pop(stack)
		}
	}

	// Limits, including the deepest nesting at runtime: an effect, an attribute or resource proc
	// it triggers, and a live modifier evaluated inside that recompute.
	world_need, live_need: u32
	for p in g.procs[1:] {
		switch {
		case .Live in p.flags:
			live_need = max(live_need, p.stack)
		case p.ctx == .Attribute || p.ctx == .Resource:
			world_need = max(world_need, p.stack)
		}
	}
	world_need += live_need
	ok := true
	for p, i in g.procs {
		if i == 0 {
			continue
		}
		need := p.stack + (.Effect in p.flags ? world_need : 0)
		if need > VM_STACK_SLOTS {
			report(c, .Expression_Too_Complex, g.proc_spans[i], "this needs %d VM stack slots (at most %d; raise ARBITER_VM_STACK_SLOTS)", need, VM_STACK_SLOTS)
			ok = false
		}
		if int(p.depth) > MAX_FRAMES {
			report(c, .Expression_Too_Complex, g.proc_spans[i], "calls are nested too deeply (%d levels, at most %d)", p.depth, MAX_FRAMES)
			ok = false
		}
	}
	return ok
}

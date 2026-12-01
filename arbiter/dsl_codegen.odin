#+vet unused shadowing style explicit-allocators
package arbiter

/*
Codegen. Registers are allocated like a stack: an expression writes its result into `dst` and
may use the registers above it as temporaries.

- Expression formulas referenced by name are inlined. Effects and block formulas are procs,
  reached with `Call`. A callee's frame starts at the caller's first argument register, so
  arguments always go into fresh registers at the top of the stack and are never copied.
- The Codegen owns the proc table. A call to a body that was not generated yet reserves its
  index and queues it; `flush_procs` generates the queue. That way const folding (scratch
  code) and the final emit share one mechanism.
- Variables (parameters, locals) get a register each; parameters are registers 0..n-1,
  locals are freed at the end of their block.
*/

@(private="file") MAX_REGISTERS :: 256
// Inlining formulas can grow code exponentially (`F2 :: F1 + F1`): cap each proc.
@(private="file") MAX_PROC_INSTRUCTIONS :: 32_767

#assert(MAX_ATTRIBUTES <= 256 && MAX_RESOURCES <= 256, "world instructions encode attribute and resource ids in 8 bits")

@(private="package")
Codegen :: struct {
	code:        [dynamic]Instr,
	consts:      [dynamic]Value,
	const_index: map[u64]u16, // Value.raw → index in `consts`
	magic_index: map[i64]u16, // divisor → its three Divm constants in `consts`
	procs:       [dynamic]Proc_Def, // index 0 = none
	proc_spans:  [dynamic]Span,     // where to report errors about each proc
	reaction_sizes: [dynamic]u8,    // cost registers of each reaction (index 0 = none), for verify_proc
	proc_of:     map[Decl_Id]u32,   // effect / block formula → its proc
	queue:       [dynamic]Decl_Id,  // bodies referenced but not generated yet

	// The proc being generated:
	next_reg:  int,
	max_reg:   int,
	entry:     int,  // first instruction
	report_at: Span, // the declaration being generated: errors point here, not into inlined code
	depth:     int,  // gen_expr recursion, including inlined formulas
	failed:    bool, // stop emitting: the current proc is abandoned
	reported:  bool, // its error was reported
	too_large: bool,
	base_reg:  int,  // >= 0: `base` is held in this register (derived attributes)
	matched_reg: int, // >= 0: a listener; this register holds `true`, which `return` returns
	var_reg:   [MAX_VARS]u8,
	empty_buckets: []Number, // non-nil: an empty-bucket recompute proc; each bucket's identity
}

@(private="package")
codegen_init :: proc(g: ^Codegen, c: ^Compiler) {
	g.code = make([dynamic]Instr, 0, 256, c.alloc)
	g.consts = make([dynamic]Value, 0, 64, c.alloc)
	g.const_index = make(map[u64]u16, 64, c.alloc)
	g.magic_index = make(map[i64]u16, 8, c.alloc)
	g.procs = make([dynamic]Proc_Def, 1, 64, c.alloc)
	g.proc_spans = make([dynamic]Span, 1, 64, c.alloc)
	g.reaction_sizes = make([dynamic]u8, 1, 8, c.alloc)
	g.proc_of = make(map[Decl_Id]u32, 64, c.alloc)
	g.queue = make([dynamic]Decl_Id, 0, 16, c.alloc)
}

// Empties `g` for another use, keeping its buffers (const folding reuses one Codegen).
@(private="package")
codegen_reset :: proc(g: ^Codegen) {
	clear(&g.code)
	clear(&g.consts)
	clear(&g.const_index)
	clear(&g.magic_index)
	resize(&g.procs, 1)
	resize(&g.proc_spans, 1)
	resize(&g.reaction_sizes, 1)
	clear(&g.proc_of)
	clear(&g.queue)
	kept := Codegen{code = g.code, consts = g.consts, const_index = g.const_index, magic_index = g.magic_index, procs = g.procs,
		proc_spans = g.proc_spans, reaction_sizes = g.reaction_sizes, proc_of = g.proc_of, queue = g.queue}
	g^ = kept
}

// Adds a finished proc to the table; returns its index.
@(private="package")
add_proc :: proc(g: ^Codegen, p: Proc_Def, span: Span) -> u32 {
	append(&g.procs, p)
	append(&g.proc_spans, span)
	return u32(len(g.procs) - 1)
}

// The proc index of an effect or block formula, generated later by `flush_procs` if needed.
@(private="package")
request_proc :: proc(c: ^Compiler, g: ^Codegen, decl: Decl_Id) -> u32 {
	if index, ok := g.proc_of[decl]; ok {
		return index
	}
	index := add_proc(g, {}, c.decls[decl].name_span)
	g.proc_of[decl] = index
	append(&g.queue, decl)
	return index
}

// Generates every queued body (and whatever those bodies call). Returns false on error.
@(private="package")
flush_procs :: proc(c: ^Compiler, g: ^Codegen) -> bool {
	ok := true
	for len(g.queue) > 0 {
		decl := pop(&g.queue)
		p, generated := gen_body_proc(c, g, decl)
		g.procs[g.proc_of[decl]] = p
		ok &&= generated
	}
	return ok
}

// A proc that evaluates `root` and returns its value. Errors are reported at `report_at`.
@(private="package")
gen_proc :: proc(c: ^Compiler, g: ^Codegen, root: Expr_Id, report_at: Span, ctx := Proc_Ctx.None) -> (p: Proc_Def, ok: bool) {
	begin_proc(g, report_at)
	entry := len(g.code)
	dst := alloc_reg(c, g)
	gen_expr(c, g, root, dst)
	emit(g, encode_abc(.Ret, dst, 0, 0))
	return end_proc(c, g, entry, ctx, 0, 0, {})
}

/*
The recompute proc of an attribute, run on every recompute:

	base   = derived expression, or the stored base
	value  = pipeline result (reading `base` and the folded buckets)
	value  = max(value, min); value = min(value, max)        (when set)
*/
@(private="package")
gen_attribute_proc :: proc(c: ^Compiler, g: ^Codegen, attr: u32, empty := false) -> (p: Proc_Def, ok: bool) {
	info := c.attributes[attr]
	pipeline := c.pipelines[info.pipeline]
	begin_proc(g, c.decls[info.decl].name_span)
	// The empty-bucket variant (P12c, lever a): run while the attribute has no modifiers, every
	// bucket is its identity, as `recompute` initialises them, and `has()` is false.
	identities: [MAX_BUCKETS]Number
	if empty {
		for b, i in pipeline.buckets {
			identities[i] = b.op == .Product ? num(1) : {}
		}
		g.empty_buckets = identities[:len(pipeline.buckets)]
	}
	defer g.empty_buckets = nil
	entry := len(g.code)

	// `base` first, so it lies below every register the result uses (calls overlay upward).
	if info.derived != 0 {
		base := alloc_reg(c, g)
		gen_expr(c, g, info.derived, base)
		g.base_reg = int(base)
	}
	dst := alloc_reg(c, g)
	gen_expr(c, g, pipeline.result, dst)
	g.base_reg = -1
	if info.min != 0 {
		tmp := alloc_reg(c, g)
		gen_expr(c, g, info.min, tmp)
		emit(g, encode_abc(.Max, dst, dst, tmp))
		free_reg(g)
	}
	if info.max != 0 {
		tmp := alloc_reg(c, g)
		gen_expr(c, g, info.max, tmp)
		emit(g, encode_abc(.Min, dst, dst, tmp))
		free_reg(g)
	}
	emit(g, encode_abc(.Ret, dst, 0, 0))
	// The empty variant declares no buckets: the verifier rejects it if a bucket read is left.
	return end_proc(c, g, entry, .Attribute, empty ? 0 : u8(len(pipeline.buckets)), 0, {})
}

// MARK: values known at load (P12c, levers a and b)

/*
The value of `id` when it is known at load, computed with exactly the operations the VM runs
for it (so a folded value is the value the VM would compute): literals, consts, inlined
expression formulas, arithmetic, comparisons, logic, conditionals, min/max/clamp/abs/floor of
known values, and in an empty-bucket recompute proc the buckets (their identity) and `has()`
(false). Only Number and Bool values; nothing random, nothing that reads the world. `&&`, `||`
and `?:` fold on a known left side or condition: what is skipped is what would not run.
*/
@(private="package")
known_value :: proc(c: ^Compiler, g: ^Codegen, id: Expr_Id, depth := 0) -> (v: Value, ok: bool) {
	if c.sys.testing_no_fold {
		return
	}
	if depth >= MAX_COMPILE_RECURSION {
		c.fold_limited = true
		return
	}
	// codegen asks about every node and inlined formulas repeat subtrees, so answers are
	// remembered (`Expr.known`), except for literals and in empty-bucket procs, where buckets
	// are known. Without it a long chain is quadratic. A failure from the depth limit depends
	// on where the question started: not remembered.
	if c.exprs[id].kind == .Literal {
		return known_eval(c, g, id, depth)
	}
	memo := g.empty_buckets == nil
	if memo {
		switch k := c.exprs[id].known; k {
		case 0:
		case 1: return
		case:   return c.known_values[k - 2], true
		}
	}
	outer := c.fold_limited
	c.fold_limited = false
	v, ok = known_eval(c, g, id, depth)
	if memo && (ok || !c.fold_limited) {
		if ok {
			if c.known_values.allocator.procedure == nil {
				c.known_values = make([dynamic]Value, 0, 256, c.alloc)
			}
			append(&c.known_values, v)
			c.exprs[id].known = u32(len(c.known_values) + 1)
		} else {
			c.exprs[id].known = 1
		}
	}
	c.fold_limited ||= outer
	return
}

@(private="file")
known_eval :: proc(c: ^Compiler, g: ^Codegen, id: Expr_Id, depth: int) -> (v: Value, ok: bool) {
	e := c.exprs[id]
	if e.type != .Number && e.type != .Bool {
		return
	}
	#partial switch e.kind {
	case .Literal:
		return e.value, true
	case .Name:
		#partial switch e.local {
		case .Bucket:
			if g.empty_buckets == nil {
				return
			}
			return Value{num = g.empty_buckets[e.local_index]}, true
		case .None:
		case:
			return
		}
		d := c.decls[e.decl]
		#partial switch d.kind {
		case .Const:
			return d.value, true
		case .Formula:
			if !d.has_body {
				return known_value(c, g, d.expr, depth + 1)
			}
		}
	case .Unary:
		x := known_value(c, g, e.args[0], depth + 1) or_return
		return e.op == .Minus ? Value{num = number_neg(x.num)} : Value{b = !x.b}, true
	case .Binary:
		x := known_value(c, g, e.args[0], depth + 1) or_return
		#partial switch e.op {
		case .And_And:
			if !x.b {
				return Value{b = false}, true
			}
			return known_value(c, g, e.args[1], depth + 1)
		case .Or_Or:
			if x.b {
				return Value{b = true}, true
			}
			return known_value(c, g, e.args[1], depth + 1)
		}
		y := known_value(c, g, e.args[1], depth + 1) or_return
		#partial switch e.op {
		case .Plus:   return Value{num = number_add(x.num, y.num)}, true
		case .Minus:  return Value{num = number_sub(x.num, y.num)}, true
		case .Star:   return Value{num = number_mul(x.num, y.num)}, true
		case .Slash:  return Value{num = number_div(x.num, y.num)}, true
		case .Lt:     return Value{b = x.num.i < y.num.i}, true
		case .Lt_Eq:  return Value{b = x.num.i <= y.num.i}, true
		case .Gt:     return Value{b = y.num.i < x.num.i}, true
		case .Gt_Eq:  return Value{b = y.num.i <= x.num.i}, true
		case .Eq_Eq:  return Value{b = x.raw == y.raw}, true
		case .Not_Eq: return Value{b = x.raw != y.raw}, true
		}
	case .Ternary:
		cond := known_value(c, g, e.args[0], depth + 1) or_return
		return known_value(c, g, e.args[1] if cond.b else e.args[2], depth + 1)
	case .Call:
		if e.op == .At {
			return
		}
		#partial switch e.builtin {
		case .Min, .Max:
			acc := known_value(c, g, e.args[0], depth + 1) or_return
			for arg in e.args[1:] {
				y := known_value(c, g, arg, depth + 1) or_return
				if e.builtin == .Min {
					acc.num = acc.num.i <= y.num.i ? acc.num : y.num
				} else {
					acc.num = acc.num.i >= y.num.i ? acc.num : y.num
				}
			}
			return Value{num = acc.num}, true
		case .Clamp:
			x := known_value(c, g, e.args[0], depth + 1) or_return
			lo := known_value(c, g, e.args[1], depth + 1) or_return
			hi := known_value(c, g, e.args[2], depth + 1) or_return
			n := x.num.i >= lo.num.i ? x.num : lo.num
			return Value{num = n.i <= hi.num.i ? n : hi.num}, true
		case .Abs:
			x := known_value(c, g, e.args[0], depth + 1) or_return
			return Value{num = x.num.i < 0 ? number_neg(x.num) : x.num}, true
		case .Floor:
			x := known_value(c, g, e.args[0], depth + 1) or_return
			return Value{num = num(number_floor(x.num))}, true
		case .Has:
			if g.empty_buckets != nil {
				return Value{b = false}, true
			}
		}
	}
	return
}


/*
A proc whose registers 0..n-1 are parameters (status expressions: owner, source, stacks):
either an expression, returning its value, or a statement body (an effect).
*/
@(private="package")
gen_param_proc :: proc(c: ^Compiler, g: ^Codegen, params: int, expr: Expr_Id, body: []Stmt_Id, effect: bool, report_at: Span) -> (p: Proc_Def, ok: bool) {
	begin_proc(g, report_at)
	entry := len(g.code)
	for i in 0 ..< params {
		g.var_reg[i] = alloc_reg(c, g)
	}
	if expr != 0 {
		dst := alloc_reg(c, g)
		gen_expr(c, g, expr, dst)
		emit(g, encode_abc(.Ret, dst, 0, 0))
	} else {
		if g.next_reg == 0 {
			alloc_reg(c, g)
		}
		gen_stmts(c, g, body)
		emit(g, encode_abc(.Ret, 0, 0, 0))
	}
	flags: Proc_Flags
	if effect {
		flags += {.Effect}
	}
	return end_proc(c, g, entry, .None, 0, u8(params), flags)
}

/*
A listener: registers 0..n-1 are (owner, source, stacks, instance, payload..., cancelled).
The filter runs first and returns early when false.
*/
@(private="package")
gen_listener_proc :: proc(c: ^Compiler, g: ^Codegen, params: int, filter: Expr_Id, body: []Stmt_Id, report_at: Span, reaction := 0, costs: []Ability_Cost_Info = nil) -> (p: Proc_Def, ok: bool) {
	begin_proc(g, report_at)
	entry := len(g.code)
	for i in 0 ..< params {
		g.var_reg[i] = alloc_reg(c, g)
	}
	// It returns whether it matched: dispatch logs nothing for a listener whose filter failed.
	matched := alloc_reg(c, g)
	if filter != 0 {
		gen_expr(c, g, filter, matched)
		run := emit_jump(g, .Jmpt, matched)
		emit(g, encode_abc(.Ret, matched, 0, 0)) // false
		patch_jump(c, g, run)
	} else {
		load_const(c, g, matched, Value{b = true})
	}
	// A reaction: its costs, then the question; a no returns as if the filter had failed.
	if reaction != 0 {
		base := g.next_reg
		for cost in costs {
			gen_expr(c, g, cost.value, alloc_reg(c, g))
		}
		if len(costs) == 0 {
			alloc_reg(c, g)
		}
		emit(g, encode_abx(.React, u8(base), u16(reaction)))
		run := emit_jump(g, .Jmpt, u8(base))
		emit(g, encode_abc(.Ret, u8(base), 0, 0))
		patch_jump(c, g, run)
		g.next_reg = base
	}
	g.matched_reg = int(matched)
	gen_stmts(c, g, body)
	emit(g, encode_abc(.Ret, matched, 0, 0))
	g.matched_reg = -1
	return end_proc(c, g, entry, .None, 0, u8(params), {.Effect, .Listener})
}

/*
A check's body: registers 0..n-1 are its payload (actor, opponent, parameters, factors, results,
outcome). It writes the results and the outcome; the runtime reads them back.
*/
@(private="package")
gen_check_body :: proc(c: ^Compiler, g: ^Codegen, ci: u32) -> (p: Proc_Def, ok: bool) {
	info := c.checks[ci]
	d := c.decls[info.decl]
	n := len(c.events[info.event].fields)
	begin_proc(g, d.name_span)
	entry := len(g.code)
	for i in 0 ..< n {
		g.var_reg[i] = alloc_reg(c, g)
	}
	outcome := u8(n - 1)
	ends := make([dynamic]int, 0, 8, c.alloc)
	k := 0
	for sid in d.body {
		st := c.stmts[sid]
		#partial switch st.kind {
		case .Factors:
		case .Results:
			for f in st.fields {
				gen_expr(c, g, f.expr, u8(check_field(c, ci, f.name)))
			}
		case .Outcomes:
			// One `#X [cond]` line: the first true one wins (a chain over the lines).
			f := st.fields[0]
			k += 1
			if f.expr != 0 {
				cond := alloc_reg(c, g)
				gen_expr(c, g, f.expr, cond)
				skip := emit_jump(g, .Jmpf, cond)
				free_reg(g)
				load_const(c, g, outcome, Value{id = u32(k)})
				append(&ends, emit_jump(g, .Jmp, 0))
				patch_jump(c, g, skip)
			} else {
				load_const(c, g, outcome, Value{id = u32(k)})
			}
		case:
			gen_stmt(c, g, sid)
		}
	}
	for j in ends {
		patch_jump(c, g, j)
	}
	emit(g, encode_abc(.Ret, 0, 0, 0))
	return end_proc(c, g, entry, .None, 0, u8(n), {})
}

// `check C(args) by actor [against opponent]`: the payload in fresh registers (fields, then
// `cancelled` and the limit slot). Returns the payload's first register; `keep`: leave it allocated
// (a local binds the results).
@(private="file")
gen_check_call :: proc(c: ^Compiler, g: ^Codegen, id: Expr_Id, dst: u8, keep: bool) -> int {
	e := c.exprs[id]
	info := c.checks[e.check]
	n := len(c.events[info.event].fields)
	base := g.next_reg
	for _ in 0 ..< n + 2 {
		alloc_reg(c, g)
	}
	for arg, i in e.args {
		if arg == 0 {
			load_const(c, g, u8(base + i), Value{})
		} else {
			gen_expr(c, g, arg, u8(base + i))
		}
	}
	for slot in len(e.args) ..< n + 1 {
		load_const(c, g, u8(base + slot), Value{}) // factors, results, outcome and `cancelled` start at 0
	}
	emit(g, encode_abx(.Check, u8(base), u16(info.event)))
	if !keep {
		emit(g, encode_abc(.Move, dst, u8(base + n - 1), 0))
		g.next_reg = base
	}
	return base
}

// The body of an effect or a block formula. Parameters are registers 0..n-1.
@(private="file")
gen_body_proc :: proc(c: ^Compiler, g: ^Codegen, decl: Decl_Id) -> (p: Proc_Def, ok: bool) {
	d := c.decls[decl]
	begin_proc(g, d.name_span)
	entry := len(g.code)
	for _, i in d.params {
		g.var_reg[i] = alloc_reg(c, g)
	}
	if g.next_reg == 0 {
		alloc_reg(c, g) // `Ret` needs a register even when there is nothing to return
	}
	gen_stmts(c, g, d.body)
	emit(g, encode_abc(.Ret, 0, 0, 0)) // effects end here; formulas returned before (checked)
	flags: Proc_Flags
	if d.kind == .Effect {
		flags += {.Effect}
	}
	return end_proc(c, g, entry, .None, 0, u8(len(d.params)), flags)
}

@(private="file")
begin_proc :: proc(g: ^Codegen, report_at: Span) {
	g.report_at = report_at
	g.base_reg = -1
	g.failed = false
	g.reported = false
	g.too_large = false
	g.next_reg = 0
	g.max_reg = 0
	g.depth = 0
	g.matched_reg = -1
	g.entry = len(g.code)
}

@(private="file")
end_proc :: proc(c: ^Compiler, g: ^Codegen, entry: int, ctx: Proc_Ctx, buckets, params: u8, flags: Proc_Flags) -> (p: Proc_Def, ok: bool) {
	if g.too_large {
		fail(c, g, "expression is too large once formulas are inlined (more than %d instructions)", MAX_PROC_INSTRUCTIONS)
	}
	return Proc_Def{
		entry    = u32(entry),
		len      = u32(len(g.code) - entry),
		num_regs = u16(g.max_reg),
		ctx      = ctx,
		buckets  = buckets,
		params   = params,
		flags    = flags,
	}, !g.failed
}

// MARK: statements

@(private="file")
gen_stmts :: proc(c: ^Compiler, g: ^Codegen, list: []Stmt_Id) {
	mark := g.next_reg
	for id in list {
		gen_stmt(c, g, id)
	}
	g.next_reg = mark // locals end with their block
}

@(private="file")
gen_stmt :: proc(c: ^Compiler, g: ^Codegen, id: Stmt_Id) {
	if g.failed {
		return
	}
	st := c.stmts[id]
	switch st.kind {
	case .Invalid:
		unreachable()

	case .Local:
		if c.exprs[st.expr].kind == .Check && st.vars != nil {
			// `c := check X(...)`: the payload stays: c, c.outcome and c.<result> are its registers.
			e := c.exprs[st.expr]
			info := c.checks[e.check]
			n := len(c.events[info.event].fields)
			base := gen_check_call(c, g, st.expr, 0, true)
			g.var_reg[st.var] = u8(base + n - 1)
			for v, i in st.vars {
				slot := i < len(info.results) ? check_field(c, e.check, info.results[i]) : n - 1
				g.var_reg[v] = u8(base + slot)
			}
			return
		}
		r := alloc_reg(c, g)
		gen_expr(c, g, st.expr, r)
		g.var_reg[st.var] = r

	case .Assign:
		// Through a temporary: `x = 1 + x` must read x before writing it.
		v := g.var_reg[st.var]
		t := alloc_reg(c, g)
		gen_expr(c, g, st.expr, t)
		#partial switch st.op {
		case .Eq:       emit(g, encode_abc(.Move, v, t, 0))
		case .Plus_Eq:  emit(g, encode_abc(.Add, v, v, t))
		case .Minus_Eq: emit(g, encode_abc(.Sub, v, v, t))
		}
		free_reg(g)

	case .If:
		cond := alloc_reg(c, g)
		gen_expr(c, g, st.expr, cond)
		to_else := emit_jump(g, .Jmpf, cond)
		free_reg(g)
		gen_stmts(c, g, st.body)
		if len(st.else_body) > 0 {
			to_end := emit_jump(g, .Jmp, 0)
			patch_jump(c, g, to_else)
			gen_stmts(c, g, st.else_body)
			patch_jump(c, g, to_end)
		} else {
			patch_jump(c, g, to_else)
		}

	case .Switch:
		// All tests first (each jumps to its body), then the default, then the bodies.
		subject := alloc_reg(c, g)
		gen_expr(c, g, st.expr, subject)
		test := alloc_reg(c, g)
		to_body := make([dynamic][dynamic]int, len(st.cases), c.alloc)
		default_case := -1
		for sc, i in st.cases {
			to_body[i] = make([dynamic]int, 0, len(sc.values), c.alloc)
			if len(sc.values) == 0 {
				default_case = i
			}
			for v in sc.values {
				gen_expr(c, g, v, test)
				emit(g, encode_abc(.Eq, test, subject, test))
				append(&to_body[i], emit_jump(g, .Jmpt, test))
			}
		}
		free_reg(g)
		free_reg(g)
		no_match := emit_jump(g, .Jmp, 0)
		to_end := make([dynamic]int, 0, len(st.cases), c.alloc)
		for sc, i in st.cases {
			for j in to_body[i] {
				patch_jump(c, g, j)
			}
			if i == default_case {
				patch_jump(c, g, no_match)
			}
			gen_stmts(c, g, sc.body)
			append(&to_end, emit_jump(g, .Jmp, 0))
		}
		if default_case < 0 {
			patch_jump(c, g, no_match)
		}
		for j in to_end {
			patch_jump(c, g, j)
		}

	case .For:
		if st.op == .Invalid { // `for t in list`: an index over the list
			list := alloc_reg(c, g)
			n := alloc_reg(c, g)
			i := alloc_reg(c, g)
			item := alloc_reg(c, g)
			gen_expr(c, g, st.expr, list)
			emit(g, encode_abc(.List_Len, n, list, 0))
			load_const(c, g, i, Value{num = num(0)})
			g.var_reg[st.var] = item
			loop := len(g.code)
			test := alloc_reg(c, g)
			emit(g, encode_abc(.Lt, test, i, n))
			exit := emit_jump(g, .Jmpf, test)
			free_reg(g)
			emit(g, encode_abc(.List_Get, item, list, i))
			gen_stmts(c, g, st.body)
			if one, ok := const_slot(c, g, Value{num = num(1)}); ok {
				emit(g, encode_abx(.Addk, i, one))
			}
			emit_back_jump(c, g, loop)
			patch_jump(c, g, exit)
			g.next_reg -= 4
			return
		}
		i := alloc_reg(c, g)
		hi := alloc_reg(c, g)
		gen_expr(c, g, st.expr, i)
		gen_expr(c, g, st.expr2, hi) // the high bound is evaluated once
		g.var_reg[st.var] = i
		loop := len(g.code)
		test := alloc_reg(c, g)
		emit(g, encode_abc(st.op == .Range_Incl ? .Le : .Lt, test, i, hi))
		exit := emit_jump(g, .Jmpf, test)
		free_reg(g)
		gen_stmts(c, g, st.body)
		if one, ok := const_slot(c, g, Value{num = num(1)}); ok {
			emit(g, encode_abx(.Addk, i, one)) // i += 1 in one instruction (lever c)
		}
		emit_back_jump(c, g, loop)
		patch_jump(c, g, exit)
		free_reg(g)
		free_reg(g)

	case .Return:
		if st.expr == 0 {
			emit(g, encode_abc(.Ret, g.matched_reg >= 0 ? u8(g.matched_reg) : 0, 0, 0))
			return
		}
		t := alloc_reg(c, g)
		gen_expr(c, g, st.expr, t)
		emit(g, encode_abc(.Ret, t, 0, 0))
		free_reg(g)

	case .Expr:
		t := alloc_reg(c, g)
		gen_expr(c, g, st.expr, t)
		free_reg(g)

	case .Factors, .Results, .Outcomes:
		// Check bodies only, generated by gen_check_body (the checker refuses them elsewhere).

	case .Emit:
		// The payload is consecutive registers (fields, then `cancelled`): listeners see it as a
		// slice of this frame.
		if st.event > u32(max(u16)) {
			fail(c, g, "too many events (more than %d)", int(max(u16)))
			return
		}
		mark := g.next_reg
		base := g.next_reg
		for v in st.vars {
			g.var_reg[v] = alloc_reg(c, g)
		}
		alloc_reg(c, g) // the event's listener limit (written by Emit, read by Emit_After)
		for init in st.fields {
			gen_expr(c, g, init.expr, u8(base) + init.field)
		}
		cancelled := u8(base + len(st.vars) - 1)
		load_const(c, g, cancelled, Value{b = false})
		emit(g, encode_abx(.Emit, u8(base), u16(st.event)))
		skip := emit_jump(g, .Jmpt, cancelled)
		gen_stmts(c, g, st.body)
		emit(g, encode_abx(.Emit_After, u8(base), u16(st.event)))
		patch_jump(c, g, skip)
		g.next_reg = mark
	}
}

// MARK: expressions

@(private="file")
gen_expr :: proc(c: ^Compiler, g: ^Codegen, id: Expr_Id, dst: u8) {
	if g.failed {
		return
	}
	if g.depth >= MAX_COMPILE_RECURSION {
		fail(c, g, "formulas are inlined too deeply (more than %d levels)", MAX_COMPILE_RECURSION)
		return
	}
	g.depth += 1
	defer g.depth -= 1

	e := c.exprs[id]
	if e.kind != .Literal {
		if v, known := known_value(c, g, id); known {
			load_const(c, g, dst, v)
			return
		}
	}
	switch e.kind {
	case .Invalid:
		unreachable()

	case .Literal:
		load_const(c, g, dst, e.value)

	case .Name:
		switch e.local {
		case .Base:
			if g.base_reg >= 0 {
				emit(g, encode_abc(.Move, dst, u8(g.base_reg), 0))
			} else {
				emit(g, encode_abx(.Base, dst, 0))
			}
			return
		case .Bucket:
			emit(g, encode_abx(.Bucket, dst, u16(e.local_index)))
			return
		case .Index:
			emit(g, encode_abx(.Index, dst, 0))
			return
		case .Var:
			if v := g.var_reg[e.local_index]; v != dst {
				emit(g, encode_abc(.Move, dst, v, 0))
			}
			return
		case .None:
		}
		d := c.decls[e.decl]
		#partial switch d.kind {
		case .Const:
			load_const(c, g, dst, d.value)
		case .Tag, .Status, .Resource, .Ability, .Cue:
			load_const(c, g, dst, e.value)
		case .Formula:
			if d.has_body {
				gen_call(c, g, e.decl, nil, dst)
			} else {
				gen_expr(c, g, d.expr, dst)
			}
		case:
			unreachable()
		}

	case .Member:
		obj := c.exprs[e.args[0]]
		switch {
		case e.type == .Tag || e.type == .Cue:
			load_const(c, g, dst, e.value) // `state.prone`, `fx.fire.hit`
		case obj.kind == .Self:
			attr := c.decls[e.decl].index
			op: Opcode = c.attributes[attr].storage == .Fractional ? .Self_Attr_Frac : .Self_Attr_Int
			emit(g, encode_abx(op, dst, u16(attr)))
		case:
			gen_world_read(c, g, id, dst)
		}

	case .Index:
		gen_world_read(c, g, id, dst)

	case .Self, .Enum:
		unreachable()

	case .Roll:
		gen_expr(c, g, e.args[0], dst)
		emit(g, encode_abc(.Roll, dst, dst, 0))

	case .Unary:
		gen_expr(c, g, e.args[0], dst)
		emit(g, encode_abc(e.op == .Minus ? .Neg : .Not, dst, dst, 0))

	case .Binary:
		#partial switch e.op {
		case .And_And, .Or_Or:
			if _, known := known_value(c, g, e.args[0]); known {
				gen_expr(c, g, e.args[1], dst) // a deciding left side was folded above
				return
			}
			// Short-circuit: the right side (and any dice in it) only runs if needed.
			gen_expr(c, g, e.args[0], dst)
			jump := emit_jump(g, e.op == .And_And ? .Jmpf : .Jmpt, dst)
			gen_expr(c, g, e.args[1], dst)
			patch_jump(c, g, jump)
			return
		}
		if gen_binary_const(c, g, e, dst) {
			return
		}
		gen_expr(c, g, e.args[0], dst)
		rhs := alloc_reg(c, g)
		gen_expr(c, g, e.args[1], rhs)
		#partial switch e.op {
		case .Plus:   emit(g, encode_abc(.Add, dst, dst, rhs))
		case .Minus:  emit(g, encode_abc(.Sub, dst, dst, rhs))
		case .Star:   emit(g, encode_abc(.Mul, dst, dst, rhs))
		case .Slash:  emit(g, encode_abc(.Div, dst, dst, rhs))
		case .Lt:     emit(g, encode_abc(.Lt, dst, dst, rhs))
		case .Lt_Eq:  emit(g, encode_abc(.Le, dst, dst, rhs))
		case .Gt:     emit(g, encode_abc(.Lt, dst, rhs, dst))
		case .Gt_Eq:  emit(g, encode_abc(.Le, dst, rhs, dst))
		case .Eq_Eq:  emit(g, encode_abc(.Eq, dst, dst, rhs))
		case .Not_Eq: emit(g, encode_abc(.Ne, dst, dst, rhs))
		case:         unreachable()
		}
		free_reg(g)

	case .Ternary:
		if cond, known := known_value(c, g, e.args[0]); known {
			gen_expr(c, g, e.args[1] if cond.b else e.args[2], dst)
			return
		}
		gen_expr(c, g, e.args[0], dst)
		to_else := emit_jump(g, .Jmpf, dst)
		gen_expr(c, g, e.args[1], dst)
		to_end := emit_jump(g, .Jmp, 0)
		patch_jump(c, g, to_else)
		gen_expr(c, g, e.args[2], dst)
		patch_jump(c, g, to_end)

	case .Call:
		gen_builtin_or_call(c, g, id, dst)

	case .Check:
		if c.decls[e.decl].kind == .Ability {
			gen_use(c, g, id)
		} else {
			gen_check_call(c, g, id, dst, false)
		}
	}
}

// `@name(args)`: the arguments in fresh registers; the result comes back in the first.
@(private="file")
gen_native :: proc(c: ^Compiler, g: ^Codegen, id: Expr_Id, dst: u8) {
	e := c.exprs[id]
	base := g.next_reg
	for _ in 0 ..< max(len(e.args), 1) {
		alloc_reg(c, g)
	}
	for arg, i in e.args {
		gen_expr(c, g, arg, u8(base + i))
	}
	emit(g, encode_abx(.Native, u8(base), u16(e.value.id)))
	if u8(base) != dst {
		emit(g, encode_abc(.Move, dst, u8(base), 0))
	}
	g.next_reg = base
}

// `Ability<caster, target>(args)`: caster, target (or a list) and parameters in fresh registers.
@(private="file")
gen_use :: proc(c: ^Compiler, g: ^Codegen, id: Expr_Id) {
	e := c.exprs[id]
	base := g.next_reg
	for _ in 0 ..< len(e.args) {
		alloc_reg(c, g)
	}
	for arg, i in e.args {
		if arg == 0 {
			load_const(c, g, u8(base + i), Value{})
		} else {
			gen_expr(c, g, arg, u8(base + i))
		}
	}
	list := e.args[1] != 0 && c.exprs[e.args[1]].type == .List
	emit(g, encode_abx(list ? .Use_List : .Use, u8(base), u16(c.decls[e.decl].index)))
	g.next_reg = base
}

@(private="file")
gen_builtin_or_call :: proc(c: ^Compiler, g: ^Codegen, id: Expr_Id, dst: u8) {
	e := c.exprs[id]
	if e.op == .At {
		gen_native(c, g, id, dst)
		return
	}
	switch e.builtin {
	case .None:
		gen_call(c, g, e.decl, e.args, dst) // an effect
	case .Min, .Max:
		op: Opcode = e.builtin == .Min ? .Min : .Max
		gen_expr(c, g, e.args[0], dst)
		tmp := alloc_reg(c, g)
		for arg in e.args[1:] {
			gen_expr(c, g, arg, tmp)
			emit(g, encode_abc(op, dst, dst, tmp))
		}
		free_reg(g)
	case .Clamp:
		// min(max(x, lo), hi): if lo > hi the result is hi.
		gen_expr(c, g, e.args[0], dst)
		tmp := alloc_reg(c, g)
		gen_expr(c, g, e.args[1], tmp)
		emit(g, encode_abc(.Max, dst, dst, tmp))
		gen_expr(c, g, e.args[2], tmp)
		emit(g, encode_abc(.Min, dst, dst, tmp))
		free_reg(g)
	case .Abs:
		gen_expr(c, g, e.args[0], dst)
		emit(g, encode_abc(.Abs, dst, dst, 0))
	case .Floor:
		gen_expr(c, g, e.args[0], dst)
		emit(g, encode_abc(.Floor, dst, dst, 0))
	case .End_Self:
		emit(g, encode_abc(.End_Self, g.var_reg[LISTENER_PARAMS - 1], 0, 0))
	case .Destroy:
		gen_expr(c, g, e.args[0], dst)
		emit(g, encode_abc(.Destroy, dst, 0, 0))
	case .Len:
		gen_expr(c, g, e.args[0], dst)
		emit(g, encode_abc(.List_Len, dst, dst, 0))
	case .Chance:
		gen_expr(c, g, e.args[0], dst)
		emit(g, encode_abc(.Chance, dst, dst, 0))
	case .Pick:
		// The weights in consecutive registers.
		base := g.next_reg
		for arg in e.args {
			gen_expr(c, g, arg, alloc_reg(c, g))
		}
		emit(g, encode_abc(.Pick, dst, u8(base), u8(len(e.args))))
		g.next_reg = base
	case .Retry:
		emit(g, encode_abc(.Retry, 0, 0, 0))
	case .Cue:
		ent := alloc_reg(c, g)
		tag := alloc_reg(c, g)
		value := alloc_reg(c, g)
		gen_expr(c, g, e.args[0], ent)
		gen_expr(c, g, e.args[1], tag)
		if len(e.args) == 3 {
			gen_expr(c, g, e.args[2], value)
		} else {
			load_const(c, g, value, Value{num = num(0)})
		}
		emit(g, encode_abc(.Cue, ent, tag, value))
		free_reg(g)
		free_reg(g)
		free_reg(g)
	case .Roll:
		gen_expr(c, g, e.args[0], dst)
		emit(g, encode_abc(.Roll, dst, dst, 0))
	case .Has:
		emit(g, encode_abx(.Has_Bucket, dst, u16(c.exprs[e.args[0]].local_index)))
	case .Dice, .Range:
		gen_expr(c, g, e.args[0], dst)
		tmp := alloc_reg(c, g)
		gen_expr(c, g, e.args[1], tmp)
		emit(g, encode_abc(e.builtin == .Dice ? .Dice : .Range, dst, dst, tmp))
		free_reg(g)
	case .Has_Tag:
		gen_expr(c, g, e.args[0], dst)
		tag := alloc_reg(c, g)
		gen_expr(c, g, e.args[1], tag)
		emit(g, encode_abc(c.exprs[e.args[0]].type == .Ability ? .Ability_Tag : .Has_Tag, dst, dst, tag))
		free_reg(g)
	case .Distance, .Sees:
		// a, b, then the measure or kind (0: the game's default), in consecutive registers.
		base := g.next_reg
		gen_expr(c, g, e.args[0], alloc_reg(c, g))
		gen_expr(c, g, e.args[1], alloc_reg(c, g))
		kind := alloc_reg(c, g)
		if len(e.args) == 3 {
			gen_expr(c, g, e.args[2], kind)
		} else {
			load_const(c, g, kind, Value{})
		}
		flags := u8(c.exprs[e.args[0]].type == .Place) | u8(c.exprs[e.args[1]].type == .Place) << 1
		emit(g, encode_abc(e.builtin == .Distance ? .Distance : .Sees, dst, u8(base), flags))
		g.next_reg = base
	case .Place_Of:
		gen_expr(c, g, e.args[0], dst)
		emit(g, encode_abc(.Place_Of, dst, dst, 0))
	case .Has_Ability:
		gen_expr(c, g, e.args[0], dst)
		ability := alloc_reg(c, g)
		gen_expr(c, g, e.args[1], ability)
		emit(g, encode_abc(.Has_Ability, dst, dst, ability))
		free_reg(g)
	case .Grant_Ability, .Revoke_Ability:
		ent := alloc_reg(c, g)
		ability := alloc_reg(c, g)
		gen_expr(c, g, e.args[0], ent)
		gen_expr(c, g, e.args[1], ability)
		emit(g, encode_abc(e.builtin == .Grant_Ability ? .Grant_Ability : .Revoke_Ability, ability, ent, 0))
		free_reg(g)
		free_reg(g)
	case .Has_Status, .Stacks:
		gen_expr(c, g, e.args[0], dst)
		status := alloc_reg(c, g)
		gen_expr(c, g, e.args[1], status)
		emit(g, encode_abc(e.builtin == .Has_Status ? .Has_Status : .Stacks, dst, dst, status))
		free_reg(g)
	case .Apply_Status, .Remove_Status:
		target := alloc_reg(c, g)
		status := alloc_reg(c, g)
		source := alloc_reg(c, g)
		gen_expr(c, g, e.args[0], target)
		gen_expr(c, g, e.args[1], status)
		if len(e.args) == 3 {
			gen_expr(c, g, e.args[2], source)
		} else {
			load_const(c, g, source, Value{ent = {}}) // no source
		}
		op: Opcode = .Apply_Status
		if e.builtin == .Remove_Status {
			op = len(e.args) == 3 ? .Remove_Status_From : .Remove_Status
		}
		emit(g, encode_abc(op, target, status, source))
		free_reg(g)
		free_reg(g)
		free_reg(g)
	case .Add_Tag, .Remove_Tag:
		ent := alloc_reg(c, g)
		tag := alloc_reg(c, g)
		gen_expr(c, g, e.args[0], ent)
		gen_expr(c, g, e.args[1], tag)
		emit(g, encode_abc(e.builtin == .Add_Tag ? .Add_Tag : .Remove_Tag, tag, ent, 0))
		free_reg(g)
		free_reg(g)
	case .Set_Base, .Modify, .Set:
		place := c.exprs[e.args[0]]
		ent := alloc_reg(c, g)
		value := alloc_reg(c, g)
		gen_place_entity(c, g, e.args[0], ent)
		gen_expr(c, g, e.args[1], value)
		target := place.value.id
		is_attr := c.decls[place.decl].kind == .Attribute
		op: Opcode
		switch e.builtin {
		case .Set_Base: op = .Set_Base
		case .Set:      op = .Set_Res
		case .Modify:   op = is_attr ? .Add_Base : .Add_Res
		case .None, .Min, .Max, .Clamp, .Abs, .Roll, .Dice, .Range, .Floor, .Has, .Has_Tag, .Add_Tag, .Remove_Tag,
		     .Has_Status, .Stacks, .Apply_Status, .Remove_Status, .End_Self, .Destroy, .Len, .Cue,
		     .Retry, .Chance, .Pick, .Distance, .Sees, .Has_Ability, .Grant_Ability, .Revoke_Ability, .Place_Of:
			unreachable()
		}
		emit(g, encode_abc(op, value, ent, u8(target)))
		free_reg(g)
		free_reg(g)
	}
}

// `target.armor`, `target.hp`, `target.spell_slot[2]`: read through the runtime API.
@(private="file")
gen_world_read :: proc(c: ^Compiler, g: ^Codegen, id: Expr_Id, dst: u8) {
	e := c.exprs[id]
	ent := alloc_reg(c, g)
	gen_place_entity(c, g, id, ent)
	is_attr := c.decls[e.decl].kind == .Attribute
	emit(g, encode_abc(is_attr ? .Get_Attr : .Get_Res, dst, ent, u8(e.value.id)))
	free_reg(g)
}

// The entity of a place: `target` in `target.hp` or `target.spell_slot[2]`.
@(private="file")
gen_place_entity :: proc(c: ^Compiler, g: ^Codegen, place: Expr_Id, dst: u8) {
	p := c.exprs[place]
	member := p.kind == .Index ? p.args[0] : place
	gen_expr(c, g, c.exprs[member].args[0], dst)
}

// Calls an effect (with `args`) or a block formula (no args). Arguments go into fresh
// registers at the top; the callee's frame starts at the first of them.
@(private="file")
gen_call :: proc(c: ^Compiler, g: ^Codegen, decl: Decl_Id, args: []Expr_Id, dst: u8) {
	target := request_proc(c, g, decl)
	base := g.next_reg
	frame := alloc_reg(c, g)
	if len(args) > 0 {
		gen_expr(c, g, args[0], frame)
		for arg in args[1:] {
			r := alloc_reg(c, g)
			gen_expr(c, g, arg, r)
		}
	}
	if target > u32(max(u16)) {
		fail(c, g, "too many procs (more than %d)", int(max(u16)))
		return
	}
	emit(g, encode_abx(.Call, frame, u16(target)))
	if frame != dst {
		emit(g, encode_abc(.Move, dst, frame, 0))
	}
	g.next_reg = base
}

// MARK: helpers

@(private="file")
emit :: proc(g: ^Codegen, i: Instr) {
	if len(g.code) - g.entry >= MAX_PROC_INSTRUCTIONS {
		g.failed = true
		g.too_large = true // reported by end_proc
		return
	}
	append(&g.code, i)
}

@(private="file")
alloc_reg :: proc(c: ^Compiler, g: ^Codegen) -> u8 {
	if g.next_reg >= MAX_REGISTERS {
		fail(c, g, "expression is too deeply nested (more than %d intermediate values)", MAX_REGISTERS)
		return 0
	}
	r := u8(g.next_reg)
	g.next_reg += 1
	g.max_reg = max(g.max_reg, g.next_reg)
	return r
}

@(private="file")
free_reg :: proc "contextless" (g: ^Codegen) {
	g.next_reg -= 1
}

@(private="file")
load_const :: proc(c: ^Compiler, g: ^Codegen, dst: u8, v: Value) {
	if index, ok := const_slot(c, g, v); ok {
		emit(g, encode_abx(.Loadk, dst, index))
	}
}

// The index of `v` in the constant table, added if new.
@(private="file")
const_slot :: proc(c: ^Compiler, g: ^Codegen, v: Value) -> (index: u16, ok: bool) {
	found: bool
	index, found = g.const_index[v.raw]
	if !found {
		if len(g.consts) > int(max(u16)) {
			if !g.reported {
				report(c, .Too_Many_Constants, g.report_at, "too many distinct constants (more than %d)", int(max(u16)) + 1)
			}
			g.reported = true
			g.failed = true
			return
		}
		index = u16(len(g.consts))
		append(&g.consts, v)
		g.const_index[v.raw] = index
	}
	return index, true
}

/*
`x op k` and `k op x` with `k` known at load, as one instruction on the register holding x
(P12c, lever c). Exact: the same operation as the two-register form. `k op x` is only taken
where it computes the same thing: + and * (commutative), == and !=, and comparisons mirrored.
*/
@(private="file")
gen_binary_const :: proc(c: ^Compiler, g: ^Codegen, e: Expr, dst: u8) -> bool {
	op: Opcode
	operand: Expr_Id
	k, right := known_value(c, g, e.args[1])
	if right {
		operand = e.args[0]
		#partial switch e.op {
		case .Plus:   op = .Addk
		case .Minus:  op = .Subk
		case .Star:   op = .Mulk
		case .Slash:  op = .Divk
		case .Lt:     op = .Ltk
		case .Lt_Eq:  op = .Lek
		case .Gt:     op = .Gtk
		case .Gt_Eq:  op = .Gek
		case .Eq_Eq:  op = .Eqk
		case .Not_Eq: op = .Nek
		case:         return false
		}
	} else {
		left: bool
		k, left = known_value(c, g, e.args[0])
		if !left {
			return false
		}
		operand = e.args[1]
		#partial switch e.op {
		case .Plus:   op = .Addk
		case .Star:   op = .Mulk
		case .Lt:     op = .Gtk // k < x: x > k
		case .Lt_Eq:  op = .Gek
		case .Gt:     op = .Ltk
		case .Gt_Eq:  op = .Lek
		case .Eq_Eq:  op = .Eqk
		case .Not_Eq: op = .Nek
		case:         return false
		}
	}
	gen_expr(c, g, operand, dst)
	if op == .Divk {
		if mg, has := div_magic(k.num); has {
			if index, ok := magic_slot(c, g, k.num, mg); ok {
				emit(g, encode_abx(.Divm, dst, index))
			}
			return true
		}
	}
	if index, ok := const_slot(c, g, k); ok {
		emit(g, encode_abx(op, dst, index))
	}
	return true
}

// A divisor's three magic constants, consecutive (lever f); shared by every Divm by it.
@(private="file")
magic_slot :: proc(c: ^Compiler, g: ^Codegen, b: Number, mg: Div_Magic) -> (index: u16, ok: bool) {
	if index, ok = g.magic_index[b.i]; ok {
		return
	}
	if len(g.consts) + 3 > int(max(u16)) + 1 {
		if !g.reported {
			report(c, .Too_Many_Constants, g.report_at, "too many distinct constants (more than %d)", int(max(u16)) + 1)
		}
		g.reported = true
		g.failed = true
		return
	}
	index = u16(len(g.consts))
	for v in div_magic_consts(b, mg) {
		append(&g.consts, v)
	}
	g.magic_index[b.i] = index
	return index, true
}

@(private="file")
emit_jump :: proc(g: ^Codegen, op: Opcode, cond: u8) -> int {
	emit(g, encode_asbx(op, cond, 0))
	return len(g.code) - 1
}

// Points the jump at `at` to the next instruction to be emitted.
@(private="file")
patch_jump :: proc(c: ^Compiler, g: ^Codegen, at: int) {
	if g.failed {
		return
	}
	offset := len(g.code) - (at + 1)
	if offset > int(max(i16)) {
		fail(c, g, "the code is too large to compile (jump of %d instructions)", offset)
		return
	}
	ins := g.code[at]
	g.code[at] = encode_asbx(instr_op(ins), instr_a(ins), i16(offset))
}

// A jump back to `target` (a loop).
@(private="file")
emit_back_jump :: proc(c: ^Compiler, g: ^Codegen, target: int) {
	offset := target - (len(g.code) + 1)
	if offset < int(min(i16)) {
		fail(c, g, "the loop body is too large to compile (%d instructions)", -offset)
		return
	}
	emit(g, encode_asbx(.Jmp, 0, i16(offset)))
}

@(private="file")
fail :: proc(c: ^Compiler, g: ^Codegen, format: string, args: ..any) {
	if !g.reported {
		report(c, .Expression_Too_Complex, g.report_at, format, ..args)
	}
	g.reported = true
	g.failed = true
}

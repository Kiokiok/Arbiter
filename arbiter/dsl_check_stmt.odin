#+vet unused shadowing style explicit-allocators
package arbiter

import "core:strings"

/*
Checks effect and block formula bodies: parameters, locals, control flow and the calls and
statements that change the world.

- Variables are parameters and locals (`x := ...`), visible from their declaration to the end
  of their block. Loop variables are read-only. A variable's id is its index in the proc's
  variable list; codegen gives each one a register.
- Effects change the world (`modify`, `set_base`, `set`, `add_tag`, `remove_tag`, effect calls)
  and return nothing. Block formulas compute a value: every path ends with `return value`.
- Effects read attributes and resources of their entity values (`target.armor`) through the
  same API as Odin code, so a read is always current. Attribute and resource expressions
  cannot read tags: they would not be recomputed when tags change.
- Calls between effects must not form a cycle (E0314): together with block formulas going
  through the declaration-cycle check, every call graph is a DAG, so stack use is bounded.
*/

@(private="package")
MAX_VARS :: 200 // parameters + locals per proc; registers are 8-bit

@(private="package")
Call_Edge :: struct {
	caller, callee: Decl_Id,
	span:           Span,
}

@(private="package")
check_effect :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	if len(d.params) > MAX_EFFECT_PARAMS {
		report(c, .Too_Many_Definitions, d.name_span, "effect '%s' has %d parameters (at most %d)", d.name, len(d.params), MAX_EFFECT_PARAMS)
		return
	}
	vars := vars_take(c)
	defer vars_give(c, vars)
	visible := make([dynamic]u8, 0, 16, c.alloc)
	for p in d.params {
		if var_visible(&vars, visible[:], p.name) >= 0 {
			report(c, .Duplicate_Declaration, p.span, "parameter '%s' is declared twice", p.name)
			continue
		}
		append(&visible, u8(len(vars)))
		append(&vars, Var_Info{name = p.name, type = p.type, span = p.span})
	}
	scope := Scope{module = d.module, vars = &vars, visible = &visible, effect = true, caller = id}
	check_stmts(c, d.body, &scope)
	finish_vars(c, id, len(vars))
	c.decls[id].type = .Void
	c.decls[id].state = .Resolved
}

@(private="package")
check_block_formula :: proc(c: ^Compiler, id: Decl_Id) -> (type: Value_Type, random: bool) {
	d := c.decls[id]
	vars := vars_take(c)
	defer vars_give(c, vars)
	visible := make([dynamic]u8, 0, 16, c.alloc)
	returns := Value_Type.Invalid
	scope := Scope{module = d.module, vars = &vars, visible = &visible, returns = &returns}
	errors_before := c.errors
	always, r := check_stmts(c, d.body, &scope)
	if !always && c.errors == errors_before {
		report(c, .Missing_Return, d.name_span, "formula '%s' does not return a value on every path: end each path with 'return value'", d.name)
	}
	finish_vars(c, id, len(vars))
	return returns, r
}

@(private="file")
finish_vars :: proc(c: ^Compiler, id: Decl_Id, count: int) {
	if count > MAX_VARS {
		report(c, .Expression_Too_Complex, c.decls[id].name_span, "'%s' has too many parameters and locals (at most %d)", c.decls[id].name, MAX_VARS)
	}
	c.decls[id].var_count = count
}

// The innermost visible variable named `name` (emit bodies shadow an outer `ev`).
@(private="file")
var_visible :: proc(vars: ^[dynamic]Var_Info, visible: []u8, name: string) -> int {
	#reverse for v in visible {
		if vars[v].name == name {
			return int(v)
		}
	}
	return -1
}

@(private="package")
find_var :: proc(s: ^Scope, name: string) -> (u8, bool) {
	v := var_visible(s.vars, s.visible[:], name)
	return u8(max(v, 0)), v >= 0
}

// One statement of a check body (the check checker walks the top level itself).
@(private="package")
check_one_stmt :: proc(c: ^Compiler, id: Stmt_Id, s: ^Scope) {
	check_stmt(c, id, s)
}

@(private="package")
check_body_random :: proc(c: ^Compiler, list: []Stmt_Id, s: ^Scope) -> bool {
	_, random := check_stmts(c, list, s)
	return random
}

// Checks a statement list in `s` (used by status hooks).
@(private="package")
check_body :: proc(c: ^Compiler, list: []Stmt_Id, s: ^Scope) {
	check_stmts(c, list, s)
}

// MARK: statements

// Returns whether every path through `list` returns, and whether anything in it is random.
@(private="file")
check_stmts :: proc(c: ^Compiler, list: []Stmt_Id, s: ^Scope) -> (always_returns: bool, random: bool) {
	mark := len(s.visible)
	for id in list {
		r, rnd := check_stmt(c, id, s)
		always_returns ||= r
		random ||= rnd
	}
	resize(s.visible, mark) // locals end with their block
	return
}

@(private="file")
check_stmt :: proc(c: ^Compiler, id: Stmt_Id, s: ^Scope) -> (always_returns: bool, random: bool) {
	st := c.stmts[id]
	switch st.kind {
	case .Invalid:

	case .Local:
		if v := var_visible(s.vars, s.visible[:], st.name); v >= 0 {
			report(c, .Duplicate_Declaration, st.name_span, "'%s' is already declared here (at %s)", st.name, span_location(c, s.vars[v].span))
			return
		}
		value := st.expr
		if c.exprs[value].kind == .Enum {
			report(c, .Invalid_Value, expr_span(c, value), "'%s%s' needs a check to belong to: compare it with an outcome or use an outcome block", c.exprs[value].op == .Hash ? "#" : ".", c.exprs[value].name)
			return
		}
		t, rnd := check_expr(c, &value, s)
		c.stmts[id].expr = value
		random = rnd
		if t == .Void {
			report(c, .Type_Mismatch, expr_span(c, value), "this call has no value to store")
			return
		}
		check := c.exprs[value].check
		c.stmts[id].var = u8(len(s.vars))
		append(s.visible, u8(len(s.vars)))
		append(s.vars, Var_Info{name = st.name, type = t, check = check, span = st.name_span})
		// `c := check X(...)`: also c.outcome and c.<result> (the check's result registers).
		if c.exprs[value].kind == .Check && t == .Outcome {
			info := c.checks[check]
			bound := make([]u8, len(info.results) + 1, c.alloc)
			for r, i in info.results {
				bound[i] = u8(len(s.vars))
				append(s.visible, u8(len(s.vars)))
				append(s.vars, Var_Info{name = strings.concatenate({st.name, ".", r}, c.alloc), type = .Number, readonly = true, why = "it is a check's result", span = st.name_span})
			}
			bound[len(info.results)] = u8(len(s.vars))
			append(s.visible, u8(len(s.vars)))
			append(s.vars, Var_Info{name = strings.concatenate({st.name, ".outcome"}, c.alloc), type = .Outcome, check = check, readonly = true, why = "it is a check's outcome", span = st.name_span})
			c.stmts[id].vars = bound
		}

	case .Assign:
		v := var_visible(s.vars, s.visible[:], st.name)
		if v < 0 {
			dot := strings.index_byte(st.name, '.')
			switch {
			case dot < 0:
				report(c, .Unknown_Name, st.name_span, "unknown variable '%s' (declare it first with '%s := ...')", st.name, st.name)
			case st.name[:dot] == "ev" && s.event != 0:
				report_no_field(c, st.name_span, s.event, st.name[dot + 1:])
			case st.name[:dot] == "ev":
				report(c, .Not_Available, st.name_span, "'ev' is only available in listeners and emit bodies")
			case:
				report(c, .Not_Assignable, st.name_span, "'%s' cannot be assigned: change attributes and resources with set_base, modify or set", st.name)
			}
			return
		}
		if s.vars[v].readonly {
			why := s.vars[v].why
			if why == "" {
				why = "it is a loop variable"
			}
			report(c, .Not_Assignable, st.name_span, "'%s' cannot be assigned: %s", st.name, why)
			return
		}
		c.stmts[id].var = u8(v)
		want := s.vars[v].type
		if want == .Outcome && st.op == .Eq && c.exprs[st.expr].kind == .Enum {
			resolve_outcome(c, st.expr, s.vars[v].check) // `ev.outcome = .Crit`
			return
		}
		if st.op != .Eq && want != .Number {
			report(c, .Type_Mismatch, st.name_span, "%s needs a number, '%s' is %s", TOKEN_TEXT[st.op], st.name, type_name(want))
			return
		}
		value := st.expr
		_, random = check_operand(c, &value, s, want)
		c.stmts[id].expr = value

	case .If:
		cond := st.expr
		_, random = check_operand(c, &cond, s, .Bool)
		c.stmts[id].expr = cond
		then_returns, r1 := check_stmts(c, st.body, s)
		else_returns, r2 := check_stmts(c, st.else_body, s)
		random ||= r1 || r2
		always_returns = then_returns && else_returns && len(st.else_body) > 0

	case .Switch:
		subject := st.expr
		t, rnd := check_expr(c, &subject, s)
		c.stmts[id].expr = subject
		random = rnd
		if t != .Invalid && t != .Number && t != .Bool && t != .Tag && t != .Outcome {
			report(c, .Type_Mismatch, expr_span(c, subject), "a switch needs a number, bool, tag or a check's outcome, found %s", type_name(t))
			t = .Invalid
		}
		subject_check := c.exprs[subject].check
		has_default := false
		all_return := true
		seen := make([dynamic]Value, 0, 8, c.alloc)
		for &sc in c.stmts[id].cases {
			if len(sc.values) == 0 {
				if has_default {
					report(c, .Duplicate_Field, sc.span, "a switch has at most one default 'case:'")
				}
				has_default = true
			}
			for &v in sc.values {
				folded, ok: = Value{}, false
				if t == .Outcome {
					if c.exprs[v].kind != .Enum {
						report(c, .Type_Mismatch, expr_span(c, v), "%s", "a case of an outcome switch is an outcome, e.g. '#Crit:'")
						continue
					}
					ok = resolve_outcome(c, v, subject_check)
					folded = c.exprs[v].value
				} else {
					folded, ok = fold_case_value(c, v, t, s.module)
				}
				if !ok {
					continue
				}
				for prev in seen {
					if prev.raw == folded.raw {
						report(c, .Duplicate_Field, expr_span(c, v), "this case value appears twice")
					}
				}
				append(&seen, folded)
				region_append(&c.exprs, Expr{kind = .Literal, type = t, value = folded, span = expr_span(c, v), depth = 1})
				v = Expr_Id(len(c.exprs) - 1)
			}
			r, rb := check_stmts(c, sc.body, s)
			all_return &&= r
			random ||= rb
		}
		always_returns = has_default && all_return

	case .For:
		mark := len(s.visible)
		if st.op == .Invalid { // `for t in targets`: a list of entities
			list := st.expr
			_, random = check_operand(c, &list, s, .List)
			c.stmts[id].expr = list
			if v := var_visible(s.vars, s.visible[:], st.name); v >= 0 {
				report(c, .Duplicate_Declaration, st.name_span, "'%s' is already declared here (at %s)", st.name, span_location(c, s.vars[v].span))
				return
			}
			c.stmts[id].var = u8(len(s.vars))
			append(s.visible, u8(len(s.vars)))
			append(s.vars, Var_Info{name = st.name, type = .Entity, readonly = true, span = st.name_span})
			_, rb := check_stmts(c, st.body, s)
			random ||= rb
			resize(s.visible, mark)
			return
		}
		lo, hi := st.expr, st.expr2
		_, r1 := check_operand(c, &lo, s, .Number)
		_, r2 := check_operand(c, &hi, s, .Number)
		c.stmts[id].expr, c.stmts[id].expr2 = lo, hi
		random = r1 || r2
		if v := var_visible(s.vars, s.visible[:], st.name); v >= 0 {
			report(c, .Duplicate_Declaration, st.name_span, "'%s' is already declared here (at %s)", st.name, span_location(c, s.vars[v].span))
			return
		}
		c.stmts[id].var = u8(len(s.vars))
		append(s.visible, u8(len(s.vars)))
		append(s.vars, Var_Info{name = st.name, type = .Number, readonly = true, span = st.name_span})
		_, rb := check_stmts(c, st.body, s)
		random ||= rb
		resize(s.visible, mark)

	case .Factors, .Results, .Outcomes:
		report(c, .Invalid_Value, st.span, "%s", "the outcome lines belong at the end of a check, not inside a block")
		return

	case .Return:
		if s.in_check {
			report(c, .Not_Available, st.span, "%s", "a check does not return: it ends with its outcome lines")
			return
		}
		if s.emit_depth > 0 {
			report(c, .Not_Available, st.span, "'return' is not allowed in an emit body: the after-listeners must run (use 'if' instead)")
			return
		}
		always_returns = true
		if s.returns == nil {
			if st.expr != 0 {
				report(c, .Type_Mismatch, expr_span(c, st.expr), "effects do not return a value: use 'return' alone")
			}
			return
		}
		if st.expr == 0 {
			report(c, .Missing_Return, st.span, "a formula must return a value: 'return value'")
			return
		}
		value := st.expr
		t: Value_Type
		if s.returns^ == .Number {
			t, random = check_operand(c, &value, s, .Number)
		} else {
			t, random = check_expr(c, &value, s)
		}
		c.stmts[id].expr = value
		if t == .Invalid {
			return
		}
		if t == .Void {
			report(c, .Type_Mismatch, expr_span(c, value), "this call has no value to return")
		} else if s.returns^ == .Invalid {
			s.returns^ = t
		} else if s.returns^ != t {
			report(c, .Type_Mismatch, expr_span(c, value), "this formula returns %s elsewhere, here %s", type_name(s.returns^), type_name(t))
		}

	case .Emit:
		random = check_emit(c, id, s)

	case .Expr:
		e := st.expr
		if c.exprs[e].kind != .Call && c.exprs[e].kind != .Check {
			report(c, .Not_A_Statement, expr_span(c, e), "the value of this expression is unused: a statement must change something (an effect call, 'modify', ...)")
			return
		}
		t, rnd := check_expr(c, &e, s)
		c.stmts[id].expr = e
		random = rnd
		if t != .Void && t != .Invalid && c.exprs[e].op != .At { // a native's result may be dropped
			report(c, .Not_A_Statement, expr_span(c, e), "the value of this call is unused: store it with 'x := ...' or use it")
		}
	}
	return
}

// A case value: a fixed value of the switch's type.
@(private="file")
fold_case_value :: proc(c: ^Compiler, v: Expr_Id, want: Value_Type, module: u16) -> (Value, bool) {
	scope := Scope{module = module}
	value := v
	t, random := check_expr(c, &value, &scope)
	if t == .Invalid || want == .Invalid {
		return {}, false
	}
	if t != want {
		report(c, .Type_Mismatch, expr_span(c, v), "case value is %s, the switch is on %s", type_name(t), type_name(want))
		return {}, false
	}
	if random {
		report(c, .Random_Not_Allowed, expr_span(c, v), "a case value must be fixed: it cannot roll dice or use 'range'")
		return {}, false
	}
	return fold_expr(c, value, expr_span(c, v))
}

// MARK: members

// `state.prone`: a child of a tag. Tag paths are fixed, so the result is a constant.
@(private="package")
check_tag_member :: proc(c: ^Compiler, id: Expr_Id, s: ^Scope) -> (Value_Type, bool) {
	e := c.exprs[id]
	obj := c.exprs[e.args[0]]
	if obj.kind != .Name && obj.kind != .Member {
		report(c, .Invalid_Value, e.span, "a tag path must be written out, e.g. 'state.prone'")
		return .Invalid, false
	}
	parent := c.tags[obj.value.tag]
	path := strings.concatenate({parent.path, ".", e.name}, c.alloc)
	tag, ok := c.modules[c.decls[parent.decl].home].tags[path] // the tree's own module
	if !ok {
		report(c, .Unknown_Name, e.span, "unknown tag '%s'", path)
		return .Invalid, false
	}
	c.exprs[id].value = Value{tag = Tag_Id(tag)}
	c.exprs[id].type = .Tag
	return .Tag, false
}

// `fx.fire.hit`: a child of a cue name, a constant.
@(private="package")
check_cue_member :: proc(c: ^Compiler, id: Expr_Id, s: ^Scope) -> (Value_Type, bool) {
	e := c.exprs[id]
	obj := c.exprs[e.args[0]]
	if obj.kind != .Name && obj.kind != .Member {
		report(c, .Invalid_Value, e.span, "a cue name must be written out, e.g. 'fx.fire.hit'")
		return .Invalid, false
	}
	parent := c.cues[obj.value.id]
	path := strings.concatenate({parent.path, ".", e.name}, c.alloc)
	index, ok := c.modules[c.decls[parent.decl].home].cues[path] // the tree's own module
	if !ok {
		report(c, .Unknown_Name, e.span, "unknown cue '%s'", path)
		return .Invalid, false
	}
	c.exprs[id].value = Value{id = index}
	c.exprs[id].type = .Cue
	return .Cue, false
}

// `target.armor` / `target.hp`: an attribute or resource of an entity value. As a place
// (`modify(target.hp, ...)`) derived attributes are refused: they have no base.
@(private="package")
check_entity_member :: proc(c: ^Compiler, id: Expr_Id, s: ^Scope, place: bool) -> Value_Type {
	e := c.exprs[id]
	target, found, reported := find_member(c, s.module, e.name, e.span)
	if reported {
		return .Invalid
	}
	if !found || (c.decls[target].kind != .Attribute && c.decls[target].kind != .Resource) {
		best, dist := closest_decl(c, e.name, s.module, {.Attribute, .Resource})
		if dist <= max(1, len(e.name) / 3) {
			report(c, .Unknown_Name, e.span, "unknown attribute or resource '%s'; did you mean '%s'?", e.name, best)
		} else {
			report(c, .Unknown_Name, e.span, "unknown attribute or resource '%s'", e.name)
		}
		return .Invalid
	}
	d := c.decls[target]
	if d.kind == .Resource && c.resources[d.index].is_family {
		report(c, .Invalid_Value, e.span, "'%s' is a family: pick a member with an index, e.g. '%s[%d]'", e.name, e.name, c.resources[d.index].member)
		return .Invalid
	}
	if place && d.kind == .Attribute && c.attributes[d.index].derived != 0 {
		report(c, .Invalid_Value, e.span, "'%s' is derived: it has no base to change", e.name)
		return .Invalid
	}
	c.exprs[id].decl = target
	c.exprs[id].value = Value{id = d.index}
	return .Number
}

// `target.spell_slot[2]`: the index is a fixed number, resolved to one family member.
@(private="package")
check_family_member :: proc(c: ^Compiler, id: Expr_Id, s: ^Scope) -> (Value_Type, bool) {
	e := c.exprs[id]
	member := e.args[0]
	m := c.exprs[member]
	obj := m.args[0]
	was_object := s.member_object
	s.member_object = true
	ot, random := check_expr(c, &obj, s)
	s.member_object = was_object
	c.exprs[member].args[0] = obj
	if ot == .Invalid {
		return .Invalid, false
	}
	if ot != .Entity || c.exprs[obj].kind == .Self {
		report(c, .Type_Mismatch, e.span, "'[index]' picks a resource family member of an entity, e.g. 'target.spell_slot[2]'")
		return .Invalid, false
	}
	target, found, reported := find_member(c, s.module, m.name, m.span)
	if reported {
		return .Invalid, false
	}
	if !found || c.decls[target].kind != .Resource || !c.resources[c.decls[target].index].is_family {
		report(c, .Invalid_Value, m.span, "'%s' is not a resource family", m.name)
		return .Invalid, false
	}
	first := c.decls[target].index
	lo, hi := c.resources[first].member, c.decls[target].family[1]

	index := e.args[1]
	if uses_variables(c, index, s) {
		report(c, .Invalid_Value, expr_span(c, index), "a family index must be a fixed number, not a variable")
		return .Invalid, false
	}
	scope := Scope{module = s.module}
	it, ir := check_expr(c, &index, &scope)
	if it == .Invalid {
		return .Invalid, false
	}
	if it != .Number || ir {
		report(c, .Invalid_Value, expr_span(c, index), "a family index must be a fixed number")
		return .Invalid, false
	}
	v, ok := fold_expr(c, index, expr_span(c, index))
	if !ok {
		return .Invalid, false
	}
	n := number_floor(v.num)
	if v.num.i & 0xFFFF != 0 || n < lo || n > hi {
		report(c, .Invalid_Value, expr_span(c, index), "'%s' has members %d to %d", m.name, lo, hi)
		return .Invalid, false
	}
	c.exprs[member].decl = target
	c.exprs[id].decl = target
	c.exprs[id].value = Value{id = first + u32(n - lo)}
	return .Number, random
}

// Does `id` mention a parameter or local of the proc being checked?
@(private="package")
uses_variables :: proc(c: ^Compiler, id: Expr_Id, s: ^Scope) -> bool {
	e := c.exprs[id]
	if e.kind == .Name && s.visible != nil {
		if _, _, is_local := resolve_local(c, s, e.name); is_local {
			return true
		}
	}
	for a in e.args {
		if uses_variables(c, a, s) {
			return true
		}
	}
	return false
}

// MARK: calls

@(private="package")
check_effect_call :: proc(c: ^Compiler, id: Expr_Id, target: Decl_Id, s: ^Scope) -> (Value_Type, bool) {
	e := c.exprs[id]
	if !s.effect {
		report(c, .Not_Available, e.span, "'%s' is an effect: only effects can call effects", e.name)
		return .Invalid, false
	}
	params := c.decls[target].params
	if len(e.args) != len(params) {
		report(c, .Wrong_Argument_Count, e.span, "'%s' takes %d argument%s, found %d", e.name, len(params), len(params) == 1 ? "" : "s", len(e.args))
		return .Invalid, false
	}
	random := false
	ok := true
	for &arg, i in c.exprs[id].args {
		t, r := check_operand(c, &arg, s, params[i].type)
		random ||= r
		ok &&= t != .Invalid
	}
	c.exprs[id].decl = target
	append(&c.calls, Call_Edge{s.caller, target, e.span})
	return ok ? .Void : .Invalid, random
}

@(private="package")
check_world_builtin :: proc(c: ^Compiler, id: Expr_Id, b: Builtin, s: ^Scope) -> (Value_Type, bool) {
	e := c.exprs[id]
	c.exprs[id].builtin = b
	if b == .Has_Tag || b == .Has_Status || b == .Stacks || b == .Distance || b == .Sees || b == .Has_Ability || b == .Place_Of {
		if s.kind != .Global {
			what := b == .Distance || b == .Sees || b == .Place_Of ? "positions" : (b == .Has_Ability ? "abilities" : "tags or statuses")
			report(c, .Not_Available, e.span, "'%s' cannot be used in attribute, resource or pipeline expressions: they would not be recomputed when %s change", e.name, what)
			return .Invalid, false
		}
	} else if !s.effect {
		report(c, .Not_Available, e.span, "'%s' changes the world: only effects can use it", e.name)
		return .Invalid, false
	}
	switch b {
	case .End_Self:
		if !s.listener {
			report(c, .Not_Available, e.span, "'end_self' is only available in a status's listeners and hooks")
			return .Invalid, false
		}
		if len(e.args) != 0 {
			report(c, .Wrong_Argument_Count, e.span, "'end_self' takes no arguments, found %d", len(e.args))
			return .Invalid, false
		}
		return .Void, false
	case .Destroy:
		if len(e.args) != 1 {
			report(c, .Wrong_Argument_Count, e.span, "'destroy' takes 1 argument, found %d", len(e.args))
			return .Invalid, false
		}
		t, r := check_operand(c, &c.exprs[id].args[0], s, .Entity)
		return t == .Invalid ? .Invalid : .Void, r
	case .Distance, .Sees:
		// distance(a, b [, measure]), sees(a, b [, kind]): entities or places; a content tag.
		if len(e.args) != 2 && len(e.args) != 3 {
			report(c, .Wrong_Argument_Count, e.span, "'%s' takes (a, b) or (a, b, %s), found %d argument%s", e.name,
				b == .Distance ? "measure" : "kind", len(e.args), len(e.args) == 1 ? "" : "s")
			return .Invalid, false
		}
		random, ok := false, true
		for &arg, i in c.exprs[id].args {
			if i == 2 {
				t, r := check_operand(c, &arg, s, .Tag)
				random ||= r
				ok &&= t != .Invalid
				continue
			}
			t, r := check_expr(c, &arg, s)
			random ||= r
			if t != .Invalid && t != .Entity && t != .Place {
				report(c, .Type_Mismatch, expr_span(c, arg), "expected an entity or a place, found %s", type_name(t))
				t = .Invalid
			}
			ok &&= t != .Invalid
		}
		if !ok {
			return .Invalid, random
		}
		return b == .Distance ? .Number : .Bool, random
	case .Place_Of:
		if len(e.args) != 1 {
			report(c, .Wrong_Argument_Count, e.span, "'place_of' takes 1 argument, found %d", len(e.args))
			return .Invalid, false
		}
		t, r := check_operand(c, &c.exprs[id].args[0], s, .Entity)
		return t == .Invalid ? .Invalid : .Place, r
	case .Cue:
		if len(e.args) != 2 && len(e.args) != 3 {
			report(c, .Wrong_Argument_Count, e.span, "'cue' takes (entity, cue) or (entity, cue, value), found %d argument%s", len(e.args), len(e.args) == 1 ? "" : "s")
			return .Invalid, false
		}
		t1, r1 := check_operand(c, &c.exprs[id].args[0], s, .Entity)
		t2, r2 := check_operand(c, &c.exprs[id].args[1], s, .Cue)
		t3, r3 := Value_Type.Number, false
		if len(e.args) == 3 {
			t3, r3 = check_operand(c, &c.exprs[id].args[2], s, .Number)
		}
		return t1 == .Invalid || t2 == .Invalid || t3 == .Invalid ? .Invalid : .Void, r1 || r2 || r3
	case .None, .Min, .Max, .Clamp, .Abs, .Roll, .Dice, .Range, .Floor, .Len, .Has, .Has_Tag, .Set_Base, .Modify, .Set,
	     .Add_Tag, .Remove_Tag, .Has_Status, .Stacks, .Apply_Status, .Remove_Status, .Retry, .Chance, .Pick,
	     .Has_Ability, .Grant_Ability, .Revoke_Ability:
	}
	if b == .Apply_Status || b == .Remove_Status {
		if len(e.args) != 2 && len(e.args) != 3 {
			report(c, .Wrong_Argument_Count, e.span, "'%s' takes (target, Status) or (target, Status, source), found %d argument%s", e.name, len(e.args), len(e.args) == 1 ? "" : "s")
			return .Invalid, false
		}
	} else if len(e.args) != 2 {
		report(c, .Wrong_Argument_Count, e.span, "'%s' takes 2 arguments, found %d", e.name, len(e.args))
		return .Invalid, false
	}
	random := false
	ok := true
	switch b {
	case .Has_Tag, .Add_Tag, .Remove_Tag:
		for &arg, i in c.exprs[id].args {
			if i == 0 && b == .Has_Tag {
				// has_tag(entity, tag) or has_tag(ability, tag)
				t, r := check_expr(c, &arg, s)
				random ||= r
				if t != .Invalid && t != .Entity && t != .Ability {
					report(c, .Type_Mismatch, expr_span(c, arg), "expected an entity or an ability, found %s", type_name(t))
					t = .Invalid
				}
				ok &&= t != .Invalid
				continue
			}
			t, r := check_operand(c, &arg, s, i == 0 ? .Entity : .Tag)
			random ||= r
			ok &&= t != .Invalid
		}
	case .Has_Ability, .Grant_Ability, .Revoke_Ability:
		want := [2]Value_Type{.Entity, .Ability}
		for &arg, i in c.exprs[id].args {
			t, r := check_operand(c, &arg, s, want[i])
			random ||= r
			ok &&= t != .Invalid
		}
	case .Has_Status, .Stacks, .Apply_Status, .Remove_Status:
		want := [3]Value_Type{.Entity, .Status, .Entity}
		for &arg, i in c.exprs[id].args {
			t, r := check_operand(c, &arg, s, want[i])
			random ||= r
			ok &&= t != .Invalid
		}
	case .Set_Base, .Modify, .Set:
		ok = check_place(c, e.args[0], s, b)
		t, r := check_operand(c, &c.exprs[id].args[1], s, .Number)
		random = r
		ok &&= t != .Invalid
	case .None, .Min, .Max, .Clamp, .Abs, .Roll, .Dice, .Range, .Floor, .Len, .Has, .End_Self, .Destroy, .Cue,
	     .Retry, .Chance, .Pick, .Distance, .Sees, .Place_Of:
		unreachable()
	}
	if !ok {
		return .Invalid, random
	}
	#partial switch b {
	case .Has_Tag, .Has_Status, .Has_Ability: return .Bool, random
	case .Stacks:                             return .Number, random
	}
	return .Void, random
}

// The first argument of set_base / modify / set: `entity.attribute` or `entity.resource`.
@(private="file")
check_place :: proc(c: ^Compiler, place: Expr_Id, s: ^Scope, b: Builtin) -> bool {
	p := c.exprs[place]
	member := place
	if p.kind == .Index {
		member = p.args[0]
	}
	if c.exprs[member].kind != .Member {
		report(c, .Invalid_Value, p.span, "'%s' needs an attribute or resource of an entity, e.g. 'target.hp'", BUILTIN_NAMES[b])
		return false
	}
	if p.kind == .Index {
		t, _ := check_family_member(c, place, s)
		if t == .Invalid {
			return false
		}
	} else {
		obj := c.exprs[member].args[0]
		was_object := s.member_object
		s.member_object = true
		ot, _ := check_expr(c, &obj, s)
		s.member_object = was_object
		c.exprs[member].args[0] = obj
		if ot == .Invalid {
			return false
		}
		if ot != .Entity || c.exprs[obj].kind == .Self {
			report(c, .Type_Mismatch, p.span, "'%s' needs an attribute or resource of an entity, e.g. 'target.hp'", BUILTIN_NAMES[b])
			return false
		}
		if check_entity_member(c, place, s, true) == .Invalid {
			return false
		}
	}
	kind := c.decls[c.exprs[place].decl].kind
	switch {
	case b == .Set_Base && kind != .Attribute:
		report(c, .Invalid_Value, p.span, "'set_base' changes an attribute's base; for a resource use 'set'")
		return false
	case b == .Set && kind != .Resource:
		report(c, .Invalid_Value, p.span, "'set' changes a resource; for an attribute use 'set_base'")
		return false
	}
	c.exprs[place].type = .Number
	return true
}

// MARK: recursion

// Effects calling each other must form a DAG: recursion would make stack use unbounded.
@(private="package")
check_effect_recursion :: proc(c: ^Compiler) {
	n := len(c.decls)
	edges := make([][dynamic]Call_Edge, n, c.alloc)
	for e in c.calls {
		if edges[e.caller] == nil {
			edges[e.caller] = make([dynamic]Call_Edge, 0, 4, c.alloc)
		}
		append(&edges[e.caller], e)
	}
	state := make([]u8, n, c.alloc)
	reported := make([]bool, n, c.alloc)
	Frame :: struct { decl: Decl_Id, next: int, span: Span }
	stack := make([dynamic]Frame, 0, 16, c.alloc)
	for start in 1 ..< n {
		if (c.decls[start].kind != .Effect && c.decls[start].kind != .Ability) || state[start] != 0 {
			continue
		}
		append(&stack, Frame{Decl_Id(start), 0, {}})
		state[start] = 1
		for len(stack) > 0 {
			top := &stack[len(stack) - 1]
			out := edges[top.decl]
			if top.next < len(out) {
				edge := out[top.next]
				top.next += 1
				switch state[edge.callee] {
				case 0:
					state[edge.callee] = 1
					append(&stack, Frame{edge.callee, 0, edge.span})
				case 1:
					report_recursion(c, stack[:], edge, reported)
				}
				continue
			}
			state[top.decl] = 2
			pop(&stack)
		}
	}
}

@(private="file")
report_recursion :: proc(c: ^Compiler, stack: []$F, edge: Call_Edge, reported: []bool) {
	start := 0
	for f, i in stack {
		if f.decl == edge.callee {
			start = i
		}
	}
	for f in stack[start:] {
		if reported[f.decl] {
			return
		}
	}
	chain := strings.builder_make(c.alloc)
	for f in stack[start:] {
		reported[f.decl] = true
		strings.write_string(&chain, c.decls[f.decl].name)
		strings.write_string(&chain, " -> ")
	}
	strings.write_string(&chain, c.decls[edge.callee].name)
	kind := c.decls[edge.callee].kind == .Ability ? "ability" : "effect"
	report(c, .Recursion, edge.span, "%s '%s' calls itself: %s (effects and abilities cannot be recursive)", kind, c.decls[edge.callee].name, strings.to_string(chain))
}

/*
`@name(args)`: a native procedure registered by the game (natives.odin). Effects may call any
native; can_use expressions, check bodies and status values only `.Pure` ones; attribute,
resource and pipeline expressions, consts and formulas none. Impure natives count as random.
*/
@(private="package")
check_native_call :: proc(c: ^Compiler, id: Expr_Id, s: ^Scope) -> (Value_Type, bool) {
	e := c.exprs[id]
	sys := c.sys
	nid, found := lookup_native(sys, e.name)
	if !found {
		report(c, .Unknown_Name, e.span, "unknown native procedure '@%s' (the game registers natives with arb.register_native before loading)", e.name)
		return .Invalid, false
	}
	nat := sys.natives[nid]
	pure := .Pure in nat.flags
	switch {
	case s.kind != .Global:
		report(c, .Not_Available, e.span, "'@%s' cannot be used in attribute, resource or pipeline expressions: they would not be recomputed when what it reads changes", e.name)
		return .Invalid, false
	case s.effect:
	case s.pure_natives && !pure:
		report(c, .Not_Available, e.span, "'@%s' is not registered as .Pure: only pure natives (no changes, no draws) can be used here", e.name)
		return .Invalid, false
	case !s.pure_natives:
		report(c, .Not_Available, e.span, "natives cannot be used in consts and formulas: '@%s'", e.name)
		return .Invalid, false
	}
	for n, i in arg_names_of(c, e.arg_names) {
		if n != "" {
			report(c, .Invalid_Value, expr_span(c, e.args[i]), "'@%s' takes its arguments in order: named arguments ('%s = ...') are only for ability targets", e.name, n)
			return .Invalid, false
		}
	}
	if len(e.args) != int(nat.n_params) {
		report(c, .Wrong_Argument_Count, e.span, "'@%s' takes %d argument%s, found %d", e.name, nat.n_params, nat.n_params == 1 ? "" : "s", len(e.args))
		return .Invalid, false
	}
	random := !pure
	ok := true
	for &arg, i in c.exprs[id].args {
		t, r := check_operand(c, &arg, s, nat.params[i])
		random ||= r
		ok &&= t != .Invalid
	}
	c.exprs[id].value = Value{id = u32(nid)}
	if !ok {
		return .Invalid, random
	}
	return nat.result, random
}

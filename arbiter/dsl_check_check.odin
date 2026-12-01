#+vet unused shadowing style explicit-allocators
package arbiter

import "core:strings"

/*
Checks: generic, interceptable decisions.

	Attack_Roll :: check<attacker, defender?>(bonus) [advantage, disadvantage, edge] -> (natural, total, margin) {
	    natural := advantage > 0 ? max(d20, d20) : d20
	    total   := natural + bonus + edge
	    margin  := total - defender.armor
	    #Crit [natural == 20]
	    #Hit  [margin >= 0]
	    #Miss
	}

	Attack_Roll<caster, target>(5) { #Crit: ... #Hit: ... }
	Attack_Roll<caster, target>(5) [advantage = 1]        // starting values of adjustable ones
	r := Attack_Roll<caster, target>(5)      // r (the outcome), r.margin; r == #Hit

- `<actor, opponent?>`: who is involved, named by the check (`?`: the caller may leave the
  opponent out; no second name: there is none). `(given) [adjustable]`: values the caller
  passes, and values listeners adjust (0 at the start unless the caller gives them in brackets).
  Types default to Number. `-> (results)`: locals of the body that callers and listeners read.
- A check is also an event named like it. Its payload: actor, opponent, the given values, the
  adjustable ones, the results and the outcome. Listeners use the phases `before` (adjustable
  values writable), `decided` (those and `ev.outcome`, `retry()`), and `after` (read-only).
- The body reads its names, may read the world and draw randomness, changes nothing, and does
  not return. The `#Outcome [condition]` lines end it; the last outcome has no condition. Inside the body, results and the outcome are hidden
  registers (`$result.<name>`, `$outcome`), so a local and a result share its name.
- Outcomes are written `#Crit` and typed per check: `#Crit` resolves against the check it meets.
*/

@(private="package")
Check_Info :: struct {
	decl:     Decl_Id,
	event:    u32, // its event, in c.events
	factors:  [dynamic]string,
	results:  [dynamic]string,
	outcomes: [dynamic]string,
	body_ok:  bool,
}

// Fields of a check's payload before its factors: actor, opponent.
@(private="package")
CHECK_FIXED :: 2

@(private="package")
reserve_checks :: proc(c: ^Compiler) {
	for i in 1 ..< len(c.decls) {
		d := c.decls[i]
		if d.kind != .Check {
			continue
		}
		if len(c.checks) >= int(max(u16)) || len(c.events) >= int(max(u16)) {
			report(c, .Too_Many_Definitions, d.name_span, "too many checks (at most %d)", int(max(u16)) - 1)
			continue
		}
		info := Check_Info{decl = Decl_Id(i), event = u32(len(c.events))}
		info.factors = make([dynamic]string, 0, 4, c.alloc)
		info.results = make([dynamic]string, 0, 4, c.alloc)
		info.outcomes = make([dynamic]string, 0, 4, c.alloc)
		// Results and outcomes are declared syntactically: collect them now, so the event exists
		// before anything is checked.
		for f in d.factors {
			append(&info.factors, f.name)
		}
		for sid in d.body {
			st := c.stmts[sid]
			#partial switch st.kind {
			case .Results:
				for f in st.fields { append(&info.results, f.name) }
			case .Outcomes:
				for f in st.fields { append(&info.outcomes, f.name) }
			}
		}
		check_index := u32(len(c.checks))
		c.decls[i].index = check_index

		ev := Event_Info{decl = Decl_Id(i), check = check_index}
		ev.fields = make([dynamic]Event_Field_Info, 0, 8, c.alloc)
		ev.priorities = make([dynamic]i64, 0, 2, c.alloc)
		append(&ev.fields, Event_Field_Info{name = d.actor.name, type = .Entity, span = d.actor.span})
		opponent := d.opponent.name != "" ? d.opponent.name : "$opponent" // no opponent: a hidden slot
		append(&ev.fields, Event_Field_Info{name = opponent, type = .Entity, span = d.opponent.span})
		for p in d.params {
			append(&ev.fields, Event_Field_Info{name = p.name, type = p.type, span = p.span})
		}
		for f in d.factors {
			append(&ev.fields, Event_Field_Info{name = f.name, type = f.type, phases = {.Before, .Decided}, span = f.span})
		}
		for r in info.results {
			append(&ev.fields, Event_Field_Info{name = r, type = .Number})
		}
		append(&ev.fields, Event_Field_Info{name = "outcome", type = .Outcome, check = check_index, phases = {.Decided}})
		ev.checked = true
		append(&c.events, ev)
		append(&c.checks, info)
	}
}

// The payload slot of field `name` in check `ci`'s event (-1: none).
@(private="package")
check_field :: proc(c: ^Compiler, ci: u32, name: string) -> int {
	for f, i in c.events[c.checks[ci].event].fields {
		if f.name == name {
			return i
		}
	}
	return -1
}

@(private="package")
check_check_decl :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	ci := d.index
	if ci == 0 {
		return
	}
	info := &c.checks[ci]
	fields := c.events[info.event].fields
	if len(fields) + 1 > MAX_EVENT_FIELDS {
		report(c, .Too_Many_Definitions, d.name_span, "check '%s' has %d parameters, factors and results (at most %d in all)", d.name, len(fields) - 3, MAX_EVENT_FIELDS - 3)
		return
	}
	// Every name once: participants, given, adjustable; outcomes among themselves.
	seen := make(map[string]bool, 16, c.alloc)
	names := make([dynamic]Param, 0, 8, c.alloc)
	append(&names, d.actor)
	if d.opponent.name != "" {
		append(&names, d.opponent)
	}
	append(&names, ..d.params)
	append(&names, ..d.factors)
	for n in names {
		if n.name == "outcome" {
			report(c, .Duplicate_Declaration, n.span, "%s", "'outcome' is built into every check: choose another name")
			return
		}
		if n.name in seen {
			report(c, .Duplicate_Declaration, n.span, "'%s' is declared twice in check '%s'", n.name, d.name)
			return
		}
		seen[n.name] = true
	}
	for f in d.factors {
		if f.type != .Number {
			report(c, .Invalid_Value, f.type_span, "adjustable values are Numbers ('%s')", f.name)
			return
		}
	}
	for sid in d.body {
		if st := c.stmts[sid]; st.kind == .Outcomes {
			key := strings.concatenate({"#", st.fields[0].name}, c.alloc)
			if key in seen {
				report(c, .Duplicate_Declaration, st.fields[0].span, "outcome '#%s' is declared twice", st.fields[0].name)
				return
			}
			seen[key] = true
		}
	}

	// The body's variables: the payload, in order (results and the outcome hidden).
	vars := vars_take(c)
	defer vars_give(c, vars)
	visible := make([dynamic]u8, 0, 16, c.alloc)
	for f, i in fields {
		name := f.name
		readonly := true
		why := ""
		switch {
		case i >= len(fields) - 1:
			name = "$outcome"
		case i >= len(fields) - 1 - len(info.results):
			name = strings.concatenate({"$result.", f.name}, c.alloc)
		case i >= CHECK_FIXED + len(d.params):
			why = "an adjustable value is changed by listeners (before or decided), not by the check"
		case i >= CHECK_FIXED:
			readonly = false // given values are ordinary variables
		case:
			why = "it is a participant of the check"
		}
		append(&vars, Var_Info{name = name, type = f.type, readonly = readonly, why = why, check = f.check, span = f.span})
		append(&visible, u8(i))
	}
	scope := Scope{module = d.module, vars = &vars, visible = &visible, caller = id, in_check = true, pure_natives = true, dollar_alias = d.actor.name}

	// Statements, then the results (the header's `-> (...)`), then the `#Outcome` lines.
	outcomes := make([dynamic]Stmt_Id, 0, 4, c.alloc)
	for sid in d.body {
		st := c.stmts[sid]
		switch st.kind {
		case .Results:
			check_results(c, sid, &scope, info)
		case .Outcomes:
			append(&outcomes, sid)
		case .Factors, .Invalid, .Local, .Assign, .If, .Switch, .For, .Return, .Expr, .Emit:
			if len(outcomes) > 0 {
				report(c, .Invalid_Value, st.span, "%s", "the outcome lines end a check: statements come before them")
				continue
			}
			check_one_stmt(c, sid, &scope)
		}
	}
	if len(outcomes) == 0 {
		report(c, .Missing_Field, d.name_span, "check '%s' needs its outcomes: '#Hit [total >= vs]', ..., then '#Miss'", d.name)
	} else {
		check_outcomes(c, outcomes[:], &scope)
	}
	if len(vars) > MAX_VARS {
		report(c, .Expression_Too_Complex, d.name_span, "check '%s' has too many locals (at most %d)", d.name, MAX_VARS)
	}
	c.decls[id].var_count = len(vars)
	c.decls[id].type = .Outcome
	c.decls[id].state = .Resolved
	info.body_ok = true
}

// `-> (natural, total)`: the locals exposed as results.
@(private="file")
check_results :: proc(c: ^Compiler, sid: Stmt_Id, s: ^Scope, info: ^Check_Info) {
	for &f in c.stmts[sid].fields {
		if _, found := find_var(s, f.name); !found {
			report(c, .Unknown_Name, f.span, "result '%s' is not a local of the check: compute it first ('%s := ...')", f.name, f.name)
			continue
		}
		region_append(&c.exprs, Expr{kind = .Name, name = f.name, span = f.span, depth = 1})
		f.expr = Expr_Id(len(c.exprs) - 1)
		check_operand(c, &f.expr, s, .Number)
	}
}

// `#Crit [natural == 20]`, ..., `#Miss`: the last one has no condition.
@(private="file")
check_outcomes :: proc(c: ^Compiler, lines: []Stmt_Id, s: ^Scope) {
	for sid, i in lines {
		f := &c.stmts[sid].fields[0]
		last := i == len(lines) - 1
		switch {
		case last && f.expr != 0:
			report(c, .Invalid_Value, f.span, "the last outcome ('#%s') has no condition: it is what happens otherwise", f.name)
		case !last && f.expr == 0:
			report(c, .Invalid_Value, f.span, "outcome '#%s' needs a condition, '[...]' (only the last one has none)", f.name)
		case f.expr != 0:
			check_operand(c, &f.expr, s, .Bool)
		}
	}
}

// `Name<actor, opponent>(args)`: the outcome (and, bound to a local, the results).
@(private="package")
check_check_expr :: proc(c: ^Compiler, id: Expr_Id, s: ^Scope) -> (Value_Type, bool) {
	e := c.exprs[id]
	target, found := c.modules[s.module].decls[e.name]
	if !s.effect {
		what := found && c.decls[target].kind == .Ability ? "abilities are used" : "checks run"
		report(c, .Not_Available, e.span, "%s in effects, abilities' resolve and listeners (they change the world and run listeners)", what)
		return .Invalid, false
	}
	if found && c.decls[target].kind == .Ability {
		return check_use_expr(c, id, s, target)
	}
	if !found || c.decls[target].kind != .Check {
		best, dist := closest_decl(c, e.name, s.module, {.Check, .Ability})
		if dist <= max(1, len(e.name) / 3) {
			report(c, .Unknown_Name, e.span, "unknown check '%s'; did you mean '%s'?", e.name, best)
		} else {
			report(c, .Unknown_Name, e.span, "unknown check '%s'", e.name)
		}
		return .Invalid, false
	}
	d := c.decls[target]
	switch {
	case d.opponent.name == "" && e.args[1] != 0:
		report(c, .Wrong_Argument_Count, e.span, "'%s' has no opponent: '%s<%s>(...)'", e.name, e.name, d.actor.name)
		return .Invalid, false
	case d.opponent.name != "" && !d.opponent_optional && e.args[1] == 0:
		report(c, .Wrong_Argument_Count, e.span, "'%s' needs its %s too: '%s<%s, %s>(...)'", e.name, d.opponent.name, e.name, d.actor.name, d.opponent.name)
		return .Invalid, false
	}
	params := d.params
	given := int(e.split) - CHECK_FIXED
	if given != len(params) {
		report(c, .Wrong_Argument_Count, e.span, "'%s' takes %d argument%s, found %d", e.name, len(params), len(params) == 1 ? "" : "s", given)
		return .Invalid, false
	}
	if !place_factors(c, id, d) {
		return .Invalid, false
	}
	ok := true
	for &arg, i in c.exprs[id].args {
		if arg == 0 {
			continue // no opponent
		}
		want := Value_Type.Number // the starting value of an adjustable one
		switch {
		case i < CHECK_FIXED:            want = .Entity
		case i < int(c.exprs[id].split): want = params[i - CHECK_FIXED].type
		}
		t, _ := check_operand(c, &arg, s, want)
		ok &&= t != .Invalid
	}
	c.exprs[id].decl = target
	c.exprs[id].check = c.decls[target].index
	return ok ? .Outcome : .Invalid, true
}

// `Attack_Roll<a, b>(5) [advantage = 1]`: the starting values of adjustable ones, in order or
// named. Rewrites the arguments in payload order (participants, given, then every adjustable
// value, 0 where it starts at 0), so codegen loads them as they are.
@(private="file")
place_factors :: proc(c: ^Compiler, id: Expr_Id, d: Decl) -> bool {
	e := c.exprs[id]
	split := int(e.split)
	if split == len(e.args) {
		return true
	}
	out := make([]Expr_Id, split + len(d.factors), c.alloc)
	copy(out, e.args[:split])
	set := make([]bool, len(d.factors), c.alloc)
	for arg, k in e.args[split:] {
		name := e.arg_names != 0 ? arg_names_of(c, e.arg_names)[split + k] : ""
		span := expr_span(c, arg)
		slot := k
		if name != "" {
			slot = -1
			for f, j in d.factors {
				if f.name == name {
					slot = j
				}
			}
			if slot < 0 {
				report(c, .Unknown_Name, span, "'%s' has no adjustable value '%s'%s", e.name, name, factor_list(c, d))
				return false
			}
		} else if slot >= len(d.factors) {
			report(c, .Wrong_Argument_Count, span, "'%s' has %d adjustable value%s%s", e.name, len(d.factors), len(d.factors) == 1 ? "" : "s", factor_list(c, d))
			return false
		}
		if set[slot] {
			report(c, .Duplicate_Field, span, "'%s' is given twice", d.factors[slot].name)
			return false
		}
		set[slot] = true
		out[split + slot] = arg
	}
	c.exprs[id].args = out
	c.exprs[id].arg_names = 0
	return true
}

@(private="file")
factor_list :: proc(c: ^Compiler, d: Decl) -> string {
	if len(d.factors) == 0 {
		return " (it has none)"
	}
	b := strings.builder_make(c.alloc)
	strings.write_string(&b, " (")
	for f, i in d.factors {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, f.name)
	}
	strings.write_string(&b, ")")
	return strings.to_string(b)
}

// `Rebuke_Strike<owner, ev.source>()`: using an ability. The participants are the caster and the
// target: an entity (single, multi), a list (multi), a place (place targets, areas), none for
// `self`.
@(private="file")
check_use_expr :: proc(c: ^Compiler, id: Expr_Id, s: ^Scope, target: Decl_Id) -> (Value_Type, bool) {
	e := c.exprs[id]
	d := c.decls[target]
	kind := c.abilities[d.index].def.target
	switch {
	case kind == .Self && e.args[1] != 0:
		report(c, .Wrong_Argument_Count, e.span, "'%s' targets its caster: '%s<caster>(...)'", e.name, e.name)
		return .Invalid, false
	case kind != .Self && e.args[1] == 0:
		report(c, .Wrong_Argument_Count, e.span, "'%s' needs a target too: '%s<caster, target>(...)'", e.name, e.name)
		return .Invalid, false
	}
	if int(e.split) != len(e.args) {
		report(c, .Wrong_Argument_Count, expr_span(c, e.args[e.split]), "'%s' is an ability: it has no adjustable values ('[...]')", e.name)
		return .Invalid, false
	}
	if len(e.args) - CHECK_FIXED != len(d.params) {
		report(c, .Wrong_Argument_Count, e.span, "'%s' takes %d argument%s, found %d", e.name, len(d.params), len(d.params) == 1 ? "" : "s", len(e.args) - CHECK_FIXED)
		return .Invalid, false
	}
	ok := true
	for &arg, i in c.exprs[id].args {
		switch {
		case arg == 0:
		case i == 1 && kind == .Multi:
			t, _ := check_expr(c, &arg, s)
			if t != .Invalid && t != .Entity && t != .List {
				report(c, .Type_Mismatch, expr_span(c, arg), "expected an entity or a list of entities, found %s", type_name(t))
				t = .Invalid
			}
			ok &&= t != .Invalid
		case i == 1 && (kind == .Place || kind == .Area):
			t, _ := check_operand(c, &arg, s, .Place) // `Ability<caster, place>()`
			ok &&= t != .Invalid
		case:
			want := i < CHECK_FIXED ? Value_Type.Entity : d.params[i - CHECK_FIXED].type
			t, _ := check_operand(c, &arg, s, want)
			ok &&= t != .Invalid
		}
	}
	c.exprs[id].decl = target
	append(&c.calls, Call_Edge{s.caller, target, e.span})
	return ok ? .Void : .Invalid, true
}

// `#Crit` where an outcome of check `ci` is expected: a literal of that outcome.
@(private="package")
resolve_outcome :: proc(c: ^Compiler, id: Expr_Id, ci: u32) -> bool {
	e := c.exprs[id]
	info := c.checks[ci]
	if e.op != .Hash {
		report(c, .Invalid_Value, e.span, "outcomes are written with '#': '#%s'", e.name)
		return false
	}
	for o, i in info.outcomes {
		if o == e.name {
			c.exprs[id] = Expr{kind = .Literal, type = .Outcome, check = ci, value = Value{id = u32(i + 1)}, span = e.span, depth = 1}
			return true
		}
	}
	b := strings.builder_make(c.alloc)
	for o, i in info.outcomes {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, "#")
		strings.write_string(&b, o)
	}
	report(c, .Unknown_Name, e.span, "'%s' has no outcome '#%s' (outcomes: %s)", c.decls[info.decl].name, e.name, strings.to_string(b))
	return false
}

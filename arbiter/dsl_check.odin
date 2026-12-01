#+vet unused shadowing style explicit-allocators
package arbiter

import "core:strings"

/*
Type rules (P1):

- Literals: `1.5` Number, `true` Bool, `2d6` Dice.
- A Dice operand used where a Number is expected is rolled (an implicit `roll`).
- `+ - * /`, unary `-`, `< <= > >=`: Numbers. `== !=`: two Numbers or two Bools.
- `&& || !`, ternary condition: Bools. Ternary branches: the same type (Dice + Number → Number).
- Builtins: `min(n, n, ...)`, `max(n, n, ...)`, `clamp(x, lo, hi)`, `abs(n)`, `roll(d)`, `dice(count, sides)`,
  `range(lo, hi)` (random whole number, both ends inclusive).
- `const` expressions must not roll dice and are folded at load. A `const` may still hold a Dice
  value (`Hit_Die :: const 1d8`): only rolling makes an expression random.
- A `formula` is a named expression evaluated at each use; dice roll every time.
*/

// Where an expression is checked: decides which names exist (`self`, `base`, buckets, `index`).
@(private="package")
Scope_Kind :: enum u8 {
	Global,    // const and formula bodies, template values
	Pipeline,  // a pipeline's `result`: `base`, its buckets, has()
	Attribute, // an attribute's `derived`, `min`, `max`: `self.<attribute>`
	Resource,  // a resource's `max`: `self.<attribute>`, and `index` in families
}

@(private="package")
Scope :: struct {
	module:    u16,
	kind:      Scope_Kind,
	pipeline:  u32,  // .Pipeline: index in c.pipelines
	family:    bool, // .Resource: `index` is available
	attr_deps: ^[dynamic]u32, // collects the attributes read through `self.<name>`

	// Effect and block formula bodies:
	vars:    ^[dynamic]Var_Info, // parameters and locals; a variable's id is its index
	visible: ^[dynamic]u8,       // ids of the variables in scope, innermost last
	effect:  bool,               // effect statements are allowed (effects only)
	pure_natives: bool,          // `.Pure` natives are allowed (can_use expressions, checks, status values)
	returns: ^Value_Type,        // block formula: the type returned so far (.Invalid: none yet)
	caller:  Decl_Id,            // the effect being checked, for call edges
	listener:   bool,            // a listener or hook: end_self() is available (instance: var 3)
	owner_is_self: bool,         // a live modifier: `owner` means `self` (the owner's attributes)
	dollar_alias:  string,       // what `$x` reads instead of `owner.x` (abilities: "caster")
	member_object: bool,         // checking the object of `x.name`: a bare `self` is allowed
	in_check:      bool,         // a check's body: no `return`; `results` and `outcomes` end it
	decided:       bool,         // a check's decided-listener: retry() is available
	event:      u32,             // the event of the listener or innermost emit body (`ev`)
	emit_depth: int,             // inside emit bodies: `return` is not allowed
}

// Variable lists of the declarations being checked: taken from a pool and given back, since
// they die with their declaration (nested checks take lists of their own).
@(private="package")
vars_take :: proc(c: ^Compiler) -> [dynamic]Var_Info {
	if len(c.var_pool) > 0 {
		v := pop(&c.var_pool)
		clear(&v)
		return v
	}
	return make([dynamic]Var_Info, 0, 16, c.alloc)
}

@(private="package")
vars_give :: proc(c: ^Compiler, v: [dynamic]Var_Info) {
	if c.var_pool.allocator.procedure == nil {
		c.var_pool = make([dynamic][dynamic]Var_Info, 0, 16, c.alloc)
	}
	append(&c.var_pool, v)
}

@(private="package")
Var_Info :: struct {
	name:     string,
	type:     Value_Type,
	readonly: bool,   // loop variables, event fields
	why:      string, // why it is read-only, for the error
	check:    u32,    // type .Outcome: the check
	span:     Span,
}

@(private="package")
check_all :: proc(c: ^Compiler) {
	// Tags and pipelines first: everything else refers to them by name.
	reserve_statuses(c)
	reserve_events(c)
	reserve_areas(c)
	reserve_clocks(c)
	reserve_abilities(c)
	reserve_checks(c)
	for i in 1 ..< len(c.decls) {
		if c.decls[i].kind == .Event {
			check_event(c, Decl_Id(i))
		}
	}
	for i in 1 ..< len(c.decls) {
		#partial switch c.decls[i].kind {
		case .Tag:      check_tag(c, Decl_Id(i))
		case .Cue:      check_cue_decl(c, Decl_Id(i))
		case .Pipeline: check_pipeline(c, Decl_Id(i))
		}
	}
	for i in 1 ..< len(c.decls) {
		#partial switch c.decls[i].kind {
		case .Const, .Formula: check_decl(c, Decl_Id(i))
		case .Attribute:       check_attribute(c, Decl_Id(i))
		case .Resource:        check_resource(c, Decl_Id(i))
		}
	}
	// Statuses after attributes (their modifiers name attributes and buckets).
	for i in 1 ..< len(c.decls) {
		#partial switch c.decls[i].kind {
		case .Status:     check_status(c, Decl_Id(i))
		case .Effect:     check_effect(c, Decl_Id(i))
		case .Ability:    check_ability(c, Decl_Id(i))
		case .Check:      check_check_decl(c, Decl_Id(i))
		}
	}
	check_effect_recursion(c)
	check_status_anchors(c)
	// Templates last: they set attributes and resources.
	for i in 1 ..< len(c.decls) {
		if c.decls[i].kind == .Template {
			check_template(c, Decl_Id(i))
		}
	}
	if c.errors == 0 {
		analyze_attribute_dependencies(c)
	}
}

@(private="package")
check_decl :: proc(c: ^Compiler, id: Decl_Id) {
	if c.decls[id].state != .Unresolved {
		return
	}
	c.decls[id].state = .Resolving
	append(&c.resolving, id)

	expr := c.decls[id].expr
	type: Value_Type
	random: bool
	if c.decls[id].has_body {
		type, random = check_block_formula(c, id)
	} else {
		scope := Scope{module = c.decls[id].module}
		type, random = check_expr(c, &expr, &scope)
	}

	d := &c.decls[id]
	d.expr = expr
	d.type = type
	d.random = random
	if d.kind == .Formula && type == .Dice && !d.has_body {
		warn_formula_returns_dice(c, id)
	}
	if d.kind == .Const && type != .Invalid {
		if random {
			report(c, .Not_Constant, d.name_span, "const '%s' is random (it rolls dice or uses 'range'); use 'formula' for values that change on every use", d.name)
			d.type = .Invalid
		} else if value, ok := fold_expr(c, c.decls[id].expr, c.decls[id].name_span); ok {
			c.decls[id].value = value
		} else {
			c.decls[id].type = .Invalid
		}
	}

	pop(&c.resolving)
	c.decls[id].state = .Resolved
}

// Checks `id^`, which may be replaced (an implicit roll wraps it). Returns its type and
// whether evaluating it rolls dice. `.Invalid` means an error was already reported.
@(private="package")
check_expr :: proc(c: ^Compiler, id: ^Expr_Id, s: ^Scope) -> (type: Value_Type, random: bool) {
	e := c.exprs[id^]
	// References to other declarations recurse too: bound the total depth.
	if c.check_depth >= MAX_COMPILE_RECURSION {
		if !c.check_too_deep {
			report(c, .Expression_Too_Complex, e.span, "definitions reference each other too deeply (more than %d levels)", MAX_COMPILE_RECURSION)
		}
		c.check_too_deep = true
		return .Invalid, false
	}
	c.check_depth += 1
	defer c.check_depth -= 1
	switch e.kind {
	case .Invalid:
		return .Invalid, false

	case .Literal:
		return e.type, false

	case .Roll:
		return .Number, true

	case .Name:
		if e.op == .Dollar && s.dollar_alias != "" {
			c.exprs[id^].name = s.dollar_alias // `$level` in an ability is `caster.level`
			e.name = s.dollar_alias
		}
		if local, index, is_local := resolve_local(c, s, e.name); is_local {
			c.exprs[id^].local = local
			c.exprs[id^].local_index = index
			switch local {
			case .Var:
				type = s.vars[index].type
				c.exprs[id^].check = s.vars[index].check
			case .Base, .Bucket, .Index: type = .Number
			case .None:
			}
			break
		}
		target, found := c.modules[s.module].decls[e.name]
		if found && c.decls[target].kind == .Tag {
			c.exprs[id^].decl = target
			c.exprs[id^].value = Value{tag = Tag_Id(c.decls[target].index)}
			type = .Tag
			break
		}
		if found && c.decls[target].kind == .Status {
			c.exprs[id^].decl = target
			c.exprs[id^].value = Value{id = c.decls[target].index}
			type = .Status
			break
		}
		if found && c.decls[target].kind == .Cue {
			c.exprs[id^].decl = target
			c.exprs[id^].value = Value{id = c.decls[target].index}
			type = .Cue
			break
		}
		if found && c.decls[target].kind == .Ability {
			c.exprs[id^].decl = target
			c.exprs[id^].value = Value{id = c.decls[target].index}
			type = .Ability
			break
		}
		if found && c.decls[target].kind == .Resource && s.kind == .Global {
			if c.resources[c.decls[target].index].is_family {
				report(c, .Invalid_Value, e.span, "'%s' is a resource family: it cannot be used as a value", e.name)
				return .Invalid, false
			}
			c.exprs[id^].decl = target
			c.exprs[id^].value = Value{id = c.decls[target].index}
			type = .Resource
			break
		}
		if found && c.decls[target].kind == .Effect {
			report(c, .Not_Callable, e.span, "'%s' is an effect: call it as a statement, e.g. '%s(...)'", e.name, e.name)
			return .Invalid, false
		}
		if found && c.decls[target].kind != .Const && c.decls[target].kind != .Formula {
			report_not_a_value(c, e.span, target, s)
			return .Invalid, false
		}
		if !found {
			if e.name == "base" {
				report(c, .Not_Available, e.span, "'base' is only available in a pipeline's result")
				return .Invalid, false
			}
			if e.name == "owner" && s.owner_is_self {
				c.exprs[id^].kind = .Self
				return check_expr(c, id, s)
			}
			if e.op == .Dollar {
				report(c, .Not_Available, e.span, "%s", "'$name' reads the owner of a status ('$hp' is 'owner.hp') or the caster of an ability: it is not available here")
				return .Invalid, false
			}
			if (e.name == "owner" || e.name == "source" || e.name == "stacks") && s.kind == .Attribute {
				report(c, .Not_Available, e.span, "'%s' is not available here: a live modifier reads only its owner's attributes, e.g. 'owner.armor'", e.name)
				return .Invalid, false
			}
			if e.name == "index" {
				report(c, .Not_Available, e.span, "%s", "'index' is only available in the max of a resource family, e.g. 'slot :: resource[1..9] { max = index }'")
				return .Invalid, false
			}
			if e.name == "ev" {
				report(c, .Not_Available, e.span, "'ev' is only available in listeners and emit bodies, as 'ev.<field>'")
				return .Invalid, false
			}
			if builtin_from_name(e.name) != .None {
				report(c, .Not_Callable, e.span, "'%s' is a builtin procedure: call it, e.g. '%s(...)'", e.name, e.name)
			} else {
				report_unknown_name(c, e.span, e.name, s.module, false)
			}
			return .Invalid, false
		}
		if c.decls[target].state == .Resolving {
			report_cycle(c, e.span, target)
			return .Invalid, false
		}
		check_decl(c, target)
		t := c.decls[target]
		c.exprs[id^].decl = target
		type, random = t.type, t.random

	case .Unary:
		arg := e.args[0]
		if e.op == .Minus {
			type, random = check_operand(c, &arg, s, .Number)
		} else {
			type, random = check_operand(c, &arg, s, .Bool)
		}
		c.exprs[id^].args[0] = arg

	case .Binary:
		lhs, rhs := e.args[0], e.args[1]
		#partial switch e.op {
		case .Plus, .Minus, .Star, .Slash, .Lt, .Lt_Eq, .Gt, .Gt_Eq:
			if is_relational(e.op) && is_relational(c.exprs[lhs].op) && c.exprs[lhs].kind == .Binary {
				report(c, .Type_Mismatch, e.span, "comparisons cannot be chained: write 'a < b && b < c'")
				return .Invalid, false
			}
			lt, lr := check_operand(c, &lhs, s, .Number)
			rt, rr := check_operand(c, &rhs, s, .Number)
			random = lr || rr
			type = .Invalid
			if lt != .Invalid && rt != .Invalid {
				type = .Number
				#partial switch e.op {
				case .Lt, .Lt_Eq, .Gt, .Gt_Eq: type = .Bool
				}
			}
		case .And_And, .Or_Or:
			lt, lr := check_operand(c, &lhs, s, .Bool)
			rt, rr := check_operand(c, &rhs, s, .Bool)
			random = lr || rr
			type = lt != .Invalid && rt != .Invalid ? .Bool : .Invalid
		case .Eq_Eq, .Not_Eq:
			if (c.exprs[lhs].kind == .Enum) != (c.exprs[rhs].kind == .Enum) {
				return check_outcome_compare(c, id^, s) // `c == .Crit`
			}
			lt, lr := check_expr(c, &lhs, s)
			rt, rr := check_expr(c, &rhs, s)
			if lt == .Dice {
				lt, lr = .Number, true
				lhs = wrap_roll(c, lhs)
			}
			if rt == .Dice {
				rt, rr = .Number, true
				rhs = wrap_roll(c, rhs)
			}
			random = lr || rr
			type = .Invalid
			if lt != .Invalid && rt != .Invalid {
				switch {
				case lt != rt:
					report(c, .Type_Mismatch, e.span, "cannot compare %s with %s", type_name(lt), type_name(rt))
				case lt == .String:
					report(c, .Type_Mismatch, e.span, "%s", "strings cannot be compared: they only go to native procedures")
				case lt == .Outcome && c.exprs[lhs].check != c.exprs[rhs].check:
					report(c, .Type_Mismatch, e.span, "%s", "these are outcomes of different checks")
				case:
					type = .Bool
				}
			}
		}
		c.exprs[id^].args[0] = lhs
		c.exprs[id^].args[1] = rhs

	case .Ternary:
		cond, a, b := e.args[0], e.args[1], e.args[2]
		ct, cr := check_operand(c, &cond, s, .Bool)
		at, ar := check_expr(c, &a, s)
		bt, br := check_expr(c, &b, s)
		if at != bt && at == .Dice && bt == .Number {
			at, ar = .Number, true
			a = wrap_roll(c, a)
		}
		if at != bt && bt == .Dice && at == .Number {
			bt, br = .Number, true
			b = wrap_roll(c, b)
		}
		random = cr || ar || br
		type = .Invalid
		if ct != .Invalid && at != .Invalid && bt != .Invalid {
			if at != bt {
				report(c, .Type_Mismatch, e.span, "both branches must have the same type, found %s and %s", type_name(at), type_name(bt))
			} else {
				type = at
			}
		}
		c.exprs[id^].args[0] = cond
		c.exprs[id^].args[1] = a
		c.exprs[id^].args[2] = b

	case .Call:
		type, random = check_call(c, id^, s)

	case .Check:
		type, random = check_check_expr(c, id^, s)

	case .Self:
		if s.kind != .Attribute && s.kind != .Resource {
			report(c, .Not_Available, e.span, "'self' is only available in attribute and resource expressions")
			return .Invalid, false
		}
		if !s.member_object {
			name := e.name == "owner" ? "owner" : "self"
			report(c, .Invalid_Value, e.span, "'%s' only reads attributes here, e.g. '%s.armor'", name, name)
			return .Invalid, false
		}
		type = .Entity

	case .Member:
		obj := e.args[0]
		// `ev.amount`, `c.total`: a payload variable (listener, emit body) or a bound check's result.
		if o := c.exprs[obj]; o.kind == .Name && s.visible != nil {
			if v, found := find_var(s, fmt_scratch(c, "%s.%s", o.name, e.name)); found {
				c.exprs[id^] = Expr{kind = .Name, local = .Var, local_index = v, type = s.vars[v].type, check = s.vars[v].check, span = e.span, depth = 1}
				return s.vars[v].type, false
			}
		}
		if o := c.exprs[obj]; o.kind == .Name && o.name == "ev" && s.visible != nil {
			if s.event != 0 {
				report_no_field(c, e.span, s.event, e.name)
				return .Invalid, false
			}
		}
		was_object := s.member_object
		s.member_object = true
		ot, or_ := check_expr(c, &obj, s)
		s.member_object = was_object
		c.exprs[id^].args[0] = obj
		if ot == .Invalid {
			return .Invalid, false
		}
		if ot == .Tag {
			return check_tag_member(c, id^, s)
		}
		if ot == .Cue {
			return check_cue_member(c, id^, s)
		}
		if ot == .Entity && c.exprs[obj].kind != .Self {
			// target.armor, target.hp: reads of an entity parameter or variable (effects).
			type = check_entity_member(c, id^, s, false)
			random = or_
			break
		}
		if ot != .Entity {
			report(c, .Type_Mismatch, e.span, "'.%s' needs an entity on the left (e.g. 'self.%s'), found %s", e.name, e.name, type_name(ot))
			return .Invalid, false
		}
		target, found, reported := find_member(c, s.module, e.name, e.span)
		if reported {
			return .Invalid, false
		}
		if !found || c.decls[target].kind != .Attribute {
			if found && c.decls[target].kind == .Resource {
				report(c, .Not_Available, e.span, "resource '%s' cannot be read here: attribute and resource expressions only read attributes", e.name)
			} else {
				report_unknown_member(c, e.span, e.name, s.module)
			}
			return .Invalid, false
		}
		c.exprs[id^].decl = target
		if s.attr_deps != nil {
			append(s.attr_deps, u32(target))
		}
		type = .Number

	case .Index:
		type, random = check_family_member(c, id^, s)

	case .Enum:
		if e.op == .Hash {
			report(c, .Invalid_Value, e.span, "'#%s' is an outcome: compare it with a check's outcome ('r == #%s') or use it in an outcome block", e.name, e.name)
		} else {
			report(c, .Invalid_Value, e.span, "'.%s' is an enum value: it goes in a field that expects one, e.g. 'precision = .Fractional'", e.name)
		}
		return .Invalid, false
	}

	c.exprs[id^].type = type
	return
}

@(private="file")
check_call :: proc(c: ^Compiler, id: Expr_Id, s: ^Scope) -> (type: Value_Type, random: bool) {
	e := c.exprs[id]
	if e.op == .At {
		return check_native_call(c, id, s)
	}
	if e.arg_names != 0 {
		for n, i in arg_names_of(c, e.arg_names) {
			if n != "" {
				report(c, .Invalid_Value, expr_span(c, e.args[i]), "'%s' takes its arguments in order: named arguments ('%s = ...') are only for ability targets", e.name, n)
				return .Invalid, false
			}
		}
	}
	b := builtin_from_name(e.name)
	if b == .None {
		if target, found := c.modules[s.module].decls[e.name]; found {
			if c.decls[target].kind == .Effect {
				return check_effect_call(c, id, target, s)
			}
			if c.decls[target].kind == .Area {
				report(c, .Not_Callable, e.span, "'%s' is an area: it is an ability's target, e.g. 'target = %s(...)'", e.name, e.name)
				return .Invalid, false
			}
			report(c, .Not_Callable, e.span, "'%s' is %s, not a procedure: use it without parentheses",
				e.name, c.decls[target].kind == .Const ? "a const" : (c.decls[target].kind == .Formula ? "a formula" : DECL_KIND_NAME[c.decls[target].kind]))
		} else {
			report_unknown_name(c, e.span, e.name, s.module, true)
		}
		return .Invalid, false
	}
	c.exprs[id].builtin = b

	min_args, max_args := 1, 1
	param := Value_Type.Number
	type = .Number
	switch b {
	case .None:
	case .Min, .Max: min_args, max_args = 2, max(int)
	case .Clamp:     min_args, max_args = 3, 3
	case .Abs:
	case .Roll:      param = .Dice
	case .Dice:      min_args, max_args = 2, 2; type = .Dice
	case .Range:     min_args, max_args = 2, 2
	case .Has_Tag, .Set_Base, .Modify, .Set, .Add_Tag, .Remove_Tag, .Has_Status, .Stacks, .Apply_Status, .Remove_Status,
	     .End_Self, .Destroy, .Cue, .Distance, .Sees, .Has_Ability, .Grant_Ability, .Revoke_Ability, .Place_Of:
		return check_world_builtin(c, id, b, s)
	case .Len:       param = .List
	case .Chance:    type = .Bool
	case .Pick:      min_args, max_args = 1, MAX_PICK; random = true
	case .Retry:
		if !s.decided {
			report(c, .Not_Available, e.span, "%s", "'retry' is only available in a check's decided-listener ('on decided Check')")
			return .Invalid, false
		}
		if len(e.args) != 0 {
			report(c, .Wrong_Argument_Count, e.span, "'retry' takes no arguments, found %d", len(e.args))
			return .Invalid, false
		}
		return .Void, false
	case .Floor:
	case .Has:
		if s.kind != .Pipeline {
			report(c, .Not_Available, e.span, "'has' is only available in a pipeline's result")
			return .Invalid, false
		}
		if len(e.args) != 1 || c.exprs[e.args[0]].kind != .Name {
			report(c, .Wrong_Argument_Count, e.span, "'has' takes the name of one bucket, e.g. 'has(set)'")
			return .Invalid, false
		}
		arg := e.args[0]
		local, index, is_local := resolve_local(c, s, c.exprs[arg].name)
		if !is_local || local != .Bucket {
			report(c, .Invalid_Value, expr_span(c, arg), "'%s' is not a bucket of this pipeline", c.exprs[arg].name)
			return .Invalid, false
		}
		c.exprs[arg].local = .Bucket
		c.exprs[arg].local_index = index
		c.exprs[arg].type = .Number
		return .Bool, false
	}

	n := len(e.args)
	if n < min_args || n > max_args {
		expected: string
		switch {
		case min_args == max_args: expected = fmt_scratch(c, "%d", min_args)
		case:                      expected = fmt_scratch(c, "at least %d", min_args)
		}
		report(c, .Wrong_Argument_Count, e.span, "'%s' takes %s argument%s, found %d", e.name, expected, min_args == 1 && max_args == 1 ? "" : "s", n)
		return .Invalid, false
	}

	ok := true
	for &arg in e.args {
		at: Value_Type
		ar: bool
		if param == .Dice {
			at, ar = check_expr(c, &arg, s)
			if at != .Invalid && at != .Dice {
				report(c, .Type_Mismatch, expr_span(c, arg), "'roll' expects dice (e.g. 'roll(2d6)'), found %s", type_name(at))
				at = .Invalid
			}
		} else {
			at, ar = check_operand(c, &arg, s, param)
		}
		random ||= ar
		ok &&= at != .Invalid
	}
	if b == .Roll || b == .Range || b == .Chance || b == .Pick {
		random = true
	}
	return ok ? type : .Invalid, random
}

// Checks an operand that must have type `want`, rolling Dice where a Number is wanted.
@(private="package")
check_operand :: proc(c: ^Compiler, id: ^Expr_Id, s: ^Scope, want: Value_Type) -> (type: Value_Type, random: bool) {
	type, random = check_expr(c, id, s)
	if type == .Dice && want == .Number {
		id^ = wrap_roll(c, id^)
		return .Number, true
	}
	if type != .Invalid && type != want {
		report(c, .Type_Mismatch, expr_span(c, id^), "expected %s, found %s", type_name(want), type_name(type))
		return .Invalid, random
	}
	return
}

@(private="file")
wrap_roll :: proc(c: ^Compiler, id: Expr_Id) -> Expr_Id {
	args := make([]Expr_Id, 1, c.alloc)
	args[0] = id
	region_append(&c.exprs, Expr{kind = .Roll, type = .Number, span = expr_span(c, id), args = args})
	return Expr_Id(len(c.exprs) - 1)
}

@(private="file")
is_relational :: proc "contextless" (op: Token_Kind) -> bool {
	#partial switch op {
	case .Lt, .Lt_Eq, .Gt, .Gt_Eq: return true
	}
	return false
}

@(private="package")
builtin_from_name :: proc "contextless" (name: string) -> Builtin {
	switch name {
	case "min":   return .Min
	case "max":   return .Max
	case "clamp": return .Clamp
	case "abs":   return .Abs
	case "roll":  return .Roll
	case "dice":  return .Dice
	case "range": return .Range
	case "floor": return .Floor
	case "len":   return .Len
	case "chance": return .Chance
	case "pick":  return .Pick
	case "retry": return .Retry
	case "has":   return .Has
	case "has_tag":    return .Has_Tag
	case "distance":   return .Distance
	case "sees":       return .Sees
	case "has_ability":    return .Has_Ability
	case "grant_ability":  return .Grant_Ability
	case "revoke_ability": return .Revoke_Ability
	case "place_of":       return .Place_Of
	case "set_base":   return .Set_Base
	case "modify":     return .Modify
	case "set":        return .Set
	case "add_tag":    return .Add_Tag
	case "remove_tag": return .Remove_Tag
	case "has_status":    return .Has_Status
	case "stacks":        return .Stacks
	case "apply_status":  return .Apply_Status
	case "remove_status": return .Remove_Status
	case "end_self":      return .End_Self
	case "destroy":       return .Destroy
	case "cue":           return .Cue
	}
	return .None
}

// The module whose names an item uses: the one that wrote it (an `extend` adds items written
// elsewhere), else its declaration's.
@(private="package")
item_module :: #force_inline proc "contextless" (module: u16, item: Block_Item) -> u16 {
	return item.scope != 0 ? item.scope : module
}

/*
An attribute or resource named as an entity's field (`target.hp`, `$hp`, `armor.flat = 2`, a
cost): the module's own, a dependency's written in full (`target.testbed_d20::hp`), or a
dependency's by plain name when only one of them declares it. Reports the ambiguous case
(`reported`); the caller reports an unknown name.
*/
@(private="package")
find_member :: proc(c: ^Compiler, module: u16, name: string, span: Span) -> (id: Decl_Id, found: bool, reported: bool) {
	if own, ok := c.modules[module].decls[name]; ok {
		return own, true, false
	}
	if theirs, ok := c.modules[module].members[name]; ok {
		if theirs == AMBIGUOUS {
			b := strings.builder_make(c.alloc)
			for dep in c.modules[module].deps {
				if other, has := c.modules[dep].decls[name]; has && c.decls[other].home == dep {
					if strings.builder_len(b) > 0 {
						strings.write_string(&b, " or ")
					}
					strings.write_string(&b, c.modules[dep].name)
					strings.write_string(&b, "::")
					strings.write_string(&b, name)
				}
			}
			report(c, .Unknown_Name, span, "'%s' is declared by several dependencies: write %s", name, strings.to_string(b))
			return 0, false, true
		}
		return theirs, true, false
	}
	return 0, false, false
}

@(private="package")
type_name :: proc "contextless" (t: Value_Type) -> string {
	switch t {
	case .Invalid: return "an invalid value"
	case .Number:  return "a number"
	case .Bool:    return "a bool"
	case .Dice:    return "dice"
	case .Entity:  return "an entity"
	case .Tag:     return "a tag"
	case .Status:  return "a status"
	case .Resource: return "a resource"
	case .Ability:  return "an ability"
	case .Cue:      return "a cue"
	case .List:     return "a list of entities"
	case .Outcome:  return "a check's outcome"
	case .Void:    return "no value"
	case .String:  return "a string"
	case .Place:   return "a place"
	}
	return ""
}

// A formula whose value is a dice pool, like `D20 :: formula d20`, almost always meant to roll
// it. Only obvious cases warn: a dice literal or a name of a dice value. Building a pool with
// `dice(n, s)` or choosing between pools with `?:` is taken as intentional.
@(private="file")
warn_formula_returns_dice :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	e := c.exprs[d.expr]
	if e.kind != .Literal && e.kind != .Name {
		return
	}
	src := c.files[e.span.file].text[e.span.offset:][:e.span.len]
	warn(c, .Formula_Returns_Dice, e.span,
		"formula '%s' returns the dice '%s' without rolling them; write 'roll(%s)' to roll, or use 'const' to name a dice pool",
		d.name, src, src)
}

// MARK: errors with context

@(private="file")
report_cycle :: proc(c: ^Compiler, span: Span, target: Decl_Id) {
	chain := strings.builder_make(c.alloc)
	start := 0
	for d, i in c.resolving {
		if d == target {
			start = i
		}
	}
	for d in c.resolving[start:] {
		strings.write_string(&chain, c.decls[d].name)
		strings.write_string(&chain, " -> ")
	}
	strings.write_string(&chain, c.decls[target].name)
	report(c, .Declaration_Cycle, span, "'%s' depends on itself: %s", c.decls[target].name, strings.to_string(chain))
}

@(private="file")
report_unknown_name :: proc(c: ^Compiler, span: Span, name: string, module: u16, is_call: bool) {
	best := ""
	best_dist := max(int)
	limit := max(1, len(name) / 3)
	consider :: proc(c: ^Compiler, name, candidate: string, best: ^string, best_dist: ^int) {
		dist := strings.levenshtein_distance(name, candidate, c.alloc)
		if dist < best_dist^ {
			best^, best_dist^ = candidate, dist
		}
	}
	// `other::X`: is `other` a dependency at all?
	plain := name
	if at := strings.index(name, "::"); at >= 0 {
		qualifier := name[:at]
		plain = name[at + 2:]
		known := false
		for dep in c.modules[module].deps {
			known ||= c.modules[dep].name == qualifier
		}
		if !known {
			report(c, .Unknown_Name, span, "unknown name '%s': '%s' is not a dependency of module '%s' (add 'depends %s' to its module.writ)",
				name, qualifier, c.modules[module].name, qualifier)
			return
		}
	}
	// Declaration order, then builtins: deterministic suggestions. A dependency's names are
	// compared without their module and suggested in full.
	for i in 1 ..< len(c.decls) {
		d := c.decls[i]
		if d.home == module || d.home == 0 {
			consider(c, plain, d.name, &best, &best_dist)
			continue
		}
		for dep in c.modules[module].deps {
			if d.home == dep {
				before := best_dist
				consider(c, plain, d.name, &best, &best_dist)
				if best_dist < before {
					best = strings.concatenate({c.modules[dep].name, "::", d.name}, c.alloc)
				}
			}
		}
	}
	for b in Builtin {
		if b != .None {
			consider(c, plain, BUILTIN_NAMES[b], &best, &best_dist)
		}
	}
	kind := is_call ? "procedure" : "name"
	if best_dist <= limit {
		report(c, .Unknown_Name, span, "unknown %s '%s'; did you mean '%s'?", kind, name, best)
	} else {
		report(c, .Unknown_Name, span, "unknown %s '%s'", kind, name)
	}
}

@(private="package", rodata)
BUILTIN_NAMES := [Builtin]string {
	.None  = "",
	.Min   = "min",
	.Max   = "max",
	.Clamp = "clamp",
	.Abs   = "abs",
	.Roll  = "roll",
	.Dice  = "dice",
	.Range = "range",
	.Floor = "floor",
	.Len   = "len",
	.Chance = "chance",
	.Pick  = "pick",
	.Has   = "has",
	.Has_Tag    = "has_tag",
	.Set_Base   = "set_base",
	.Modify     = "modify",
	.Set        = "set",
	.Add_Tag    = "add_tag",
	.Remove_Tag = "remove_tag",
	.Has_Status    = "has_status",
	.Stacks        = "stacks",
	.Apply_Status  = "apply_status",
	.Remove_Status = "remove_status",
	.End_Self      = "end_self",
	.Destroy       = "destroy",
	.Cue           = "cue",
	.Retry         = "retry",
	.Distance      = "distance",
	.Sees          = "sees",
	.Has_Ability    = "has_ability",
	.Grant_Ability  = "grant_ability",
	.Revoke_Ability = "revoke_ability",
	.Place_Of       = "place_of",
}

// `c == .Crit`, `ev.outcome != .Miss`: `.Crit` takes its check from the other side. Out of
// check_expr, whose frame is on the stack once per nesting level.
@(private="file")
check_outcome_compare :: proc(c: ^Compiler, id: Expr_Id, s: ^Scope) -> (Value_Type, bool) {
	lhs, rhs := c.exprs[id].args[0], c.exprs[id].args[1]
	lhs_enum := c.exprs[lhs].kind == .Enum
	known, enum_side := lhs_enum ? &rhs : &lhs, lhs_enum ? lhs : rhs
	kt, kr := check_expr(c, known, s)
	if kt == .Invalid {
		return .Invalid, false
	}
	if kt != .Outcome {
		name := c.exprs[enum_side].name
		report(c, .Type_Mismatch, expr_span(c, enum_side), "'#%s' is an outcome: compare it with a check's outcome, e.g. 'r == #%s'", name, name)
		return .Invalid, false
	}
	if !resolve_outcome(c, enum_side, c.exprs[known^].check) {
		return .Invalid, false
	}
	c.exprs[id].args[0] = lhs
	c.exprs[id].args[1] = rhs
	c.exprs[id].type = .Bool
	return .Bool, kr
}

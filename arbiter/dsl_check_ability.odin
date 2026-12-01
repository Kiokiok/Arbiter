#+vet unused shadowing style explicit-allocators
package arbiter

import "core:strings"

/*
Abilities.

	Fire_Bolt :: ability {
	    cost    { action = 1 }
	    target  = single(range = 18)
	    filter  = target != caster && target.hp > 0
	    resolve {
	        deal_typed_damage(target, roll(1d10) + $level / 5, damage.fire)
	    }
	}

- Every ability proc takes (caster, target, targets, params...): `caster` uses it, `target` is the
  first target (the caster for `self`), `targets` all of them (a List, `for t in targets`).
  In abilities, `$x` is `caster.x`.
- `target` is a descriptor:
	self
	single(range = r, measure = m, sight = s)            range 0 or omitted: unlimited
	multi(count = n, range = r, measure = m, sight = s)
	place(range = r, measure = m, sight = s)             a place chosen by the game
	Cone(length = l, angle = a, range = r, ..., cover = true)   an area the content declared
  `range`, `count` and an area's values are Numbers of the caster and the ability's parameters
  (not random, not the targets); `measure` is a tag, `sight` true, false or a tag, `cover` true
  or false. The game answers distances, sight and what is inside areas (World_Callbacks).
- Every ability proc also sees `place`: the place a `place` or area target was given (0 otherwise).
- `filter` (per target, `target` bound) and `requires` (once) are Bool expressions; costs are
  Numbers. They are evaluated by `can_use`, which must not change anything: they read the world
  but cannot roll dice.
- `resolve { }` is the effect body that runs when the ability is used.
*/

@(private="package")
Ability_Cost_Info :: struct {
	resource: u32,
	value:    Expr_Id,
}

// A number of an ability's target: folded when it reads nothing, otherwise an expression.
@(private="package")
Target_Value :: struct {
	expr:  Expr_Id, // 0: `value`
	value: Number,
}

@(private="package")
Ability_Info :: struct {
	decl:     Decl_Id,
	def:      Ability_Def, // descriptor fields (procs filled in at emit)
	range:    Target_Value,
	count:    Target_Value,
	area_args: []Target_Value,
	costs:    [dynamic]Ability_Cost_Info,
	requires: Expr_Id,
	filter:   Expr_Id,
	level:    Expr_Id,
	tags:     [dynamic]u32,
	hints:    [dynamic]Hint_Info,
	resolve:  []Stmt_Id,
	vars:     int, // parameters and locals of the resolve body
}

@(private="package")
reserve_abilities :: proc(c: ^Compiler) {
	n := 0
	for d in c.decls[1:] {
		n += int(d.kind == .Ability)
	}
	reserve(&c.abilities, len(c.abilities) + n) // exact: a doubling array leaves its old buffers in the arena
	for i in 1 ..< len(c.decls) {
		if c.decls[i].kind == .Ability {
			if len(c.abilities) >= int(max(u16)) {
				report(c, .Too_Many_Definitions, c.decls[i].name_span, "too many abilities (at most %d)", int(max(u16)) - 1)
				continue
			}
			c.decls[i].index = u32(len(c.abilities))
			info := Ability_Info{decl = Decl_Id(i)}
			info.def.target = target_kind_of(c, Decl_Id(i)) // abilities use each other before they are checked
			append(&c.abilities, info)
		}
	}
}

// The kind of an ability's `target` from its form alone (checked properly by check_ability).
@(private="file")
target_kind_of :: proc(c: ^Compiler, id: Decl_Id) -> Target_Kind {
	d := c.decls[id]
	for item in d.block {
		if item.kind != .Field || len(item.path) != 1 || item.path[0] != "target" {
			continue
		}
		e := c.exprs[item.value]
		switch e.name {
		case "single": return .Single
		case "multi":  return .Multi
		case "place":  return .Place
		}
		if found, ok := c.modules[item_module(d.module, item)].decls[e.name]; ok && c.decls[found].kind == .Area {
			return .Area
		}
	}
	return .Self
}

// `Cone :: area(length, angle)`: an area and the names of its values (Numbers).
@(private="package")
reserve_areas :: proc(c: ^Compiler) {
	for i in 1 ..< len(c.decls) {
		d := c.decls[i]
		if d.kind != .Area {
			continue
		}
		if len(c.areas) >= int(max(u16)) {
			report(c, .Too_Many_Definitions, d.name_span, "too many areas (at most %d)", int(max(u16)) - 1)
			continue
		}
		if len(d.params) > MAX_AREA_PARAMS {
			report(c, .Too_Many_Definitions, d.name_span, "area '%s' has %d values (at most %d)", d.name, len(d.params), MAX_AREA_PARAMS)
		}
		for p, j in d.params {
			switch p.name {
			case "range", "measure", "sight", "cover", "count":
				report(c, .Duplicate_Declaration, p.span, "'%s' is a target's own setting: name this value differently", p.name)
			}
			if p.type != .Number {
				report(c, .Type_Mismatch, p.span, "an area's values are numbers: '%s' is %s", p.name, type_name(p.type))
			}
			for q in d.params[:j] {
				if q.name == p.name {
					report(c, .Duplicate_Field, p.span, "'%s' is given twice", p.name)
				}
			}
		}
		c.decls[i].index = u32(len(c.areas))
		append(&c.areas, Decl_Id(i))
		c.decls[i].state = .Resolved
	}
}

// caster, target, targets, then the ability's own parameters.
@(private="package")
ability_scope :: proc(c: ^Compiler, d: Decl, vars: ^[dynamic]Var_Info, visible: ^[dynamic]u8, effect: bool, id: Decl_Id) -> Scope {
	append(vars, Var_Info{name = "caster", type = .Entity, readonly = true, why = "it is the ability's caster"})
	append(vars, Var_Info{name = "target", type = .Entity, readonly = true, why = "it is the ability's target"})
	append(vars, Var_Info{name = "targets", type = .List, readonly = true, why = "it is the ability's targets"})
	append(vars, Var_Info{name = "place", type = .Place, readonly = true, why = "it is the ability's place"})
	for p in d.params {
		append(vars, Var_Info{name = p.name, type = p.type, span = p.span})
	}
	for i in 0 ..< len(vars) {
		append(visible, u8(i))
	}
	return Scope{module = d.module, vars = vars, visible = visible, effect = effect, pure_natives = true, caller = id, dollar_alias = "caster"}
}

@(private="package")
check_ability :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	if d.index == 0 {
		return
	}
	info := &c.abilities[d.index]
	info.costs = make([dynamic]Ability_Cost_Info, 0, 2, c.alloc)
	info.tags = make([dynamic]u32, 0, 2, c.alloc)
	info.hints = make([dynamic]Hint_Info, 0, 2, c.alloc)
	if len(d.params) + ABILITY_PARAMS > MAX_EFFECT_PARAMS {
		report(c, .Too_Many_Definitions, d.name_span, "ability '%s' has %d parameters (at most %d)", d.name, len(d.params), MAX_EFFECT_PARAMS - ABILITY_PARAMS)
		return
	}
	for p in d.params {
		switch p.name {
		case "caster", "target", "targets":
			report(c, .Duplicate_Declaration, p.span, "'%s' is built into every ability: choose another parameter name", p.name)
			return
		}
	}

	// Expressions of can_use: they read the world, change nothing, roll nothing.
	vars := vars_take(c)
	defer vars_give(c, vars)
	visible := make([dynamic]u8, 0, 8, c.alloc)
	query := ability_scope(c, d, &vars, &visible, false, id)

	seen := make(map[string]bool, 8, c.alloc)
	has_target, has_resolve := false, false
	for item in d.block {
		name := item.path[0] if len(item.path) > 0 else ""
		query.module = item_module(d.module, item)
		if item.kind == .Field && len(item.path) == 1 && item.index == 0 || item.kind == .Section || item.kind == .Body {
			if name in seen {
				report(c, .Duplicate_Field, item.span, "'%s' is given twice", name)
				continue
			}
			seen[name] = true
		}
		switch {
		case item.kind == .Body && name == "resolve":
			has_resolve = true
			rvars := vars_take(c)
			defer vars_give(c, rvars)
			rvisible := make([dynamic]u8, 0, 16, c.alloc)
			scope := ability_scope(c, d, &rvars, &rvisible, true, id)
			scope.module = item_module(d.module, item)
			check_body(c, item.body, &scope)
			info.resolve = item.body
			info.vars = len(rvars)
			if len(rvars) > MAX_VARS {
				report(c, .Expression_Too_Complex, item.span, "'resolve' has too many locals (at most %d)", MAX_VARS)
			}
		case item.kind == .Section && name == "cost":
			info.costs = check_costs(c, item_module(d.module, item), item.children, &query, "can_use must give the same answer every time")
		case item.kind == .Section && name == "tags":
			for t in item.children {
				if t.kind != .Bare {
					report(c, .Invalid_Value, t.span, "the tags section lists tags, e.g. 'spell.evocation'")
					continue
				}
				if tag := resolve_tag_path(c, t, item_module(d.module, t)); tag != 0 {
					append(&info.tags, tag)
				}
			}
		case item.kind == .Section && name == "ai":
			check_ai_hints(c, item.children, item_module(d.module, item), &info.hints)
		case item.kind == .Field && len(item.path) == 1 && item.index == 0:
			switch name {
			case "target":
				has_target = check_target_descriptor(c, info, item.value, &query)
			case "filter", "requires", "level":
				value := item.value
				t, random := check_operand(c, &value, &query, name == "level" ? .Number : .Bool)
				if t == .Invalid {
					continue
				}
				if random {
					report(c, .Random_Not_Allowed, expr_span(c, value), "'%s' must not be random: can_use is asked often (UI, AI) and must give the same answer", name)
					continue
				}
				switch name {
				case "filter": info.filter = value
				case "level":  info.level = value
				case:          info.requires = value
				}
			case:
				report(c, .Unknown_Field, item.span, "unknown ability field '%s' (fields: target, filter, requires, level; sections: cost, tags, ai; body: %s)", name, "resolve { }")
			}
		case:
			report(c, .Invalid_Value, item.span, "%s", "expected 'target = ...', 'filter = ...', 'requires = ...', 'level = ...', 'cost { ... }', 'tags { ... }', 'ai { ... }' or 'resolve { ... }'")
		}
	}
	if !has_target && !seen["target"] {
		report(c, .Missing_Field, d.name_span, "ability '%s' needs a target: 'target = self', 'single(range = 18)', ...", d.name)
	}
	if !has_resolve {
		report(c, .Missing_Field, d.name_span, "ability '%s' needs '%s': what happens when it is used", d.name, "resolve { ... }")
	}
	c.decls[id].state = .Resolved
}

// `cost { action = 1, spell_slot[1] = 1 }` of an ability or a reaction. Amounts are Numbers in
// `scope`, never random.
@(private="package")
check_costs :: proc(c: ^Compiler, module: u16, items: []Block_Item, query: ^Scope, why: string) -> [dynamic]Ability_Cost_Info {
	costs := make([dynamic]Ability_Cost_Info, 0, len(items), c.alloc)
	for it in items {
		if it.kind != .Field || len(it.path) != 1 {
			report(c, .Invalid_Value, it.span, "a cost is 'resource = amount', e.g. 'action = 1' or 'spell_slot[1] = 1'")
			continue
		}
		m := item_module(module, it)
		query.module = m
		target, found, reported := find_member(c, m, it.path[0], it.span)
		if reported {
			continue
		}
		if !found || c.decls[target].kind != .Resource {
			best, dist := closest_decl(c, it.path[0], m, {.Resource})
			if dist <= max(1, len(it.path[0]) / 3) {
				report(c, .Unknown_Name, it.span, "unknown resource '%s'; did you mean '%s'?", it.path[0], best)
			} else {
				report(c, .Unknown_Name, it.span, "unknown resource '%s'", it.path[0])
			}
			continue
		}
		first := c.decls[target].index
		resource := first
		family := c.resources[first].is_family
		switch {
		case family && it.index == 0:
			report(c, .Invalid_Value, it.span, "'%s' is a family: pick a member, e.g. '%s[%d] = 1'", it.path[0], it.path[0], c.resources[first].member)
			continue
		case !family && it.index != 0:
			report(c, .Invalid_Value, it.span, "'%s' is not a resource family", it.path[0])
			continue
		case family:
			scope := Scope{module = module}
			index := it.index
			t, random := check_expr(c, &index, &scope)
			v, ok := Value{}, false
			if t == .Number && !random {
				v, ok = fold_expr(c, index, expr_span(c, index))
			}
			lo, hi := c.resources[first].member, c.decls[target].family[1]
			n := number_floor(v.num)
			if !ok || v.num.i & 0xFFFF != 0 || n < lo || n > hi {
				report(c, .Invalid_Value, expr_span(c, it.index), "'%s' has members %d to %d", it.path[0], lo, hi)
				continue
			}
			resource = first + u32(n - lo)
		}
		value := it.value
		t, random := check_operand(c, &value, query, .Number)
		if t == .Invalid {
			continue
		}
		if random {
			report(c, .Random_Not_Allowed, expr_span(c, value), "a cost must not be random: %s", why)
			continue
		}
		append(&costs, Ability_Cost_Info{resource = resource, value = value})
	}
	return costs
}

// `self`, `single(range = 18)`, `place(range = 6)`, `Cone(length = 6, angle = 60)`, ...
@(private="file")
check_target_descriptor :: proc(c: ^Compiler, info: ^Ability_Info, value: Expr_Id, query: ^Scope) -> bool {
	e := c.exprs[value]
	def := &info.def
	def.sight = true
	if e.kind == .Self || (e.kind == .Name && e.name == "self") {
		def.target = .Self
		return true
	}
	USAGE :: "a target is self, single(range = r), multi(count = n, range = r), place(range = r) or an area the content declares (e.g. 'Cone :: area(length, angle)', then 'target = Cone(length = 6, angle = 60)')"
	if e.kind != .Name && e.kind != .Call {
		report(c, .Invalid_Value, e.span, "%s", USAGE)
		return false
	}
	allowed := make([dynamic]string, 0, 8, c.alloc)
	required := make([dynamic]string, 0, 8, c.alloc)
	append(&allowed, "range", "measure", "sight")
	area: Decl_Id
	switch e.name {
	case "single": def.target = .Single
	case "multi":  def.target = .Multi; append(&allowed, "count"); append(&required, "count")
	case "place":  def.target = .Place
	case:
		found, ok := c.modules[query.module].decls[e.name]
		if !ok || c.decls[found].kind != .Area {
			switch e.name {
			case "sphere", "cone", "line":
				report(c, .Invalid_Value, e.span, "'%s' is not built in: areas are declared by the content, e.g. '%s :: area(...)', and the game says what is inside them", e.name, e.name == "sphere" ? "Sphere" : (e.name == "cone" ? "Cone" : "Line"))
			case:
				report(c, .Invalid_Value, e.span, "%s", USAGE)
			}
			return false
		}
		area = found
		def.target = .Area
		def.area = Area_Id(c.decls[found].index)
		append(&allowed, "cover")
		for p in c.decls[found].params {
			append(&allowed, p.name)
			append(&required, p.name)
		}
		info.area_args = make([]Target_Value, len(c.decls[found].params), c.alloc)
	}
	given := make(map[string]bool, 8, c.alloc)
	ok := true
	args: []Expr_Id
	names: []string
	if e.kind == .Call {
		args, names = e.args, arg_names_of(c, e.arg_names)
	}
	for arg, i in args {
		name := names[i] if names != nil else ""
		if name == "" {
			report(c, .Invalid_Value, expr_span(c, arg), "name the value, e.g. '%s = ...'", allowed[0] if len(required) == 0 else required[0])
			ok = false
			continue
		}
		if !slice_has(allowed[:], name) {
			report(c, .Unknown_Field, expr_span(c, arg), "'%s' has no '%s' (it takes %s)", e.name, name, join_names(c, allowed[:]))
			ok = false
			continue
		}
		if name in given {
			report(c, .Duplicate_Field, expr_span(c, arg), "'%s' is given twice", name)
			ok = false
			continue
		}
		given[name] = true
		switch name {
		case "measure":
			v, fixed := fixed_target_value(c, arg, query, .Tag, "measure", "a tag, e.g. 'measure = measure.walk'")
			ok &&= fixed
			def.measure = v.tag
		case "sight":
			scope := Scope{module = query.module}
			x := arg
			t, _ := check_expr(c, &x, &scope)
			if t == .Tag {
				v, fixed := fixed_target_value(c, arg, query, .Tag, "sight", "true, false or a tag, e.g. 'sight = vision.effect'")
				ok &&= fixed
				def.sight, def.sight_kind = true, v.tag
			} else {
				v, fixed := fixed_target_value(c, arg, query, .Bool, "sight", "true, false or a tag, e.g. 'sight = vision.effect'")
				ok &&= fixed
				def.sight = v.b
			}
		case "cover":
			v, fixed := fixed_target_value(c, arg, query, .Bool, "cover", "true or false")
			ok &&= fixed
			def.cover = v.b
		case:
			tv, good := number_target_value(c, arg, query, name)
			ok &&= good
			switch name {
			case "range": info.range = tv
			case "count": info.count = tv
			case:
				for p, j in c.decls[area].params {
					if p.name == name {
						info.area_args[j] = tv
					}
				}
			}
		}
	}
	if def.target == .Multi && given["count"] && info.count.expr == 0 {
		k := number_floor(info.count.value)
		if info.count.value.i & 0xFFFF != 0 || k < 1 || k > MAX_TARGETS {
			report(c, .Invalid_Value, e.span, "'count' is a whole number from 1 to %d", MAX_TARGETS)
			ok = false
		}
	}
	for r in required {
		if !given[r] {
			report(c, .Missing_Field, e.span, "'%s' needs '%s = ...'", e.name, r)
			ok = false
		}
	}
	return ok
}

@(private="file")
slice_has :: proc(xs: []string, x: string) -> bool {
	for y in xs {
		if y == x {
			return true
		}
	}
	return false
}

// `measure`, `sight`, `cover`: a fixed value of type `want`.
@(private="file")
fixed_target_value :: proc(c: ^Compiler, arg: Expr_Id, query: ^Scope, want: Value_Type, name, what: string) -> (Value, bool) {
	scope := Scope{module = query.module}
	v := arg
	t, random := check_expr(c, &v, &scope)
	if t == .Invalid {
		return {}, false
	}
	if t == want && !random {
		if folded, ok := fold_expr(c, v, expr_span(c, v)); ok {
			return folded, true
		}
	}
	report(c, .Invalid_Value, expr_span(c, arg), "'%s' is %s", name, what)
	return {}, false
}

/*
`range`, `count` and an area's values: Numbers of the caster and the ability's parameters, never
random, evaluated when the ability is checked (before any target is known). Folded when they
read nothing.
*/
@(private="file")
number_target_value :: proc(c: ^Compiler, arg: Expr_Id, query: ^Scope, name: string) -> (Target_Value, bool) {
	v := arg
	t, random := check_operand(c, &v, query, .Number)
	if t == .Invalid {
		return {}, false
	}
	if random {
		report(c, .Random_Not_Allowed, expr_span(c, arg), "'%s' must not be random: can_use is asked often (UI, AI) and must give the same answer", name)
		return {}, false
	}
	if what, reads := reads_targets(c, v); reads {
		report(c, .Not_Available, expr_span(c, arg), "'%s' cannot read '%s': it is known before the targets are (it can read the caster and the ability's parameters)", name, what)
		return {}, false
	}
	if !uses_variables(c, v, query) {
		folded, ok := fold_expr(c, v, expr_span(c, v))
		if !ok {
			return {}, false
		}
		if folded.num.i < 0 {
			report(c, .Invalid_Value, expr_span(c, arg), "'%s' cannot be negative", name)
			return {}, false
		}
		return {value = folded.num}, true
	}
	return {expr = v}, true
}

// Whether a checked expression reads `target`, `targets` or `place` (ability_scope's 1, 2, 3).
@(private="file")
reads_targets :: proc(c: ^Compiler, id: Expr_Id) -> (string, bool) {
	e := c.exprs[id]
	if e.kind == .Name && e.local == .Var {
		switch e.local_index {
		case 1: return "target", true
		case 2: return "targets", true
		case 3: return "place", true
		}
	}
	for a in e.args {
		if a != 0 {
			if name, reads := reads_targets(c, a); reads {
				return name, true
			}
		}
	}
	return "", false
}

@(private="file")
join_names :: proc(c: ^Compiler, names: []string) -> string {
	b := make([dynamic]u8, 0, 32, c.alloc)
	for n, i in names {
		if i > 0 {
			append(&b, ", ")
		}
		append(&b, n)
	}
	return string(b[:])
}

// `abilities { Attack, Fire_Bolt }` of a template or a status: indices in c.abilities.
@(private="package")
check_ability_list :: proc(c: ^Compiler, items: []Block_Item, module: u16, into: ^[dynamic]u32) {
	for it in items {
		m := item_module(module, it)
		target, found := Decl_Id(0), false
		if it.kind == .Bare && len(it.path) == 1 {
			target, found = c.modules[m].decls[it.path[0]]
		}
		if !found || c.decls[target].kind != .Ability {
			name := strings.join(it.path, ".", c.alloc)
			best, dist := closest_decl(c, name, m, {.Ability})
			if dist <= max(1, len(name) / 3) {
				report(c, .Unknown_Name, it.span, "unknown ability '%s'; did you mean '%s'?", name, best)
			} else {
				report(c, .Unknown_Name, it.span, "unknown ability '%s'", name)
			}
			continue
		}
		index := c.decls[target].index
		if contains_u32(into[:], index) {
			report(c, .Duplicate_Field, it.span, "ability '%s' is listed twice", it.path[0])
			continue
		}
		append(into, index)
	}
}

/*
`ai { threat = 3, role = role.damage }` of an ability or a status: hints for the game's AI, which
the rules never read. Values are fixed numbers or tags.
*/
@(private="package")
Hint_Info :: struct {
	key:   string,
	type:  Value_Type, // .Number or .Tag
	value: Value,
}

@(private="package")
check_ai_hints :: proc(c: ^Compiler, items: []Block_Item, module: u16, into: ^[dynamic]Hint_Info) {
	for it in items {
		if it.kind != .Field || len(it.path) != 1 || it.index != 0 {
			report(c, .Invalid_Value, it.span, "an AI hint is 'name = value', e.g. 'threat = 3' or 'role = role.damage'")
			continue
		}
		dup := false
		for h in into {
			dup ||= h.key == it.path[0]
		}
		if dup {
			report(c, .Duplicate_Field, it.span, "AI hint '%s' is given twice", it.path[0])
			continue
		}
		if path, is_path := expr_dotted_path(c, it.value); is_path {
			if tag, ok := find_tag(c, item_module(module, it), path); ok {
				append(into, Hint_Info{it.path[0], .Tag, Value{tag = Tag_Id(tag)}})
				continue
			}
		}
		if v, ok := fold_field(c, it, module, "an AI hint"); ok {
			append(into, Hint_Info{it.path[0], .Number, v})
		}
	}
}

// `a.b.c` written as names and members: "a.b.c".
@(private="file")
expr_dotted_path :: proc(c: ^Compiler, e: Expr_Id) -> (path: string, ok: bool) {
	x := c.exprs[e]
	#partial switch x.kind {
	case .Name:
		return x.name, true
	case .Member:
		if len(x.args) != 1 {
			return "", false
		}
		head := expr_dotted_path(c, x.args[0]) or_return
		return strings.concatenate({head, ".", x.name}, c.alloc), true
	}
	return "", false
}

#+vet unused shadowing style explicit-allocators
package arbiter

/*
Checks `status` / `passive` declarations.

A status's expressions run with three implicit parameters, registers 0..2:
	owner  (Entity)  the entity the status is on
	source (Entity)  who applied it (may be stale or none)
	stacks (Number)  current stack count

- duration, power and `modifiers { attr.bucket = value }` are evaluated when the status is
  applied (or re-applied), so they may read anything, including the source, and may be random.
- `live_modifiers { attr.bucket = value }` are re-evaluated on every recompute of the target
  attribute and may only read the owner's attributes (`owner.<attribute>`, or `self.<attribute>`:
  the same thing here). Their reads become static
  dependencies of the target attribute, so dirtying and cycle detection need no runtime
  tracking.
- Listeners (`on [before|after] Event ...`, see dsl_check_event.odin) and the hooks
  `on Event { }` listeners and `every N of Clock { }` periodic effects are effect bodies
  with a fourth parameter, the instance (for `end_self()`), and the event payload.
- `ends_with = source.Anchor` (or `owner.Anchor`, `$Anchor`): the status needs an instance of
  `Anchor` on that entity to be applied at all, joins it, and ends when it ends
  (concentration-style).
*/

@(private="package")
Status_Modifier_Info :: struct {
	attr:   u32,
	bucket: u8,
	live:   bool,
	value:  Expr_Id,
	span:   Span,
}

// `every N of Clock { ... }` in a status.
@(private="package")
Every_Info :: struct {
	clock:  u32, // index in c.clocks
	period: Expr_Id,
	filter: Expr_Id, // `when [...]`, or 0
	body:   []Stmt_Id,
	span:   Span,
}

@(private="package")
Status_Info :: struct {
	decl:          Decl_Id,
	duration_kind: Duration_Kind,
	duration:      Expr_Id, // the N in `N per Event` / `N of Clock`
	clock:         u32,     // N of Clock: index in c.clocks
	everies:       [dynamic]Every_Info,
	stacking:      Stacking,
	instances:     Status_Instances,
	max_stacks:    u16,
	power:         Expr_Id,
	anchor:        u32, // index in c.statuses, 0 = none
	anchor_holder: Anchor_Holder,
	cue:           u32,
	tags:          [dynamic]u32,
	abilities:     [dynamic]u32, // granted while it lasts
	hints:         [dynamic]Hint_Info,
	modifiers:     [dynamic]Status_Modifier_Info,
	listeners:     [dynamic]Listener_Info,
	value_vars:    int, // variables of the apply-time expressions (the 3 parameters)
}

@(private="package")
STATUS_PARAMS :: 3 // owner, source, stacks

@(private="file")
STATUS_FIELDS := [?]string{"duration", "stacking", "instances", "max_stacks", "power", "ends_with", "cue"}

// Status indices are assigned before anything is checked, so statuses can be named anywhere.
@(private="package")
reserve_statuses :: proc(c: ^Compiler) {
	n := 0
	for d in c.decls[1:] {
		n += int(d.kind == .Status)
	}
	reserve(&c.statuses, len(c.statuses) + n) // exact: a doubling array leaves its old buffers in the arena
	for i in 1 ..< len(c.decls) {
		if c.decls[i].kind == .Status {
			if len(c.statuses) >= int(max(u16)) {
				report(c, .Too_Many_Definitions, c.decls[i].name_span, "too many statuses (at most %d)", int(max(u16)) - 1)
				continue
			}
			c.decls[i].index = u32(len(c.statuses))
			append(&c.statuses, Status_Info{decl = Decl_Id(i), max_stacks = max(u16)})
		}
	}
}

@(private="package")
status_scope :: proc(c: ^Compiler, module: u16, vars: ^[dynamic]Var_Info, visible: ^[dynamic]u8, effect: bool, caller: Decl_Id) -> Scope {
	append(vars, Var_Info{name = "owner", type = .Entity})
	append(vars, Var_Info{name = "source", type = .Entity})
	append(vars, Var_Info{name = "stacks", type = .Number, readonly = true})
	for i in 0 ..< STATUS_PARAMS {
		append(visible, u8(i))
	}
	return Scope{module = module, vars = vars, visible = visible, effect = effect, pure_natives = true, caller = caller}
}

@(private="package")
check_status :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	index := d.index
	if index == 0 {
		return
	}
	info := &c.statuses[index]
	info.tags = make([dynamic]u32, 0, 4, c.alloc)
	info.abilities = make([dynamic]u32, 0, 2, c.alloc)
	info.hints = make([dynamic]Hint_Info, 0, 2, c.alloc)
	info.modifiers = make([dynamic]Status_Modifier_Info, 0, 4, c.alloc)
	info.listeners = make([dynamic]Listener_Info, 0, 2, c.alloc)
	info.everies = make([dynamic]Every_Info, 0, 1, c.alloc)
	info.stacking = d.passive ? .Ignore : .Refresh
	info.instances = d.passive ? .Shared : .Per_Source

	value_vars := vars_take(c)
	defer vars_give(c, value_vars)
	value_visible := make([dynamic]u8, 0, 8, c.alloc)
	values := status_scope(c, d.module, &value_vars, &value_visible, false, id)

	for item in d.block {
		switch item.kind {
		case .Field: // checked below, once every section is known
		case .Section:
			check_status_section(c, id, item, &values)
		case .Hook:
			if l, ok := check_listener(c, id, item); ok {
				append(&info.listeners, l)
				note_listener(c, l)
			}
		case .Every:
			check_every(c, id, info, item, &values)
		case .Typed, .Bare, .Body:
			report(c, .Invalid_Value, item.span, "%s", "expected 'field = value', a section (tags, abilities, modifiers, live_modifiers, ai) or a listener (on Event { ... }) or a periodic effect (every N of Clock { ... })")
		}
	}

	seen := make(map[string]bool, 8, c.alloc)
	for item in d.block {
		if item.kind != .Field {
			continue
		}
		name := item.path[0]
		values.module = item_module(d.module, item)
		if len(item.path) != 1 || item.index != 0 {
			report(c, .Invalid_Value, item.span, "expected 'name = value' in a status")
			continue
		}
		if name in seen {
			report(c, .Duplicate_Field, item.span, "'%s' is set twice", name)
			continue
		}
		seen[name] = true
		switch name {
		case "duration":
			if d.passive {
				report(c, .Invalid_Value, item.span, "a passive lasts until removed: it has no duration")
				continue
			}
			check_duration(c, id, info, item, &values)
		case "tick_on":
			report(c, .Unknown_Field, item.span, "%s", "'tick_on' is gone: a counted duration names its event, e.g. 'duration = 2 per Turn_Started(owner)'")
		case "stacking":
			switch enum_value(c, item, {"Refresh", "Extend", "Stack", "Replace", "Replace_If_Stronger", "Ignore"}) {
			case 1: info.stacking = .Refresh
			case 2: info.stacking = .Extend
			case 3: info.stacking = .Stack
			case 4: info.stacking = .Replace
			case 5: info.stacking = .Replace_If_Stronger
			case 6: info.stacking = .Ignore
			}
		case "instances":
			switch enum_value(c, item, {"Per_Source", "Shared"}) {
			case 1: info.instances = .Per_Source
			case 2: info.instances = .Shared
			}
		case "max_stacks":
			scope := Scope{module = item_module(d.module, item)}
			value := item.value
			t, random := check_expr(c, &value, &scope)
			if v, ok := fold_value(c, value, t, random, "max_stacks"); ok {
				n := number_floor(v.num)
				if n < 1 || n > i64(max(u16)) || v.num.i & 0xFFFF != 0 {
					report(c, .Invalid_Value, expr_span(c, value), "max_stacks must be a whole number from 1 to %d", int(max(u16)))
				} else {
					info.max_stacks = u16(n)
				}
			}
		case "power":
			value := item.value
			t, _ := check_operand(c, &value, &values, .Number)
			if t != .Invalid {
				info.power = value
			}
		case "ends_with":
			// `source.Concentrating`: a member whose object names the holder.
			e := c.exprs[item.value]
			holder: Maybe(Anchor_Holder)
			if e.kind == .Member {
				if o := c.exprs[e.args[0]]; o.kind == .Name {
					switch o.name {
					case "source": holder = .Source
					case "owner":  holder = .Owner
					}
				}
			}
			target, found := c.modules[item_module(d.module, item)].decls[e.name]
			h, has_holder := holder.?
			if !has_holder || !found || c.decls[target].kind != .Status {
				report(c, .Invalid_Value, expr_span(c, item.value), "%s",
					"'ends_with' names whose status it depends on: 'source.Concentrating' (whoever applies it) or 'owner.Concentrating' ($Concentrating)")
				continue
			}
			info.anchor = c.decls[target].index
			info.anchor_holder = h
		case "cue":
			scope := Scope{module = item_module(d.module, item)}
			value := item.value
			t, _ := check_expr(c, &value, &scope)
			if t != .Cue {
				if t != .Invalid {
					report(c, .Invalid_Value, expr_span(c, item.value), "%s", "'cue' names what the game plays while the status lasts, e.g. 'cue = fx.burning' (see 'fx :: cue { ... }')")
				}
				continue
			}
			info.cue = c.exprs[value].value.id
		case "linked_to":
			report(c, .Unknown_Field, item.span, "%s", "'linked_to' is now 'ends_with', naming whose status it depends on: 'ends_with = source.Concentrating'")
		case:
			report(c, .Unknown_Field, item.span, "unknown status field '%s' (fields: duration, stacking, instances, max_stacks, power, ends_with, cue)", name)
		}
	}
	if info.power != 0 && info.stacking != .Replace_If_Stronger {
		report(c, .Invalid_Value, d.name_span, "'power' is only used with 'stacking = .Replace_If_Stronger'")
	}
	if info.stacking == .Replace_If_Stronger && info.power == 0 {
		report(c, .Missing_Field, d.name_span, "status '%s' uses .Replace_If_Stronger: add 'power = ...' to compare instances", d.name)
	}
	info.value_vars = len(value_vars)
	c.decls[id].state = .Resolved
}

@(private="file")
check_duration :: proc(c: ^Compiler, id: Decl_Id, info: ^Status_Info, item: Block_Item, values: ^Scope) {
	e := c.exprs[item.value]
	if e.kind == .Call && e.name == "per" && len(e.args) == 2 {
		check_counted_duration(c, id, info, item, values)
		return
	}
	if e.kind == .Call && e.name == "of" && len(e.args) == 2 {
		clock := resolve_clock(c, item_module(c.decls[id].module, item), e.args[1])
		n := e.args[0]
		if clock == 0 {
			return
		}
		if t, _ := check_operand(c, &n, values, .Number); t == .Invalid {
			return
		}
		info.duration_kind = .Timed
		info.duration = n
		info.clock = clock
		return
	}
	if e.kind == .Call && (e.name == "turns" || e.name == "rounds") {
		report(c, .Invalid_Value, expr_span(c, item.value), "'%s(n)' is gone: the game declares its turn events; count one with 'n per Event', e.g. 'duration = 2 per Turn_Started(owner)'", e.name)
		return
	}
	report(c, .Invalid_Value, expr_span(c, item.value), "%s", "a duration is 'N per Event' (counted) or 'N of Clock' (timed); leave it out for a status that lasts until removed")
}

/*
`N per Event`, `N per Event(owner)`, `N per Event(field = owner)`: the status lasts N
occurrences of the event (of those whose entity field is the owner). It becomes a listener that
counts after the event's other listeners (priority above all of them).
*/
@(private="file")
check_counted_duration :: proc(c: ^Compiler, id: Decl_Id, info: ^Status_Info, item: Block_Item, values: ^Scope) {
	e := c.exprs[item.value]
	module := item_module(c.decls[id].module, item)
	unit := c.exprs[e.args[1]]
	name: string
	filter := false
	field_name := ""
	#partial switch unit.kind {
	case .Name:
		name = unit.name
	case .Call:
		name = unit.name
		names := arg_names_of(c, unit.arg_names)
		if len(unit.args) != 1 || c.exprs[unit.args[0]].kind != .Name || c.exprs[unit.args[0]].name != "owner" {
			report(c, .Invalid_Value, expr_span(c, e.args[1]), "a counted duration's filter is '(owner)' or '(field = owner)': 'per %s(owner)'", name)
			return
		}
		filter = true
		if names != nil {
			field_name = names[0]
		}
	case:
		report(c, .Invalid_Value, expr_span(c, e.args[1]), "a counted duration is 'N per Event' or 'N per Event(owner)'")
		return
	}
	ev := resolve_event(c, module, name, expr_span(c, e.args[1]))
	if ev == 0 {
		return
	}
	subject := i8(-1)
	if filter {
		fields := c.events[ev].fields
		for f, i in fields {
			if f.type == .Entity && (field_name == "" || f.name == field_name) {
				subject = i8(i)
				break
			}
		}
		if subject < 0 {
			if field_name == "" {
				report(c, .Invalid_Value, expr_span(c, e.args[1]), "'%s' has no Entity field to compare with the owner", name)
			} else {
				report(c, .Unknown_Field, expr_span(c, e.args[1]), "'%s' has no Entity field '%s'", name, field_name)
			}
			return
		}
	}
	n := e.args[0]
	if t, _ := check_operand(c, &n, values, .Number); t == .Invalid {
		return
	}
	info.duration_kind = .Counted
	info.duration = n
	l := Listener_Info{event = ev, phase = .After, priority = max(i64), subject = subject, span = item.span, tick = true}
	append(&info.listeners, l)
	note_listener(c, l)
}

@(private="file")
check_status_section :: proc(c: ^Compiler, id: Decl_Id, item: Block_Item, values: ^Scope) {
	d := c.decls[id]
	info := &c.statuses[d.index]
	if len(item.path) != 1 {
		report(c, .Unknown_Field, item.span, "unknown status section")
		return
	}
	switch item.path[0] {
	case "tags":
		for t in item.children {
			if t.kind != .Bare {
				report(c, .Invalid_Value, t.span, "the tags section lists tags, e.g. 'state.burning'")
				continue
			}
			if tag := resolve_tag_path(c, t, item_module(d.module, t)); tag != 0 {
				append(&info.tags, tag)
			}
		}
	case "abilities":
		check_ability_list(c, item.children, item_module(d.module, item), &info.abilities)
	case "ai":
		check_ai_hints(c, item.children, item_module(d.module, item), &info.hints)
	case "modifiers", "live_modifiers":
		live := item.path[0] == "live_modifiers"
		for m in item.children {
			if m.kind != .Field || len(m.path) != 2 || m.index != 0 {
				report(c, .Invalid_Value, m.span, "a modifier is 'attribute.bucket = value', e.g. 'armor.flat = 2'")
				continue
			}
			module := item_module(d.module, m)
			values.module = module
			target, found, reported := find_member(c, module, m.path[0], m.span)
			if reported {
				continue
			}
			if !found || c.decls[target].kind != .Attribute {
				best, dist := closest_decl(c, m.path[0], module, {.Attribute})
				if dist <= max(1, len(m.path[0]) / 3) {
					report(c, .Unknown_Name, m.span, "unknown attribute '%s'; did you mean '%s'?", m.path[0], best)
				} else {
					report(c, .Unknown_Name, m.span, "unknown attribute '%s'", m.path[0])
				}
				continue
			}
			attr := c.decls[target].index
			pipeline := c.pipelines[c.attributes[attr].pipeline]
			bucket := -1
			for b, i in pipeline.buckets {
				if b.name == m.path[1] {
					bucket = i
				}
			}
			if bucket < 0 {
				report(c, .Unknown_Name, m.span, "pipeline '%s' of '%s' has no bucket '%s'", c.decls[pipeline.decl].name, m.path[0], m.path[1])
				continue
			}
			value := m.value
			if live {
				// Live: the owner's attributes only; they become static dependencies of `attr`.
				scope := Scope{module = module, kind = .Attribute, attr_deps = &c.attributes[attr].deps, owner_is_self = true}
				t, random := check_operand(c, &value, &scope, .Number)
				if t == .Invalid {
					continue
				}
				if random {
					report(c, .Random_Not_Allowed, expr_span(c, value), "a live modifier must not be random: it is recomputed whenever it is read")
					continue
				}
			} else {
				t, _ := check_operand(c, &value, values, .Number)
				if t == .Invalid {
					continue
				}
			}
			append(&info.modifiers, Status_Modifier_Info{attr = attr, bucket = u8(bucket), live = live, value = value, span = m.span})
		}
	case:
		report(c, .Unknown_Field, item.span, "unknown status section '%s' (sections: tags, abilities, modifiers, live_modifiers, ai)", item.path[0])
	}
}

// Anchor chains (ends_with) must not loop: removing an anchor removes its links recursively.
// Each cycle is reported once, at its first member, with its path; a status that only leads
// into a cycle is not reported. Acyclic chains are limited to MAX_ANCHOR_DEPTH.
@(private="package")
check_status_anchors :: proc(c: ^Compiler) {
	MAX_ANCHOR_DEPTH :: 16
	n := len(c.statuses)
	for i in 1 ..< n {
		// Walk at most n steps: either the chain ends, returns to i, or loops elsewhere.
		depth := 0
		cycle := false
		smallest := i
		for a, steps := c.statuses[i].anchor, 0; a != 0 && steps < n; a, steps = c.statuses[a].anchor, steps + 1 {
			depth += 1
			if a == u32(i) {
				cycle = true
				break
			}
			smallest = min(smallest, int(a))
		}
		switch {
		case cycle && smallest == i:
			b := make([dynamic]u8, 0, 64, c.alloc)
			append(&b, c.decls[c.statuses[i].decl].name)
			for a := c.statuses[i].anchor; ; a = c.statuses[a].anchor {
				append(&b, " -> ")
				append(&b, c.decls[c.statuses[a].decl].name)
				if a == u32(i) {
					break
				}
			}
			report(c, .Declaration_Cycle, c.decls[c.statuses[i].decl].name_span,
				"status '%s' depends on itself through 'ends_with': %s", c.decls[c.statuses[i].decl].name, string(b[:]))
		case !cycle && depth > MAX_ANCHOR_DEPTH && depth < n:
			report(c, .Declaration_Cycle, c.decls[c.statuses[i].decl].name_span,
				"the 'ends_with' chain of status '%s' is %d long (at most %d)", c.decls[c.statuses[i].decl].name, depth, MAX_ANCHOR_DEPTH)
		}
	}
}

// MARK: helpers

@(private="file")
enum_value :: proc(c: ^Compiler, item: Block_Item, names: []string) -> int {
	e := c.exprs[item.value]
	if e.kind == .Enum {
		for n, i in names {
			if n == e.name {
				return i + 1
			}
		}
	}
	b := make([dynamic]u8, 0, 64, c.alloc)
	for n, i in names {
		if i > 0 {
			append(&b, ", ")
		}
		append(&b, ".")
		append(&b, n)
	}
	report(c, .Invalid_Value, expr_span(c, item.value), "'%s' must be one of %s", item.path[0], string(b[:]))
	return 0
}

@(private="file")
fold_value :: proc(c: ^Compiler, value: Expr_Id, type: Value_Type, random: bool, what: string) -> (Value, bool) {
	if type == .Invalid {
		return {}, false
	}
	if type != .Number || random {
		report(c, .Invalid_Value, expr_span(c, value), "%s must be a fixed number", what)
		return {}, false
	}
	return fold_expr(c, value, expr_span(c, value))
}

// `Game_Time :: clock` declarations get their Clock_Id before anything is checked.
@(private="package")
reserve_clocks :: proc(c: ^Compiler) {
	for i in 1 ..< len(c.decls) {
		if c.decls[i].kind != .Clock {
			continue
		}
		if len(c.clocks) >= MAX_CLOCKS {
			report(c, .Too_Many_Definitions, c.decls[i].name_span, "too many clocks (at most %d; raise ARBITER_MAX_CLOCKS)", MAX_CLOCKS - 1)
			continue
		}
		c.decls[i].index = u32(len(c.clocks))
		append(&c.clocks, Decl_Id(i))
	}
}

// The clock a unit names (`of Game_Time`): its index in c.clocks, or 0 (reported).
@(private="file")
resolve_clock :: proc(c: ^Compiler, module: u16, unit: Expr_Id) -> u32 {
	e := c.exprs[unit]
	if e.kind == .Name {
		if found, ok := c.modules[module].decls[e.name]; ok && c.decls[found].kind == .Clock && c.decls[found].index != 0 {
			return c.decls[found].index
		}
	}
	report(c, .Unknown_Name, expr_span(c, unit), "%s", "'of' needs a clock: declare one with 'Game_Time :: clock', then 'N of Game_Time'")
	return 0
}

// `every N of Clock { statements }`: N over the status's values, the body like a hook's (owner,
// source, stacks; end_self()).
@(private="file")
check_every :: proc(c: ^Compiler, id: Decl_Id, info: ^Status_Info, item: Block_Item, values: ^Scope) {
	e := c.exprs[item.value]
	if e.kind != .Call || e.name != "of" || len(e.args) != 2 {
		report(c, .Invalid_Value, item.span, "%s", "a periodic effect is 'every N of Clock { ... }'")
		return
	}
	module := item_module(c.decls[id].module, item)
	clock := resolve_clock(c, module, e.args[1])
	if clock == 0 {
		return
	}
	period := e.args[0]
	if t, _ := check_operand(c, &period, values, .Number); t == .Invalid {
		return
	}
	vars := vars_take(c)
	defer vars_give(c, vars)
	visible := make([dynamic]u8, 0, 16, c.alloc)
	scope := status_scope(c, module, &vars, &visible, true, id)
	append(&vars, Var_Info{name = "", type = .Status}) // the instance (hidden): end_self()
	scope.listener = true
	filter := item.filter
	if filter != 0 {
		if t, _ := check_operand(c, &filter, &scope, .Bool); t == .Invalid {
			return
		}
	}
	check_body(c, item.body, &scope)
	if len(vars) > MAX_VARS {
		report(c, .Expression_Too_Complex, item.span, "this periodic effect has too many locals (at most %d)", MAX_VARS - LISTENER_PARAMS)
		return
	}
	append(&info.everies, Every_Info{clock = clock, period = period, filter = filter, body = item.body, span = item.span})
}


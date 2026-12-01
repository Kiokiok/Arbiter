#+vet unused shadowing style explicit-allocators
package arbiter

import "core:strings"

/*
Events and listeners.

	Damaged :: event(target: Entity, kind: Tag) [amount]   // [ ]: before-listeners may change it

	emit Damaged(t, damage.fire) [7] {   // or by name: emit Damaged(t, kind = damage.fire) [amount = 7]
	    modify(t.hp, -ev.amount)        // runs after the before-listeners, unless one cancelled
	}

	on before Damaged[-10] when [ev.target == owner && ev.kind == damage.fire] {     // [-10]: priority
	    ev.amount = floor(ev.amount / 2)
	}

- An emit runs the before-listeners, then its body (skipped if a listener set `ev.cancelled`),
  then the after-listeners (skipped too). `return` is not allowed in an emit body: the
  after-listeners must run.
- In a listener, `ev.<field>` reads the payload. Before-listeners may assign `mut` fields and
  `ev.cancelled` (user events only: lifecycle events cannot be cancelled).
- Listener procs take (owner, source, stacks, instance, payload..., cancelled) in registers;
  the payload variables are named `ev.<field>`, so reads and writes are plain variables.
- `when [ev.<entity field> == owner]` (a top-level conjunct) makes the listener a subject
  listener: dispatch finds it through that entity instead of scanning every listener.
- Lifecycle events are declared in module `arbiter` (PRELUDE_SOURCE), visible in every module.
*/

@(private="package")
Event_Field_Info :: struct {
	name:   string,
	type:   Value_Type,
	mut:    bool,
	phases: bit_set[Listener_Phase], // listener phases that may write it (`mut` fields: before)
	check:  u32,                     // .Outcome fields: the check
	span:   Span,
}

@(private="package")
Event_Info :: struct {
	decl:        Decl_Id,
	fields:      [dynamic]Event_Field_Info,
	cancellable: bool,
	checked:     bool,
	check:       u32, // a check's event: the check (index in c.checks)
	priorities:  [dynamic]i64, // distinct listener priorities, sorted: band = index
	subjects:    bit_set[0 ..< MAX_EVENT_FIELDS; u32],
	listeners:   u32,
	phase_listeners: [Listener_Phase]u32,
}

@(private="package")
Listener_Info :: struct {
	event:    u32, // index in c.events
	phase:    Listener_Phase,
	priority: i64,
	subject:  i8,
	filter:   Expr_Id,
	body:     []Stmt_Id,
	span:     Span,
	reaction: bool,
	costs:    [dynamic]Ability_Cost_Info, // a reaction's, in the listener's scope
	instance_only: bool, // `on source_lost`: only the instance whose source was lost
	tick:     bool, // a counted duration's listener (`N per Event`): counts the instance down
}

@(private="package")
PRELUDE_MODULE :: "arbiter"

// Lifecycle events, in the order of `Lifecycle_Event`.
@(private="package", rodata)
PRELUDE_SOURCE := `
Status_Applied   :: event(target: Entity, status: Status, source: Entity)
Status_Removed   :: event(target: Entity, status: Status, source: Entity)
Entity_Spawned   :: event(entity: Entity)
Entity_Destroyed :: event(entity: Entity)
Resource_Changed :: event(entity: Entity, resource: Resource, old, new)
Ability_Used     :: event(caster: Entity, ability: Ability, target: Entity, targets, level)
Source_Lost      :: event(target: Entity, status: Status, source: Entity)
`

@(private="package")
reserve_events :: proc(c: ^Compiler) {
	for i in 1 ..< len(c.decls) {
		if c.decls[i].kind == .Event {
			if len(c.events) >= int(max(u16)) {
				report(c, .Too_Many_Definitions, c.decls[i].name_span, "too many events (at most %d)", int(max(u16)) - 1)
				continue
			}
			c.decls[i].index = u32(len(c.events))
			// Lifecycle events cannot be cancelled, except an ability being used (a counterspell).
			cancellable := c.decls[i].module != 0 || c.decls[i].name == "Ability_Used"
			append(&c.events, Event_Info{decl = Decl_Id(i), cancellable = cancellable})
		}
	}
}

@(private="package")
check_event :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	if d.index == 0 {
		return
	}
	info := &c.events[d.index]
	info.fields = make([dynamic]Event_Field_Info, 0, 4, c.alloc)
	info.priorities = make([dynamic]i64, 0, 2, c.alloc)
	// `(given) [adjustable]`: the adjustable ones are what before-listeners may change.
	for list, adjustable in ([2][]Param{d.params, d.factors}) {
		for f in list {
			if f.name == "cancelled" {
				report(c, .Invalid_Value, f.span, "'cancelled' is built into every event")
				continue
			}
			dup := false
			for g in info.fields {
				dup ||= g.name == f.name
			}
			if dup {
				report(c, .Duplicate_Field, f.span, "field '%s' is declared twice", f.name)
				continue
			}
			if len(info.fields) == MAX_EVENT_FIELDS {
				report(c, .Too_Many_Definitions, f.span, "event '%s' has too many fields (at most %d)", d.name, MAX_EVENT_FIELDS)
				break
			}
			phases: bit_set[Listener_Phase] = adjustable == 1 ? {.Before} : {}
			append(&info.fields, Event_Field_Info{name = f.name, type = f.type, mut = adjustable == 1, phases = phases, span = f.span})
		}
	}
	info.checked = true
	c.decls[id].state = .Resolved
}

// The event a name refers to (index in c.events), reporting unknown names.
@(private="package")
resolve_event :: proc(c: ^Compiler, module: u16, name: string, span: Span) -> u32 {
	target, found := c.modules[module].decls[name]
	if found && c.decls[target].kind == .Event {
		return c.decls[target].index
	}
	if found && c.decls[target].kind == .Check && c.decls[target].index != 0 {
		return c.checks[c.decls[target].index].event // a check is also an event
	}
	best, dist := closest_decl(c, name, module, {.Event})
	switch {
	case found:
		report(c, .Invalid_Value, span, "'%s' is not an event (it is %s)", name, with_article(DECL_KIND_NAME[c.decls[target].kind]))
	case dist <= max(1, len(name) / 3):
		report(c, .Unknown_Name, span, "unknown event '%s'; did you mean '%s'?", name, best)
	case:
		report(c, .Unknown_Name, span, "unknown event '%s'", name)
	}
	return 0
}

// Payload variables `ev.<field>` and `ev.cancelled`, consecutive from the current count.
// `phase` is the listener's phase (nil: an emit body, where nothing is writable).
@(private="package")
add_payload_vars :: proc(c: ^Compiler, s: ^Scope, event: u32, phase: Maybe(Listener_Phase), why: string) -> []u8 {
	info := c.events[event]
	ph, in_listener := phase.?
	ids := make([]u8, len(info.fields) + 1, c.alloc)
	for f, i in info.fields {
		ids[i] = u8(len(s.vars))
		writable := in_listener && ph in f.phases
		reason := why
		switch {
		case writable:
		case !in_listener:
		case info.check != 0 && f.phases != {}:
			reason = ph == .After ? "after-listeners only react: the check is decided" : "only decided-listeners change the outcome"
		case info.check != 0:
			reason = "listeners change a check's adjustable values (and, when decided, its outcome), not its given values or results"
		case ph == .Before:
			reason = "it is not adjustable: list it in the event's brackets, '(...) [amount]'"
		}
		append(s.vars, Var_Info{name = strings.concatenate({"ev.", f.name}, c.alloc), type = f.type, readonly = !writable, why = reason, check = f.check, span = f.span})
	}
	ids[len(info.fields)] = u8(len(s.vars))
	cancel_ok := in_listener && ph == .Before && info.cancellable
	cancel_why := why
	switch {
	case info.check != 0:
		cancel_why = "checks cannot be cancelled (a decided-listener may force the outcome)"
	case in_listener && ph == .Before && !info.cancellable:
		cancel_why = "lifecycle events cannot be cancelled"
	}
	append(s.vars, Var_Info{name = "ev.cancelled", type = .Bool, readonly = !cancel_ok, why = cancel_why})
	return ids
}

// A listener inside a status: `on [before|after] Event[priority] [when [cond]] { body }`, or
// the hook `on source_lost { }` (this instance's source was destroyed or unloaded).
@(private="package")
check_listener :: proc(c: ^Compiler, status: Decl_Id, item: Block_Item) -> (info: Listener_Info, ok: bool) {
	d := c.decls[status]
	module := item_module(d.module, item)
	name := item.path[0]
	info = Listener_Info{phase = item.phase, subject = -1, body = item.body, span = item.span, reaction = item.reaction}
	switch name {
	case "turn_start", "turn_end":
		report(c, .Unknown_Field, item.span, "'on %s' is gone: the game declares its turn events, e.g. 'Turn_Started :: event(entity: Entity)', and a status listens with 'on after Turn_Started when [ev.entity == owner]'", name)
		return
	case "source_lost":
		if item.phase == .Before {
			report(c, .Invalid_Value, item.span, "'on %s' is a hook: it has no before or after", name)
			return
		}
		info.event = u32(Lifecycle_Event.Source_Lost)
		info.subject = 0 // ev.target == owner
		info.instance_only = true
	case:
		if _, found := c.modules[module].decls[name]; !found && name[0] >= 'a' && name[0] <= 'z' && !strings.contains(name, "::") {
			report(c, .Unknown_Field, item.span, "unknown hook 'on %s' (hooks: on source_lost; or 'on [before|after] Event')", name)
			return
		}
		info.event = resolve_event(c, module, name, item.span)
		if info.event == 0 {
			return
		}
	}

	if item.priority != 0 {
		scope := Scope{module = module}
		value := item.priority
		t, random := check_expr(c, &value, &scope)
		if t == .Invalid {
			return
		}
		v, folded := Value{}, false
		if t == .Number && !random {
			v, folded = fold_expr(c, value, expr_span(c, value))
		}
		n := number_floor(v.num)
		if !folded || v.num.i & 0xFFFF != 0 || n < -1000 || n > 1000 {
			report(c, .Invalid_Value, expr_span(c, item.priority), "a priority is a fixed whole number from -1000 to 1000 (lower runs first; default 0)")
			return
		}
		info.priority = n
	}

	vars := vars_take(c)
	defer vars_give(c, vars)
	visible := make([dynamic]u8, 0, 16, c.alloc)
	scope := status_scope(c, module, &vars, &visible, true, status)
	append(&vars, Var_Info{name = "", type = .Status}) // the instance (hidden): end_self()
	if info.phase == .Decided && c.events[info.event].check == 0 {
		report(c, .Invalid_Value, item.span, "%s", "only checks have a 'decided' phase (use before or after)")
		return
	}
	why := info.phase == .Before ? "" : "only before-listeners change the event"
	for v in add_payload_vars(c, &scope, info.event, info.phase, why) {
		append(&visible, v)
	}
	scope.listener = true
	scope.event = info.event
	scope.decided = info.phase == .Decided

	if item.filter != 0 {
		filter := item.filter
		t, _ := check_operand(c, &filter, &scope, .Bool)
		if t == .Invalid {
			return
		}
		info.filter = filter
		if info.subject < 0 {
			info.subject = find_subject(c, filter, c.events[info.event])
		}
	}
	if item.reaction {
		info.costs = check_costs(c, module, item.children, &scope, "the decision shows it before anything happens")
		if len(info.costs) > MAX_REACTION_COSTS {
			report(c, .Too_Many_Definitions, item.span, "a reaction has at most %d costs", MAX_REACTION_COSTS)
		}
	}
	check_body(c, item.body, &scope)
	if len(vars) > MAX_VARS {
		report(c, .Expression_Too_Complex, item.span, "this listener has too many locals (at most %d)", MAX_VARS - len(c.events[info.event].fields) - LISTENER_PARAMS - 1)
		return
	}
	return info, true
}

// `ev.<entity field> == owner` as a top-level conjunct of the filter: that field's index.
@(private="file")
find_subject :: proc(c: ^Compiler, filter: Expr_Id, event: Event_Info) -> i8 {
	e := c.exprs[filter]
	if e.kind != .Binary {
		return -1
	}
	#partial switch e.op {
	case .And_And:
		if s := find_subject(c, e.args[0], event); s >= 0 {
			return s
		}
		return find_subject(c, e.args[1], event)
	case .Eq_Eq:
		a, b := c.exprs[e.args[0]], c.exprs[e.args[1]]
		for pair in ([2][2]Expr{{a, b}, {b, a}}) {
			field, owner := pair[0], pair[1]
			is_owner := owner.kind == .Name && owner.local == .Var && owner.local_index == 0
			is_field := field.kind == .Name && field.local == .Var && field.type == .Entity &&
			            int(field.local_index) >= LISTENER_PARAMS && int(field.local_index) < LISTENER_PARAMS + len(event.fields)
			if is_owner && is_field {
				return i8(int(field.local_index) - LISTENER_PARAMS)
			}
		}
	}
	return -1
}

// `emit Event(given) [adjustable] { body }` (effects only).
@(private="package")
check_emit :: proc(c: ^Compiler, id: Stmt_Id, s: ^Scope) -> (random: bool) {
	st := c.stmts[id]
	if !s.effect {
		report(c, .Not_Available, st.span, "only effects can emit events")
		return
	}
	event := resolve_event(c, s.module, st.name, st.name_span)
	if event == 0 {
		return
	}
	if c.events[event].check != 0 {
		report(c, .Invalid_Value, st.name_span, "'%s' is a check: run it with '%s<actor>(...)'", st.name, st.name)
		return
	}
	info := c.events[event]
	given := make([]bool, len(info.fields), c.alloc)
	ok := true
	// The fields of each list, in order: given ones in parentheses, adjustable ones in brackets.
	lists: [2][dynamic]int
	for l in 0 ..< 2 {
		lists[l] = make([dynamic]int, 0, len(info.fields), c.alloc)
	}
	for f, i in info.fields {
		append(&lists[int(f.mut)], i)
	}
	positions: [2]int
	complete := true // every field was placed (else "does not give" would only repeat the error)
	for &init in c.stmts[id].fields {
		list := lists[int(init.adjust)]
		field := -1
		if init.name == "" {
			at := positions[int(init.adjust)]
			positions[int(init.adjust)] += 1
			if at >= len(list) {
				other := lists[int(!init.adjust)][:]
				hint := ""
				if !init.adjust && len(other) > 0 {
					hint = strings.concatenate({": adjustable ones go in brackets, '[", names_list(c, info, other), "]'"}, c.alloc)
				}
				report(c, .Wrong_Argument_Count, init.span, "'%s' has %d %s field%s (%s)%s", st.name, len(list),
					init.adjust ? "adjustable" : "given", len(list) == 1 ? "" : "s", names_list(c, info, list[:]), hint)
				ok = false
				complete = false
				break
			}
			field = list[at]
		} else {
			for f, i in info.fields {
				if f.name == init.name {
					field = i
				}
			}
			if field >= 0 && info.fields[field].mut != init.adjust {
				if init.adjust {
					report(c, .Invalid_Value, init.span, "'%s' is given in parentheses: only adjustable fields go in brackets", init.name)
				} else {
					report(c, .Invalid_Value, init.span, "'%s' is adjustable by listeners: give it in brackets, '[%s = ...]'", init.name, init.name)
				}
				given[field] = true
				ok = false
				continue
			}
		}
		if field < 0 {
			report_no_field(c, init.span, event, init.name)
			ok = false
			continue
		}
		if given[field] {
			report(c, .Duplicate_Field, init.span, "field '%s' is given twice", info.fields[field].name)
			ok = false
			continue
		}
		given[field] = true
		init.field = u8(field)
		t, r := check_operand(c, &init.expr, s, info.fields[field].type)
		random ||= r
		ok &&= t != .Invalid
	}
	for f, i in info.fields {
		if !given[i] && complete {
			report(c, .Missing_Field, st.span, "this emit does not give field '%s' of '%s'", f.name, st.name)
			ok = false
		}
	}
	if !ok {
		return
	}
	mark := len(s.visible)
	vars := add_payload_vars(c, s, event, nil, "only before-listeners change the event, and they have run")
	for v in vars {
		append(s.visible, v)
	}
	c.stmts[id].vars = vars
	c.stmts[id].event = event
	outer := s.event
	s.event = event
	s.emit_depth += 1
	r := check_body_random(c, st.body, s)
	s.emit_depth -= 1
	s.event = outer
	resize(s.visible, mark)
	return random || r
}

@(private="package")
report_no_field :: proc(c: ^Compiler, span: Span, event: u32, name: string) {
	info := c.events[event]
	report(c, .Unknown_Name, span, "event '%s' has no field '%s'%s", c.decls[info.decl].name, name, field_list(c, info))
}

@(private="file")
names_list :: proc(c: ^Compiler, info: Event_Info, fields: []int) -> string {
	if len(fields) == 0 {
		return "none"
	}
	b := strings.builder_make(c.alloc)
	for f, i in fields {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, info.fields[f].name)
	}
	return strings.to_string(b)
}

@(private="file")
field_list :: proc(c: ^Compiler, info: Event_Info) -> string {
	if len(info.fields) == 0 {
		return " (it has no fields)"
	}
	b := strings.builder_make(c.alloc)
	strings.write_string(&b, " (fields: ")
	for f, i in info.fields {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, f.name)
	}
	strings.write_string(&b, ")")
	return strings.to_string(b)
}

// Bands: the distinct priorities of an event's listeners, sorted.
@(private="package")
note_listener :: proc(c: ^Compiler, l: Listener_Info) {
	info := &c.events[l.event]
	info.listeners += 1
	info.phase_listeners[l.phase] += 1
	if l.subject >= 0 {
		info.subjects += {int(l.subject)}
	}
	for p, i in info.priorities {
		if p == l.priority {
			return
		}
		if p > l.priority {
			inject_at(&info.priorities, i, l.priority)
			return
		}
	}
	append(&info.priorities, l.priority)
}

@(private="package")
listener_band :: proc(c: ^Compiler, l: Listener_Info) -> u8 {
	for p, i in c.events[l.event].priorities {
		if p == l.priority {
			return u8(i)
		}
	}
	return 0
}

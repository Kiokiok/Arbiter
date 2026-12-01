#+vet unused shadowing style explicit-allocators
package arbiter

/*
Checks every index the runtime follows without bounds checks: attribute, resource, bucket and
proc references, the shared list ranges, template rows, and tag parents. Like `verify_proc` for
bytecode, a failure here is a compiler bug reported at load (E0499), never a memory error at
runtime. Tags must list their parent first, which also guarantees ancestor walks terminate.
*/
@(private="package")
verify_defs :: proc "contextless" (defs: ^Defs) -> (ok: bool, what: string) {
	n_attrs := len(defs.attributes)
	n_res := len(defs.resources)
	if n_attrs > MAX_ATTRIBUTES || n_res > MAX_RESOURCES || len(defs.tags) > MAX_TAGS {
		return false, "table larger than its runtime row"
	}
	range_ok :: proc "contextless" (r: Def_Range, n: int) -> bool {
		return int(r.first) + int(r.count) <= n
	}
	list_ok :: proc "contextless" (defs: ^Defs, r: Def_Range, limit: int) -> bool {
		if !range_ok(r, len(defs.attr_lists)) {
			return false
		}
		for x in defs.attr_lists[r.first:][:r.count] {
			if x == 0 || int(x) >= limit {
				return false
			}
		}
		return true
	}
	proc_ok :: proc "contextless" (defs: ^Defs, p: Proc_Id, ctx: Proc_Ctx) -> bool {
		return p > 0 && int(p) < len(defs.procs) && defs.procs[p].ctx == ctx
	}

	for p in defs.pipelines[1:] {
		if !range_ok(p.buckets, len(defs.buckets)) || p.buckets.count > MAX_BUCKETS {
			return false, "pipeline buckets"
		}
	}
	for a in defs.attributes[1:] {
		if a.pipeline == 0 || int(a.pipeline) >= len(defs.pipelines) {
			return false, "attribute pipeline"
		}
		if !proc_ok(defs, a.recompute, .Attribute) || u32(defs.procs[a.recompute].buckets) != defs.pipelines[a.pipeline].buckets.count {
			return false, "attribute recompute proc"
		}
		if a.recompute_empty != 0 && (!proc_ok(defs, a.recompute_empty, .Attribute) || defs.procs[a.recompute_empty].buckets != 0) {
			return false, "attribute empty-bucket recompute proc" // it must read no bucket
		}
		if !list_ok(defs, a.deps, n_attrs) || !list_ok(defs, a.dependents, n_attrs) || !list_ok(defs, a.resources, n_res) {
			return false, "attribute lists"
		}
	}
	for r in defs.resources[1:] {
		if r.max != 0 && !proc_ok(defs, r.max, .Resource) {
			return false, "resource max proc"
		}
		if !list_ok(defs, r.deps, n_attrs) {
			return false, "resource deps"
		}
	}
	for e in defs.effects[1:] {
		if e.body == 0 || int(e.body) >= len(defs.procs) || .Effect not_in defs.procs[e.body].flags ||
		   !range_ok(e.params, len(defs.param_types)) || e.params.count != u32(defs.procs[e.body].params) ||
		   e.params.count > MAX_EFFECT_PARAMS {
			return false, "effect"
		}
	}
	for f in defs.formulas[1:] {
		if f.body == 0 || int(f.body) >= len(defs.procs) || defs.procs[f.body].ctx != .None || defs.procs[f.body].params != 0 {
			return false, "formula body"
		}
	}
	value_proc_ok :: proc "contextless" (defs: ^Defs, p: Proc_Id) -> bool {
		return p == 0 || (int(p) < len(defs.procs) && defs.procs[p].ctx == .None && defs.procs[p].params == STATUS_PARAMS && .Effect not_in defs.procs[p].flags)
	}
	for sd in defs.statuses[1:] {
		if int(sd.anchor) >= len(defs.statuses) || !value_proc_ok(defs, sd.duration) || !value_proc_ok(defs, sd.power) ||
		   (sd.duration_kind != .Permanent && sd.duration == 0) ||
		   !range_ok(sd.tags, len(defs.status_tags)) || !range_ok(sd.modifiers, len(defs.status_modifiers)) {
			return false, "status"
		}
		for tag in defs.status_tags[sd.tags.first:][:sd.tags.count] {
			if tag == 0 || int(tag) >= len(defs.tags) {
				return false, "status tag"
			}
		}
		for m in defs.status_modifiers[sd.modifiers.first:][:sd.modifiers.count] {
			if m.attribute == 0 || int(m.attribute) >= n_attrs || u32(m.bucket) >= defs.pipelines[defs.attributes[m.attribute].pipeline].buckets.count {
				return false, "status modifier target"
			}
			live_ok := m.value != 0 && int(m.value) < len(defs.procs) && defs.procs[m.value].ctx == .Attribute && .Live in defs.procs[m.value].flags
			if m.live ? !live_ok : (m.value == 0 || !value_proc_ok(defs, m.value)) {
				return false, "status modifier value"
			}
		}
		if !range_ok(sd.listeners, len(defs.listeners)) || int(sd.cue) >= len(defs.cues) {
			return false, "status listeners or cue"
		}
		if !abilities_ok(defs, defs.status_abilities, sd.abilities) || !hints_ok(defs, sd.hints) {
			return false, "status abilities or hints"
		}
	}
	for cd in defs.checks[1:] {
		if cd.event == 0 || int(cd.event) >= len(defs.events) || !range_ok(cd.outcomes, len(defs.check_outcomes)) || cd.outcomes.count == 0 {
			return false, "check"
		}
		ev := defs.events[cd.event]
		n := int(cd.first_result) + int(cd.n_results) + 1
		b := cd.body
		if u32(n) != ev.fields.count || int(cd.first_factor) != CHECK_FIXED + int(cd.n_params) || cd.first_result < cd.first_factor ||
		   b == 0 || int(b) >= len(defs.procs) || int(defs.procs[b].params) != n || .Effect in defs.procs[b].flags || defs.procs[b].ctx != .None {
			return false, "check layout"
		}
	}
	for ev, i in defs.events {
		if ev.check != 0 && (int(ev.check) >= len(defs.checks) || int(defs.checks[ev.check].event) != i) {
			return false, "check event"
		}
	}
	for area in defs.areas[1:] {
		if !range_ok(area.params, len(defs.area_params)) || area.params.count > MAX_AREA_PARAMS {
			return false, "area"
		}
	}
	for ab in defs.abilities[1:] {
		n := ABILITY_PARAMS + int(ab.params.count)
		query_ok :: proc "contextless" (defs: ^Defs, p: Proc_Id, n: int) -> bool {
			return p == 0 || (int(p) < len(defs.procs) && defs.procs[p].ctx == .None && int(defs.procs[p].params) == n && .Effect not_in defs.procs[p].flags)
		}
		r := ab.resolve
		if !range_ok(ab.params, len(defs.param_types)) || n > MAX_EFFECT_PARAMS || !range_ok(ab.costs, len(defs.ability_costs)) ||
		   !query_ok(defs, ab.requires, n) || !query_ok(defs, ab.filter, n) || !query_ok(defs, ab.level, n) ||
		   !range_ok(ab.tags, len(defs.ability_tags)) ||
		   r == 0 || int(r) >= len(defs.procs) || .Effect not_in defs.procs[r].flags || int(defs.procs[r].params) != n ||
		   !query_ok(defs, ab.range.proc_, n) || !query_ok(defs, ab.count.proc_, n) ||
		   !range_ok(ab.area_args, len(defs.ability_values)) || ab.area_args.count > MAX_AREA_PARAMS ||
		   (ab.target == .Area) != (ab.area != 0) || int(ab.area) >= len(defs.areas) ||
		   (ab.target == .Area && ab.area_args.count != defs.areas[ab.area].params.count) {
			return false, "ability"
		}
		if int(ab.measure) >= len(defs.tags) || int(ab.sight_kind) >= len(defs.tags) {
			return false, "ability measure or sight"
		}
		for v in defs.ability_values[ab.area_args.first:][:ab.area_args.count] {
			if !query_ok(defs, v.proc_, n) {
				return false, "ability area value"
			}
		}
		for cost in defs.ability_costs[ab.costs.first:][:ab.costs.count] {
			if cost.resource == 0 || int(cost.resource) >= n_res || cost.value == 0 || !query_ok(defs, cost.value, n) {
				return false, "ability cost"
			}
		}
		for t in defs.ability_tags[ab.tags.first:][:ab.tags.count] {
			if t == 0 || int(t) >= len(defs.tags) {
				return false, "ability tag"
			}
		}
	}
	if len(defs.events) < len(Lifecycle_Event) {
		return false, "lifecycle events"
	}
	for ev in defs.events[1:] {
		if !range_ok(ev.fields, len(defs.event_fields)) || ev.fields.count > MAX_EVENT_FIELDS {
			return false, "event fields"
		}
	}
	for l in defs.listeners[1:] {
		if l.event == 0 || int(l.event) >= len(defs.events) {
			return false, "listener event"
		}
		ev := defs.events[l.event]
		p := l.body
		if l.tick {
			if p != 0 || l.phase != .After {
				return false, "counted duration"
			}
		} else if p == 0 || int(p) >= len(defs.procs) || defs.procs[p].flags & {.Effect, .Listener} != {.Effect, .Listener} ||
		   int(defs.procs[p].params) != LISTENER_PARAMS + int(ev.fields.count) + 1 {
			return false, "listener body"
		}
		if l.subject >= 0 && (u32(l.subject) >= ev.fields.count || defs.event_fields[ev.fields.first + u32(l.subject)].type != .Entity) {
			return false, "listener subject"
		}

	}
	for r in defs.reactions[1:] {
		if r.status == 0 || int(r.status) >= len(defs.statuses) || r.listener == 0 || int(r.listener) >= len(defs.listeners) ||
		   !range_ok(r.costs, len(defs.reaction_costs)) || r.costs.count > MAX_REACTION_COSTS {
			return false, "reaction"
		}
		for res in defs.reaction_costs[r.costs.first:][:r.costs.count] {
			if res == 0 || int(res) >= n_res {
				return false, "reaction cost"
			}
		}
	}
	for t, i in defs.tags {
		if i > 0 && int(t.parent) >= i {
			return false, "tag parent must come first"
		}
	}
	for t in defs.templates {
		if int(t.row) + n_attrs > len(defs.template_rows) || !range_ok(t.tags, len(defs.template_tags)) ||
		   !range_ok(t.resources, len(defs.template_resources)) {
			return false, "template ranges"
		}
		for tag in defs.template_tags[t.tags.first:][:t.tags.count] {
			if tag == 0 || int(tag) >= len(defs.tags) {
				return false, "template tag"
			}
		}
		for v in defs.template_resources[t.resources.first:][:t.resources.count] {
			if v.resource == 0 || int(v.resource) >= n_res {
				return false, "template resource"
			}
		}
		if !range_ok(t.statuses, len(defs.template_statuses)) {
			return false, "template statuses"
		}
		for st in defs.template_statuses[t.statuses.first:][:t.statuses.count] {
			if st == 0 || int(st) >= len(defs.statuses) {
				return false, "template status"
			}
		}
		if !abilities_ok(defs, defs.template_abilities, t.abilities) {
			return false, "template abilities"
		}
	}
	for ab in defs.abilities[1:] {
		if !hints_ok(defs, ab.hints) {
			return false, "ability hints"
		}
	}
	return true, ""
}

@(private="file")
abilities_ok :: proc "contextless" (defs: ^Defs, table: []Ability_Id, r: Def_Range) -> bool {
	if u64(r.first) + u64(r.count) > u64(len(table)) {
		return false
	}
	for ab in table[r.first:][:r.count] {
		if ab == 0 || int(ab) >= len(defs.abilities) {
			return false
		}
	}
	return true
}

@(private="file")
hints_ok :: proc "contextless" (defs: ^Defs, r: Def_Range) -> bool {
	if u64(r.first) + u64(r.count) > u64(len(defs.hints)) {
		return false
	}
	for h in defs.hints[r.first:][:r.count] {
		if h.key == 0 || int(h.key) > len(defs.hint_keys) || (h.type != .Number && h.type != .Tag) ||
		   (h.type == .Tag && (h.value.tag == 0 || int(h.value.tag) >= len(defs.tags))) {
			return false
		}
	}
	return true
}

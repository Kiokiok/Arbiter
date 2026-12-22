#+vet unused shadowing style explicit-allocators
package arbiter

import "core:fmt"
import "core:io"
import "core:strconv"

/*
Combat log: a ring of fixed-size records, readable by cursor. Records hold ids, not strings;
`write_log_record` formats them (canonical text, used by golden tests).

P2 logs the changes made through the API; checks, events and breakdowns come in P4 and P5.
Attribute *final* values are computed lazily, so the log records the inputs that changed
(bases, modifiers), not recomputed results.
*/

Log_Kind :: enum u8 {
	Entity_Spawned,   // id: template
	Entity_Destroyed,
	Base_Set,         // id: attribute; old/new: Number.i
	Modifier_Added,   // id: attribute; old: bucket; new: value (Number.i)
	Modifier_Removed, // id: attribute; old: bucket; new: value (Number.i)
	Resource_Set,     // id: resource; old/new: Number.i
	Tag_Added,        // id: tag
	Tag_Removed,      // id: tag
	Status_Applied,   // id: status; old: stacks; new: remaining
	Status_Changed,   // re-applied (refresh, extend, stack): same fields
	Status_Removed,   // id: status
	Status_Expired,   // id: status
	Action_Aborted,   // id: the Budget that ran out
	Status_Refused,   // id: status; its `ends_with` anchor was missing (entity: the target)
	Ability_Used,     // entity: caster; id: ability; old: the first target (Entity bits); new: target count
	Ability_Cancelled, // entity: caster; id: ability (a before-listener cancelled it)
	Scope_Begin,      // aux: Log_Scope. Check: id check, entity actor, old opponent (bits). Event: id event, new phase
	Scope_End,        // aux: Log_Scope (an ability use is opened by its Ability_Used record)
	Field_Changed,    // a listener changed an event's field: id = event << 16 | the listener's status; aux: field; old/new: raw values
	Draw,             // aux: Draw_Kind; old, new: see Draw_Kind
	Check_Result,     // id: check; aux: payload slot; new: Number.i
	Check_Outcome,    // id: check; new: outcome (1..n); live: forced by a listener
	Check_Retry,      // id: check; aux: the retrying listener's status
	Reaction,         // entity: the reactor; id: its status; aux: reaction; new: 1 accepted, 0 declined
	Use_Failed,       // entity: caster; id: ability; aux: Fail_Reason (an ability used from DSL code)
	Ability_Granted,  // id: ability (Odin or DSL; template and status grants are not logged)
	Ability_Revoked,  // id: ability
	Entity_Dormant,   // new: 1 dormant, 0 active again
	Entity_Unloaded,  // unload_entity: removed without events
	Entity_Deserialized,  // id: template (deserialize_entity)
	Definition_Dropped, // a deserialized reference to a definition no longer loaded: aux Def_Kind, old: its Stable_Id (aux .Pipeline: a modifier's bucket, id its attribute)
}

Log_Record :: struct {
	seq:    u64,
	entity: Entity,
	old:    i64,
	new:    i64,
	id:     u32,
	kind:   Log_Kind,
	live:   bool, // Modifier_*: a live modifier (its value is evaluated on read: none logged)
	aux:    u16,  // Modifier_*: the status that granted it (0: added through the API)
}
#assert(size_of(Log_Record) == 40)

LOG_CAPACITY :: LOG_RING_BYTES / size_of(Log_Record)

Log :: struct {
	records: [LOG_CAPACITY]Log_Record,
	next:    u64, // sequence number of the next record
	// Event scopes in progress (see open_scope): where each began.
	open_at:    [64]u64,
	open_count: int,
}

// A reading position; start from `log_cursor(sys)` to read only what happens from now on.
Log_Cursor :: distinct u64

log_cursor :: proc(sys: ^System) -> Log_Cursor {
	return Log_Cursor(sys.log.next)
}

// Copies records from `cursor` into `out` and advances the cursor. `lost` counts records that
// were overwritten before they were read (the reader fell behind by more than LOG_CAPACITY), or
// logged before a load (a save does not hold them).
log_read :: proc(sys: ^System, cursor: ^Log_Cursor, out: []Log_Record) -> (n: int, lost: u64) {
	next := sys.log.next
	oldest := max(next - min(next, LOG_CAPACITY), sys.log_first)
	if u64(cursor^) < oldest {
		lost = oldest - u64(cursor^)
		cursor^ = Log_Cursor(oldest)
	}
	for u64(cursor^) < next && n < len(out) {
		out[n] = sys.log.records[u64(cursor^) % LOG_CAPACITY]
		n += 1
		cursor^ += 1
	}
	return
}

// Records as an indented tree: scopes (ability uses, checks, events with listeners) nest.
write_log :: proc(sys: ^System, w: io.Writer, records: []Log_Record, depth := 0) -> (end_depth: int) {
	depth := depth
	for r in records {
		if r.kind == .Scope_End {
			depth = max(depth - 1, 0)
		}
		write_record(sys, w, r, depth)
		if r.kind == .Scope_Begin || r.kind == .Ability_Used {
			depth += 1
		}
	}
	return depth
}

// One line, e.g. `#12 base e1.1 testbed_d20::strength 10 -> 14`.
write_log_record :: proc(sys: ^System, w: io.Writer, r: Log_Record) {
	write_record(sys, w, r, 0)
}

/*
One check scope as a tooltip line, from the first check that begins in `records`:

	testbed_d20::Attack_Roll e1.1 vs e2.1: advantage 0 -> 1 (Flanking), d20 14, d20 6,
	natural 14, total 19, margin 4 -> Hit

Only the check's own records are used (not those of events nested inside its listeners).
*/
write_check_breakdown :: proc(sys: ^System, w: io.Writer, records: []Log_Record) -> bool {
	defs := sys.defs
	start := -1
	for r, i in records {
		if r.kind == .Scope_Begin && Log_Scope(r.aux) == .Check {
			start = i
			break
		}
	}
	if start < 0 {
		return false
	}
	head := records[start]
	cd := defs.checks[head.id]
	fmt.wprintf(w, "%s %s", def_string(defs, cd.name), entity_text(head.entity))
	if opponent := transmute(Entity)head.old; opponent != {} {
		fmt.wprintf(w, " vs %s", entity_text(opponent))
	}
	io.write_string(w, ":")
	depth := 0
	first := true
	part :: proc(w: io.Writer, first: ^bool) {
		io.write_string(w, first^ ? " " : ", ")
		first^ = false
	}
	for r in records[start + 1:] {
		switch r.kind {
		case .Scope_Begin, .Ability_Used:
			depth += 1
			continue
		case .Scope_End:
			if depth == 0 {
				return true
			}
			depth -= 1
			continue
		case .Entity_Spawned, .Entity_Destroyed, .Base_Set, .Modifier_Added, .Modifier_Removed, .Resource_Set,
		     .Tag_Added, .Tag_Removed, .Status_Applied, .Status_Changed, .Status_Removed, .Status_Expired,
		     .Action_Aborted, .Status_Refused,
		     .Ability_Cancelled, .Field_Changed, .Draw, .Check_Result, .Check_Outcome, .Check_Retry,
		     .Reaction, .Use_Failed, .Ability_Granted, .Ability_Revoked, .Entity_Dormant, .Entity_Unloaded,
		     .Entity_Deserialized, .Definition_Dropped:
		}
		if depth > 0 {
			continue
		}
		#partial switch r.kind {
		case .Field_Changed:
			ev, st := Event_Id(r.id >> 16), Status_Id(r.id & 0xFFFF)
			if r.aux == CANCELLED_FIELD {
				continue // checks cannot be cancelled
			}
			field := defs.event_fields[defs.events[ev].fields.first + u32(r.aux)]
			part(w, &first)
			fmt.wprintf(w, "%s ", def_string(defs, field.name))
			write_field_value(sys, w, ev, field, r.old)
			io.write_string(w, " -> ")
			write_field_value(sys, w, ev, field, r.new)
			fmt.wprintf(w, " (%s)", short_name(def_string(defs, defs.statuses[st].name)))
		case .Draw:
			part(w, &first)
			write_draw(w, r)
		case .Check_Retry:
			part(w, &first)
			fmt.wprintf(w, "retry (%s)", short_name(def_string(defs, defs.statuses[r.aux].name)))
		case .Check_Result:
			field := defs.event_fields[defs.events[cd.event].fields.first + u32(r.aux)]
			part(w, &first)
			fmt.wprintf(w, "%s ", def_string(defs, field.name))
			write_number(w, Number{i = r.new})
		case .Check_Outcome:
			fmt.wprintf(w, " -> %s", outcome_name(sys, Check_Id(r.id), u32(r.new)))
			if r.live {
				io.write_string(w, " (forced)")
			}
		}
	}
	return true
}

// Field_Changed.aux for an event's `cancelled` slot.
CANCELLED_FIELD :: max(u16)

@(private="file")
short_name :: proc(qualified: string) -> string {
	for i := len(qualified) - 1; i > 0; i -= 1 {
		if qualified[i] == ':' {
			return qualified[i + 1:]
		}
	}
	return qualified
}

@(private="file")
write_draw :: proc(w: io.Writer, r: Log_Record) {
	switch Draw_Kind(r.aux) {
	case .Die:    fmt.wprintf(w, "d%d %d", r.old, r.new)
	case .Range:  fmt.wprintf(w, "range %d", r.new)
	case .Chance:
		// p is stored in 1/65536 units: show it to the hundredth of a percent (0.3 -> 30%).
		hundredths := (r.old * 10_000 + 32_768) / 65_536
		if hundredths % 100 == 0 {
			fmt.wprintf(w, "chance %d%%", hundredths / 100)
		} else {
			fmt.wprintf(w, "chance %d.%02d%%", hundredths / 100, hundredths % 100)
		}
		io.write_string(w, r.new != 0 ? " yes" : " no")
	case .Pick:   fmt.wprintf(w, "pick %d of %d", r.new, r.old)
	case .Pool:   fmt.wprintf(w, "%dd%d %d", r.old >> 32, r.old & 0xFFFF_FFFF, r.new)
	}
}

@(private="file")
write_field_value :: proc(sys: ^System, w: io.Writer, ev: Event_Id, field: Event_Field, raw: i64) {
	v := Value{raw = u64(raw)}
	#partial switch field.type {
	case .Number:  write_number(w, v.num)
	case .Entity:  io.write_string(w, entity_text(v.ent))
	case .Bool:    io.write_string(w, v.b ? "true" : "false")
	case .Outcome:
		if name := outcome_name(sys, sys.defs.events[ev].check, v.id); name != "" {
			io.write_string(w, name)
		} else {
			io.write_string(w, "none")
		}
	case:          fmt.wprintf(w, "%d", v.id)
	}
}

@(private="file")
write_record :: proc(sys: ^System, w: io.Writer, r: Log_Record, depth: int) {
	defs := sys.defs
	fmt.wprintf(w, "#%d ", r.seq)
	for _ in 0 ..< depth {
		io.write_string(w, "  ")
	}
	switch r.kind {
	case .Entity_Spawned:
		fmt.wprintf(w, "spawn %s", entity_text(r.entity))
		if r.id != 0 {
			fmt.wprintf(w, " %s", def_string(defs, defs.templates[r.id].name))
		}
	case .Entity_Destroyed:
		fmt.wprintf(w, "destroy %s", entity_text(r.entity))
	case .Base_Set:
		fmt.wprintf(w, "base %s %s ", entity_text(r.entity), def_string(defs, defs.attributes[r.id].name))
		write_number(w, Number{i = r.old})
		io.write_string(w, " -> ")
		write_number(w, Number{i = r.new})
	case .Modifier_Added, .Modifier_Removed:
		fmt.wprintf(w, "%s %s %s.%s ", r.kind == .Modifier_Added ? "modifier+" : "modifier-", entity_text(r.entity),
			def_string(defs, defs.attributes[r.id].name), bucket_name(defs, Attribute_Id(r.id), r.old))
		if r.live {
			io.write_string(w, "live")
		} else {
			write_number(w, Number{i = r.new})
		}
		if r.aux != 0 {
			fmt.wprintf(w, " (%s)", def_string(defs, defs.statuses[r.aux].name))
		}
	case .Resource_Set:
		fmt.wprintf(w, "resource %s %s ", entity_text(r.entity), def_string(defs, defs.resources[r.id].name))
		write_number(w, Number{i = r.old})
		io.write_string(w, " -> ")
		write_number(w, Number{i = r.new})
	case .Tag_Added, .Tag_Removed:
		fmt.wprintf(w, "%s %s %s", r.kind == .Tag_Added ? "tag+" : "tag-", entity_text(r.entity), def_string(defs, defs.tags[r.id].name))
	case .Status_Applied, .Status_Changed:
		fmt.wprintf(w, "%s %s %s stacks %d", r.kind == .Status_Applied ? "status+" : "status~", entity_text(r.entity),
			def_string(defs, defs.statuses[r.id].name), r.old)
		if defs.statuses[r.id].duration_kind == .Counted {
			fmt.wprintf(w, " left %d", r.new)
		}
	case .Status_Removed, .Status_Expired:
		fmt.wprintf(w, "%s %s %s", r.kind == .Status_Removed ? "status-" : "expired", entity_text(r.entity), def_string(defs, defs.statuses[r.id].name))
	case .Action_Aborted:
		fmt.wprintf(w, "action aborted: budget %v exceeded", Budget(r.id))
	case .Ability_Used:
		fmt.wprintf(w, "ability %s %s", entity_text(r.entity), def_string(defs, defs.abilities[r.id].name))
		if first := transmute(Entity)r.old; first != {} {
			fmt.wprintf(w, " -> %s", entity_text(first))
			if r.new > 1 {
				fmt.wprintf(w, " (+%d more)", r.new - 1)
			}
		}
	case .Ability_Cancelled:
		fmt.wprintf(w, "ability cancelled %s %s", entity_text(r.entity), def_string(defs, defs.abilities[r.id].name))
	case .Scope_Begin:
		switch Log_Scope(r.aux) {
		case .Check:
			fmt.wprintf(w, "check %s %s", def_string(defs, defs.checks[r.id].name), entity_text(r.entity))
			if opponent := transmute(Entity)r.old; opponent != {} {
				fmt.wprintf(w, " vs %s", entity_text(opponent))
			}
		case .Event:
			fmt.wprintf(w, "event %s (%v)", def_string(defs, defs.events[r.id].name), Listener_Phase(r.new))
		case .Ability:
			io.write_string(w, "ability")
		}
	case .Scope_End:
		io.write_string(w, "end")
	case .Field_Changed:
		ev, st := Event_Id(r.id >> 16), Status_Id(r.id & 0xFFFF)
		if r.aux == CANCELLED_FIELD {
			fmt.wprintf(w, "%s cancelled (%s)", def_string(defs, defs.events[ev].name), def_string(defs, defs.statuses[st].name))
			break
		}
		field := defs.event_fields[defs.events[ev].fields.first + u32(r.aux)]
		fmt.wprintf(w, "%s.%s ", def_string(defs, defs.events[ev].name), def_string(defs, field.name))
		write_field_value(sys, w, ev, field, r.old)
		io.write_string(w, " -> ")
		write_field_value(sys, w, ev, field, r.new)
		fmt.wprintf(w, " (%s)", def_string(defs, defs.statuses[st].name))
	case .Draw:
		write_draw(w, r)
	case .Check_Result:
		cd := defs.checks[r.id]
		field := defs.event_fields[defs.events[cd.event].fields.first + u32(r.aux)]
		fmt.wprintf(w, "result %s = ", def_string(defs, field.name))
		write_number(w, Number{i = r.new})
	case .Check_Outcome:
		fmt.wprintf(w, "outcome %s", outcome_name(sys, Check_Id(r.id), u32(r.new)))
		if r.live {
			io.write_string(w, " (forced)")
		}
	case .Check_Retry:
		fmt.wprintf(w, "retry (%s)", def_string(defs, defs.statuses[r.aux].name))
	case .Reaction:
		fmt.wprintf(w, "reaction %s %s %s", r.new != 0 ? "accepted" : "declined", entity_text(r.entity), def_string(defs, defs.statuses[r.id].name))
	case .Use_Failed:
		fmt.wprintf(w, "ability failed %s %s: %v", entity_text(r.entity), def_string(defs, defs.abilities[r.id].name), Fail_Reason(r.aux))
	case .Ability_Granted, .Ability_Revoked:
		fmt.wprintf(w, "%s %s %s", r.kind == .Ability_Granted ? "ability+" : "ability-", entity_text(r.entity), def_string(defs, defs.abilities[r.id].name))
	case .Entity_Dormant:
		fmt.wprintf(w, "%s %s", r.new != 0 ? "dormant" : "active", entity_text(r.entity))
	case .Entity_Unloaded:
		fmt.wprintf(w, "unload %s", entity_text(r.entity))
	case .Entity_Deserialized:
		fmt.wprintf(w, "deserialize %s", entity_text(r.entity))
		if r.id != 0 {
			fmt.wprintf(w, " %s", def_string(defs, defs.templates[r.id].name))
		}
	case .Definition_Dropped:
		if Def_Kind(r.aux) == .Pipeline { // a modifier's bucket: id is the attribute
			fmt.wprintf(w, "warning: deserialize %s: bucket %16x of %s is not loaded (modifier dropped)", entity_text(r.entity), u64(r.old),
				def_string(defs, defs.attributes[r.id].name))
			break
		}
		fmt.wprintf(w, "warning: deserialize %s: %v %16x is not loaded (dropped)", entity_text(r.entity), Def_Kind(r.aux), u64(r.old))
	case .Status_Refused:
		sd := defs.statuses[r.id]
		fmt.wprintf(w, "status refused %s %s: needs %s.%s", entity_text(r.entity), def_string(defs, sd.name),
			sd.anchor_holder == .Source ? "source" : "owner", def_string(defs, defs.statuses[sd.anchor].name))
	}
	io.write_byte(w, '\n')
}

// Exact decimal form of a Number: `12`, `-2.5`, `0.33332`. Deterministic, no floats.
write_number :: proc(w: io.Writer, n: Number) {
	buf: [64]u8
	v := n.i
	if v < 0 {
		io.write_byte(w, '-')
		if v == min(i64) {
			v += 1 // off by one ulp at the very end of the range, never reached in practice
		}
		v = -v
	}
	io.write_string(w, strconv.write_int(buf[:], v >> NUMBER_FRACTION_BITS, 10))
	frac := v & ((1 << NUMBER_FRACTION_BITS) - 1)
	if frac == 0 {
		return
	}
	// 16 fraction bits need at most 16 decimals to be exact; print 5 and trim trailing zeros.
	digits: [5]u8
	scaled := (frac * 100000) >> NUMBER_FRACTION_BITS
	for i := 4; i >= 0; i -= 1 {
		digits[i] = u8('0' + scaled % 10)
		scaled /= 10
	}
	end := 5
	for end > 1 && digits[end - 1] == '0' {
		end -= 1
	}
	io.write_byte(w, '.')
	io.write(w, digits[:end])
}

// MARK: internal

@(private="package")
log_push :: proc(sys: ^System, r: Log_Record) {
	if sys.preview_depth > 0 {
		preview_log_push(sys, r)
		return
	}
	r := r
	r.seq = sys.log.next
	sys.log.records[sys.log.next % LOG_CAPACITY] = r
	sys.log.next += 1
}

/*
Event scopes that end up empty are taken back: `open_scope` writes the begin record and
remembers where; `close_scope` removes it again if nothing was logged after it, otherwise
writes the end. Nothing reads the log during a dispatch, so no reader sees a removed record,
and log_push stays a plain write.
*/
@(private="package")
open_scope :: proc(sys: ^System, begin: Log_Record) {
	if sys.preview_depth > 0 {
		preview_open_scope(sys, begin)
		return
	}
	l := &sys.log
	if l.open_count < len(l.open_at) {
		l.open_at[l.open_count] = l.next
	}
	l.open_count += 1
	log_push(sys, begin)
}

@(private="package")
close_scope :: proc(sys: ^System, end: Log_Record) {
	if sys.preview_depth > 0 {
		preview_close_scope(sys, end)
		return
	}
	l := &sys.log
	l.open_count -= 1
	if l.open_count < len(l.open_at) && l.next == l.open_at[l.open_count] + 1 {
		l.next -= 1 // nothing happened inside: no scope at all
		return
	}
	log_push(sys, end)
}

@(private="file")
entity_text :: proc(e: Entity) -> string {
	return fmt.tprintf("e%d.%d", e.idx, e.gen)
}

@(private="package")
bucket_name :: proc(defs: ^Defs, a: Attribute_Id, bucket: i64) -> string {
	p := defs.pipelines[defs.attributes[a].pipeline]
	return def_string(defs, defs.buckets[p.buckets.first + u32(bucket)].name)
}

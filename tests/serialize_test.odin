package arbiter_tests

import "core:slice"
import "core:strings"
import "core:testing"
import arb "../arbiter"

// P9: serialization, unload and deserialization; dormant entities; `on source_lost`.
@(private="file")
SOURCE :: `
Stat :: pipeline { flat: sum, set: last, result = has(set) ? set : base + flat }
strength :: attribute { pipeline = Stat, base = 10 }
armor    :: attribute { pipeline = Stat, base = 5 }
hp       :: resource { max = 20 }
lost     :: resource { max = 1000 }   // on source_lost runs
removed  :: resource { max = 1000 }   // what the witness heard
state    :: tag { marked, blessed }

Strike :: ability {
    target  = single(range = 0, sight = false)
    filter  = target != caster
    resolve { modify(target.hp, -1) }
}
Dash :: ability {
    target  = self
    resolve { }
}

Concentrating :: status { stacking = .Replace }
Turn_Ended :: event(entity: Entity)
Round_Ended :: event()
Blessed :: status {
    duration  = 3 per Turn_Ended(owner)
    ends_with = source.Concentrating
    modifiers { strength.flat = 2 }
}
// A random modifier: rolled once when applied, and restored (not rolled again) by a deserialization.
Burning :: status {
    duration  = 4 per Round_Ended
    tags      { state.marked }
    abilities { Dash }
    modifiers { armor.flat = range(1, 6) }
    live_modifiers { strength.flat = owner.armor }
    on after Turn_Ended when [ev.entity == owner] { modify(owner.hp, -1) }
    on source_lost { modify(owner.lost, 1) }
}
Hexed :: status {
    stacking   = .Stack
    max_stacks = 5
    on source_lost { modify(owner.lost, 10) }
}
Witness :: passive {
    on Status_Removed { modify(owner.removed, 1) }
    on Entity_Destroyed { modify(owner.removed, 100) }
}
knight :: template {
    attributes { strength = 14 }
    tags       { state.blessed }
    resources  { lost = 0, removed = 0 }
    abilities  { Strike }
    statuses   { Concentrating }
}
`

@(private="file")
Scene :: struct {
	sys:                                  ^arb.System,
	strength, armor:                      arb.Attribute_Id,
	hp, lost, removed:                    arb.Resource_Id,
	marked, blessed:                      arb.Tag_Id,
	concentrating, bless, burning, hexed: arb.Status_Id,
	witness:                              arb.Status_Id,
	strike, dash:                         arb.Ability_Id,
	knight:                               arb.Template_Id,
}

@(private="file")
scene :: proc(t: ^testing.T, seed: u64 = 7) -> (s: Scene, ok: bool) {
	s.sys = new_system(seed)
	if !load_source(t, s.sys, SOURCE) {
		free_system(s.sys)
		return
	}
	sys := s.sys
	s.strength, s.armor = attr(t, sys, "test::strength"), attr(t, sys, "test::armor")
	s.hp, s.lost, s.removed = res(t, sys, "test::hp"), res(t, sys, "test::lost"), res(t, sys, "test::removed")
	s.marked, s.blessed = tag(t, sys, "test::state.marked"), tag(t, sys, "test::state.blessed")
	s.concentrating, s.bless = status(t, sys, "test::Concentrating"), status(t, sys, "test::Blessed")
	s.burning, s.hexed, s.witness = status(t, sys, "test::Burning"), status(t, sys, "test::Hexed"), status(t, sys, "test::Witness")
	s.strike, _ = arb.lookup_ability(sys, "test::Strike")
	s.dash, _ = arb.lookup_ability(sys, "test::Dash")
	s.knight = templ(t, sys, "test::knight")
	return s, true
}

@(private="file")
counter :: proc(s: Scene, e: arb.Entity, r: arb.Resource_Id) -> i64 {
	return arb.to_int(arb.resource_get(s.sys, e, r))
}

@(private="file")
zero_counters :: proc(s: Scene, es: ..arb.Entity) {
	for e in es {
		arb.resource_set(s.sys, e, s.lost, {})
		arb.resource_set(s.sys, e, s.removed, {})
	}
}

@(private="file")
serialize :: proc(t: ^testing.T, sys: ^arb.System, e: arb.Entity, loc := #caller_location) -> []byte {
	size := arb.serialized_size(sys, e)
	buf := make([]byte, size, context.temp_allocator)
	n, err := arb.serialize_entity(sys, e, buf)
	testing.expect_value(t, err, arb.Error.None, loc = loc)
	testing.expect_value(t, n, size, loc = loc)
	return buf[:n]
}

// What an entity looks like from outside, for comparisons.
@(private="file")
Snapshot :: struct {
	strength, armor, hp, lost: i64,
	marked, blessed, strike, dash: bool,
	burning, hexed, concentrating, bless: int,
	burning_left: int,
	policy: arb.Reaction_Policy,
	tags: int,
}

@(private="file")
snapshot :: proc(s: Scene, e: arb.Entity) -> Snapshot {
	sys := s.sys
	return {
		strength = arb.get_int(sys, e, s.strength), armor = arb.get_int(sys, e, s.armor),
		hp = counter(s, e, s.hp), lost = counter(s, e, s.lost),
		marked = arb.has_tag(sys, e, s.marked), blessed = arb.has_tag(sys, e, s.blessed),
		strike = arb.has_ability(sys, e, s.strike), dash = arb.has_ability(sys, e, s.dash),
		burning = arb.status_stacks(sys, e, s.burning), hexed = arb.status_stacks(sys, e, s.hexed),
		concentrating = arb.status_stacks(sys, e, s.concentrating), bless = arb.status_stacks(sys, e, s.bless),
		burning_left = arb.status_remaining(sys, e, s.burning),
		policy = arb.reaction_policy(sys, e, s.hexed),
	}
}

@(test)
test_serialize_round_trip :: proc(t: ^testing.T) {
	s, ok := scene(t)
	if !ok {
		return
	}
	sys := s.sys
	defer free_system(sys)
	a := spawn_ok(t, sys)
	b := spawn_ok(t, sys, s.knight)
	testing.expect_value(t, arb.set_order(sys, b, -3), arb.Error.None)

	// b: its own anchor (template) with a member linked to it, statuses from a, API changes.
	apply_ok(t, sys, b, s.bless, b)
	apply_ok(t, sys, b, s.burning, a)
	for _ in 0 ..< 3 {
		apply_ok(t, sys, b, s.hexed, a)
	}
	arb.set_base(sys, b, s.strength, arb.num(12))
	flat := bucket(t, sys, s.strength, "flat")
	set := bucket(t, sys, s.armor, "set")
	arb.add_modifier(sys, b, s.strength, flat, arb.num(1))
	arb.add_modifier(sys, b, s.armor, set, arb.num(9)) // `last` wins over Burning's flat
	arb.add_tag(sys, b, s.marked)
	arb.grant_ability(sys, b, s.dash)
	arb.set_reaction_policy(sys, b, .Never, s.hexed)
	arb.resource_set(sys, b, s.hp, arb.num(7))
	zero_counters(s, b)
	before := snapshot(s, b)
	testing.expect(t, before.armor == 9 && before.concentrating == 1 && before.bless == 1 && before.hexed == 3)

	first := slice.clone(serialize(t, sys, b), context.temp_allocator)
	short: [8]byte
	n, err := arb.serialize_entity(sys, b, short[:])
	testing.expect_value(t, err, arb.Error.Invalid_Argument)
	testing.expect_value(t, n, len(first))

	testing.expect_value(t, arb.unload_entity(sys, b), arb.Error.None)
	testing.expect(t, !arb.is_alive(sys, b))

	b2, ierr := arb.deserialize_entity(sys, first)
	testing.expect_value(t, ierr, arb.Error.None)
	testing.expect(t, b2 != b)
	after := snapshot(s, b2)
	testing.expect_value(t, after, before)
	testing.expect_value(t, arb.order_of(sys, b2), -3)
	// The same bytes again, except the handle it had.
	second := serialize(t, sys, b2)
	testing.expect(t, len(second) == len(first) && slice.equal(first[:16], second[:16]) && slice.equal(first[24:], second[24:]),
		"serializing again differs")

	// The link inside the entity survived: ending the anchor ends its member.
	arb.remove_status(sys, b2, s.concentrating)
	testing.expect_value(t, arb.status_stacks(sys, b2, s.bless), 0)
	// And Burning still belongs to a: destroying a runs its on source_lost.
	arb.destroy_entity(sys, a)
	testing.expect_value(t, counter(s, b2, s.lost), 11) // Burning 1, Hexed 10
}

@(test)
test_unload_relations :: proc(t: ^testing.T) {
	s, ok := scene(t)
	if !ok {
		return
	}
	sys := s.sys
	defer free_system(sys)
	w := spawn_ok(t, sys)
	apply_ok(t, sys, w, s.witness, w)
	c, target, other := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	apply_ok(t, sys, c, s.concentrating, c)
	apply_ok(t, sys, target, s.bless, c)  // linked to c's concentration
	apply_ok(t, sys, other, s.burning, c)
	apply_ok(t, sys, other, s.hexed, c)
	apply_ok(t, sys, c, s.hexed, target)  // c holds a status from target
	zero_counters(s, w, other, target)

	start := arb.log_cursor(sys)
	testing.expect_value(t, arb.unload_entity(sys, c), arb.Error.None)
	// The link across the boundary ended normally (one Status_Removed); c's own statuses
	// left quietly; no Entity_Destroyed.
	testing.expect_value(t, counter(s, w, s.removed), 1)
	testing.expect_value(t, arb.status_stacks(sys, target, s.bless), 0)
	// Statuses c applied keep running, with on source_lost.
	testing.expect_value(t, arb.status_stacks(sys, other, s.burning), 1)
	testing.expect_value(t, counter(s, other, s.lost), 11)
	testing.expect_value(t, counter(s, target, s.lost), 0)
	text := log_text(sys, start)
	testing.expectf(t, strings.contains(text, "unload e"), "log: %s", text)
	testing.expectf(t, !strings.contains(text, "destroy"), "log: %s", text)

	// Refused inside an action and in previews.
	arb.preview_begin(sys)
	testing.expect_value(t, arb.unload_entity(sys, other), arb.Error.Invalid_State)
	_, perr := arb.deserialize_entity(sys, {})
	testing.expect_value(t, perr, arb.Error.Invalid_State)
	arb.preview_end(sys)
	testing.expect_value(t, arb.unload_entity(sys, c), arb.Error.Invalid_Handle)
}

@(test)
test_deserialize_sources :: proc(t: ^testing.T) {
	s, ok := scene(t)
	if !ok {
		return
	}
	sys := s.sys
	defer free_system(sys)
	a, b := spawn_ok(t, sys), spawn_ok(t, sys)
	apply_ok(t, sys, b, s.burning, a)
	zero_counters(s, b)

	// The source is alive: reconnected (its destruction reaches the deserialized status).
	data := slice.clone(serialize(t, sys, b), context.temp_allocator)
	arb.unload_entity(sys, b)
	b2, _ := arb.deserialize_entity(sys, data)
	testing.expect_value(t, counter(s, b2, s.lost), 0)

	// The source is gone by the time it comes back: on source_lost runs during the deserialization.
	data = slice.clone(serialize(t, sys, b2), context.temp_allocator)
	arb.unload_entity(sys, b2)
	arb.destroy_entity(sys, a)
	b3, _ := arb.deserialize_entity(sys, data)
	testing.expect_value(t, counter(s, b3, s.lost), 1)
	testing.expect_value(t, arb.status_stacks(sys, b3, s.burning), 1)

	// And the live case for real: a new source, destroyed after the deserialization.
	c := spawn_ok(t, sys)
	apply_ok(t, sys, b3, s.hexed, c)
	data = slice.clone(serialize(t, sys, b3), context.temp_allocator)
	arb.unload_entity(sys, b3)
	b4, _ := arb.deserialize_entity(sys, data)
	arb.destroy_entity(sys, c)
	testing.expect_value(t, counter(s, b4, s.lost), 11)
}

@(test)
test_deserialize_changed_content :: proc(t: ^testing.T) {
	s, ok := scene(t)
	if !ok {
		return
	}
	defer free_system(s.sys)
	k := spawn_ok(t, s.sys, s.knight)
	apply_ok(t, s.sys, k, s.hexed, k)
	arb.set_base(s.sys, k, s.armor, arb.num(8))
	arb.add_modifier(s.sys, k, s.strength, bucket(t, s.sys, s.strength, "flat"), arb.num(1))
	arb.add_modifier(s.sys, k, s.armor, bucket(t, s.sys, s.armor, "flat"), arb.num(1))
	data := slice.clone(serialize(t, s.sys, k), context.temp_allocator)
	blank := slice.clone(serialize(t, s.sys, spawn_ok(t, s.sys)), context.temp_allocator)

	// Another system: without Hexed and armor, the pipeline's buckets in another order, and
	// strength fractional. Buckets are found by name, bases converted to the new precision.
	changed, _ := strings.replace(SOURCE, "Hexed :: status {", "Cursed :: status {", 1, context.temp_allocator)
	changed, _ = strings.replace(changed, "Stat :: pipeline { flat: sum, set: last,", "Stat :: pipeline { set: last, flat: sum,", 1, context.temp_allocator)
	changed, _ = strings.replace(changed, "strength :: attribute { pipeline = Stat, base = 10 }",
		"strength :: attribute { pipeline = Stat, base = 10, precision = .Fractional }", 1, context.temp_allocator)
	changed, _ = strings.replace(changed, "armor    :: attribute", "toughness :: attribute", 1, context.temp_allocator)
	changed, _ = strings.replace_all(changed, "owner.armor", "owner.toughness", context.temp_allocator)
	changed, _ = strings.replace_all(changed, "armor.flat", "toughness.flat", context.temp_allocator)
	other := new_system(3)
	defer free_system(other)
	if !load_source(t, other, changed) {
		return
	}
	start := arb.log_cursor(other)
	k2, err := arb.deserialize_entity(other, data)
	testing.expect_value(t, err, arb.Error.None)
	text := log_text(other, start)
	testing.expectf(t, strings.count(text, "warning: deserialize") == 3, "log: %s", text) // Hexed, armor (base, modifier)
	strength := attr(t, other, "test::strength")
	testing.expect_value(t, arb.get_int(other, k2, strength), 15) // 14 + the API modifier, still in `flat`
	testing.expect_value(t, arb.get_base(other, k2, strength), arb.num(14))
	parts: [4]arb.Contribution
	n, _ := arb.breakdown(other, k2, strength, parts[:])
	testing.expect(t, n == 1 && parts[0].bucket == bucket(t, other, strength, "flat"))

	// A bucket no longer in the pipeline: that modifier is dropped, with a warning.
	no_flat, _ := strings.replace(changed, "Stat :: pipeline { set: last, flat: sum,", "Stat :: pipeline { set: last, bonus: sum,", 1, context.temp_allocator)
	no_flat, _ = strings.replace_all(no_flat, ".flat", ".bonus", context.temp_allocator)
	no_flat, _ = strings.replace(no_flat, ": base + flat", ": base + bonus", 1, context.temp_allocator)
	fourth := new_system(3)
	defer free_system(fourth)
	if !load_source(t, fourth, no_flat) {
		return
	}
	start = arb.log_cursor(fourth)
	k4, _ := arb.deserialize_entity(fourth, data)
	text = log_text(fourth, start)
	testing.expectf(t, strings.contains(text, "bucket") && strings.contains(text, "of test::strength is not loaded (modifier dropped)"), "log: %s", text)
	testing.expect_value(t, arb.get_int(fourth, k4, attr(t, fourth, "test::strength")), 14)
	testing.expect(t, arb.has_status(other, k2, status(t, other, "test::Concentrating")))

	// Without the template: refused, nothing created.
	no_knight, _ := strings.replace(SOURCE, "knight :: template", "squire :: template", 1, context.temp_allocator)
	third := new_system(3)
	defer free_system(third)
	if !load_source(t, third, no_knight) {
		return
	}
	_, err = arb.deserialize_entity(third, data)
	testing.expect_value(t, err, arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.entity_count(third), 0)
	_, err = arb.deserialize_entity(third, blank)
	testing.expect_value(t, err, arb.Error.None)

	// Malformed: truncated, or not a serialized entity.
	_, err = arb.deserialize_entity(third, data[:len(data) - 3])
	testing.expect_value(t, err, arb.Error.Invalid_Argument)
	_, err = arb.deserialize_entity(third, transmute([]byte)string("hello, world"))
	testing.expect_value(t, err, arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.entity_count(third), 1)
}

@(test)
test_dormant :: proc(t: ^testing.T) {
	s, ok := scene(t)
	if !ok {
		return
	}
	sys := s.sys
	defer free_system(sys)
	w, a, b := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	apply_ok(t, sys, w, s.witness, w)
	arb.grant_ability(sys, a, s.strike)
	zero_counters(s, w)

	testing.expect_value(t, arb.set_dormant(sys, w, true), arb.Error.None)
	testing.expect_value(t, arb.set_dormant(sys, b, true), arb.Error.None)
	testing.expect(t, arb.is_dormant(sys, w))
	apply_ok(t, sys, a, s.hexed)
	arb.remove_status(sys, a, s.hexed)
	testing.expect_value(t, counter(s, w, s.removed), 0) // its listeners did not run

	ok_use, fail := arb.can_use(sys, a, s.strike, {entities = {b}})
	testing.expect(t, !ok_use && fail.reason == .Dormant && fail.target == 0)
	_, fail = arb.can_use(sys, b, s.dash, {})
	testing.expect_value(t, fail.reason, arb.Fail_Reason.Dormant)
	options: [8]arb.Target_Option
	n, _, _ := arb.query_targets(sys, a, s.strike, options[:])
	for o in options[:n] {
		testing.expect(t, o.entity != b && o.entity != w)
	}

	// Awake again: everything as before.
	arb.set_dormant(sys, w, false)
	arb.set_dormant(sys, b, false)
	apply_ok(t, sys, a, s.hexed)
	arb.remove_status(sys, a, s.hexed)
	testing.expect_value(t, counter(s, w, s.removed), 1)
	// The flag is serialized.
	arb.set_dormant(sys, w, true)
	data := slice.clone(serialize(t, sys, w), context.temp_allocator)
	arb.unload_entity(sys, w)
	w2, _ := arb.deserialize_entity(sys, data)
	testing.expect(t, arb.is_dormant(sys, w2))
}

@(test)
test_source_lost_on_destroy :: proc(t: ^testing.T) {
	s, ok := scene(t)
	if !ok {
		return
	}
	sys := s.sys
	defer free_system(sys)
	a, c, b := spawn_ok(t, sys), spawn_ok(t, sys), spawn_ok(t, sys)
	apply_ok(t, sys, b, s.hexed, a)
	apply_ok(t, sys, b, s.hexed, c) // another instance (one per source)
	apply_ok(t, sys, b, s.burning, c)
	zero_counters(s, b)
	arb.destroy_entity(sys, a)
	testing.expect_value(t, counter(s, b, s.lost), 10) // only a's instance
	arb.destroy_entity(sys, c)
	testing.expect_value(t, counter(s, b, s.lost), 21)
	testing.expect_value(t, arb.status_instance_count(sys, b, s.hexed), 2) // they keep running
}

// Churn with statuses, serializations and deserializations: the log stays the same from run to run.
@(test)
test_serialize_churn_golden :: proc(t: ^testing.T) {
	s, ok := scene(t, seed = 5)
	if !ok {
		return
	}
	sys := s.sys
	defer free_system(sys)
	start := arb.log_cursor(sys)
	prev := spawn_ok(t, sys, s.knight)
	for i in 0 ..< 4 {
		e := spawn_ok(t, sys, s.knight)
		apply_ok(t, sys, e, s.burning, prev)
		apply_ok(t, sys, e, s.hexed, prev)
		if i % 2 == 0 {
			data := slice.clone(serialize(t, sys, e), context.temp_allocator)
			arb.unload_entity(sys, e)
			e, _ = arb.deserialize_entity(sys, data)
		}
		arb.destroy_entity(sys, prev)
		prev = e
	}
	expect_golden(t, "log/serialize_churn.txt", log_text(sys, start))
}

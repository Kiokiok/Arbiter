package arbiter_tests

import "core:mem"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:testing"
import arb "../arbiter"

// Save and load (P10): the whole world back exactly, play continuing as if nothing happened.

// One turn: the current combatant uses its first usable ability on the first valid target (or
// itself), then the turn ends. The same calls on the same world give the same log. The turn
// loop is the game's state: it is saved and loaded with the world (as a copy here).
@(private="file")
play_turn :: proc(sys: ^arb.System, loop: ^Turn_Loop) {
	actor := turn_loop_current(loop)
	if actor != {} {
		usable: [32]arb.Usable_Ability
		n, _ := arb.query_abilities(sys, actor, usable[:])
		used := false
		for u in usable[:n] {
			if used || u.fail.reason != .None {
				continue
			}
			if !u.partial { // a self ability: checked whole
				used = arb.use_ability(sys, actor, u.ability, {}).used
				continue
			}
			options: [64]arb.Target_Option
			m, _, _ := arb.query_targets(sys, actor, u.ability, options[:])
			for o in options[:m] {
				if o.fail.reason == .None && o.entity != actor {
					used = arb.use_ability(sys, actor, u.ability, {entities = {o.entity}}).used
					break
				}
			}
		}
	}
	turn_loop_next(loop)
}

@(private="file")
D20_Scene :: struct {
	fighter, wizard, goblin, troll: arb.Entity,
	ring:                           arb.Modifier_Inst, // added by "the game", removed after loading
	burning:                        arb.Status_Inst,
}

@(private="file")
d20_scene :: proc(t: ^testing.T, sys: ^arb.System, loop: ^Turn_Loop) -> (s: D20_Scene) {
	s.fighter = spawn_ok(t, sys, templ(t, sys, "testbed_d20::fighter"))
	s.wizard = spawn_ok(t, sys, templ(t, sys, "testbed_d20::wizard"))
	s.goblin = spawn_ok(t, sys, templ(t, sys, "testbed_d20::goblin"))
	s.troll = spawn_ok(t, sys, templ(t, sys, "testbed_d20::troll"))
	// Reactions during play: the goblin shields itself and counterspells.
	for name in ([]string{"testbed_d20::Shield", "testbed_d20::Counterspell", "testbed_d20::Thorns"}) {
		apply_ok(t, sys, s.goblin, status(t, sys, name), s.goblin)
	}
	arb.set_reaction_policy(sys, s.goblin, .Always)
	arb.resource_set(sys, s.goblin, res(t, sys, "testbed_d20::spell_slot[1]"), arb.num(2))
	// A link across entities: the wizard's concentration holds the fighter's Shield of Faith.
	refill(t, sys, s.wizard)
	testing.expect(t, arb.use_ability(sys, s.wizard, ability(t, sys, "testbed_d20::Shield_Of_Faith"), {entities = {s.fighter}}).used)
	// A takeover: Haste is shared, the stronger source takes it over (the wizard's sourced list
	// gains it after its own statuses, out of seq order).
	haste := status(t, sys, "testbed_d20::Haste")
	apply_ok(t, sys, s.goblin, haste, s.fighter)
	apply_ok(t, sys, s.goblin, haste, s.wizard)
	s.burning = apply_ok(t, sys, s.troll, status(t, sys, "testbed_d20::Burning"), s.wizard)
	armor := attr(t, sys, "testbed_d20::armor")
	s.ring, _ = arb.add_modifier(sys, s.fighter, armor, bucket(t, sys, armor, "penalty"), arb.num(-1))
	ok: bool
	loop^, ok = turn_loop_begin(sys, "testbed_d20", {s.fighter, s.wizard, s.goblin, s.troll}, "testbed_d20::Initiative")
	testing.expect(t, ok)
	return
}

@(private="file")
ability :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Ability_Id {
	id, ok := arb.lookup_ability(sys, name)
	testing.expectf(t, ok, "ability %s not found", name, loc = loc)
	return id
}

@(private="file")
save :: proc(t: ^testing.T, sys: ^arb.System, loc := #caller_location) -> []byte {
	buf := make([]byte, arb.save_size(sys), context.temp_allocator)
	n, err := arb.save_world(sys, buf)
	testing.expect_value(t, err, arb.Error.None, loc = loc)
	testing.expect_value(t, n, len(buf), loc = loc)
	return buf[:n]
}

// A world, saved after `before` turns: what `after` more turns log with and without the save
// in between must be identical.
@(private="file")
Round_Trip :: struct {
	continued, loaded: string,
	hash_saved, hash_loaded: u64,
	spawn_continued, spawn_loaded: arb.Entity,
}

@(private="file")
round_trip :: proc(t: ^testing.T, seed: u64, setup: proc(t: ^testing.T, sys: ^arb.System, loop: ^Turn_Loop), before, after: int) -> (rt: Round_Trip) {
	a := new_system(seed)
	defer free_system(a)
	if !load_testbeds(t, a) {
		return
	}
	loop: Turn_Loop
	a.callbacks = turn_loop_world(&loop)
	setup(t, a, &loop)
	for _ in 0 ..< before {
		play_turn(a, &loop)
	}
	data := slice.clone(save(t, a), context.temp_allocator)
	saved_loop := loop
	rt.hash_saved = arb.world_hash(a)
	start := arb.log_cursor(a)
	for _ in 0 ..< after {
		play_turn(a, &loop)
	}
	rt.continued = log_text(a, start)
	rt.spawn_continued, _ = arb.spawn(a)

	b := new_system(seed + 1) // a different seed: the save's RNG replaces it
	defer free_system(b)
	if !load_testbeds(t, b) {
		return
	}
	loop_b := saved_loop
	loop_b.sys = b
	b.callbacks = turn_loop_world(&loop_b)
	spawn_ok(t, b) // something to replace
	testing.expect_value(t, arb.load_world(b, data), arb.Error.None)
	rt.hash_loaded = arb.world_hash(b)
	start = arb.log_cursor(b)
	for _ in 0 ..< after {
		play_turn(b, &loop_b)
	}
	rt.loaded = log_text(b, start)
	rt.spawn_loaded, _ = arb.spawn(b)
	return
}

@(test)
test_save_load_continue_d20 :: proc(t: ^testing.T) {
	rt := round_trip(t, 21, proc(t: ^testing.T, sys: ^arb.System, loop: ^Turn_Loop) { d20_scene(t, sys, loop) }, 3, 12)
	testing.expect_value(t, rt.hash_loaded, rt.hash_saved)
	testing.expect(t, len(rt.continued) > 200 && strings.contains(rt.continued, "reaction"), "the scene should play reactions")
	testing.expectf(t, rt.loaded == rt.continued, "logs differ:\n--- continued\n%s--- loaded\n%s", rt.continued, rt.loaded)
	testing.expect_value(t, rt.spawn_loaded, rt.spawn_continued)
}

@(test)
test_save_load_continue_bands :: proc(t: ^testing.T) {
	rt := round_trip(t, 5, proc(t: ^testing.T, sys: ^arb.System, loop: ^Turn_Loop) {
		heroes: [4]arb.Entity
		for name, i in ([]string{"scout", "veteran", "warden", "scout"}) {
			heroes[i] = spawn_ok(t, sys, templ(t, sys, strings.concatenate({"testbed_bands::", name}, context.temp_allocator)))
		}
		ok: bool
		loop^, ok = turn_loop_begin(sys, "testbed_bands", heroes[:], "testbed_bands::Order")
		testing.expect(t, ok)
	}, 2, 10)
	testing.expect_value(t, rt.hash_loaded, rt.hash_saved)
	testing.expect(t, len(rt.continued) > 100)
	testing.expectf(t, rt.loaded == rt.continued, "logs differ:\n--- continued\n%s--- loaded\n%s", rt.continued, rt.loaded)
	testing.expect_value(t, rt.spawn_loaded, rt.spawn_continued)
}

// The game's own handles still mean the same things after loading.
@(test)
test_save_keeps_handles :: proc(t: ^testing.T) {
	a := new_system(3)
	defer free_system(a)
	if !load_testbeds(t, a) {
		return
	}
	loop: Turn_Loop
	a.callbacks = turn_loop_world(&loop)
	s := d20_scene(t, a, &loop)
	arb.destroy_entity(a, spawn_ok(t, a)) // a free slot with a used generation
	data := slice.clone(save(t, a), context.temp_allocator)
	armor := attr(t, a, "testbed_d20::armor")
	with_ring := arb.get(a, s.fighter, armor)

	b := new_system()
	defer free_system(b)
	if !load_testbeds(t, b) {
		return
	}
	testing.expect_value(t, arb.load_world(b, data), arb.Error.None)
	testing.expect(t, arb.is_alive(b, s.fighter) && arb.is_alive(b, s.troll))
	testing.expect_value(t, arb.get(b, s.fighter, armor), with_ring)
	testing.expect(t, arb.remove_modifier(b, s.ring))
	testing.expect(t, arb.get(b, s.fighter, armor).i > with_ring.i)
	testing.expect(t, arb.remove_status(b, s.troll, status(t, b, "testbed_d20::Burning")))
	// The link survived: ending the wizard's concentration ends the fighter's shield.
	shield := status(t, b, "testbed_d20::Shielded_By_Faith")
	testing.expect(t, arb.has_status(b, s.fighter, shield))
	arb.remove_status(b, s.wizard, status(t, b, "testbed_d20::Concentrating"))
	testing.expect(t, !arb.has_status(b, s.fighter, shield))
	// Order keys are saved.
	testing.expect_value(t, arb.order_of(b, s.wizard), arb.order_of(a, s.wizard))
	testing.expect(t, arb.order_of(b, s.wizard) != 0)
}

// Content that changed: a status and a template removed. The rest loads, with warnings.
@(test)
test_load_with_changed_content :: proc(t: ^testing.T) {
	a := new_system(3)
	defer free_system(a)
	if !load_source(t, a, SAVE_SOURCE) {
		return
	}
	k := spawn_ok(t, a, templ(t, a, "test::knight"))
	apply_ok(t, a, k, status(t, a, "test::Hexed"), k)
	apply_ok(t, a, k, status(t, a, "test::Blessed"), k)
	data := slice.clone(save(t, a), context.temp_allocator)
	saved_at := arb.log_cursor(a) // a load continues the saved log: its warnings come next
	testing.expect(t, arb.save_content_matches(a, data))

	changed, _ := strings.replace(SAVE_SOURCE, "Hexed   :: status", "Cursed  :: status", 1, context.temp_allocator)
	changed, _ = strings.replace(changed, "knight :: template", "squire :: template", 1, context.temp_allocator)
	// A new modifier, evaluated during the load from the owner's attributes.
	changed, _ = strings.replace(changed, "strength.flat = 1 }", "strength.flat = 1, armor.flat = owner.strength }", 1, context.temp_allocator)
	changed = strings.concatenate({changed, "armor :: attribute { pipeline = Stat, base = 10 }\n"}, context.temp_allocator)
	b := new_system()
	defer free_system(b)
	if !load_source(t, b, changed) {
		return
	}
	testing.expect(t, !arb.save_content_matches(b, data))
	// The slot the save's entity takes was used: its cached strength must not be read.
	old := spawn_ok(t, b)
	testing.expect_value(t, old, k)
	arb.set_base(b, old, attr(t, b, "test::strength"), arb.num(99))
	testing.expect_value(t, arb.get_int(b, old, attr(t, b, "test::strength")), 99)
	testing.expect_value(t, arb.load_world(b, data), arb.Error.None)
	text := log_text(b, saved_at)
	testing.expectf(t, strings.count(text, "warning: deserialize") == 2, "log: %s", text) // the template, Hexed
	testing.expect(t, arb.is_alive(b, k))
	testing.expect_value(t, arb.entity_template(b, k), 0)
	testing.expect(t, arb.has_status(b, k, status(t, b, "test::Blessed")))
	testing.expect_value(t, arb.get_int(b, k, attr(t, b, "test::strength")), 15) // 14 + Blessed
	testing.expect_value(t, arb.get_int(b, k, attr(t, b, "test::armor")), 25) // 10 + the strength of 15
}

@(private="file")
SAVE_SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
strength :: attribute { pipeline = Stat, base = 10 }
Hexed   :: status { modifiers { strength.flat = -2 } }
Blessed :: status { modifiers { strength.flat = 1 } }
knight :: template { attributes { strength = 14 } }
`

// Only at idle; anything that is not a good save changes nothing.
@(test)
test_save_refusals :: proc(t: ^testing.T) {
	sys := new_system(3)
	defer free_system(sys)
	if !load_source(t, sys, SAVE_SOURCE) {
		return
	}
	k := spawn_ok(t, sys, templ(t, sys, "test::knight"))
	data := slice.clone(save(t, sys), context.temp_allocator)
	before := arb.world_hash(sys)

	arb.preview_begin(sys)
	_, err := arb.save_world(sys, data)
	testing.expect_value(t, err, arb.Error.Invalid_State)
	testing.expect_value(t, arb.load_world(sys, data), arb.Error.Invalid_State)
	arb.preview_end(sys)

	testing.expect_value(t, arb.load_world(sys, data[:len(data) - 1]), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.load_world(sys, transmute([]byte)string("not a save at all, really")), arb.Error.Invalid_Argument)
	bad := slice.clone(data, context.temp_allocator)
	bad[4] = 99 // another version
	testing.expect_value(t, arb.load_world(sys, bad), arb.Error.Invalid_Argument)
	testing.expect_value(t, arb.world_hash(sys), before)
	testing.expect(t, arb.is_alive(sys, k))

	short: [16]byte
	n, short_err := arb.save_world(sys, short[:])
	testing.expect_value(t, short_err, arb.Error.Invalid_Argument)
	testing.expect_value(t, n, len(data))
	// A save is not a streaming record.
	_, derr := arb.deserialize_entity(sys, data)
	testing.expect_value(t, derr, arb.Error.Invalid_Argument)
}

// What a load leaves as it was: memory nothing reads until it is written again. Everything else
// in System must be the same whatever world was replaced (a new field: reset it in reset_world).
@(private="file", rodata)
LEFT_BY_LOAD := [?]string{
	"entities", "statuses", "modifiers", "listeners", // slots past used_len, free slots
	"mod_attr_links", "mod_status_links", "status_owner_links", "status_source_links",
	"status_anchor_links", "listener_event_links", "listener_status_links",
	"attr_base", "attr_cached", "attr_dirty", "attr_mods", "tag_table", "tag_bits", // rows of unused slots
	"resources", "grants", "grant_count",
	"vm", "preview", "log", "clocks", // buffers; their counters are checked below
	"action_buf", "status_buf", "event_queue", "dispatch_buf", "pending_destroy", "target_buf", "cues", "tape",
}

// Loading over a world that was played is loading into a new System.
@(test)
test_load_into_used_world :: proc(t: ^testing.T) {
	sys := new_system(21)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	loop: Turn_Loop
	sys.callbacks = turn_loop_world(&loop)
	s := d20_scene(t, sys, &loop)
	for _ in 0 ..< 3 {
		play_turn(sys, &loop)
	}
	data := slice.clone(save(t, sys), context.temp_allocator)
	saved_loop := loop
	callbacks := sys.callbacks

	arb.init(sys, callbacks) // a new System at the same address: its pointers compare too
	sys.budgets.policy = .Return
	if !load_testbeds(t, sys) {
		return
	}
	defs := sys.defs
	testing.expect_value(t, arb.load_world(sys, data), arb.Error.None)
	fresh := slice.clone(mem.byte_slice(sys, size_of(arb.System)), context.temp_allocator)
	hash := arb.world_hash(sys)
	Played :: struct {
		log:   string,
		spawn: arb.Entity,
		hash:  u64,
	}
	play :: proc(sys: ^arb.System, loop: ^Turn_Loop) -> (p: Played) {
		start := arb.log_cursor(sys)
		for _ in 0 ..< 12 {
			play_turn(sys, loop)
		}
		p.log = log_text(sys, start)
		p.spawn, _ = arb.spawn(sys)
		p.hash = arb.world_hash(sys)
		return
	}
	first := play(sys, &loop)

	// More of everything, then the same save again.
	burning := status(t, sys, "testbed_d20::Burning")
	game_time, _ := arb.lookup_clock(sys, "testbed_d20::Game_Time")
	goblin := templ(t, sys, "testbed_d20::goblin")
	for i in 0 ..< 20 {
		e := spawn_ok(t, sys, goblin)
		apply_ok(t, sys, e, burning, s.wizard)
		if i % 3 == 0 {
			arb.destroy_entity(sys, e)
		}
	}
	arb.advance_clock(sys, game_time, arb.num(3))
	arb.preview_begin(sys)
	arb.remove_status(sys, s.troll, burning)
	arb.preview_end(sys)
	testing.expect(t, arb.world_hash(sys) != hash)

	testing.expect_value(t, arb.load_world(sys, data), arb.Error.None)
	now := mem.byte_slice(sys, size_of(arb.System))
	for f in reflect.struct_fields_zipped(arb.System) {
		if !slice.contains(LEFT_BY_LOAD[:], f.name) {
			lo, hi := int(f.offset), int(f.offset) + f.type.size
			testing.expectf(t, slice.equal(fresh[lo:hi], now[lo:hi]), "%s depends on the replaced world", f.name)
		}
	}
	was := (^arb.System)(raw_data(fresh))
	testing.expect_value(t, sys.vm.top, was.vm.top)
	testing.expect_value(t, sys.vm.stats, was.vm.stats)
	testing.expect_value(t, sys.log.open_count, 0)
	testing.expect_value(t, sys.preview.journal_top, 0)
	testing.expect_value(t, sys.preview.image_top, 0)
	testing.expect(t, sys.defs == defs)
	testing.expect_value(t, arb.world_hash(sys), hash)

	loop = saved_loop
	again := play(sys, &loop)
	testing.expect(t, len(first.log) > 200)
	testing.expectf(t, again.log == first.log, "logs differ:\n--- new\n%s--- used\n%s", first.log, again.log)
	testing.expect_value(t, again.spawn, first.spawn)
	testing.expect_value(t, again.hash, first.hash)
}

@(private="file")
CROWD_SOURCE :: `
Stat :: pipeline { flat: sum, result = base + flat }
strength :: attribute { pipeline = Stat, base = 10 }
hp    :: resource { max = 100 }
state :: tag { angry }
Ping  :: event(target: Entity)
Watch :: status { tags { state.angry }, modifiers { strength.flat = 5 }, on after Ping { modify(owner.hp, -1) } }
Hurt  :: status { on after Ping when [ev.target == owner] { modify(owner.hp, -10) } }
`

// A small save over a crowd: nothing of the crowd is left, in the slots spawned next either, and
// a log cursor from before the load reads none of its records.
@(test)
test_load_smaller_world :: proc(t: ^testing.T) {
	hashes: [2]u64
	data: []byte
	for used, run in ([2]bool{false, true}) {
		sys := new_system(3)
		defer free_system(sys)
		if !load_source(t, sys, CROWD_SOURCE) {
			return
		}
		watch, hurt := status(t, sys, "test::Watch"), status(t, sys, "test::Hurt")
		hp := res(t, sys, "test::hp")
		ping, _ := arb.lookup_event(sys, "test::Ping")
		cursor := arb.log_cursor(sys)
		if used {
			for _ in 0 ..< 30 {
				e := spawn_ok(t, sys)
				apply_ok(t, sys, e, watch, e)
				apply_ok(t, sys, e, hurt, e)
			}
			arb.emit_event(sys, ping, arb.arg_entity(spawn_ok(t, sys)))
		} else {
			apply_ok(t, sys, spawn_ok(t, sys), watch)
			data = slice.clone(save(t, sys), context.temp_allocator)
		}
		testing.expect_value(t, arb.load_world(sys, data), arb.Error.None)
		testing.expect_value(t, arb.entity_count(sys), 1)
		testing.expect_value(t, arb.listener_count(sys), 1)
		records: [64]arb.Log_Record
		n, lost := arb.log_read(sys, &cursor, records[:])
		testing.expect_value(t, n, 0)
		testing.expect(t, lost > 0)

		e: arb.Entity
		for _ in 0 ..< 5 {
			e = spawn_ok(t, sys)
		}
		arb.emit_event(sys, ping, arb.arg_entity(e))
		testing.expect_value(t, arb.resource_get(sys, e, hp), arb.num(100))
		n, lost = arb.log_read(sys, &cursor, records[:])
		testing.expect(t, n > 0 && lost == 0)
		hashes[run] = arb.world_hash(sys)
	}
	testing.expect_value(t, hashes[1], hashes[0])
}

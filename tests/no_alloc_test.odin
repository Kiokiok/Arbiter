package arbiter_tests

import "base:runtime"
import "core:mem"
import "core:testing"
import arb "../arbiter"

/*
P12a: no allocation in gameplay. Setup may allocate (content, interactive mode, the game's own
buffers); then both allocators fail on any use, and a session goes through every path: combat
rounds, the dummy AI (queries, previews, probabilities), abilities of every target kind, a
reaction waiting for a decision, previews applying statuses and advancing, an async AI job,
serialize, unload and deserialize, save and load. An allocation panics at its call. Results are
collected during the session and checked afterwards: a failed expectation allocates.
*/
@(test)
test_no_allocation_in_gameplay :: proc(t: ^testing.T) {
	w: Mock_World
	defer free_world(&w)
	sys := new_world_system(&w, seed = 31)
	defer free_system(sys)
	if !load_testbeds(t, sys) {
		return
	}
	f := fight_scene(t, sys, &w)
	everyone := fight_entities(&f)
	party, goblins := tag(t, sys, "testbed_d20::faction.party"), tag(t, sys, "testbed_d20::faction.goblins")
	arb.add_tag(sys, f.troll, goblins)
	ai := Dummy_AI{health = res(t, sys, "testbed_d20::hp"), down_at = arb.num(0), sides = {party, goblins}, result = new_result()}
	defer free(ai.result)
	bolt := ability(t, sys, "testbed_d20::Fire_Bolt")
	fireball := ability(t, sys, "testbed_d20::Fireball")
	bless := status(t, sys, "testbed_d20::Bless")
	turn_ended, _ := arb.lookup_event(sys, "testbed_d20::Turn_Ended")
	round_ended, _ := arb.lookup_event(sys, "testbed_d20::Round_Ended")
	game_time, _ := arb.lookup_clock(sys, "testbed_d20::Game_Time")
	smouldering := status(t, sys, "testbed_d20::Smouldering")
	blast_at := place_at(&w, w.pos[f.goblins[1]])
	// Ids looked up now: the session itself only calls the library.
	economy := [3]arb.Resource_Id{res(t, sys, "testbed_d20::action"), res(t, sys, "testbed_d20::bonus_action"), res(t, sys, "testbed_d20::reaction")}
	slot1, slot3 := res(t, sys, "testbed_d20::spell_slot[1]"), res(t, sys, "testbed_d20::spell_slot[3]")
	level := attr(t, sys, "testbed_d20::level")
	refill_now :: proc(sys: ^arb.System, e: arb.Entity, economy: [3]arb.Resource_Id, slot: arb.Resource_Id) {
		for r in economy {
			arb.resource_set(sys, e, r, arb.num(1))
		}
		arb.resource_set(sys, e, slot, arb.num(2))
	}
	record := make([]byte, 64 * 1024)
	defer delete(record)
	save_buf := make([]byte, 8 * 1024 * 1024)
	defer delete(save_buf)
	testing.expect_value(t, arb.begin_interactive(sys), arb.Error.None)
	defer arb.end_interactive(sys)

	Session :: struct {
		combat, clock, decision, decided, fireball, preview_kept, async_ok: bool,
		serialized, restored, saved, loaded: bool,
		actions: int,
		hash_before, hash_after: u64,
	}
	s: Session
	refused: Refused
	{
		context.allocator = refusing_allocator(&refused)
		context.temp_allocator = refusing_allocator(&refused)

		loop: Turn_Loop
		loop, s.combat = turn_loop_begin(sys, "testbed_d20", everyone[:], "testbed_d20::Initiative")
		for _ in 0 ..< 2 * len(everyone) {
			actor := turn_loop_current(&loop)
			if actor != {} && !ai_down(sys, &ai, actor) {
				ai.actor = actor
				ai_choose(sys, &ai)
				if c := &ai.choice; c.ok {
					r := arb.use_ability(sys, actor, c.ability, ai_targets(c), ..c.args[:c.n_args])
					if r.err == .Awaiting_Decision {
						arb.decide(sys, false)
					}
					s.actions += 1
				}
			}
			turn_loop_next(&loop)
		}

		// Real time: a timed status with a periodic effect, over steps of a frame.
		arb.apply_status(sys, f.troll, smouldering, f.wizard)
		s.clock = true
		for _ in 0 ..< 400 {
			s.clock &&= arb.advance_clock(sys, game_time, arb.num_ratio(1, 60)) == .None
		}
		s.clock &&= !arb.has_status(sys, f.troll, smouldering)

		// A reaction waits for the game: the goblin mage's Counterspell.
		refill_now(sys, f.wizard, economy, slot1)
		refill_now(sys, f.mage, economy, slot1)
		arb.set_base(sys, f.mage, level, arb.num(5))
		arb.resource_set(sys, f.mage, slot3, arb.num(1))
		pending := arb.use_ability(sys, f.wizard, bolt, {entities = {f.troll}})
		s.decision = pending.err == .Awaiting_Decision
		s.decided = arb.decide(sys, true).err == .None

		// An area at a place.
		refill_now(sys, f.wizard, economy, slot1)
		arb.resource_set(sys, f.wizard, slot3, arb.num(1))
		r := arb.use_ability(sys, f.wizard, fireball, {place = blast_at})
		if r.err == .Awaiting_Decision {
			arb.decide(sys, false)
		}
		s.fireball = r.used || r.err == .Awaiting_Decision

		// A preview applying a status and moving time on (turn, round, clock), undone.
		s.hash_before = arb.world_hash(sys)
		if arb.preview_begin(sys) == .None {
			arb.apply_status(sys, f.fighter, bless, f.wizard)
			arb.apply_status(sys, f.fighter, smouldering, f.wizard)
			arb.emit_event(sys, turn_ended, arb.arg_entity(f.fighter))
			arb.emit_event(sys, round_ended)
			arb.advance_clock(sys, game_time, arb.num(3))
			arb.preview_end(sys)
		}
		s.hash_after = arb.world_hash(sys)
		s.preview_kept = s.hash_before == s.hash_after

		// The AI as an async job.
		ai.actor = f.fighter
		if arb.run_async(sys, ai_choose, &ai) == .None {
			arb.async_wait(sys)
			s.async_ok = true
		}

		// A goblin leaves the world and comes back.
		if n, err := arb.serialize_entity(sys, f.goblins[2], record); err == .None {
			s.serialized = arb.unload_entity(sys, f.goblins[2]) == .None
			_, derr := arb.deserialize_entity(sys, record[:n])
			s.restored = derr == .None
		}

		// Save and load.
		if n, err := arb.save_world(sys, save_buf); err == .None {
			s.saved = true
			s.loaded = arb.load_world(sys, save_buf[:n]) == .None
		}
	}

	testing.expectf(t, refused.count == 0, "%d allocation(s), the first at %v", refused.count, refused.first)
	testing.expect(t, s.combat)
	testing.expect(t, s.clock)
	testing.expectf(t, s.actions >= 3, "%d actions", s.actions)
	testing.expect(t, s.decision && s.decided)
	testing.expect(t, s.fireball)
	testing.expect(t, s.preview_kept)
	testing.expect(t, s.async_ok)
	testing.expect(t, s.serialized && s.restored)
	testing.expect(t, s.saved && s.loaded)
}

// Fails every allocation and remembers where the first one came from (a panic would hide it).
@(private="file")
Refused :: struct {
	count: int,
	first: runtime.Source_Code_Location,
}

@(private="file")
refusing_allocator :: proc(r: ^Refused) -> mem.Allocator {
	return {procedure = proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		r := (^Refused)(data)
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			if r.count == 0 {
				r.first = loc
			}
			r.count += 1
			return nil, .Out_Of_Memory
		}
		return nil, nil
	}, data = r}
}


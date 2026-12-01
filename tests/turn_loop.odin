package arbiter_tests

import arb "../arbiter"

/*
A game's turn loop, as the tests (and the integration guide) write it: the library has no
turns. `turn_loop_begin` rolls the content's initiative check for each combatant (highest first,
ties in the order given), sets the order keys from it, and starts the first turn; `turn_loop_next`
ends the current turn and starts the next one, ending the round after the last combatant.

	turn start: Turn_Started(entity)
	turn end:   Turn_Ended(entity)
	round end:  Round_Ended()

Destroyed combatants are skipped. The events are `<module>::Turn_Started` and so on.
*/

TURN_LOOP_MAX :: 64

Turn_Loop :: struct {
	sys:                       ^arb.System,
	order:                     [TURN_LOOP_MAX]arb.Entity,
	initiative:                [TURN_LOOP_MAX]arb.Number,
	n, cursor, round:          int,
	started, ended, round_end: arb.Event_Id,
}

turn_loop_begin :: proc(sys: ^arb.System, module: string, combatants: []arb.Entity, initiative := "") -> (l: Turn_Loop, ok: bool) {
	l.sys = sys
	buf: [128]byte
	l.started = event_named(sys, buf[:], module, "Turn_Started") or_return
	l.ended = event_named(sys, buf[:], module, "Turn_Ended") or_return
	l.round_end = event_named(sys, buf[:], module, "Round_Ended") or_return
	check: arb.Check_Id
	if initiative != "" {
		check = arb.lookup_check(sys, initiative) or_return
	}
	if len(combatants) > TURN_LOOP_MAX {
		return {}, false
	}
	for e in combatants {
		value: arb.Number
		if check != 0 {
			r, err := arb.roll_check(sys, check, e, {})
			if err != .None {
				return {}, false
			}
			value = r.results[0]
		}
		// Insertion after every equal or higher initiative: ties keep the order given.
		at := l.n
		for at > 0 && l.initiative[at - 1].i < value.i {
			l.order[at], l.initiative[at] = l.order[at - 1], l.initiative[at - 1]
			at -= 1
		}
		l.order[at], l.initiative[at] = e, value
		l.n += 1
	}
	// Combatants' listeners run in turn order, before everyone else's (key 0).
	for e, i in l.order[:l.n] {
		arb.set_order(sys, e, i32(i - TURN_LOOP_MAX))
	}
	l.round = 1
	l.cursor = -1
	l.cursor = next_alive(&l, 0)
	if l.cursor >= 0 {
		emit(&l, l.started, l.order[l.cursor])
	}
	return l, true
}

// Ends the current turn and starts the next; false when no combatant is left.
turn_loop_next :: proc(l: ^Turn_Loop) -> bool {
	if l.cursor < 0 {
		return false
	}
	if arb.is_alive(l.sys, l.order[l.cursor]) {
		emit(l, l.ended, l.order[l.cursor])
	}
	next := next_alive(l, l.cursor + 1)
	if next < 0 {
		arb.emit_event(l.sys, l.round_end)
		l.round += 1
		next = next_alive(l, 0)
	}
	l.cursor = next
	if next < 0 {
		return false
	}
	emit(l, l.started, l.order[next])
	return true
}

turn_loop_current :: proc(l: ^Turn_Loop) -> arb.Entity {
	return l.order[l.cursor] if l.cursor >= 0 else {}
}

// Every combatant back to the default order key.
turn_loop_end :: proc(l: ^Turn_Loop) {
	for e in l.order[:l.n] {
		if arb.is_alive(l.sys, e) {
			arb.set_order(l.sys, e, 0)
		}
	}
	l^ = {}
}

@(private="file")
next_alive :: proc(l: ^Turn_Loop, from: int) -> int {
	for i in from ..< l.n {
		if arb.is_alive(l.sys, l.order[i]) {
			return i
		}
	}
	return -1
}

@(private="file")
emit :: proc(l: ^Turn_Loop, ev: arb.Event_Id, e: arb.Entity) {
	arb.emit_event(l.sys, ev, arb.arg_entity(e))
}

@(private="file")
event_named :: proc(sys: ^arb.System, buf: []byte, module, name: string) -> (arb.Event_Id, bool) {
	n := copy(buf, module)
	n += copy(buf[n:], "::")
	n += copy(buf[n:], name)
	return arb.lookup_event(sys, string(buf[:n]))
}

// `near_world`, with the loop's living combatants (in turn order) as everyone's candidate
// targets, as they were when the library ran combat. `l` must stay where it is.
turn_loop_world :: proc(l: ^Turn_Loop) -> arb.World_Callbacks {
	w := near_world()
	w.user = l
	w.candidate_entities = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Entity) -> int {
		l := (^Turn_Loop)(user)
		n := 0
		for e in l.order[:l.n] {
			if arb.is_alive(l.sys, e) {
				if n < len(out) {
					out[n] = e
				}
				n += 1
			}
		}
		return n
	}
	return w
}

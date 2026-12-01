#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Listener instances: one per listener definition of a status instance, created and removed with
it (derived data: never saved, re-granted on load and reload). A subject listener lives in its
owner's list (`Entity_Data.listeners`); every other listener in the global list of its event.
*/

Listener_Data :: struct {
	handle:      Listener_Inst, // required by handle_map
	def:         u16,           // index in Defs.listeners
	owner:       Entity,
	status:      Status_Inst,   // the instance that granted it
	seq:         u32,
}

@(private="package")
grant_listeners :: proc(sys: ^System, owner: ^Entity_Data, st: ^Status_Data) {
	defs := sys.defs
	sd := defs.statuses[st.def]
	for i in sd.listeners.first ..< sd.listeners.first + sd.listeners.count {
		h, added := p_add(sys, &sys.listeners, Listener_Data{def = u16(i), owner = st.owner, status = st.handle, seq = sys.next_seq})
		if !added {
			budget_fail(&sys.budgets, .Listener_Inst)
			continue
		}
		sys.next_seq += 1
		sys.listener_count += 1
		budget_note(&sys.budgets, .Listener_Inst, sys.listener_count)
		l := hm.get(&sys.listeners, h)
		ld := defs.listeners[i]
		if ld.subject >= 0 {
			p_push_back(sys, sys.listener_event_links[:], &owner.listeners, l)
		} else {
			p_push_back(sys, sys.listener_event_links[:], &sys.event_lists[ld.event], l)
		}
		p_push_back(sys, sys.listener_status_links[:], &st.listeners, l)
	}
}

@(private="package")
revoke_listeners :: proc(sys: ^System, st: ^Status_Data, owner: ^Entity_Data) {
	defs := sys.defs
	for !ilist_empty(st.listeners) {
		l := ilist_first(&sys.listeners, st.listeners)
		p_remove(sys, sys.listener_status_links[:], &st.listeners, l)
		ld := defs.listeners[l.def]
		if ld.subject < 0 {
			p_remove(sys, sys.listener_event_links[:], &sys.event_lists[ld.event], l)
		} else if owner != nil {
			p_remove(sys, sys.listener_event_links[:], &owner.listeners, l)
		}
		p_free(sys, &sys.listeners, l.handle)
		sys.listener_count -= 1
	}
}

listener_count :: proc(sys: ^System) -> int {
	return sys.listener_count
}

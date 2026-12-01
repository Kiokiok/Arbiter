#+vet unused shadowing style explicit-allocators
package arbiter

import "core:hash"
import "core:mem"
import hm "core:container/handle_map"

/*
A hash of everything the rules can observe: entities (handles, flags, order keys, policies),
attribute bases and final values, resources, tags, ability grants, status instances, modifiers,
clocks and their timers, the counters and the RNG. Two systems with the same history have the same hash, and a
preview leaves it unchanged (the tests' safety net). Attribute caches are cleaned on the way, as
any read would.
*/
world_hash :: proc(sys: ^System) -> u64 {
	h := u64(0xcbf29ce484222325)
	mix :: proc(h: ^u64, v: $T) {
		v := v
		h^ = hash.fnv64a(mem.ptr_to_bytes(&v), h^)
	}
	mix_slice :: proc(h: ^u64, s: []$T) {
		h^ = hash.fnv64a(mem.slice_to_bytes(s), h^)
	}
	defs := sys.defs
	if defs == nil {
		return h
	}
	n_attrs, n_res := len(defs.attributes), len(defs.resources)
	it := hm.iterator_make(&sys.entities)
	for data, e in hm.iterate(&it) {
		idx := e.idx
		mix(&h, e)
		mix(&h, data.template)
		mix(&h, data.flags)
		mix(&h, data.order_key)
		mix(&h, data.seq)
		mix(&h, data.policy)
		for o in data.policies[:data.n_policies] {
			mix(&h, o.status)
			mix(&h, o.policy)
		}
		mix_slice(&h, sys.attr_base[idx][:n_attrs])
		for a in 1 ..< n_attrs {
			mix(&h, get(sys, e, Attribute_Id(a)).i)
		}
		mix_slice(&h, sys.resources[idx][:n_res])
		mix_slice(&h, sys.tag_table[idx][:])
		mix_slice(&h, sys.tag_bits[idx][:])
		for g in sys.grants[idx][:sys.grant_count[idx]] {
			mix(&h, g.ability)
			mix(&h, g.count)
		}
		sts := ilist_iterator(&sys.statuses, sys.status_owner_links[:], data.statuses)
		for st in ilist_next(&sts) {
			mix(&h, st.handle)
			mix(&h, st.def)
			mix(&h, st.stacks)
			mix(&h, st.remaining)
			mix(&h, st.expires)
			mix(&h, st.seq)
			mix(&h, st.source)
			mix(&h, st.power)
			mix(&h, st.anchor)
		}
		for a in 1 ..< n_attrs {
			mods := ilist_iterator(&sys.modifiers, sys.mod_attr_links[:], sys.attr_mods[idx][a])
			for m in ilist_next(&mods) {
				mix(&h, m.handle)
				mix(&h, m.bucket)
				mix(&h, m.value)
				mix(&h, m.source)
			}
		}
	}
	mix(&h, sys.entity_count)
	mix(&h, sys.modifier_count)
	mix(&h, sys.status_count)
	mix(&h, sys.listener_count)
	mix(&h, sys.next_seq)
	mix(&h, sys.next_use)
	mix(&h, sys.rng)
	mix(&h, sys.log.next)
	mix(&h, sys.cue_next)
	mix(&h, sys.queue_len)
	mix(&h, sys.pending_count)
	mix(&h, sys.timer_seq)
	for i in 1 ..< len(defs.clocks) {
		c := &sys.clocks[i]
		mix(&h, c.now)
		mix(&h, c.n)
		for t in c.heap[:c.n] {
			mix(&h, t)
		}
	}
	return h
}

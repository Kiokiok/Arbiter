#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Reactions: listeners that run only when their owner says yes.

	Shield :: passive {
	    react decided Attack_Roll when [ev.defender == owner && ev.outcome == #Hit] {
	        cost { reaction = 1, spell_slot[1] = 1 }
	        ev.armor_bonus += 5
	    }
	}

When a reaction's filter matches and its owner can pay its costs, the library asks for a
decision, through one decision point that takes the first answer available:

	1. the owner's policy for it: `.Always` or `.Never` (`set_reaction_policy`);
	2. the game's `World_Callbacks.decide`, a synchronous answer (it runs with the library locked);
	3. in interactive mode, the game later: the action suspends and the entry point returns
	   `.Awaiting_Decision` (resolver.odin);
	4. otherwise no.

A yes pays the costs and runs the body; either answer is logged (answers are inputs to the
combat: replaying the same answers replays the same combat). Candidates of one event phase are
asked one at a time in dispatch order, so an earlier answer can change what later ones see.
*/

MAX_REACTION_COSTS :: 8
MAX_POLICIES       :: #config(ARBITER_MAX_POLICIES, 8) // per-entity policies for single reactions

Reaction_Id :: distinct u16

Reaction_Policy :: enum u8 {
	Ask,
	Always,
	Never,
}

Reaction_Cost :: struct {
	resource: Resource_Id,
	amount:   Number,
}

// What the game is asked: who may react, with what, to which event, at what cost.
Decision :: struct {
	reactor:  Entity,
	status:   Status_Id,   // the status or passive whose reaction this is (its name: the prompt)
	reaction: Reaction_Id,
	event:    Event_Id,
	fields:   [MAX_EVENT_FIELDS]Value, // the event's payload, in field order (`event_field_name`, `event_field_index`)
	n_fields: int,
	costs:    [MAX_REACTION_COSTS]Reaction_Cost,
	n_costs:  int,
}

@(private="package")
Policy_Override :: struct {
	status: Status_Id,
	policy: Reaction_Policy,
}

/*
The policy of `e` for the reactions of `status`, or with `status == 0` its default for every
reaction without a policy of its own. At most MAX_POLICIES statuses per entity have their own;
setting `.Ask` for a status removes its policy.
*/
set_reaction_policy :: proc(sys: ^System, e: Entity, policy: Reaction_Policy, status: Status_Id = 0) -> Error {
	if err := structural_error(sys); err != .None {
		return err
	}
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return .Invalid_Handle
	}
	if sys.defs == nil || int(status) >= len(sys.defs.statuses) {
		return .Invalid_Argument
	}
	if status == 0 {
		data.policy = policy
		return .None
	}
	n := int(data.n_policies)
	for i in 0 ..< n {
		if data.policies[i].status == status {
			if policy == .Ask {
				data.policies[i] = data.policies[n - 1]
				data.n_policies -= 1
			} else {
				data.policies[i].policy = policy
			}
			return .None
		}
	}
	if policy == .Ask {
		return .None
	}
	if n >= MAX_POLICIES {
		return budget_fail(&sys.budgets, .Policies)
	}
	data.policies[n] = {status, policy}
	data.n_policies += 1
	budget_note(&sys.budgets, .Policies, int(data.n_policies))
	return .None
}

reaction_policy :: proc(sys: ^System, e: Entity, status: Status_Id = 0) -> Reaction_Policy {
	data, ok := hm.get(&sys.entities, e)
	if !ok {
		return .Ask
	}
	if status != 0 {
		for o in data.policies[:data.n_policies] {
			if o.status == status {
				return o.policy
			}
		}
	}
	return data.policy
}

// MARK: the React instruction

/*
A reaction listener after its filter matched: `r` is its frame (owner, source, stacks,
instance, payload...), `costs` the amounts its `cost { }` computed. Returns whether it runs.
*/
@(private="package")
ask_reaction :: proc(sys: ^System, id: Reaction_Id, r: [^]Value, costs: []Value) -> bool {
	defs := sys.defs
	rd := defs.reactions[id]
	owner := r[0].ent
	d := Decision{reactor = owner, status = rd.status, reaction = id, event = defs.listeners[rd.listener].event}
	resources := defs.reaction_costs[rd.costs.first:][:rd.costs.count]
	for res, i in resources {
		amount := costs[i].num
		if resource_get(sys, owner, res).i < amount.i {
			return false // cannot pay: not asked
		}
		d.costs[i] = {res, amount}
	}
	d.n_costs = len(resources)
	d.n_fields = int(defs.events[d.event].fields.count)
	copy(d.fields[:d.n_fields], r[LISTENER_PARAMS:][:d.n_fields])

	accept := decide_reaction(sys, &d)
	log_push(sys, {kind = .Reaction, entity = owner, id = u32(rd.status), aux = u16(id), new = accept ? 1 : 0})
	if accept {
		for c in d.costs[:d.n_costs] {
			resource_add(sys, owner, c.resource, number_neg(c.amount))
		}
	}
	return accept
}

// The decision point (see the top of this file).
@(private="file")
decide_reaction :: proc(sys: ^System, d: ^Decision) -> bool {
	policy := reaction_policy(sys, d.reactor, d.status)
	if in_preview(sys) {
		return preview_reaction(sys, d, policy) // nobody is asked
	}
	switch policy {
	case .Always: return true
	case .Never:  return false
	case .Ask:
	}
	if cb := sys.callbacks; cb.decide != nil {
		was := sys.in_callback
		sys.in_callback = true
		accept := cb.decide(cb.user, d)
		sys.in_callback = was
		return accept
	}
	if sys.on_worker {
		return suspend_for(sys, d)
	}
	return false
}

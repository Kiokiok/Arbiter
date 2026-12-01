#+vet unused shadowing style explicit-allocators
package arbiter

/*
Instructions are 32-bit: `op:8 | a:8 | b:8 | c:8`, or `op:8 | a:8 | bx:16`.
`a`, `b`, `c` are registers of the current frame. `bx` is a constant index (unsigned) or a
jump offset relative to the next instruction (signed, `sbx`).
*/
Instr :: distinct u32

Opcode :: enum u8 {
	Ret,    // return r[a]
	Loadk,  // r[a] = consts[bx]
	Move,   // r[a] = r[b]
	Add,    // r[a] = r[b] + r[c]
	Sub,
	Mul,
	Div,
	Neg,    // r[a] = -r[b]
	Min,    // r[a] = min(r[b], r[c])
	Max,
	Abs,    // r[a] = abs(r[b])
	Floor,  // r[a] = floor(r[b])
	List_Len, // r[a] = number of entities in list r[b]
	List_Get, // r[a] = entity r[c] of list r[b] (zero outside it)
	Lt,     // r[a] = r[b] < r[c]  (numbers)
	Le,
	Eq,     // r[a] = r[b] == r[c] (any type, compares all 8 bytes)
	Ne,
	Not,    // r[a] = !r[b]
	Jmp,    // pc += sbx
	Jmpf,   // if !r[a] { pc += sbx }
	Jmpt,   // if r[a]  { pc += sbx }
	Dice,   // r[a] = dice(count = r[b], sides = r[c])
	Roll,   // r[a] = roll(r[b])
	Range,  // r[a] = random whole number in [r[b], r[c]]

	// With a constant operand (P12c, lever c): r[a] = r[a] op consts[bx], computed exactly as the
	// two-register forms. Gtk and Gek compare the other way round: r[a] > k, r[a] >= k.
	Addk,
	Subk,
	Mulk,
	Divk,
	Ltk,
	Lek,
	Gtk,
	Gek,
	Eqk,
	Nek,
	Divm, // r[a] = r[a] / consts[bx], by its magic in consts[bx + 1], consts[bx + 2] (number.odin, lever f)

	// Context reads (only in procs whose Proc_Ctx allows them, see verify_proc):
	Base,           // r[a] = the attribute's stored base                          (.Attribute)
	Bucket,         // r[a] = folded value of pipeline bucket bx                  (.Attribute)
	Has_Bucket,     // r[a] = bucket bx received at least one modifier             (.Attribute)
	Self_Attr_Int,  // r[a] = attribute bx of self, stored as a whole number      (.Attribute, .Resource)
	Self_Attr_Frac, // r[a] = attribute bx of self, stored as Q16.16              (.Attribute, .Resource)
	Index,          // r[a] = the resource family index                          (.Resource)

	// Calls (bx: callee proc). The callee's frame starts at r[a]: its parameters are
	// r[a], r[a+1], ...; its result is written to r[a] on return.
	Call,

	// World access through the runtime API (c: attribute / resource id). Stale entities read 0
	// and are not changed. Writes are only allowed in effects (see verify_proc).
	Get_Attr,   // r[a] = get(r[b].ent, attribute c)
	Get_Res,    // r[a] = resource_get(r[b].ent, resource c)
	Has_Tag,    // r[a] = has_tag(r[b].ent, r[c].tag)
	Set_Base,   // set_base(r[b].ent, attribute c, r[a])
	Add_Base,   // set_base(r[b].ent, attribute c, base + r[a])
	Set_Res,    // resource_set(r[b].ent, resource c, r[a])
	Add_Res,    // resource_add(r[b].ent, resource c, r[a])
	Add_Tag,    // add_tag(r[b].ent, r[a].tag)
	Remove_Tag, // remove_tag(r[b].ent, r[a].tag)
	Has_Status,    // r[a] = has_status(r[b].ent, r[c].id)
	Stacks,        // r[a] = stacks of status r[c].id on r[b].ent (0 if absent)
	Apply_Status,  // apply_status(target r[a].ent, status r[b].id, source r[c].ent)
	Remove_Status,      // remove every instance of status r[b].id from r[a].ent
	Remove_Status_From, // remove the instance of status r[b].id applied by r[c].ent

	// Events (bx: event id). The payload is r[a], r[a+1], ...: the fields, then `cancelled`,
	// then a hidden register holding the event's listener limit (written by Emit).
	Emit,       // dispatch to the before-listeners (they may change the payload)
	Emit_After, // dispatch to the after-listeners
	End_Self,   // end the status instance r[a] (listeners: the instance parameter)
	Destroy,    // destroy r[a].ent (deferred to the end of the action)
	Cue,        // presentation cue: entity r[a].ent, cue r[b].id, value r[c].num
	Check,      // run the check of event bx on the payload r[a], r[a+1], ... (see checks.odin)
	Retry,      // retry(): the check being decided redraws after this listener
	Chance,     // r[a] = chance(r[b].num)
	Pick,       // r[a] = pick(r[b], ..., r[b + c - 1])
	Distance,    // r[a] = distance(r[b], r[b+1]) by measure r[b+2].tag (World_Callbacks; 0 without one); c: bit 0, 1: r[b], r[b+1] is a place
	Sees,        // r[a] = line of sight from r[b] to r[b+1], kind r[b+2].tag (true without a callback); c as for Distance
	Ability_Tag, // r[a] = ability r[b].id has tag r[c].tag (or one below it)
	React,       // r[a] = reaction bx is accepted (its costs in r[a], r[a+1], ...; reactions.odin)
	Use,         // use ability bx: caster r[a].ent, target r[a+1].ent (or none), parameters r[a+2], ...
	Use_List,    // the same with the targets in list r[a+1]
	Has_Ability,    // r[a] = r[b].ent has ability r[c].id (abilities.odin)
	Grant_Ability,  // grant ability r[a].id to r[b].ent
	Revoke_Ability, // revoke one grant of ability r[a].id from r[b].ent
	Native,         // call native bx: arguments r[a], r[a+1], ...; its result into r[a] (natives.odin)
	Place_Of,       // r[a] = the place of r[b].ent (World_Callbacks.place_of; 0 without one)
}

encode_abc :: #force_inline proc "contextless" (op: Opcode, a, b, c: u8) -> Instr {
	return Instr(u32(op) | u32(a) << 8 | u32(b) << 16 | u32(c) << 24)
}

encode_abx :: #force_inline proc "contextless" (op: Opcode, a: u8, bx: u16) -> Instr {
	return Instr(u32(op) | u32(a) << 8 | u32(bx) << 16)
}

encode_asbx :: #force_inline proc "contextless" (op: Opcode, a: u8, sbx: i16) -> Instr {
	return encode_abx(op, a, u16(sbx))
}

instr_op  :: #force_inline proc "contextless" (i: Instr) -> Opcode { return Opcode(u32(i) & 0xff) }
instr_a   :: #force_inline proc "contextless" (i: Instr) -> u8     { return u8(u32(i) >> 8) }
instr_b   :: #force_inline proc "contextless" (i: Instr) -> u8     { return u8(u32(i) >> 16) }
instr_c   :: #force_inline proc "contextless" (i: Instr) -> u8     { return u8(u32(i) >> 24) }
instr_bx  :: #force_inline proc "contextless" (i: Instr) -> u16    { return u16(u32(i) >> 16) }
instr_sbx :: #force_inline proc "contextless" (i: Instr) -> i16    { return i16(instr_bx(i)) }

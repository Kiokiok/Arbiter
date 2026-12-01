#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

// MARK: handles

// The game may hold entity handles for a long time, so the generation is 32-bit (no wrap).
Entity :: distinct hm.Handle64

when MAX_STATUS_INST + 1 < 65535 {
	Status_Inst :: distinct hm.Handle32
} else {
	Status_Inst :: distinct hm.Handle64
}

when MAX_MODIFIER_INST + 1 < 65535 {
	Modifier_Inst :: distinct hm.Handle32
} else {
	Modifier_Inst :: distinct hm.Handle64
}

when MAX_LISTENER_INST + 1 < 65535 {
	Listener_Inst :: distinct hm.Handle32
} else {
	Listener_Inst :: distinct hm.Handle64
}

// MARK: definition ids

// Dense indices into the definition tables. Index 0 of every table is a reserved "none" entry.
Attribute_Id :: distinct u16
Resource_Id  :: distinct u16
Tag_Id       :: distinct u16
Status_Id    :: distinct u16
Ability_Id   :: distinct u16
Check_Id     :: distinct u16
Event_Id     :: distinct u16
Template_Id  :: distinct u16
Proc_Id      :: distinct u32
Const_Id    :: distinct u16
Formula_Id  :: distinct u16
Pipeline_Id :: distinct u16
Effect_Id   :: distinct u16
Cue_Id        :: distinct u16
Area_Id       :: distinct u16
Clock_Id      :: distinct u16

// Hash of a qualified name (`module::Name`), used by saves, hot reload and mods.
Stable_Id :: distinct u64

// MARK: values

MAX_DICE_COUNT :: #config(ARBITER_MAX_DICE_COUNT, 1000)      // dice per roll; larger counts are clamped
MAX_DICE_SIDES :: #config(ARBITER_MAX_DICE_SIDES, 1_000_000)

// A dice pool such as `2d6`. Rolling it gives the sum; a count or side count below 1 rolls 0.
Dice :: struct {
	count: i32,
	sides: i32,
}

// Static type of a DSL value.
Value_Type :: enum u8 {
	Invalid,
	Number,
	Bool,
	Dice,
	Entity,
	Tag,
	Status,   // a status declaration (`Burning`)
	Resource, // a resource declaration (`hp`), e.g. in `ev.resource == hp`
	Ability,  // an ability declaration (`Fire_Bolt`), e.g. in `ev.ability == Fire_Bolt`
	List,     // a list of entities (an ability's `targets`), iterated with `for t in list`
	Cue,      // a cue name (`fx.fire.hit`): presentation only, see `cue` declarations
	Outcome,  // an outcome of one check (`.Crit`); which check is in Expr.check / Var_Info.check
	Void,     // effects and effect statements: no value
	String,   // a string literal (`"potion"`): offset and length in `Defs.strings`; natives' arguments only
	Place,    // a place on the game's board (abilities.odin): compared, passed to natives
}

// One VM register / stack slot. Untagged: the DSL is statically typed.
// Always build values with a compound literal so unused bytes are zero (`raw` equality).
Value :: struct #raw_union {
	num:  Number,
	ent:  Entity,
	b:    bool,
	dice: Dice,
	tag:  Tag_Id,
	id:   u32,
	raw:  u64,
}
#assert(size_of(Value) == 8)

// A string literal's value: (offset, length) in the content's string pool.
@(private="package")
string_value_of :: #force_inline proc "contextless" (offset, length: u32) -> Value {
	return Value{raw = u64(offset) | u64(length) << 32}
}

// The text of a String value (a string const, or a native's argument), valid until the next
// `load_content`.
string_value :: proc(sys: ^System, v: Value) -> string {
	if sys.defs == nil {
		return ""
	}
	offset, length := int(u32(v.raw)), int(v.raw >> 32)
	if offset + length > len(sys.defs.strings) {
		return ""
	}
	return string(sys.defs.strings[offset:][:length])
}

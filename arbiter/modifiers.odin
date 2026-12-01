#+vet unused shadowing style explicit-allocators
package arbiter


// Modifiers come from `add_modifier` (no source) or from statuses (`source`).

Modifier_Data :: struct {
	handle:      Modifier_Inst, // required by handle_map
	attribute:   Attribute_Id,
	bucket:      u8, // pipeline bucket index
	owner:       Entity,
	source:      Status_Inst, // the status that granted it; zero for API modifiers
	value:       Number,      // snapshot value
	live:        Proc_Id,     // non-zero: re-evaluated on every recompute (ctx .Attribute, owner)
}

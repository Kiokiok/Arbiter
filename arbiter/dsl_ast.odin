#+vet unused shadowing style explicit-allocators
package arbiter

// Index-based AST living in the compiler's scratch arena. Index 0 is "none".
Expr_Id :: distinct u32
Decl_Id :: distinct u32

Expr_Kind :: enum u8 {
	Invalid, // placeholder after a parse error
	Literal, // Number, Bool or Dice in `value`
	Name,
	Unary,   // op, args[0]
	Binary,  // op, args[0], args[1]
	Ternary, // args[0] ? args[1] : args[2]
	Call,    // name(args...)
	Roll,    // implicit roll of a Dice operand, inserted by the checker
	Self,    // `self`: the entity whose attribute or resource is being computed
	Member,  // args[0].name, e.g. `self.max_hp`, `target.hp`, `state.prone`
	Index,   // args[0][args[1]]: a resource family member, e.g. `target.spell_slot[2]`
	Enum,    // `.Name`: an enum value, only valid where a field expects one; `#Name` (op .Hash): an outcome
	Check,   // Name<actor, opponent>(args): args = {actor, opponent or 0, params...}
}

Builtin :: enum u8 {
	None,
	Min,
	Max,
	Clamp,
	Abs,
	Roll,
	Dice,
	Range,
	Has,   // has(bucket): the bucket received at least one modifier (pipeline `result` only)
	Floor, // floor(n): round down to a whole number
	Len,   // len(list): number of entities in a list
	Has_Tag,    // has_tag(entity, tag) -> Bool
	Has_Status, // has_status(entity, Status) -> Bool
	Stacks,     // stacks(entity, Status) -> Number (0 if absent)
	// Effect statements (no value; only in effects):
	Set_Base,   // set_base(entity.attribute, value)
	Modify,     // modify(entity.attribute_or_resource, delta)
	Set,        // set(entity.resource, value)
	Add_Tag,    // add_tag(entity, tag)
	Remove_Tag, // remove_tag(entity, tag)
	Apply_Status,  // apply_status(target, Status [, source])
	Remove_Status, // remove_status(target, Status [, source]): all instances, or one source's
	End_Self,      // end_self(): ends the status instance whose listener is running
	Destroy,       // destroy(entity): deferred to the end of the action
	Cue,           // cue(entity, name [, value]): a presentation cue for the game (VFX, audio, UI)
	Retry,         // retry(): in a check's `decided` listener, redo the check with fresh draws
	Chance,        // chance(p): true with probability p (0 to 1)
	Pick,          // pick(w1, w2, ...): a weighted choice, 1 to n (0 if every weight is 0)
	Distance,      // distance(a, b [, measure]) -> Number, through the game's callback (entities or places)
	Sees,          // sees(a, b [, kind]) -> Bool: line of sight from a to b
	Has_Ability,    // has_ability(entity, Ability) -> Bool
	Grant_Ability,  // grant_ability(entity, Ability): counted, like tags
	Revoke_Ability, // revoke_ability(entity, Ability)
	Place_Of,       // place_of(entity) -> Place, through the game's callback
}

// What a Name resolved to when it is not a declaration.
Local_Kind :: enum u8 {
	None,
	Base,   // `base` in a pipeline's result
	Bucket, // a bucket of the pipeline (index in `local_index`)
	Index,  // `index` in a resource family's max
	Var,    // a parameter or local variable of an effect or block formula (`local_index`: its id)
}

// Ordered for size (80 bytes): the compiler holds one per expression of all loaded content.
Expr :: struct {
	kind:        Expr_Kind,
	op:          Token_Kind,
	type:        Value_Type, // set by the checker
	builtin:     Builtin,    // Call: resolved builtin
	local:       Local_Kind, // Name: resolved to a local instead of a declaration
	local_index: u8,
	split:       u8,         // Check: args[split:] are the `[...]` starting values (named in its arg names)
	depth:       u16,        // 1 + deepest argument; bounded by MAX_EXPR_DEPTH
	span:        Span,
	value:       Value,      // Literal
	name:        string,     // Name, Call, Member, Enum
	args:        []Expr_Id,
	decl:        Decl_Id,    // Name / Member: resolved declaration
	check:       u32,        // type .Outcome: the check (index in c.checks); Check: the check called
	arg_names:   u32,        // Call: index in c.arg_names of its `name = value` names ("" for positional); 0 if none are named
	known:       u32,        // codegen's memo (known_value): 0 not asked, 1 not known, n: c.known_values[n - 2]
}

// The `name = value` names of a call's arguments (nil if none are named).
@(private="package")
arg_names_of :: #force_inline proc(c: ^Compiler, index: u32) -> []string {
	return c.arg_names[index] if index != 0 else nil
}

@(private="package")
add_arg_names :: proc(c: ^Compiler, names: []string) -> u32 {
	if c.arg_names.allocator.procedure == nil {
		c.arg_names = make([dynamic][]string, 1, 64, c.alloc)
	}
	append(&c.arg_names, names)
	return u32(len(c.arg_names) - 1)
}

// The checker and codegen recurse over expressions, so nesting is bounded at parse time:
// content (including mods) can never overflow the native stack.
MAX_EXPR_DEPTH :: 128

Decl_Kind :: enum u8 {
	Const,
	Formula,
	Pipeline,
	Attribute,
	Resource,
	Tag,
	Template,
	Effect,
	Status,     // `status` and `passive`
	Event,
	Ability,
	Cue, // `fx :: cue { fire { cast, hit } }`: names for presentation cues
	Check, // `Attack_Roll :: check(vs: Number) { ... }`: an interceptable decision
	Area,  // `Cone :: area(length, angle)`: a name for the game's area queries
	Clock, // `Game_Time :: clock`: continuous time the game advances
}

@(rodata)
DECL_KIND_NAME := [Decl_Kind]string {
	.Const     = "const",
	.Formula   = "formula",
	.Pipeline  = "pipeline",
	.Attribute = "attribute",
	.Resource  = "resource",
	.Tag       = "tag",
	.Template  = "template",
	.Effect    = "effect",
	.Status    = "status",
	.Event      = "event",
	.Ability    = "ability",
	.Cue        = "cue",
	.Check      = "check",
	.Area       = "area",
	.Clock     = "clock",
}

Resolve_State :: enum u8 {
	Unresolved,
	Resolving,
	Resolved,
}

// Ordered for size, as Expr.
Decl :: struct {
	kind:      Decl_Kind,
	state:     Resolve_State,
	type:      Value_Type,
	random:    bool, // the expression rolls dice
	opponent_optional: bool, // Check: `opponent?`
	has_body:  bool,         // Formula: `formula { ... }` instead of `formula expr`
	passive:   bool,         // Status declared with `passive`
	module:    u16,
	home:      u16,          // the module whose name it carries (`home::name`, its stable id); `module` is
	                         // the one whose names its code uses (they differ for an override)
	overridden_by: u16,      // the module whose override replaced it (0: none)
	name_span: Span,
	expr:      Expr_Id,      // Const, Formula
	index:     u32,          // index of this declaration's entry in its Defs table
	var_count: int,          // Effect / block Formula: parameters + locals
	name:      string,
	block:     []Block_Item, // Pipeline, Attribute, Resource, Tag, Template
	family:    [2]i64,       // Resource: `resource[1..9]` bounds ({0, 0} when not a family)
	value:     Value,        // Const: folded value
	params:    []Param,      // Effect, Ability; Check and Event: the `(...)` values
	factors:   []Param,      // Check and Event: the `[...]` values listeners may adjust
	actor:     Param,        // Check: `check<actor, opponent?>`
	opponent:  Param,        // Check: name "" when the check has no opponent
	body:      []Stmt_Id,    // Effect, and Formula with a block body
}

Param :: struct {
	name:      string,
	type:      Value_Type,
	span:      Span,
	type_span: Span,
}

// MARK: statements (effect and block formula bodies)

Stmt_Id :: distinct u32

Stmt_Kind :: enum u8 {
	Invalid,
	Local,     // name := expr
	Assign,    // name = expr, name += expr, name -= expr (op)
	If,        // if expr { body } else { else_body }   (else if: else_body holds one If)
	Switch,    // switch expr { case values: body ... }
	For,       // for name in expr ..= / ..< expr { body }, or for name in list { body } (op: Invalid)
	Return,    // return [expr]
	Expr,      // a call: an effect, an effect statement, a block formula
	Emit,      // emit Event(given) [adjustable] { body }: before listeners, body, after listeners
	Factors,   // (unused: factors are declared in the check's header)
	Results,   // check bodies: the header's `-> (a, b)`, placed before the outcomes (fields: the locals exposed)
	Outcomes,  // check bodies: `#Name [condition]` (one field: name, condition or 0)
}

// `field = expr` in an emit.
Field_Init :: struct {
	name:   string,
	span:   Span,
	expr:   Expr_Id,
	field:  u8,   // index in the event's fields, set by the checker
	adjust: bool, // given in brackets: an adjustable field
}

Switch_Case :: struct {
	values: []Expr_Id, // empty: the default case
	body:   []Stmt_Id,
	span:   Span,
}

// Ordered for size, as Expr.
Stmt :: struct {
	kind:      Stmt_Kind,
	op:        Token_Kind, // Assign: Eq, Plus_Eq, Minus_Eq; For: Range_Incl, Range_Excl
	var:       u8,         // Local, Assign, For: resolved variable id
	span:      Span,
	name_span: Span,
	expr:      Expr_Id,    // Local/Assign value, If/Switch condition, For low bound, Return value, Expr
	expr2:     Expr_Id,    // For: high bound
	event:     u32,        // Emit: index of the event, set by the checker
	name:      string,     // Local, Assign, For
	body:      []Stmt_Id,
	else_body: []Stmt_Id,
	cases:     []Switch_Case,
	fields:    []Field_Init, // Emit (name: the event)
	vars:      []u8,         // Emit: the payload variables (fields, then `cancelled`), set by the checker
}

/*
Declaration bodies use one generic block syntax, interpreted by the checker per kind:

	{ name = expr }          Field          (attribute: `base = 10`)
	{ name[expr] = expr }    Field + index  (template: `spell_slot[1] = 2`)
	{ name: op }             Typed          (pipeline: `flat: sum`)
	{ name { ... } }         Section        (template: `attributes { ... }`, tag children)
	{ a.b.c }                Bare path      (tag children, template tag lists)

Items are separated by line breaks or commas.
*/
Block_Item_Kind :: enum u8 {
	Field,
	Typed,
	Section,
	Bare,
	Hook, // on [before|after] Name[priority] [when [cond]] { statements }; `on source_lost { }`
	Body, // name { statements }   (ability: `resolve { ... }`)
	Every, // every N of Clock { statements }   (status: a periodic effect)
}

Listener_Phase :: enum u8 {
	After,   // the default
	Before,
	Decided, // checks only: the outcome is known but not final
}

Block_Item :: struct {
	kind:      Block_Item_Kind,
	path:      []string, // `a.b.c` → {"a", "b", "c"}; usually one element
	span:      Span,     // the whole path
	index:     Expr_Id,  // Field: optional `[expr]`
	value:     Expr_Id,  // Field
	type_name: string,   // Typed
	type_span: Span,
	children:  []Block_Item, // Section
	body:      []Stmt_Id,    // Hook, Body
	mut:       bool,         // Typed: `mut amount: Number` (event fields)
	phase:     Listener_Phase, // Hook
	priority:  Expr_Id,        // Hook: `priority n` (0: none)
	filter:    Expr_Id,        // Hook: `when cond` (0: none)
	reaction:  bool,           // Hook: `react` instead of `on` (its `cost { }` in children)
	scope:     u16,            // the module whose names it uses, when an `extend` added it (0: its declaration's)
}

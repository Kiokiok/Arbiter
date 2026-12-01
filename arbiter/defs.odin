#+vet unused shadowing style explicit-allocators
package arbiter

import "core:crypto/siphash"
import "core:slice"

// Part of the save format: changing it changes every stable id.
@(private="package")
STABLE_ID_KEY :: "arb-stable-id-v1"
#assert(len(STABLE_ID_KEY) == siphash.KEY_SIZE)

// A string in `Defs.strings`.
Def_String :: struct {
	offset: u32,
	len:    u32,
}

// A run of entries in one of the shared lists of `Defs`.
Def_Range :: struct {
	first: u32,
	count: u32,
}

// What a proc may read besides its constants. Checked by `verify_proc`.
Proc_Ctx :: enum u8 {
	None,      // formulas and consts
	Attribute, // attribute recompute: self's attributes, its stored base, the pipeline buckets
	Resource,  // resource max: self's attributes, the family index
}

Proc_Flag :: enum u8 {
	Effect,   // may change the world (and call other effects)
	Live,     // a live modifier: runs nested inside an attribute recompute
	Listener, // a listener or hook: (owner, source, stacks, instance, payload...)
}
Proc_Flags :: bit_set[Proc_Flag; u8]

Proc_Def :: struct {
	entry:    u32, // first instruction in `Defs.code`
	len:      u32,
	stack:    u32, // stack slots needed by this proc and everything it calls (from r[0])
	num_regs: u16,
	ctx:      Proc_Ctx,
	buckets:  u8,  // .Attribute: number of pipeline buckets
	params:   u8,  // effects: parameters, in registers 0..params-1
	depth:    u8,  // frames needed: 1 + the deepest callee (callees are strictly shallower)
	flags:    Proc_Flags,
}

// Frames one VM run can hold. Call chains are DAGs, checked at load against this.
MAX_FRAMES :: 64

// Parameters per effect (run_effect copies arguments through a fixed array).
MAX_EFFECT_PARAMS :: 32

Const_Def :: struct {
	name:  Def_String, // qualified: `module::Name`
	type:  Value_Type,
	value: Value,
}

Formula_Def :: struct {
	name: Def_String,
	type: Value_Type,
	body: Proc_Id,
}

Duration_Kind :: enum u8 {
	Permanent, // until removed
	Counted,   // `N per Event[(owner)]`: counts the event's occurrences (a listener does it)
	Timed,     // `N of Clock`: ends when that much time has passed on the clock (clocks.odin)
}

// Whose anchor status a dependent status follows (`ends_with = source.Concentrating`).
Anchor_Holder :: enum u8 {
	Source, // the entity that applies it (concentration: the caster)
	Owner,  // the entity it is applied to
}

// Which instance a new application of a status belongs to.
Status_Instances :: enum u8 {
	Per_Source, // one instance per (owner, source): different sources coexist (default)
	Shared,     // one instance per owner: a new source takes it over (default for passives)
}

// What applying a status does when the target already has the instance it belongs to.
Stacking :: enum u8 {
	Refresh,             // restart the duration; re-evaluate modifiers with the new source
	Extend,              // add the new duration to what is left
	Stack,               // one more stack (up to max_stacks), restart the duration
	Replace,             // remove the old instance (and its links), apply a new one
	Replace_If_Stronger, // replace only if the new power is at least the old one
	Ignore,              // keep the existing instance
}

Status_Modifier :: struct {
	attribute: Attribute_Id,
	bucket:    u8,
	live:      bool,    // re-evaluated on recompute (owner only); otherwise evaluated at apply
	value:     Proc_Id, // live: ctx .Attribute; apply-time: parameters (owner, source, stacks)
}

Status_Def :: struct {
	name:          Def_String,
	duration_kind: Duration_Kind,
	stacking:      Stacking,
	instances:     Status_Instances,
	passive:       bool,
	max_stacks:    u16,
	anchor:        Status_Id, // ends_with: required at apply, and ends this status when it ends
	anchor_holder: Anchor_Holder,
	duration:      Proc_Id,   // (owner, source, stacks) -> Number; 0 when permanent
	clock:         Clock_Id,  // .Timed: the clock it is measured on
	everies:       Def_Range, // in `status_everies`
	power:         Proc_Id,   // (owner, source, stacks) -> Number; Replace_If_Stronger
	tags:          Def_Range, // in `status_tags`
	modifiers:     Def_Range, // in `status_modifiers`
	listeners:     Def_Range, // in `listeners`
	cue:           Cue_Id,    // Status_Started / Status_Stopped cues (0: none)
	abilities:     Def_Range, // in `status_abilities`: granted while an instance lasts
	hints:         Def_Range, // in `hints`: `ai { }`
}

// MARK: events

// Fields of an event payload; the payload also holds `cancelled` after the last field.
MAX_EVENT_FIELDS :: 24 // checks: actor, opponent, parameters, factors, results, outcome

Event_Field :: struct {
	name: Def_String,
	type: Value_Type,
	mut:  bool, // before-listeners may change it
}

Event_Def :: struct {
	name:        Def_String,
	fields:      Def_Range, // in `event_fields`
	cancellable: bool,      // user events; lifecycle events cannot be cancelled
	// Entity fields that some listener uses as its subject (`when ev.target == owner`): dispatch
	// visits those entities' own listener lists.
	subjects:    bit_set[0 ..< MAX_EVENT_FIELDS; u32],
	listeners:   u32,       // listener definitions on this event (0: nothing is queued or dispatched)
	check:       Check_Id,  // a check's event: the check
	phase_listeners: [Listener_Phase]u32, // ...of each phase (0: that phase is skipped)
}

// Lifecycle events, declared by the library in module `arbiter` and loaded first, in this order.
Lifecycle_Event :: enum u16 {
	None,
	Status_Applied,   // target, status, source
	Status_Removed,   // target, status, source
	Entity_Spawned,   // entity
	Entity_Destroyed, // entity
	Resource_Changed, // entity, resource, old, new
	Ability_Used,     // caster, ability, target (the first), targets (count); cancellable
	Source_Lost,      // target, status, source: the status's source was destroyed or unloaded
}

// Fixed parameters of a listener proc, before the payload.
LISTENER_PARAMS :: 4 // owner, source, stacks, instance

Listener_Def :: struct {
	event:   Event_Id,
	phase:   Listener_Phase,
	band:    u8, // priority band: lower runs first
	subject: i8, // payload field that must be the owner (dispatch by subject), or -1
	body:    Proc_Id, // returns Bool: whether it matched (its `when [...]` filter comes first)
	instance_only: bool, // `on source_lost`: only for the instance that lost its source
	tick:    bool, // a counted duration (`N per Event`): counts its instance down; no body
}

// A `react` listener: asked before it runs (reactions.odin).
Reaction_Def :: struct {
	status:   Status_Id,
	listener: u16,       // index in Defs.listeners
	costs:    Def_Range, // in `reaction_costs` (the amounts are computed by the listener)
}

// MARK: checks

// A check's payload: actor, opponent, parameters, factors, results, outcome (then `cancelled`
// and the limit slot, like every emit).
Check_Def :: struct {
	name:         Def_String,
	event:        Event_Id,
	body:         Proc_Id,   // (payload...) -> writes results and the outcome
	n_params:     u8,
	first_factor: u8,
	first_result: u8,
	n_results:    u8,
	outcomes:     Def_Range, // names, in `check_outcomes`; outcome k (1..n) is entry k - 1
}

// MARK: abilities

// Fixed parameters of every ability proc (requires, filter, costs, resolve), before its own.
ABILITY_PARAMS :: 4 // caster, target, targets, place

Target_Kind :: enum u8 {
	Self,   // the caster
	Single, // one entity chosen by the game
	Multi,  // 1..count distinct entities chosen by the game
	Place,  // a place chosen by the game (no entities)
	Area,   // the entities the game's query_area finds in an area (`area`) at a place
}

// A number of an ability's targeting: fixed, or a proc of the caster and the ability's
// parameters (called like `requires`, with no target yet).
Ability_Value :: struct {
	value: Number,
	proc_: Proc_Id, // 0: `value`
}

// `Cone :: area(length, angle)`: a name and its parameters; the game says what is inside.
// `Game_Time :: clock`: continuous time the game advances (clocks.odin).
Clock_Def :: struct {
	name: Def_String,
}

// `every N of Clock { ... }` in a status: `period` over (owner, source, stacks), `body` a listener-
// like proc over (owner, source, stacks, instance).
Every_Def :: struct {
	clock:  Clock_Id,
	period: Proc_Id,
	body:   Proc_Id,
}

Area_Def :: struct {
	name:   Def_String,
	params: Def_Range, // in `area_params`
}

Ability_Cost :: struct {
	resource: Resource_Id,
	value:    Proc_Id, // (caster, target, targets, params...) -> Number
}

Ability_Def :: struct {
	name:     Def_String,
	target:   Target_Kind,
	area:     Area_Id,
	sight:    bool,   // targets, the place or the area's place must be in the caster's sight
	cover:    bool,   // Area: each entity inside must be in sight from the area's place
	sight_kind: Tag_Id, // passed to line_of_sight (0: the game's default)
	measure:  Tag_Id,   // passed to distance (0: the game's default)
	count:    Ability_Value, // Multi: at most this many targets
	range:    Ability_Value, // how far from the caster (to the targets or the place); 0: unlimited
	area_args: Def_Range,    // Area: the values of its parameters, in `ability_values`
	params:   Def_Range, // in `param_types`
	costs:    Def_Range, // in `ability_costs`
	requires: Proc_Id,   // Bool, or 0
	filter:   Proc_Id,   // Bool per target (`target` bound), or 0
	resolve:  Proc_Id,   // effect
	level:    Proc_Id,   // Number (Ability_Used's `level`), or 0
	tags:     Def_Range, // in `ability_tags`
	hints:    Def_Range, // in `hints`: `ai { }`
}

Effect_Def :: struct {
	name:   Def_String,
	body:   Proc_Id,
	params: Def_Range, // in `param_types`
}

Bucket_Op :: enum u8 {
	Sum,     // empty: 0
	Product, // empty: 1
	Max,     // empty: 0 (use has() to tell)
	Min,     // empty: 0
	Last,    // empty: 0; otherwise the most recently added modifier
}

Bucket_Def :: struct {
	name: Def_String,
	op:   Bucket_Op,
}

Pipeline_Def :: struct {
	name:    Def_String,
	buckets: Def_Range, // in `Defs.buckets`
}

Attribute_Def :: struct {
	name:         Def_String,
	pipeline:     Pipeline_Id,
	storage:      Storage_Kind,
	rounding:     Rounding,
	derived:      bool,
	default_base: i32,       // storage form
	recompute:    Proc_Id,   // computes the final value (derived base, pipeline, clamps)
	recompute_empty: Proc_Id, // the same with every bucket empty, folded: used while it has no modifiers
	deps:         Def_Range, // in `attr_lists`: attributes read, in evaluation order
	dependents:   Def_Range, // in `attr_lists`: attributes to mark dirty on change
	resources:    Def_Range, // in `attr_lists`: resources whose max reads this attribute
}

Resource_Def :: struct {
	name:   Def_String, // `module::hp` or `module::spell_slot[3]`
	min:    i32,
	max:    Proc_Id,    // 0: unbounded
	member: i32,        // family index (`spell_slot[3]` → 3), 0 outside families
	deps:   Def_Range,  // in `attr_lists`: attributes `max` reads directly
}

Tag_Def :: struct {
	name:   Def_String, // `module::damage.fire`
	parent: Tag_Id,     // 0 for a root tag
}

Template_Resource :: struct {
	resource: Resource_Id,
	value:    i32,
}

Template_Def :: struct {
	name:      Def_String,
	row:       u32,       // offset of its attribute base row in `template_rows`
	tags:      Def_Range, // in `template_tags`
	resources: Def_Range, // in `template_resources`; others start at their max
	statuses:  Def_Range, // in `template_statuses`; applied at spawn with the entity as source
	abilities: Def_Range, // in `template_abilities`; granted at spawn
}

Def_Kind :: enum u8 {
	Const,
	Formula,
	Pipeline,
	Attribute,
	Resource,
	Tag,
	Template,
	Effect,
	Status,
	Event,
	Ability,
	Cue,
	Check,
	Area,
	Clock,
}

// An `ai { key = value }` pair of an ability or a status: data for the game's AI, never read by
// the rules. `value` is a Number or a Tag.
AI_Hint :: struct {
	key:   Hint_Key,
	type:  Value_Type,
	value: Value,
}

// Hint keys are names shared by every module (`threat`), 1-based.
Hint_Key :: distinct u16

// A cue name, e.g. `testbed_d20::fx.fire.hit`.
Cue_Def :: struct {
	name: Def_String,
}

Stable_Entry :: struct {
	id:    Stable_Id,
	index: u32,
}

// Immutable output of `load_content`, living in the definition arena.
// Index 0 of every table is a reserved "none" entry. Template 0 is the "blank" template:
// every attribute at its default base, no tags.
Defs :: struct {
	code:      []Instr,
	consts:    []Value,
	procs:     []Proc_Def,
	strings:   []u8,
	constants: []Const_Def,
	formulas:  []Formula_Def,
	pipelines: []Pipeline_Def,
	buckets:   []Bucket_Def,
	attributes: []Attribute_Def,
	resources: []Resource_Def,
	tags:      []Tag_Def,
	templates: []Template_Def,
	effects:   []Effect_Def,
	param_types: []Value_Type,
	statuses:  []Status_Def,
	status_tags:      []Tag_Id,
	status_modifiers: []Status_Modifier,
	template_statuses: []Status_Id,
	cues:          []Cue_Def,
	checks:        []Check_Def,
	check_outcomes: []Def_String,
	abilities:     []Ability_Def,
	ability_values: []Ability_Value,
	areas:         []Area_Def,
	clocks:        []Clock_Def,
	status_everies: []Every_Def,
	area_params:   []Def_String,
	ability_costs: []Ability_Cost,
	ability_tags:  []Tag_Id,
	reactions:      []Reaction_Def,
	reaction_costs: []Resource_Id,
	events:       []Event_Def,
	event_fields: []Event_Field,
	listeners:    []Listener_Def,

	attr_lists:         []u16, // shared storage for the attribute and resource ranges above
	template_rows:      []i32, // one row of len(attributes) per template
	template_tags:      []Tag_Id,
	template_resources: []Template_Resource,
	template_abilities: []Ability_Id,
	status_abilities:   []Ability_Id,
	hints:              []AI_Hint,
	hint_keys:          []Def_String, // names of the keys used in `ai { }` blocks (Hint_Key - 1)

	stable:     [Def_Kind][]Stable_Entry, // sorted by id
	stable_ids: [Def_Kind][]Stable_Id,    // by index (0: none)
	bucket_ids: []Stable_Id,              // stable_id of each bucket's name, parallel to `buckets`
}

stable_id :: proc(qualified_name: string) -> Stable_Id {
	return Stable_Id(siphash.sum_string_2_4(qualified_name, STABLE_ID_KEY))
}

// The definition of `kind` with stable id `id` in the loaded content (0, false: none).
@(private="package")
stable_index :: proc(defs: ^Defs, kind: Def_Kind, id: Stable_Id) -> (u32, bool) {
	table := defs.stable[kind]
	i, found := slice.binary_search_by(table, id, proc(e: Stable_Entry, id: Stable_Id) -> slice.Ordering {
		return slice.cmp(e.id, id)
	})
	return found ? table[i].index : 0, found
}

@(private="package")
def_string :: proc "contextless" (defs: ^Defs, s: Def_String) -> string {
	return string(defs.strings[s.offset:][:s.len])
}

@(private="package")
def_list :: #force_inline proc "contextless" (defs: ^Defs, r: Def_Range) -> []u16 {
	return defs.attr_lists[r.first:][:r.count]
}

@(private="package")
def_name :: proc "contextless" (defs: ^Defs, kind: Def_Kind, index: u32) -> Def_String {
	switch kind {
	case .Const:     return defs.constants[index].name
	case .Formula:   return defs.formulas[index].name
	case .Pipeline:  return defs.pipelines[index].name
	case .Attribute: return defs.attributes[index].name
	case .Resource:  return defs.resources[index].name
	case .Tag:       return defs.tags[index].name
	case .Template:  return defs.templates[index].name
	case .Effect:    return defs.effects[index].name
	case .Status:    return defs.statuses[index].name
	case .Event:     return defs.events[index].name
	case .Ability:   return defs.abilities[index].name
	case .Cue:       return defs.cues[index].name
	case .Check:     return defs.checks[index].name
	case .Area:      return defs.areas[index].name
	case .Clock:     return defs.clocks[index].name
	}
	return {}
}

@(private="file")
def_count :: proc "contextless" (defs: ^Defs, kind: Def_Kind) -> int {
	switch kind {
	case .Const:      return len(defs.constants)
	case .Formula:    return len(defs.formulas)
	case .Pipeline:   return len(defs.pipelines)
	case .Attribute:  return len(defs.attributes)
	case .Resource:   return len(defs.resources)
	case .Tag:        return len(defs.tags)
	case .Template:   return len(defs.templates)
	case .Effect:     return len(defs.effects)
	case .Status:     return len(defs.statuses)
	case .Event:      return len(defs.events)
	case .Ability:    return len(defs.abilities)
	case .Cue:        return len(defs.cues)
	case .Check:      return len(defs.checks)
	case .Area:       return len(defs.areas)
	case .Clock:      return len(defs.clocks)
	}
	return 0
}

// MARK: names

/*
The qualified name of a definition (`testbed_d20::Shield`, `testbed_d20::damage.fire`,
`testbed_d20::spell_slot[3]`), as `lookup_*` takes it; "" for 0 or an unknown id. For display,
the part after `::` is the declared name. The typed procs below are shortcuts.
*/
definition_name :: proc(sys: ^System, kind: Def_Kind, index: int) -> string {
	defs := sys.defs
	if defs == nil || index <= 0 || index >= def_count(defs, kind) {
		return ""
	}
	return def_string(defs, def_name(defs, kind, u32(index)))
}

attribute_name :: proc(sys: ^System, id: Attribute_Id) -> string { return definition_name(sys, .Attribute, int(id)) }
resource_name  :: proc(sys: ^System, id: Resource_Id) -> string  { return definition_name(sys, .Resource, int(id)) }
tag_name       :: proc(sys: ^System, id: Tag_Id) -> string       { return definition_name(sys, .Tag, int(id)) }
template_name  :: proc(sys: ^System, id: Template_Id) -> string  { return definition_name(sys, .Template, int(id)) }
status_name    :: proc(sys: ^System, id: Status_Id) -> string    { return definition_name(sys, .Status, int(id)) }
ability_name   :: proc(sys: ^System, id: Ability_Id) -> string   { return definition_name(sys, .Ability, int(id)) }
effect_name    :: proc(sys: ^System, id: Effect_Id) -> string    { return definition_name(sys, .Effect, int(id)) }
event_name     :: proc(sys: ^System, id: Event_Id) -> string     { return definition_name(sys, .Event, int(id)) }
check_name     :: proc(sys: ^System, id: Check_Id) -> string     { return definition_name(sys, .Check, int(id)) }
area_name      :: proc(sys: ^System, id: Area_Id) -> string      { return definition_name(sys, .Area, int(id)) }
clock_name     :: proc(sys: ^System, id: Clock_Id) -> string     { return definition_name(sys, .Clock, int(id)) }

// The parameters of an area, in declaration order: the order of `Area_Query.params`.
area_param_count :: proc(sys: ^System, id: Area_Id) -> int {
	defs := sys.defs
	if defs == nil || id == 0 || int(id) >= len(defs.areas) {
		return 0
	}
	return int(defs.areas[id].params.count)
}

area_param_name :: proc(sys: ^System, id: Area_Id, index: int) -> string {
	if index < 0 || index >= area_param_count(sys, id) {
		return ""
	}
	defs := sys.defs
	return def_string(defs, defs.area_params[int(defs.areas[id].params.first) + index])
}

// MARK: event fields

/*
The fields of an event, in declaration order: what `emit_event` takes, what `Event_Result.fields`
and `Decision.fields` hold. `cancelled` is not a field. For a check's event: its participants,
given and adjustable values, results, then `outcome`.
*/
event_field_count :: proc(sys: ^System, id: Event_Id) -> int {
	defs := sys.defs
	if defs == nil || id == 0 || int(id) >= len(defs.events) {
		return 0
	}
	return int(defs.events[id].fields.count)
}

// The name of field `index` of event `id` ("amount"); "" outside the fields.
event_field_name :: proc(sys: ^System, id: Event_Id, index: int) -> string {
	if index < 0 || index >= event_field_count(sys, id) {
		return ""
	}
	defs := sys.defs
	return def_string(defs, defs.event_fields[defs.events[id].fields.first + u32(index)].name)
}

// The type of field `index` of event `id` (`.Invalid` outside the fields).
event_field_type :: proc(sys: ^System, id: Event_Id, index: int) -> Value_Type {
	if index < 0 || index >= event_field_count(sys, id) {
		return .Invalid
	}
	defs := sys.defs
	return defs.event_fields[defs.events[id].fields.first + u32(index)].type
}

// The index of field `name` of event `id`, or -1.
event_field_index :: proc(sys: ^System, id: Event_Id, name: string) -> int {
	for i in 0 ..< event_field_count(sys, id) {
		if event_field_name(sys, id, i) == name {
			return i
		}
	}
	return -1
}

@(private="package")
defs_find :: proc(defs: ^Defs, kind: Def_Kind, qualified_name: string) -> (index: u32, ok: bool) {
	if defs == nil {
		return 0, false
	}
	id := stable_id(qualified_name)
	table := defs.stable[kind]
	i, found := slice.binary_search_by(table, id, proc(e: Stable_Entry, id: Stable_Id) -> slice.Ordering {
		return slice.cmp(e.id, id)
	})
	if !found {
		return 0, false
	}
	// Loaded names never collide (checked at load), but an unknown name could hash to a
	// loaded one: confirm the name.
	index = table[i].index
	return index, def_string(defs, def_name(defs, kind, index)) == qualified_name
}

// MARK: public lookups
// Resolve names once (at game init) and keep the ids: lookups hash the name.

lookup_const :: proc(sys: ^System, qualified_name: string) -> (Const_Id, bool) {
	i, ok := defs_find(sys.defs, .Const, qualified_name)
	return Const_Id(i), ok
}

lookup_formula :: proc(sys: ^System, qualified_name: string) -> (Formula_Id, bool) {
	i, ok := defs_find(sys.defs, .Formula, qualified_name)
	return Formula_Id(i), ok
}

lookup_pipeline :: proc(sys: ^System, qualified_name: string) -> (Pipeline_Id, bool) {
	i, ok := defs_find(sys.defs, .Pipeline, qualified_name)
	return Pipeline_Id(i), ok
}

lookup_attribute :: proc(sys: ^System, qualified_name: string) -> (Attribute_Id, bool) {
	i, ok := defs_find(sys.defs, .Attribute, qualified_name)
	return Attribute_Id(i), ok
}

// `module::hp`, or a family member: `module::spell_slot[3]`.
lookup_resource :: proc(sys: ^System, qualified_name: string) -> (Resource_Id, bool) {
	i, ok := defs_find(sys.defs, .Resource, qualified_name)
	return Resource_Id(i), ok
}

// `module::damage.fire`.
lookup_tag :: proc(sys: ^System, qualified_name: string) -> (Tag_Id, bool) {
	i, ok := defs_find(sys.defs, .Tag, qualified_name)
	return Tag_Id(i), ok
}

lookup_template :: proc(sys: ^System, qualified_name: string) -> (Template_Id, bool) {
	i, ok := defs_find(sys.defs, .Template, qualified_name)
	return Template_Id(i), ok
}

lookup_status :: proc(sys: ^System, qualified_name: string) -> (Status_Id, bool) {
	i, ok := defs_find(sys.defs, .Status, qualified_name)
	return Status_Id(i), ok
}

// `module::fx.fire.hit`. Resolve the cues the game plays once, at startup.
lookup_cue :: proc(sys: ^System, qualified_name: string) -> (Cue_Id, bool) {
	i, ok := defs_find(sys.defs, .Cue, qualified_name)
	return Cue_Id(i), ok
}

// Cue ids are 1 ..< cue_count: the game can list every cue content uses (e.g. to check at
// startup that each one has an asset).
cue_count :: proc(sys: ^System) -> int {
	return sys.defs == nil ? 0 : len(sys.defs.cues)
}

cue_name :: proc(sys: ^System, id: Cue_Id) -> string {
	defs := sys.defs
	if defs == nil || id == 0 || int(id) >= len(defs.cues) {
		return ""
	}
	return def_string(defs, defs.cues[id].name)
}

lookup_check :: proc(sys: ^System, qualified_name: string) -> (Check_Id, bool) {
	i, ok := defs_find(sys.defs, .Check, qualified_name)
	return Check_Id(i), ok
}

// `module::Cone`: an area the content declared (`Cone :: area(length, angle)`).
lookup_area :: proc(sys: ^System, qualified_name: string) -> (Area_Id, bool) {
	i, ok := defs_find(sys.defs, .Area, qualified_name)
	return Area_Id(i), ok
}

// `module::Game_Time`: a clock the content declared (`Game_Time :: clock`).
lookup_clock :: proc(sys: ^System, qualified_name: string) -> (Clock_Id, bool) {
	i, ok := defs_find(sys.defs, .Clock, qualified_name)
	return Clock_Id(i), ok
}

// The name of outcome `outcome` (1..n) of check `id`, e.g. "Crit".
outcome_name :: proc(sys: ^System, id: Check_Id, outcome: u32) -> string {
	defs := sys.defs
	if defs == nil || id == 0 || int(id) >= len(defs.checks) || outcome == 0 || outcome > defs.checks[id].outcomes.count {
		return ""
	}
	return def_string(defs, defs.check_outcomes[defs.checks[id].outcomes.first + outcome - 1])
}

lookup_ability :: proc(sys: ^System, qualified_name: string) -> (Ability_Id, bool) {
	i, ok := defs_find(sys.defs, .Ability, qualified_name)
	return Ability_Id(i), ok
}

// `module::Damaged`; lifecycle events are in module `arbiter` (`arbiter::Status_Applied`).
lookup_event :: proc(sys: ^System, qualified_name: string) -> (Event_Id, bool) {
	i, ok := defs_find(sys.defs, .Event, qualified_name)
	return Event_Id(i), ok
}

lookup_effect :: proc(sys: ^System, qualified_name: string) -> (Effect_Id, bool) {
	i, ok := defs_find(sys.defs, .Effect, qualified_name)
	return Effect_Id(i), ok
}

// The index of bucket `name` in the pipeline of attribute `a`, for `add_modifier`.
lookup_bucket :: proc(sys: ^System, a: Attribute_Id, name: string) -> (bucket: u8, ok: bool) {
	defs := sys.defs
	if defs == nil || int(a) <= 0 || int(a) >= len(defs.attributes) {
		return 0, false
	}
	p := defs.pipelines[defs.attributes[a].pipeline]
	for b, i in defs.buckets[p.buckets.first:][:p.buckets.count] {
		if def_string(defs, b.name) == name {
			return u8(i), true
		}
	}
	return 0, false
}

const_value :: proc(sys: ^System, id: Const_Id) -> (value: Value, type: Value_Type) {
	c := sys.defs.constants[id]
	return c.value, c.type
}

formula_type :: proc(sys: ^System, id: Formula_Id) -> Value_Type {
	return sys.defs.formulas[id].type
}

// Evaluates a formula with the gameplay RNG. Allocation-free.
eval_formula :: proc(sys: ^System, id: Formula_Id) -> (Value, Error) {
	defs := sys.defs
	f := defs.formulas[id]
	return vm_run(sys, &sys.vm, &sys.rng, code_view(defs), f.body, nil, nil)
}

// MARK: AI hint keys

// The key named `name` in some `ai { }` block (`threat`); 0 if none uses it.
lookup_hint_key :: proc(sys: ^System, name: string) -> Hint_Key {
	defs := sys.defs
	if defs == nil {
		return 0
	}
	for k, i in defs.hint_keys {
		if def_string(defs, k) == name {
			return Hint_Key(i + 1)
		}
	}
	return 0
}

hint_key_name :: proc(sys: ^System, key: Hint_Key) -> string {
	defs := sys.defs
	if defs == nil || key == 0 || int(key) > len(defs.hint_keys) {
		return ""
	}
	return def_string(defs, defs.hint_keys[key - 1])
}

// The outcome of check `id` named `name` (`"Crit"`): 1..n; false if it has none of that name.
lookup_outcome :: proc(sys: ^System, id: Check_Id, name: string) -> (u32, bool) {
	defs := sys.defs
	if defs == nil || id == 0 || int(id) >= len(defs.checks) {
		return 0, false
	}
	cd := defs.checks[id]
	for o, i in defs.check_outcomes[cd.outcomes.first:][:cd.outcomes.count] {
		if def_string(defs, o) == name {
			return u32(i + 1), true
		}
	}
	return 0, false
}

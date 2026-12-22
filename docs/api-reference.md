# Odin API reference

Everything a game calls to drive, change and read the simulation. Everything lives in one
package, `arbiter` (`import arb "arbiter"`). The rules themselves (attributes, statuses, abilities...)
are content written in Writ, the declarative rules language (`dsl-reference.md`), and these
procs are how the game asks the rules solver about them; this reference is for the programmers who
integrate the library into the game. A whole small game using it is at the end, in *A complete
example*.

## At a glance

The whole API by task, and the types that appear everywhere. Each row points to the section that
explains it.

### By task

| Task | Main procs | Section |
|---|---|---|
| Create and configure the system | `init`, `destroy`, `World_Callbacks` | *Setup* |
| Load the rules | `load_content`, `lookup_*`, `*_name` | *Loading content* |
| Build and read numbers | `num`, `num_ratio`, `to_int`, `to_f32` | *Numbers and values* |
| Create and remove entities | `spawn`, `destroy_entity`, `is_alive`, `set_dormant` | *Entities* |
| Read and change entities | `get`, `set_base`, `add_modifier`, `breakdown`, `resource_get`, `resource_add`, `add_tag`, `apply_status` | *Attributes*, *Resources*, *Tags*, *Statuses* |
| Move time on | `emit_event` (turns), `advance_clock` (real time), `roll_check`, `set_order` | *Time* |
| Use abilities | `can_use`, `use_ability`, `grant_ability` | *Abilities* |
| Run rules directly | `run_effect`, `emit_event` | *Effects and events* |
| Answer reactions | `set_reaction_policy`, `decide`, `begin_interactive` | *Reactions and decisions* |
| Play VFX, audio, UI | `poll_cues` | *Cues* |
| Show what happened | `log_read`, `write_log`, `write_check_breakdown` | *The combat log* |
| Fill the UI, feed the AI | `query_abilities`, `query_targets`, `query_statuses`, ... | *Queries* |
| Show what would happen | `preview_ability`, `preview_begin`, `preview_end` | *Previews* |
| Know how likely it is | `preview_probabilities`, `preview_chance_at_most` | *Probabilities* |
| Think without blocking frames | `run_async`, `async_done` | *Async AI jobs* |
| Extend the rules in Odin | `register_native` | *Native procedures* |
| Save an entity and restore it | `serialize_entity`, `unload_entity`, `deserialize_entity` | *Serialization* |
| Save the whole game and load it | `save_world`, `load_world`, `save_content_matches` | *Saving and loading* |

### Types

| Type | What it is |
|---|---|
| `System` | The whole simulation, one large struct (tens of MiB): allocate it once. |
| `Entity`, `Status_Inst`, `Modifier_Inst` | Generational handles to runtime things; a stale one is refused or reads as zero. |
| `Attribute_Id`, `Resource_Id`, `Tag_Id`, `Status_Id`, `Ability_Id`, `Effect_Id`, `Event_Id`, `Check_Id`, `Cue_Id`, `Template_Id`, `Formula_Id`, `Const_Id`, `Pipeline_Id`, `Area_Id`, `Clock_Id` | Indexes of loaded definitions, found by name with `lookup_*`. |
| `Reaction_Id` | A reaction of a status (`Decision.reaction`). |
| `Number` | Q48.16 fixed point: every value of the rules. |
| `Value`, `Value_Type` | One DSL value (8 bytes) and its type: event fields, consts, formula results. |
| `Dice` | A pool, `{count, sides}`. |
| `Arg` | A typed argument for effects, events and abilities with parameters: `arg(x)`. |
| `Targets`, `Place`, `Spot` | What an ability is used on: entities, or a place (the game's own id of a cell, a hex, a slot, a point) for place and area targets. A `Spot` is an entity or a place. |
| `Error` | What a call that changes the library returns (see *Conventions*). |
| `Fail`, `Use_Result` | Why an ability cannot be used; what a use did. |
| `Decision` | A reaction waiting for an answer. |
| `Cue`, `Log_Record` | Presentation events; combat log records. |
| `Preview_Result`, `Probability_Result` | What a preview found. |

## Conventions

What holds for every call: handles, errors, numbers, locking, actions and determinism.

- **Handles and ids.** `Entity`, `Status_Inst` and `Modifier_Inst` are generational handles:
  stale ones are refused or read as zero, never misread. `*_Id` values (`Attribute_Id`,
  `Status_Id`, `Ability_Id`, ...) index the loaded content; get them by name with `lookup_*`,
  once after loading.
- **Errors.** Calls that change the library return an `Error` (or carry one), never panic:

  | `Error` | Meaning |
  |---|---|
  | `.None` | done |
  | `.Budget_Exceeded` | a fixed budget ran out (ship builds; dev builds assert). Changes already made stay. |
  | `.Invalid_Handle` | a stale or zero handle: nothing happened |
  | `.Invalid_Argument` | wrong id, wrong arguments, or an operation that makes no sense (e.g. the base of a derived attribute) |
  | `.Not_Loaded` | no content loaded yet |
  | `.Missing_Anchor` | a status with `ends_with` applied without its anchor: not applied |
  | `.Invalid_State` | the library is locked (inside a world callback, while a decision is pending), or a preview refuses the call |
  | `.Awaiting_Decision` | interactive mode: the action waits for `decide` |
  | `.Busy` | an async job runs on the worker thread: the library belongs to it |

- **Numbers** are `Number`, Q48.16 fixed point: build them with `num(5)`, `num_ratio(3, 2)`,
  read them with `to_f32`, `to_int` (see *Numbers and values*). The simulation has no floats.
- **Locking.** While a world callback runs or a decision is pending, everything that changes the
  library returns `.Invalid_State`; reading always works. Previews are the exception: they may
  begin anywhere (see *Previews*). While an async job runs, other threads get `.Busy`.
- **Actions.** Every top-level call that runs DSL code (`use_ability`, `advance`, `run_effect`,
  ...) is an action, together with everything it triggers. An action has an instruction budget
  (`ARBITER_INSTRUCTION_BUDGET`, 1,000,000), at most 10,000 listener runs
  (`ARBITER_MAX_LISTENER_CALLS`) and 32 nested events (`ARBITER_MAX_EVENT_DEPTH`). If a limit is hit,
  the action stops, the abort is logged, the call returns `.Budget_Exceeded`, and what was
  already done stays. Lifecycle events are delivered when the call that caused them finishes;
  entities destroyed during an action are destroyed when it ends.
- **Determinism.** Same content, same seed, same calls in the same order (and the same answers
  to reactions) give the same results and the same log.

## Setup

Create the system once, give it the callbacks through which it asks the game about the world,
and size its budgets when building.

```odin
sys := new(arb.System)                       // large (tens of MiB): allocate once
arb.init(sys, callbacks = world_callbacks(&my_world), seed = 1234)
defer { arb.destroy(sys); free(sys) }
```

| Proc | |
|---|---|
| `init(sys, callbacks = {}, seed = 0) -> Error` | Resets `sys` completely (zeroed memory, or a system initialised before: its content is released). |
| `destroy(sys)` | Releases what lives outside `System`: the content arena, the interactive worker. |
| `size_report(out: []Size_Entry) -> []Size_Entry` | Bytes per `System` field, for memory budgeting. |

Every runtime budget is a `#config` constant, set when building:
`-define:ARBITER_MAX_ENTITIES=4096`. `sys.budgets` (a `Budget_Tracker`) records high-water marks and
overflows per `Budget` (every budget but the log ring, which wraps by design);
`sys.budgets.policy` (a `Budget_Policy`) is `.Assert` (dev default) or `.Return`. The per-action marks
(instructions, listener calls, action scratch) are recorded only with `ARBITER_BUDGET_MARKS`, on by
default in debug builds (they cost about 1 ns an action). `tests/playtest_test.odin` records a
playtest-sized session's marks, to help size them. At the defaults `System` is about 14.8 MiB; `size_report` breaks it down. Pools up to 65,535 items
(statuses, modifiers, listeners; the modifier default is 65,535) link their lists with 16-bit
indices, larger ones with 32-bit.

### World callbacks

The library stores no positions and knows no geometry: places are the game's ids, and areas,
measures and sight kinds are names from the content (`Cone :: area(length, angle)`,
`measure :: tag { walk }`). Abilities, `distance`, `sees`, `place_of` and queries ask the game:

```odin
Place :: distinct u64                    // the game's encoding: packed (x, y, z), (q, r), a slot, an index
Spot  :: struct { entity: Entity, place: Place } // an entity, or a place when `entity` is zero

World_Callbacks :: struct {
    user:               rawptr,
    distance:           proc(user: rawptr, a, b: Spot, measure: Tag_Id) -> Number,
    line_of_sight:      proc(user: rawptr, a, b: Spot, kind: Tag_Id) -> bool,
    place_of:           proc(user: rawptr, e: Entity) -> Place,
    query_area:         proc(user: rawptr, q: Area_Query, out: []Entity) -> int,      // the entities inside
    candidate_entities: proc(user: rawptr, q: Candidate_Query, out: []Entity) -> int, // for queries
    candidate_places:   proc(user: rawptr, q: Candidate_Query, out: []Place) -> int,
    decide:             proc(user: rawptr, d: ^Decision) -> bool,                     // answers reactions at once
}
```
- **Any may be nil.** Abilities needing a missing one fail with `.No_World`. Without `distance`,
  DSL `distance(a, b)` reads 0; without `line_of_sight`, everything is in sight; without
  `place_of`, everyone is at place 0; without candidates, queries propose nothing.
- **They run with the library locked:** don't change it from inside.
- **`measure` and `kind`** are content tags (0: the game's default), from an ability's
  `measure = ...` and `sight = ...` or the DSL's `distance(a, b, m)` and `sees(a, b, k)`. Look
  them up once with `lookup_tag` and switch on them.
- **`Area_Query`:** `area` (an `Area_Id`: `lookup_area(sys, "module::Cone")`), `caster`,
  `place` (where the game was told to put it), `params` and `n_params` (the area's values in
  declaration order: `area_param_name(sys, area, i)`). The order `query_area` returns doesn't
  matter: targets are sorted by spawn order. With `cover = true` on the ability, the library also
  asks `line_of_sight` from the place to each entity inside.
- **`Candidate_Query`:** `caster`, `ability`, `kind` (the ability's `Target_Kind`), `range` and
  `measure`. Return what the caster might target there (entities for `single` and `multi`
  for `single` and `multi`, places for `place` and areas); the library checks each like `can_use`.
- **Lists** are written into `out`, a buffer of the library's (`MAX_TARGETS` for areas,
  `ARBITER_MAX_CANDIDATES` for candidates); return how many there are. More than `len(out)`: the
  rest is left out, and queries report it (`truncated`).
- **The library never goes over every entity** for content: areas and candidates are the game's
  to answer, with whatever spatial index it has.
- **Answers are checked, not trusted:** counts are clamped to the buffer, stale and zero
  entities are dropped, an entity reported twice in an area is hit once. Nonsense distances or
  sight give nonsense rules, but a consistent, deterministic world.

## Loading content

Compile the rules from source, at startup, before any entity exists. Afterwards, look up once,
by name, the definitions the game refers to.

```odin
disk := My_Files{root = "content"}
result := arb.load_content(sys, provider(&disk), {"testbed_d20"}, context.allocator)
defer arb.compile_result_destroy(result, context.allocator)
for d in result.diagnostics {
    arb.write_diagnostic(os.to_stream(os.stderr), d)   // path:line:col: error E0301: ... + source line
}
if !result.ok { return }
```

| Proc | |
|---|---|
| `load_content(sys, files, modules, diagnostics_allocator, scratch_reserve) -> Compile_Result` | Compiles the modules, their dependencies first, and replaces the loaded content. |
| `compile_result_destroy(r, allocator)` | Frees the diagnostics. |
| `write_diagnostic(w: io.Writer, d: Diagnostic)` | The canonical message, with the source line and a caret. |

`load_content` changes nothing on failure. `ok` is false only on errors; warnings may be
present. It is refused (E0498, nothing changes) while any entity exists, or from inside a
callback, a native or a preview. Interactive mode stays on. `files` is a `File_Provider` and
`modules` a `[]string`.

The compiler's scratch memory is at most `scratch_reserve` bytes (default
`COMPILE_RESERVE`, set by `ARBITER_COMPILE_RESERVE`: 256 MiB, about 30 bytes per byte of
source), released before returning; content that needs more fails with E0404.
`sys.budgets.high_water[.Compile_Arena]` is what the largest load needed.

`File_Provider` has two procs: `list_files(user, module, allocator) -> ([]string, bool)`, every
`.writ` file of a module including its `module.writ`, and `read_file(user, path, allocator) ->
([]byte, bool)`. A `Diagnostic` has `code` (a `Diag_Code`: the number in the Writ reference's error table),
`severity` (a `Severity`: `.Error` or `.Warning`), `path`, `line`, `column`, `length`,
`message` and `source_line`.

- **Mods:** load them with the base game, `{"testbed_d20", "testbed_mod"}`; a module's
  dependencies load first whatever the order. An override keeps the overridden definition's
  name, so the game's lookups and saves are unaffected.
- **Changing content with entities alive:** save the world (*Saving and loading*), destroy or
  unload every entity, load the content, then load the save. Entities keep what they had;
  definitions that disappeared are dropped with a warning in the log.
- **`tools/writ_check`** (`build writ_check <content dir> <module>...`) prints the same diagnostics
  for content outside the game, and exits non-zero on errors.

### Finding things by name

Names are qualified: `module::Name`, and tags take their full path (`testbed_d20::damage.fire`).

```odin
hp, _      := arb.lookup_resource(sys, "testbed_d20::hp")
fire, _    := arb.lookup_tag(sys, "testbed_d20::damage.fire")
bolt, _    := arb.lookup_ability(sys, "testbed_d20::Fire_Bolt")
slot3, _   := arb.lookup_resource(sys, "testbed_d20::spell_slot[3]")   // a family member
flat, _    := arb.lookup_bucket(sys, armor, "bonus")                   // a pipeline bucket of an attribute
```

`lookup_attribute`, `lookup_resource`, `lookup_tag`, `lookup_template`, `lookup_status`,
`lookup_ability`, `lookup_effect`, `lookup_event` (built-in events are `arbiter::Ability_Used`, ...),
`lookup_check`, `lookup_cue`, `lookup_area`, `lookup_clock`, `lookup_const`,
`lookup_formula`, `lookup_pipeline` all return `(id, found)`. `lookup_bucket(sys, attribute, name) -> (u8, bool)`.

| Proc | |
|---|---|
| `stable_id(qualified_name) -> Stable_Id` | A 64-bit hash of a name: stable across loads, hot reload and mods (for saves). |
| `cue_count(sys) -> int`, `cue_name(sys, id) -> string` | Cue ids are dense, `1 ..< cue_count`: map them to assets once. |
| `outcome_name(sys, check, outcome) -> string` | `"Crit"`, `"Hit"`... for a check's outcome number. |
| `area_param_count(sys, area) -> int`, `area_param_name(sys, area, i) -> string` | An area's values, in the order `Area_Query.params` holds them (`length`, `angle`). |
| `status_name`, `ability_name`, `attribute_name`, `resource_name`, `tag_name`, `template_name`, `effect_name`, `event_name`, `check_name`, `area_name` `(sys, id) -> string` | The qualified name, as `lookup_*` takes it (`testbed_d20::Shield`, `testbed_d20::spell_slot[3]`); "" for 0 or an unknown id. For display, the part after `::` is the declared name. |
| `definition_name(sys, kind: Def_Kind, index) -> string` | The same for any kind of definition (`.Const`, `.Formula`, `.Pipeline`, `.Clock`, `.Cue`, ...). |
| `const_value(sys, id) -> (Value, Value_Type)` | A const's value. |
| `string_value(sys, v) -> string` | The text of a `.String` value (a string const); valid until the next `load_content`. |
| `formula_type(sys, id) -> Value_Type`, `eval_formula(sys, id) -> (Value, Error)` | Evaluates a formula with the gameplay RNG. |
| `effect_param_count(sys, id) -> int` | Parameters of an effect. |

### Event fields

What `emit_event` takes and what `Event_Result.fields` and `Decision.fields` hold, in
declaration order. `cancelled` is not a field. A check's event has its participants (by their
names), its given and adjustable values, its results, then `outcome`.

| Proc | |
|---|---|
| `event_field_count(sys, event) -> int` | |
| `event_field_name(sys, event, index) -> string` | `"amount"`; "" outside the fields. |
| `event_field_type(sys, event, index) -> Value_Type` | `.Invalid` outside the fields. |
| `event_field_index(sys, event, name) -> int` | -1 if absent. |

## Numbers and values

The rules use exact fixed-point numbers, never floats, so results are the same on every machine.
Convert at the edges: build numbers for the API, turn them into ints or floats for display.

| Proc | |
|---|---|
| `num(i) -> Number` | A whole number. |
| `num_ratio(n, d) -> Number` | An exact rational (rounded toward −∞): `num_ratio(3, 2)` is 1.5. |
| `num_from_f64(f) -> Number` | For tools and tests; not for rules. |
| `to_f64`, `to_f32` | Display. |
| `to_int`, `number_floor` | Rounded toward −∞. |
| `number_ceil`, `number_round(n, .Floor / .Ceil / .Nearest)` | `.Nearest` rounds halves toward +∞. |
| `number_add`, `number_sub`, `number_neg`, `number_mul`, `number_div` | Saturating; `mul` and `div` round toward −∞; division by zero is 0. |
| `write_number(w, n)` | Exact decimal text (`12`, `-2.5`). |

`Value` is the 8-byte cell DSL values live in (`.num`, `.b`, `.ent`, `.tag`, `.id`, `.dice`),
with `Value_Type` naming which. `Dice` is `{count, sides}`.

### Randomness

All randomness comes from `sys.rng` (an `Rng`: xoshiro256**, seeded by `init`). Its procs (`rng_seed`,
`rng_is_seeded`, `rng_u64`, `rng_range`, `rng_sum_dice`, `rng_generator` for `core:math/rand`) are public for
tools and tests. Drawing from it outside the library changes every later roll, so a game should
use its own generator for anything outside the rules.

## Entities

Anything with attributes, resources, tags or statuses: characters, summons, objects, traps.
Entities are created from templates and referred to by handle.

```odin
goblin, err := arb.spawn(sys, goblin_template)     // template 0: the blank template
if err != .None { ... }
arb.destroy_entity(sys, goblin)
```

| Proc | |
|---|---|
| `spawn(sys, template = 0) -> (Entity, Error)` | Creates an entity from a template: its bases, tags, resources (explicit values or their max) and statuses. Entity_Spawned is delivered once it is complete. |
| `spawn_batch(sys, template, out: []Entity) -> (int, Error)` | Spawns up to `len(out)`. |
| `destroy_entity(sys, e) -> bool` | Removes it and what it owns (its statuses and whatever is linked to them, listeners, modifiers). During an action it is only marked, and destroyed when the action ends. |
| `is_alive(sys, e) -> bool`, `is_pending_destroy(sys, e) -> bool` | |
| `set_dormant(sys, e, dormant) -> Error`, `is_dormant(sys, e) -> bool` | A dormant entity keeps its state but takes no part: its listeners and reactions do not run, it cannot be targeted or use abilities (`Fail_Reason.Dormant`). For entities loaded but far away. Logged. |
| `entity_template(sys, e) -> Template_Id`, `entity_count(sys) -> int` | |
| `listener_count(sys) -> int` | Listener instances granted by statuses, over all entities. |

Statuses an entity applied to others outlive it, with a stale `source`. When it is destroyed or
unloaded, the lifecycle event `Source_Lost` (target, status, source) is raised once for each of
them, which runs their `on source_lost` hooks.

## Attributes

The numbers of an entity (strength, armor), computed from a stored base, modifiers and the
attribute's pipeline. Values are recomputed only when read after a change.

```odin
armor := arb.get(sys, hero, armor_id)                    // final value: base, modifiers, pipeline
arb.set_base(sys, hero, strength_id, arb.num(16))
m, _ := arb.add_modifier(sys, hero, armor_id, bonus_bucket, arb.num(2))
arb.remove_modifier(sys, m)
```

| Proc | |
|---|---|
| `get(sys, e, a) -> Number` | The final value, recomputed lazily if something it depends on changed. A stale entity reads 0. |
| `get_many(sys, e, attrs: []Attribute_Id, out: []Number) -> bool` | `get` for several attributes of one entity after one handle check (about 12% faster for four). Fills `min(len(attrs), len(out))` values; an invalid id reads 0; a stale entity reads 0 everywhere and returns false. |
| `get_int(sys, e, a) -> i64`, `get_f32(sys, e, a) -> f32` | The same, converted (f32 is for display only). |
| `get_base(sys, e, a) -> Number` | The stored base (a derived attribute has none: 0). |
| `set_base(sys, e, a, value) -> Error` | `.Invalid_Argument` for a derived attribute. |
| `add_modifier(sys, e, a, bucket, value) -> (Modifier_Inst, Error)` | A modifier the game manages itself (statuses add theirs automatically). |
| `remove_modifier(sys, m) -> bool` | |
| `settle(sys)` | Recomputes every dirty attribute now, so later reads do no work (e.g. before a frame reads many). |
| `breakdown(sys, e, a, out: []Contribution) -> (written, total: int)` | The modifiers of an attribute in folding order, each with its `bucket`, `value`, granting `status` and `source` instance: a tooltip's "where does this come from". |

```odin
parts: [32]arb.Contribution
n, _ := arb.breakdown(sys, hero, armor_id, parts[:])
for c in parts[:n] {
    name := c.status != 0 ? arb.status_name(sys, c.status) : "equipment"
    fmt.printf("%s %v\n", name, arb.to_f32(c.value))
}
```

## Resources

The pools an entity spends and refills (hp, spell slots): whole numbers within their bounds.

| Proc | |
|---|---|
| `resource_get(sys, e, r) -> Number` | The current value (whole numbers). |
| `resource_min(sys, e, r) -> Number` | Its min (`min = -10`; 0 when not declared). |
| `resource_max(sys, e, r) -> Number` | Its max now (`max = self.max_hp`...); a max below the min reads as the min (values are clamped the same way). |
| `resource_set(sys, e, r, value) -> Error` | Rounded down, clamped to [min, max]. Raises Resource_Changed. |
| `resource_add(sys, e, r, delta) -> (Number, Error)` | Adds (negative to spend), clamped; returns the new value. |

## Tags

An entity's hierarchical flags (`state.prone`), counted so two sources can add the same tag.

| Proc | |
|---|---|
| `has_tag(sys, e, t) -> bool` | True for the tag or any tag below it (`damage` for `damage.fire`). |
| `has_any(sys, e, set) -> bool`, `has_all(sys, e, set) -> bool` | Against a `Tag_Set` built with `tag_set(a, b, ...)`. |
| `add_tag(sys, e, t) -> Error`, `remove_tag(sys, e, t) -> Error` | Counted: two adds need two removes. Removing a tag present only through a child fails. `.Budget_Exceeded` past 255 adds of one tag (or below one ancestor), or past `ARBITER_MAX_ENTITY_TAGS` (256) distinct tags on one entity, ancestors included. |
| `ability_has_tag(sys, ability, t) -> bool` | An ability's `tags { }`, with the same hierarchy. |

## Statuses

Lasting states on an entity, defined in content: they bring their modifiers, tags, abilities and
listeners with them.

```odin
inst, err := arb.apply_status(sys, goblin, burning, wizard)   // source may be zero
if err == .Missing_Anchor { ... }                               // `ends_with` anchor absent
left := arb.status_remaining(sys, goblin, burning)      // Burning: 3 per Turn_Ended(owner)
secs := arb.status_time_left(sys, goblin, smouldering)  // Smouldering: 6 of Game_Time
```

| Proc | |
|---|---|
| `apply_status(sys, target, status, source = {}) -> (Status_Inst, Error)` | Applies or re-applies it, following its stacking and instance rules. |
| `remove_status(sys, e, status) -> bool` | Every instance of it. |
| `remove_status_from(sys, e, status, source) -> bool` | The instance `source` applied (zero: the one without a source). |
| `has_status(sys, e, status) -> bool` | |
| `status_stacks(sys, e, status) -> int` | Stacks, summed over its instances (0 if absent). |
| `status_remaining(sys, e, status) -> int` | A counted duration's occurrences left (`N per Event`): the longest instance (0 if none, permanent or timed). |
| `status_time_left(sys, e, status) -> Number` | A timed duration's time left on its clock (`N of Clock`): the longest instance (0 if none or not timed). |
| `status_instance_count(sys, e, status) -> int` | Instances (one per source by default). |

## Time

The library has no turns and no clock: the game decides who acts and when, and tells the rules
that time passed (the Writ reference's *Time*). Turns are events the content declares and the
game emits; real time is clocks the content declares and the game advances. A game may use
either or both.

```odin
// Turn-based: the game's turn loop (the integration guide writes it in full).
for e, i in order {                                      // from initiative, below
	arb.set_order(sys, e, i32(i))                        // equal listeners run in turn order
}
for !game_over {
	for actor in order {
		arb.emit_event(sys, turn_started, arb.arg(actor)) // refills, damage over time...
		... the actor acts: use_ability, ...
		arb.emit_event(sys, turn_ended, arb.arg(actor))   // `N per Turn_Ended(owner)` counts down
	}
	arb.emit_event(sys, round_ended)
}

// One way to order the turns: an initiative check from the content, rolled for each combatant.
r, _ := arb.roll_check(sys, initiative, hero, {})
hero_initiative := r.results[0]                          // `-> (total)`

// Real time: once per frame, or per fixed step.
arb.advance_clock(sys, game_time, arb.num_ratio(1, 60))
```

| Proc | |
|---|---|
| `emit_event(sys, event, args: ..Arg)` | Turns, rounds, phases: ordinary content events (*Effects and events*). Durations counting them count down; listeners on them run. |
| `roll_check(sys, check, actor, opponent: Entity, args: ..Arg) -> (Check_Result, Error)` | Runs a content check from Odin, listeners included (before, decided, after), with the system's RNG. `opponent` may be zero; `args` are its parameters in order. One action. |
| `set_order(sys, e, key: i32) -> Error` | `e`'s order key: listeners of one event and one priority run in ascending key order, then in the order their statuses were applied. Kept until changed, saved and serialized with the entity. Refused during an action or a preview (`.Invalid_State`). |
| `order_of(sys, e) -> i32` | Its key; 0 when never set. |
| `advance_clock(sys, clock, dt: Number) -> Error` | Moves the clock forward by `dt` (≥ 0, in the game's unit): timed statuses whose time is up expire, and `every` blocks due run, in time order, each at its own time. One action. `.Invalid_Argument` for an unknown clock or a negative step. Works in previews (undone). |
| `clock_now(sys, clock) -> Number` | The clock's time: 0 until advanced. |
| `lookup_clock(sys, name) -> (Clock_Id, bool)`, `clock_name(sys, clock) -> string` | `"testbed_d20::Game_Time"`. |

`roll_check` returns a `Check_Result`: `outcome` (1..n, see `check_outcome_name`), and `results`
and `n_results` (the check's `-> (...)` values). An unknown check or mismatched parameters give
`.Invalid_Argument`.

- **Without order keys the order can surprise.** Keys left unset are all 0, and listeners of
  equal priority then run in the order their statuses were applied. That is deterministic, but
  whose Counterspell cancels a spell, or whose aura applies first, then depends on who received
  their status first, not on who acts first. The game sets the keys from whatever order it uses
  (initiative, sides, a fixed order), each round if it changes.
- **Several actions in a row, sides, phases:** the loop is the game's, so an entity may act
  twice before the next one, a whole side may act then the other, and a game may emit its own
  `Phase_Started`. Counted durations count whatever the game emits.
- **Real-time determinism:** a clock's time is a fixed-point `Number` (steps of 1/65,536). One
  step of 10 gives the same world as ten steps of 1 (everything due runs at its own time), but a
  replay needs the same sequence of `dt`: a fixed timestep replays exactly.
- **Budgets:** `ARBITER_MAX_CLOCKS` (4, so 3 clocks) and `ARBITER_MAX_TIMERS` (4,096 pending expiries and
  every blocks per clock; `Budget.Timers`). A step that runs out of instructions (an `every` with
  a tiny period, a huge step) is aborted like any action, the clock is at its target time, and
  what was not run yet runs on the next step.

## Abilities

What entities can do. `can_use` answers whether (for the UI and AI, without changing anything);
`use_ability` does it.

```odin
targets := arb.Targets{entities = {goblin}}          // or {place = cell} for place targets and areas
ok, why := arb.can_use(sys, wizard, fire_bolt, targets)
if !ok {
    show_reason(why.reason, why.target, why.resource) // .Out_Of_Range, .Not_Enough + resource, ...
}
r := arb.use_ability(sys, wizard, fire_bolt, targets)
switch {
case r.fail.reason != .None: // nothing happened
case r.cancelled:            // paid, then cancelled (a counterspell)
case r.used:                 // resolved
}
// An ability with parameters, e.g. `Chaos_Bolt :: ability(slot: Number)`: pass them after the targets.
upcast := arb.use_ability(sys, wizard, chaos_bolt, targets, arb.arg(arb.num(4)))
```

| Proc | |
|---|---|
| `can_use(sys, caster, ability, targets, args: ..Arg) -> (bool, Fail)` | Every check, nothing changes: caster, arguments, target count, range and sight (through the callbacks), `filter`, `requires`, costs. For UI and AI. |
| `use_ability(sys, caster, ability, targets, args: ..Arg) -> Use_Result` | The same checks, then: pays the costs, Ability_Used (before: may cancel), `resolve`, Ability_Used (after). |

- `Use_Result` has `used`, `cancelled`, `fail` and `err`. `Fail` has `reason: Fail_Reason`,
  `target` (the index of the target concerned, or -1) and `resource` (for `.Not_Enough`).
- `Fail_Reason` values: `.Not_Loaded`, `.Unknown_Ability`, `.Invalid_Caster`, `.Invalid_State`,
  `.Wrong_Arguments`, `.Target_Count`, `.Invalid_Target`, `.Duplicate_Target`, `.Out_Of_Range`,
  `.No_Line_Of_Sight`, `.Filtered`, `.No_World`, `.Requirements`, `.Not_Enough`,
  `.Too_Many_Targets`, `.Dormant` (the caster, or the target at `target`).

### Abilities on entities

Entities have abilities: their template's (`abilities { }`), those of their statuses and
passives while they last, and any granted from Odin or DSL effects. Grants are counted like
tags (two grants need two revokes). `use_ability` does not look at the list (the game can make
anyone use anything); `query_abilities` lists exactly what the entity has.

| Proc | |
|---|---|
| `grant_ability(sys, e, ability) -> Error` | One more grant (logged: `ability+`). `.Budget_Exceeded` past `ARBITER_MAX_ENTITY_ABILITIES` (32) distinct abilities. |
| `revoke_ability(sys, e, ability) -> Error` | One grant less (`ability-`); `.Invalid_Argument` if `e` does not have it. |
| `has_ability(sys, e, ability) -> bool` | |
| `entity_abilities(sys, e, out: []Ability_Id) -> (written, total)` | In order of first grant. |

Sides are content: `faction :: tag { party, goblins }` on templates, read with `has_tag`. The
library has no allies or enemies.

## Effects and events

Run a DSL effect or emit a DSL event directly from the game, e.g. a trap going off.

```odin
arb.run_effect(sys, deal_damage, arb.arg(goblin), arb.arg(arb.num(7)))
res, err := arb.emit_event(sys, trap_sprung, arb.arg(hero), arb.arg(arb.num(3)))
if res.cancelled { ... }       // res.fields: the payload after the before-listeners
```

| Proc | |
|---|---|
| `run_effect(sys, effect, args: ..Arg) -> Error` | Runs a DSL effect. Arguments carry their type and must match its parameters in order. A stale entity argument makes the effect's changes to it no-ops. |
| `emit_event(sys, event, args: ..Arg) -> (Event_Result, Error)` | Before-listeners, then (unless cancelled) after-listeners. Arguments are the event's fields in declaration order. `Event_Result` has the final payload and whether it was cancelled. |
| `arg(x) -> Arg` | Overloaded: `Entity`, `Number`, `bool`, `Tag_Id`, `Dice` (`arg_entity`, `arg_number`, `arg_bool`, `arg_tag`, `arg_dice`). Other types: `arb.Arg{.Ability, {id = u32(ability)}}`. |

## Reactions and decisions

Some rules interrupt an action to ask whether to react (Shield, Counterspell). The game answers
through standing policies, a callback (the AI), or the player in interactive mode.

A `react` listener in the content asks its owner before it runs. The answer comes from the first
of: the owner's policy, the `decide` callback, the player in interactive mode, otherwise no.

```odin
arb.set_reaction_policy(sys, ai_goblin, .Always)                 // every reaction of this entity
arb.set_reaction_policy(sys, hero, .Never, counterspell_status)  // just this one
arb.set_reaction_policy(sys, hero, .Ask, counterspell_status)    // back to the entity's default
```

| Proc | |
|---|---|
| `set_reaction_policy(sys, e, policy, status = 0) -> Error` | `.Ask`, `.Always`, `.Never`. `status = 0` sets the entity's default; otherwise the policy of that status's reactions (at most `ARBITER_MAX_POLICIES` per entity; `.Ask` removes it). |
| `reaction_policy(sys, e, status = 0) -> Reaction_Policy` | The policy that applies (a status's own, else the default). |

`Decision` gives:
- `reactor`, and `status`: the passive or status that has the reaction, whose name is the prompt.
- `reaction`.
- `event`, and its payload in `fields[:n_fields]`, in field order.
- `costs[:n_costs]`: each a `Reaction_Cost`, a `resource` and an `amount`.

```odin
prompt :: proc(sys: ^arb.System, d: ^arb.Decision) {
    fmt.printf("%s: react with %s?", arb.event_name(sys, d.event), arb.status_name(sys, d.status))
    if i := arb.event_field_index(sys, d.event, "caster"); i >= 0 {
        show_portrait(d.fields[i].ent)               // who is casting
    }
    for c in d.costs[:d.n_costs] {
        fmt.printf(" %s %v", arb.resource_name(sys, c.resource), arb.to_int(c.amount))
    }
}
```

### The callback: answer at once

```odin
callbacks.decide = proc(user: rawptr, d: ^arb.Decision) -> bool {
    game := (^Game)(user)
    return game.ai_wants(d.reactor, d.status)     // the library is locked during the call
}
```

### Interactive mode: answer later

```odin
arb.begin_interactive(sys)              // once, at setup: starts the worker thread

r := arb.use_ability(sys, wizard, fire_bolt, {entities = {goblin}})
for r.err == .Awaiting_Decision {
    d := arb.pending_decision(sys)       // "Counterspell? (reaction, spell slot 3)"
    yes := ui_prompt(d)                  // frames go by; reads work, changes are refused
    r = arb.decide(sys, yes).use
}
```

| Proc | |
|---|---|
| `begin_interactive(sys, allocator = context.allocator) -> Error` | Starts the worker; allocates once. From then on `use_ability`, `advance`, `run_effect` and `emit_event` run their action on it and may return `.Awaiting_Decision`. |
| `end_interactive(sys)` | Stops the worker; a pending decision is declined and its action finished first. `destroy` calls it. |
| `is_interactive(sys) -> bool` | |
| `pending_decision(sys) -> ^Decision` | The decision waited for; nil when none. |
| `decide(sys, accept) -> Resolution` | Continues the action until it ends or asks again. `Resolution` has `err` (`.Awaiting_Decision` again, or the call's final error), `use` (for `use_ability`) and `event` (for `emit_event`). |
| `abort_pending(sys) -> Resolution` | Declines this decision and every later one of the action, and finishes it. |

While a decision is pending, everything that changes the library returns `.Invalid_State`;
`can_use`, `get`, `resource_get`, `breakdown`, `poll_cues`, the log, ... work, so the cast can be
shown before the answer. Other calls (e.g. `apply_status` from the game) never wait: there, an
unanswered reaction is a no.

Only one thread ever runs the simulation, so the same answers give the same combat whether they
come from the callback or from `decide`.

## Cues

The game's feed for VFX, audio and UI. Nothing in the rules reads it. A `Cue`'s `kind` is a
`Cue_Kind`: `.Ability_Started`, `.Ability_Cancelled`, `.Ability_Finished`, `.Custom` (the DSL's
`cue(...)`), `.Status_Started`, `.Status_Stopped`.

```odin
cues: [64]arb.Cue
for {
    n, lost := arb.poll_cues(sys, cues[:])
    if n == 0 { break }
    for c in cues[:n] {
        switch c.kind {
        case .Ability_Started:  play_cast(c.ability, c.entity, c.target, c.place)
        case .Custom:           play(cue_assets[c.cue], c.entity, c.value)   // cue(e, fx.fire.hit, 12)
        case .Status_Started:   start_loop(c.cue, c.entity, c.status)
        case .Status_Stopped:   stop_loop(c.status)
        case .Ability_Cancelled, .Ability_Finished:
        }
    }
}
```

| Proc | |
|---|---|
| `poll_cues(sys, out: []Cue) -> (n: int, lost: u64)` | The cues since the last poll, oldest first; `lost` counts those overwritten unread (`ARBITER_CUE_RING`). |

`Cue` fields:
- `seq` and `kind`.
- `cue`: which cue, for `Custom` and `Status_*`.
- `ability`, and `use`: the cues of one ability use share it, to group them.
- `entity`: where it plays. `source`: who caused it.
- `target` and `count`: the targets, for `Ability_*`.
- `value`: for `Custom`, e.g. the damage dealt.
- `place`: for `Ability_*` with a place target or an area.
- `status`: the instance, pairing `Status_Started` with `Status_Stopped`.

## The combat log

A structured record of everything that happened and why, for the combat-log UI, tooltips and
tests. Read it with your own cursor.

```odin
cursor := arb.log_cursor(sys)                 // read only what happens from now on
... play a turn ...
records: [256]arb.Log_Record
n, lost := arb.log_read(sys, &cursor, records[:])
arb.write_log(sys, os.to_stream(os.stdout), records[:n])     // an indented tree
```
```
#17 ability e1.1 testbed_d20::Fire_Bolt -> e2.1
#18   check testbed_d20::Attack_Roll e1.1 vs e2.1
#19     d20 7
#20     reaction accepted e2.1 testbed_d20::Shield
...
```

| Proc | |
|---|---|
| `log_cursor(sys) -> Log_Cursor` | The position of the next record. |
| `log_read(sys, cursor: ^Log_Cursor, out) -> (n: int, lost: u64)` | Copies records and advances the cursor; `lost` counts those overwritten unread (`ARBITER_LOG_RING_BYTES`). Any number of readers, each with its own cursor. |
| `write_log(sys, w, records, depth = 0) -> int` | Canonical text as a tree (ability uses, checks and events are scopes). Returns the depth at the end, to continue across reads. |
| `write_log_record(sys, w, r)` | One record, one line. |
| `write_check_breakdown(sys, w, records) -> bool` | The first check in `records` as a tooltip line: `Attack_Roll e1.1 vs e3.1: d4 2, bonus 0 -> 2 (Bless), d20 14, natural 14, total 19, margin 4 -> Hit`. |

- Ability uses, checks and event dispatches are scopes (begin and end records, their `aux` a
  `Log_Scope`); an event scope where nothing happened is not written. A `Draw` record's `aux` is
  a `Draw_Kind` (a die, a range, a chance, a pick, or a pool drawn as its total).
- Every change a before- or decided-listener makes to an event is logged with its source,
  `testbed_d20::Damaged.amount 11.8 -> 5 (testbed_d20::Fire_Resistance)`, and so is a
  cancellation.

A `Log_Record` (40 bytes) has `seq`, `kind: Log_Kind`, `entity`, `id`, `aux`, `old`, `new` and
`live`; their meaning per kind is documented on `Log_Kind`. Records hold ids, not text: a game
can build its own combat-log UI from them, or use `write_log_record`'s text.

## Queries

For the UI and the AI. They change nothing, allocate nothing, and write into the caller's
slices; each returns `(written, total)`, so a short slice can be retried with a longer one.

```odin
usable: [16]arb.Usable_Ability
n, _ := arb.query_abilities(sys, wizard, usable[:])
for u in usable[:n] {
    if u.fail.reason != .None { grey_out(u.ability, u.fail); continue }
    options: [64]arb.Target_Option
    m, _, _ := arb.query_targets(sys, wizard, u.ability, options[:])
    for o in options[:m] {
        if o.fail.reason == .None { highlight(o.entity, o.place) }   // else: .Out_Of_Range, .Filtered...
    }
}
```

| Proc | |
|---|---|
| `query_abilities(sys, e, out: []Usable_Ability)` | The abilities `e` has, each with `can_use`'s answer without targets (`fail`): the caster, `requires` and costs with no target, or the full check for `self`. `partial`: targets (or the ability's arguments) are still to check. |
| `query_targets(sys, caster, ability, out: []Target_Option, args: ..Arg) -> (written, total, truncated)` | Candidates, each with `can_use`'s answer as the only target (`entity` or `place`, and `fail`). |
| `query_statuses(sys, e, out: []Status_Entry)` | Instances in order of application: status, instance, stacks, remaining, permanent, source. |
| `query_resources(sys, e, out: []Resource_Entry)` | Every resource in declaration order: value, min, max, bounded. |
| `query_ai_hints(sys, kind, id, out: []AI_Hint)` | The `ai { }` hints of an ability (`kind = .Ability`) or a status (`.Status`): key, type (`.Number` or `.Tag`), value. |
| `ai_hint(sys, kind, id, key) -> (AI_Hint, bool)` | One hint by key. |
| `lookup_hint_key(sys, name) -> Hint_Key`, `hint_key_name(sys, key) -> string` | Hint keys are plain names shared by every module (`threat`). |

`query_targets` asks the game for candidates: `candidate_entities` for `single` and `multi`,
`candidate_places` for `place` and areas, none for `self`. `truncated` is set when the game
proposed more than `ARBITER_MAX_CANDIDATES` (256), or when `out` was too small.

## Previews

What would happen, without it happening. Between `preview_begin` and `preview_end`, the real
rules run on the real world, so listeners, filters and checks see previewed values exactly as in
a real use; everything is undone at `preview_end`.

```odin
// One call: what Fire_Bolt would do, at mean dice.
r := arb.preview_ability(sys, wizard, fire_bolt, {entities = {goblin}})
for d in r.deltas[:r.n_deltas] { ... d.entity, d.kind (.Attribute/.Resource), d.id, d.before, d.after }
for s in r.statuses[:r.n_statuses] { ... Burning on goblin: before_stacks 0, after_stacks 1, after_remaining 3 }
for i in r.intents[:r.n_intents] { ... .Destroy goblin, .Spawn a summon's template ... }
for x in r.reactions[:r.n_reactions] { ... the goblin mage's Counterspell, assumed declined }

// Or by hand: any calls, any reads, then undo. Previews nest (lookahead).
arb.preview_begin(sys, {dice = .Random, seed = 42})
arb.apply_status(sys, fighter, bless, cleric)            // statuses happen for real, undone at the end
arb.use_ability(sys, fighter, attack, {entities = {goblin}})
arb.emit_event(sys, turn_ended, arb.arg(fighter))        // the end of its turn too: durations count down
arb.advance_clock(sys, game_time, arb.num(3))            // and three seconds later
arb.preview_begin(sys)                                   // and then?
arb.use_ability(sys, wizard, fire_bolt, {entities = {goblin}})
hp := arb.resource_get(sys, goblin, hp_id)
arb.preview_end(sys)
arb.write_check_breakdown(sys, w, arb.preview_log(sys))  // the attack roll, before it happens
arb.preview_end(sys)
```

| Proc | |
|---|---|
| `preview_begin(sys, opts = {}) -> Error` | Starts a preview, nested in the current one if any. `.Budget_Exceeded` past `ARBITER_MAX_PREVIEW_DEPTH` (8), `.Busy` during another thread's async job. |
| `preview_end(sys)` | Undoes everything since the matching `preview_begin`. |
| `preview_depth(sys) -> int` | |
| `preview_log(sys) -> []Log_Record` | The current preview's log records (format them with `write_log`, `write_check_breakdown`). |
| `preview_cues(sys) -> []Cue` | Its cues. The game's log and cue cursors see nothing of a preview. |
| `preview_intents(sys) -> []Preview_Intent` | What it would create or destroy but does not, by `kind` (an `Intent_Kind`): `.Spawn` (with the `template`) and `.Destroy` (with the `entity`). |
| `preview_reactions(sys) -> []Preview_Reaction` | Every reaction that could have triggered: reactor, status, reaction, event, `accepted`, `by_policy`. |
| `preview_truncated(sys) -> bool` | Something did not fit (log records, cues, intents, reactions), or an operation was refused for lack of image room. |
| `preview_ability(sys, caster, ability, targets, args: ..Arg) -> Preview_Result` | Begin, `use_ability`, collect, end; mean dice. |
| `preview_ability_with(sys, opts, caster, ability, targets, args: ..Arg) -> Preview_Result` | The same, with options. |
| `world_hash(sys) -> u64` | A hash of everything the rules can observe; no preview changes it. For tests and save checks. |

**`Preview_Options`:** `dice` (`Dice_Mode`), `seed` (for `.Random`; 0: derived from the log
position and depth), `accept_reactions` (the answer to reactions without a policy; false:
decline), `instructions` (the budget per action inside the preview; 0: the system's).

**`Dice_Mode`:** `.Random` (the preview's own RNG; gameplay draws are untouched), `.Min` (every
die at 1, `range` low, `chance(p)` only when p is 1), `.Mean` (dice and `range` at their exact,
possibly fractional mean, `chance(p)` when p ≥ 1/2), `.Max` (every die at its sides, `range`
high, `chance(p)` when p > 0). Outside `.Random`, `pick` takes the heaviest option. Resources
are whole numbers: 3.5 mean damage on 10 hp leaves 6.

**`Preview_Result`:** `use` (as `use_ability` would return it), `err` (the preview's own:
`.Busy`, `.Not_Loaded`, depth), `deltas` (`Preview_Delta`, its `kind` a `Delta_Kind`: per entity and attribute or resource, before and
after; attribute deltas cover changed bases, modifiers added or removed, and what derives from
them; the caster's spent resources are among them), `statuses` (`Status_Delta`: per entity and
status, `before_stacks`/`after_stacks` summed over its instances, 0 meaning absent, and
`before_remaining`/`after_remaining`, the longest), `intents`, `reactions`, `truncated`.
Outcomes with their chances: *Probabilities*.

How it works, and its limits:
- **Everything happens for real and is undone exactly:** statuses applied, stacked, refreshed,
  replaced, removed and expired, with their modifiers, listeners (which run), tags, abilities and
  links; `add_modifier`, `remove_modifier`; time events and `advance_clock` (counted and timed
  durations, every blocks). Scalars are journaled; pool slots, list nodes and clock timers are
  saved as byte images
  before their first write; counters, the RNG and budgets are saved at `preview_begin`. After
  `preview_end` the world is the same byte for byte, attribute caches aside (they are marked
  dirty and read the same), and the next handles are the ones it would have given anyway.
- **Room:** the journal (`ARBITER_PREVIEW_JOURNAL`, 16,384 entries) and the images
  (`ARBITER_PREVIEW_IMAGES`, 256 KiB) are shared by the preview chain. An operation that might not
  fit is not started: it fails with `.Budget_Exceeded`, the previewed action is aborted and the
  preview is marked truncated. Nothing is ever left half done.
- **Intents, not performed:** `spawn` (it returns a zero entity, so a summon's own effects do
  nothing in a preview) and `destroy_entity`.
- **Refused in a preview** (`.Invalid_State`): `set_order`, `set_dormant`, `serialize_entity`, `unload_entity`, `deserialize_entity`,
  `save_world`, `load_world`, `set_reaction_policy`, `load_content`, `begin_interactive`,
  `run_async`.
- **Reactions never ask anyone:** a policy answers, otherwise the assumption.
- **Anywhere:** a preview may begin while a decision is pending (on the calling thread) or
  inside a world callback such as `decide` (an AI weighing a counterspell). The paused action
  is saved and restored around it; the lock stays for real changes.

## Probabilities

What a use does, with how likely each result is. Two tiers for an AI: `preview_ability` (mean
dice, under a microsecond) ranks every option; `preview_probabilities` is for the few it keeps.

```odin
r := new(arb.Probability_Result)   // ~40 KiB: allocate once, reuse
arb.preview_probabilities(sys, r, {}, wizard, fire_bolt, {entities = {goblin}})

attack, _ := arb.lookup_check(sys, "testbed_d20::Attack_Roll")
crit, _   := arb.lookup_outcome(sys, attack, "Crit")
p_crit := arb.preview_outcome_chance(r, attack, crit)            // 0.05
p_kill := arb.preview_chance_at_most(sys, r, goblin, hp, arb.num(0))
mean   := arb.preview_expected(sys, r, goblin, hp)               // expected hp after
p_burn := arb.preview_status_chance(sys, r, goblin, burning)     // 0.05: a crit sets it on fire
```

**How:** every draw of the use is enumerated as a whole value: a `roll(NdS)` total (weighted by
the exact distribution of the pool), `range` (uniform), `chance` (p and 1 − p), `pick` (by
weight). The use runs once per combination (a "leaf"), each in a nested preview rolled back
after, so everything the rules do counts exactly: listeners, rerolls, resistances, reactions (by
policy or assumption), later checks. Above `max_leaves` leaves (or a draw too wide to enumerate:
a pool of more than 512 totals, a range of more than 4,096 values, more than 64 draws), the
result is sampled: `samples` runs on the preview's RNG, each counting 1/samples. Leaves write no
log records and no cues.

| Proc | |
|---|---|
| `preview_probabilities(sys, out, opts, caster, ability, targets, args: ..Arg) -> Error` | Fills `out`. `.Busy`, `.Not_Loaded`, `.Invalid_State` inside a leaf, `.Budget_Exceeded` past the preview depth. A use that cannot happen sets `out.fail` and nothing else. |
| `preview_outcome_chance(r, check, outcome) -> f64` | The chance of `outcome` (1..n) the first time `check` runs in the use. |
| `preview_value(r, e, kind, id) -> (Value_Distribution, bool)` | A value some leaf changed: `before`, `min`, `max`, `mean`, `changed` (the chance it differs), `complete`. |
| `preview_distribution(r, e, kind, id, out: []Dist_Point) -> (written, total)` | Its (value, chance) points, lowest value first. |
| `preview_chance_at_most(sys, r, e, res, x)`, `preview_chance_at_least(...)` | The chance resource `res` of `e` ends ≤ `x` (≥ `x`). Unchanged resources keep their current value. |
| `preview_expected(sys, r, e, res) -> f64` | Its expected value after the use. |
| `preview_status_chance(sys, r, e, status) -> f64` | The chance `e` has `status` after the use. A status no leaf changed is read from the world: call it right after computing `r`. |
| `preview_commit(sys, r, check = 0, outcome = 0) -> (Use_Result, Error)` | Lookahead: replays the most likely leaf (with `outcome` of `check`, if given) in the current preview, keeping its writes until that preview ends. Right after computing `r`, in the same state. `.Invalid_State` outside a preview; `.Invalid_Argument` if no leaf had that outcome. |
| `lookup_outcome(sys, check, name) -> (u32, bool)` | An outcome by name (`"Crit"`). |

**`Probability_Options`:** `accept_reactions`, `max_leaves` (0: `ARBITER_PREVIEW_LEAVES`, 1,024),
`samples` (0: `ARBITER_PREVIEW_SAMPLES`, 500), `seed` (sampling; 0: derived from the log position),
`sample` (sample even when enumeration fits).

**`Probability_Result`:** `fail`, `sampled`, `leaves` (runs), `total` (1 up to rounding), `used`
and `cancelled` (chances), `outcomes` (`Outcome_Chance`), `values` (`Value_Distribution`) with
their `points` (at most `ARBITER_PREVIEW_POINTS`, 1,024, over all values; past that a value is not
`complete` but its min, mean and max stay exact), `statuses` (`Status_Chance`: per entity and
status some leaf changed, whether it was there `before` and the `chance` it is there after),
`intents` (`Intent_Chance`), `reactions` (`Reaction_Chance`), `truncated`, and `paths`
(`Leaf_Path`: the draws of the most likely leaf, overall and per outcome, which `preview_commit`
replays).

Probabilities are `f64`, summed in leaf order: the same on every IEEE platform. They are results
for the AI, never inputs to the rules.

```odin
// Lookahead: if the attack hits, can the bonus action finish the goblin?
arb.preview_begin(sys)
arb.preview_probabilities(sys, r, {}, fighter, attack, {entities = {goblin}})
arb.preview_commit(sys, r, attack_roll, hit)           // the most likely hit, kept
arb.preview_probabilities(sys, r2, {}, fighter, flurry, {entities = {goblin}}, arb.arg(arb.num(2)))
p := arb.preview_chance_at_most(sys, r2, goblin, hp, arb.num(0))
arb.preview_end(sys)
```

A chain sees everything earlier steps did, statuses included: with Bless applied in the outer
preview, the attack's chances include its +1d4.

## Async AI jobs

The AI can search while the main thread keeps rendering:

```odin
plan_turn :: proc(sys: ^arb.System, user: rawptr) {
    ai := (^My_AI)(user)
    ... any number of queries and previews; it may also use abilities for real ...
}
arb.run_async(sys, plan_turn, &ai)
for !arb.async_done(sys) { draw_frame() }   // or arb.async_wait(sys)
```

| Proc | |
|---|---|
| `run_async(sys, job: Async_Proc, user: rawptr = nil, allocator := context.allocator) -> Error` | Runs `job(sys, user)` on the worker thread (started if interactive mode is off) and returns at once. `.Invalid_State` inside an action, a preview, a callback, or while a job or a decision is in progress. |
| `async_done(sys) -> bool` | Never blocks; true when there is no job. |
| `async_wait(sys)` | Blocks until the job is over. |

While a job runs, the library belongs to it: calls from other threads that can fail return
`.Busy`, and reads assert in debug builds. Inside a job, a reaction that needs an answer is
declined (nobody can be asked) unless a policy or a preview answers it.

## Native procedures

Plain Odin procedures the DSL calls as `@name(...)`: the escape hatch for rules the DSL cannot
say. Register them after `init`, before `load_content`; they stay registered across loads.

```odin
polymorphed: arb.Status_Id   // looked up after loading

wild_surge :: proc(sys: ^arb.System, caster: arb.Entity, roll: arb.Number) {
    if arb.to_int(roll) <= 5 {
        arb.apply_status(sys, caster, polymorphed, caster)
    }
}
is_flanked :: proc(sys: ^arb.System, e: arb.Entity) -> bool { ... reads only ... }

arb.register_native(sys, "wild_surge", wild_surge)
arb.register_native(sys, "is_flanked", is_flanked, {.Pure})
// DSL: resolve { @wild_surge(caster, roll(1d100)) }     filter = !@is_flanked(target)
```

| Proc | |
|---|---|
| `register_native(sys, name, fn, flags = {}) -> Error` | `flags` is a `Native_Flags`: `{.Pure}` (a `Native_Flag`) for a native that only reads (no changes, no draws), which formulas and filters may then call. |
| `lookup_native(sys, name) -> (Native_Id, bool)`, `native_count(sys)` | |
| `roll(sys, dice) -> Number`, `draw_range(sys, lo, hi) -> Number`, `draw_chance(sys, p) -> bool`, `draw_pick(sys, weights: []Number) -> int` | Draws for natives: the same as the DSL's `roll`, `range`, `chance`, `pick`. |
| `in_preview(sys) -> bool` | A preview is running: skip work the player would see (VFX, sounds). |

`register_native` fails with `.Invalid_Argument` when the name is taken or not an identifier,
`.Budget_Exceeded` past `ARBITER_MAX_NATIVES` (64), and `.Invalid_State` inside an action.

- **Signature:** an optional first parameter `sys: ^arb.System`, then up to 8 parameters, and
  at most one result, of the types below. The signature is read at compile time: any other type,
  a list as the result, or more than one result fails the game's build with a message naming
  the supported types.

  | Odin type | DSL type | As a parameter, the DSL passes | As the result |
  |---|---|---|---|
  | `^arb.System` | — | nothing: only as the first parameter, the system itself | — |
  | `arb.Entity` | Entity | an entity (`caster`, `target`, `ev.attacker`); possibly stale or zero | yes |
  | `arb.Number` | Number | a number (`roll(1d100)`, `$level`); Q48.16 | yes |
  | `bool` | Bool | `true`, `false`, a condition | yes: a pure native returning `bool` can be a `filter` |
  | `arb.Tag_Id` | Tag | a tag path (`damage.fire`, `ev.kind`) | yes |
  | `arb.Status_Id` | Status | a status name (`Burning`, `ev.status`) | yes |
  | `arb.Ability_Id` | Ability | an ability name (`Fire_Bolt`, `ev.ability`) | yes |
  | `arb.Resource_Id` | Resource | a resource name (`hp`, `ev.resource`) | yes |
  | `arb.Cue_Id` | Cue | a cue name (`fx.fire.hit`) | yes |
  | `arb.Dice` | Dice | a pool, unrolled (`2d6`, `dice(n, 6)`): roll it with `arb.roll` | yes |
  | `string` | String | a literal of the content (`"potion_of_healing"`, a string const): read-only, valid until the next `load_content` (copy it to keep it) | no |
  | `arb.Place` | Place | a place of the game's board (`place`, `place_of(e)`) | yes |
  | `[]arb.Entity` | List | a list of entities (`targets`): read-only, valid only during the call | no |

  ```odin
  pick_weakest :: proc(sys: ^arb.System, among: []arb.Entity) -> arb.Entity { ... }   // @pick_weakest(targets)
  burst        :: proc(sys: ^arb.System, e: arb.Entity, pool: arb.Dice, kind: arb.Tag_Id)       // @burst(target, 3d6, damage.fire)
  ```
- **Changes** go through the ordinary API with `sys`: in previews they are undone at the end
  (spawns and destroys are intents), they are logged, and they deliver their events, like DSL
  statements.
- **Randomness** must come from the draw procs above, never from `sys.rng` or another
  generator: then preview dice modes, `preview_probabilities` (which enumerates a native's draws
  exactly) and check replays see it.
- **`.Pure`** natives only read. They may also be used in `filter`, `requires`, `cost`, `level`,
  check bodies and status values. While one runs the library is locked: writes return
  `.Invalid_State` and draws return 0 / false. Impure natives: effects, `resolve`, listeners.
- **While any native runs,** `load_content`, `begin_interactive`, `end_interactive`,
  `run_async`, `init` and `destroy` are refused (or do nothing).
- **Rules only the game can keep:** no state outside the library (a preview would not undo it),
  and no game data the main thread uses (natives run on the worker in interactive mode and async
  jobs).
- **Cost:** each call is charged `ARBITER_NATIVE_COST` (16) instructions of the action's budget.

## Serialization

An entity's state written to bytes and read back into an entity, at a cost that depends only on
the entity (not on the world's size). With `unload_entity`, an NPC can leave the simulation and
come back later with its buffs, hp and resources.

```odin
buf: [4096]byte
n, err := arb.serialize_entity(sys, npc, buf[:])    // read only; arb.serialized_size(sys, npc) bytes
arb.unload_entity(sys, npc)                      // quiet removal
...
npc, err = arb.deserialize_entity(sys, buf[:n])       // a new handle, the same state
```

| Proc | |
|---|---|
| `serialized_size(sys, e) -> int` | The bytes `serialize_entity` writes (0 for a stale handle). |
| `serialize_entity(sys, e, out: []byte) -> (int, Error)` | Writes `e`'s state; changes nothing. Returns the size; `.Invalid_Argument` (with the size needed) if `out` is too short. |
| `unload_entity(sys, e) -> Error` | Removes `e` quietly: no DSL runs for it, no events about it, its statuses end without their on-removed effects (Status_Stopped cues are still raised). Statuses linked to its anchors on other entities end normally; statuses it applied to others get `Source_Lost`. Logged as `unload`. |
| `deserialize_entity(sys, data: []byte) -> (Entity, Error)` | Creates the entity again with a new handle; no Entity_Spawned or Status_Applied (Status_Started cues are raised). `.Invalid_Argument` for data that is not a serialized entity, is truncated, or whose template is no longer loaded: nothing is created then. Logged as `deserialize`. |

- **Saved:** base attributes, resources, tags and ability grants (except those its statuses give),
  reaction policies, the dormant flag, the order key, modifiers added through the API, and each
  status with its stacks, remaining count or expiry time, power, source and the values of its
  fixed modifiers (not
  evaluated again: a buff computed from its caster's strength stays what it was). Modifier order
  within an attribute is kept (`last` buckets depend on it).
- **Rebuilt from the definitions:** status listeners, live modifiers, status tags and abilities.
  A timed status keeps its expiry on its clock; its `every` blocks start again from the
  deserialization (the clock went on without them).
- **Definitions** are referred to by stable id, so a serialized entity survives content changes and
  another load. One no longer loaded is dropped, with a warning record per definition
  (`Definition_Dropped`: `warning: deserialize e5.1: Status ... is not loaded (dropped)`).
- **Across the boundary:** a status linked to another entity's anchor is not serialized (it ends
  when the entity is unloaded). A status whose source is another entity keeps its handle: on
  import it is reconnected if that entity is still alive, otherwise its `on source_lost` runs
  during the deserialization (once: a source already lost when serialized stays lost quietly).
- **Refused** (`.Invalid_State`) inside an action (a listener, a native) and in previews:
  `unload_entity`, `deserialize_entity`. `serialize_entity` works anywhere.
- **Format:** little-endian, versioned (`SERIAL_VERSION`, header `ARBE`); the same record is used
  by saves. The byte layout is in `04-serialization-format.md`.

## Saving and loading

The whole simulation, saved at idle and loaded back exactly: the game's own handles (entities,
status instances, modifiers) stay valid, and play continues as if the save never happened, down
to the log's line numbers.

```odin
buf := make([]byte, arb.save_size(sys))
n, err := arb.save_world(sys, buf)               // at idle only
...
if !arb.save_content_matches(sys, buf[:n]) { warn_player() }   // made with other content
err = arb.load_world(sys, buf[:n])               // replaces the world, keeps the content
```

| Proc | |
|---|---|
| `save_size(sys) -> int` | The bytes `save_world` writes now. |
| `save_world(sys, out: []byte) -> (int, Error)` | Writes the world; changes nothing. `.Invalid_Argument` (with the size needed) when `out` is too short. |
| `load_world(sys, data: []byte) -> Error` | Replaces the world: entities, statuses, modifiers, order keys, clocks, the RNG, the counters. Checks the whole save first: `.Invalid_Argument` for malformed data, another version or another stable-id key, and nothing changes. |
| `save_content_matches(sys, data) -> bool` | Whether the save was made with the content loaded now (false for anything that is not a save). |

- **Only at idle:** both return `.Invalid_State` inside an action (a listener, a native), a
  preview or a world callback, while a decision is pending or lifecycle events wait; `.Busy`
  during an async job.
- **Restored exactly:** every entity, status instance and modifier in its own slot with its own
  generation, the free slots too (the next spawn gets the handle it would have had), creation
  sequences, the order of every list, snapshot modifier values, order keys, each clock's time
  and pending timers, the RNG, the ability-use and log counters (so preview seeds match). The
  game's own turn state (whose turn it is, the round) is the game's to save.
- **Rebuilt from the definitions:** status listeners, live modifiers, status tags and abilities.
- **Kept, not loaded:** the content, natives, callbacks and the interactive worker are the game's.
- **Not saved:** the log's records, cues not yet polled (poll before saving), budget high-water
  marks.
- **Changed content:** definitions no longer loaded are dropped with a `Definition_Dropped`
  record each; an entity whose template is gone is kept, without one (`entity_template` is 0).
  The warnings follow the saved log counter: read them from the cursor the game had when it
  saved. Records from before the load are gone: an older cursor counts them as `lost`.
- **Silent:** loading logs nothing else and raises no cues; the game rebuilds its presentation
  from the world it loaded (`query_statuses`, ...).
- **Size and speed:** about 440 bytes per entity with a status (plus the pools' layout); 2,000
  entities save in about 1 ms and load in about 2 ms; 8 entities save in about 3 µs and load in
  about 9 µs. Neither depends on the budgets.

## A complete example

A small game from start to finish: a fighter and a wizard against three goblins, using the d20
testbed's content. It shows the order of things a game does: init with world callbacks, load
content from disk, look up names, spawn and place entities, set reaction policies, roll
initiative and run the turns with a simple AI (queries, then a preview per option, then the best
use), play cues and print the log after every turn. It builds with `-vet -strict-style` and runs as is from the
repository root (with `arbiter/` next to the game's package).

```odin
// A small arena: a fighter and a wizard against three goblins, until one side is down.
package arena

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import arb "arbiter"

// The game owns the world: the board, files, the AI. The library asks through callbacks.
Cell :: [2]i32 // a square grid, one cell a meter

Game :: struct {
	sys:      ^arb.System,
	entities: [dynamic]arb.Entity,
	pos:      map[arb.Entity]Cell,

	// Looked up once, after loading.
	hp:      arb.Resource_Id,
	party:   arb.Tag_Id,
	goblins: arb.Tag_Id,
	sphere:  arb.Area_Id,
}

// The game's places: a cell packed into the u64 the library carries around.
cell_place :: proc(c: Cell) -> arb.Place { return arb.Place(u64(u32(c.x)) | u64(u32(c.y)) << 32) }
place_cell :: proc(p: arb.Place) -> Cell { return {i32(u32(p)), i32(u32(p >> 32))} }

main :: proc() {
	game: Game
	game.pos = make(map[arb.Entity]Cell)

	// 1. Setup: allocate once, then init with the world callbacks and a seed.
	sys := new(arb.System)
	defer free(sys)
	game.sys = sys
	arb.init(sys, world_callbacks(&game), seed = 1234)
	defer arb.destroy(sys)

	// 2. Load the rules from source. The library never reads files: the game provides them.
	files := Disk_Files{root = "content/"}
	result := arb.load_content(sys, disk_files(&files), {"testbed_d20"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	for d in result.diagnostics {
		arb.write_diagnostic(os.to_stream(os.stderr), d) // path:line:col: error E0301: ...
	}
	if !result.ok {
		os.exit(1)
	}

	// 3. Look up what the game refers to, once.
	game.hp, _      = arb.lookup_resource(sys, "testbed_d20::hp")
	game.party, _   = arb.lookup_tag(sys, "testbed_d20::faction.party")
	game.goblins, _ = arb.lookup_tag(sys, "testbed_d20::faction.goblins")
	fighter_t, _ := arb.lookup_template(sys, "testbed_d20::fighter")
	wizard_t, _  := arb.lookup_template(sys, "testbed_d20::wizard")
	goblin_t, _  := arb.lookup_template(sys, "testbed_d20::goblin")
	initiative, _   := arb.lookup_check(sys, "testbed_d20::Initiative")
	turn_started, _ := arb.lookup_event(sys, "testbed_d20::Turn_Started")
	turn_ended, _   := arb.lookup_event(sys, "testbed_d20::Turn_Ended")
	round_ended, _  := arb.lookup_event(sys, "testbed_d20::Round_Ended")
	game.sphere, _ = arb.lookup_area(sys, "testbed_d20::Sphere")

	// 4. Spawn, and place them in the game's world.
	place :: proc(game: ^Game, template: arb.Template_Id, at: Cell) -> arb.Entity {
		e, _ := arb.spawn(game.sys, template)
		append(&game.entities, e)
		game.pos[e] = at
		return e
	}
	place(&game, fighter_t, {0, 0})
	place(&game, wizard_t, {-6, 0})
	for i in 0 ..< 3 {
		place(&game, goblin_t, {1, i32(i) - 1})
	}

	// Goblins always use their reactions; the party's are answered by the `decide` callback.
	for e in game.entities {
		if arb.has_tag(sys, e, game.goblins) {
			arb.set_reaction_policy(sys, e, .Always)
		}
	}

	// 5. Combat: the game runs the turns, in initiative order, and tells the rules when each
	// one starts and ends (the content's events: refills, damage over time, durations).
	log_cursor := arb.log_cursor(sys)
	order := roll_initiative(&game, initiative)
	fight: for round := 1; round <= 10; round += 1 {
		for actor in order {
			if !side_alive(&game, game.party) || !side_alive(&game, game.goblins) {
				break fight
			}
			if arb.resource_get(sys, actor, game.hp).i <= 0 {
				continue // down: no turn
			}
			arb.emit_event(sys, turn_started, arb.arg(actor))
			take_turn(&game, actor)
			arb.emit_event(sys, turn_ended, arb.arg(actor))
			play_cues(&game)
			print_log(&game, &log_cursor)
		}
		arb.emit_event(sys, round_ended)
	}
	fmt.println(side_alive(&game, game.party) ? "the party wins" : "the goblins win")
}

// Initiative: the content's check, rolled once for each combatant; highest first, ties in spawn
// order. The order keys make equal listeners (two Counterspells) answer in the same order.
roll_initiative :: proc(game: ^Game, check: arb.Check_Id) -> []arb.Entity {
	Roll :: struct {
		entity: arb.Entity,
		total:  i64,
	}
	rolls := make([]Roll, len(game.entities))
	for e, i in game.entities {
		r, _ := arb.roll_check(game.sys, check, e, {})
		rolls[i] = {e, r.results[0].i}
	}
	slice.stable_sort_by(rolls, proc(a, b: Roll) -> bool { return a.total > b.total })
	order := make([]arb.Entity, len(rolls))
	for r, i in rolls {
		order[i] = r.entity
		arb.set_order(game.sys, r.entity, i32(i))
	}
	return order
}

// A simple AI: preview every usable ability on every valid target at mean dice, and use the one
// that takes the most hp from the other side.
take_turn :: proc(game: ^Game, actor: arb.Entity) {
	sys := game.sys
	best: struct {
		ability: arb.Ability_Id,
		target:  arb.Entity,
		score:   i64,
	}
	usable: [16]arb.Usable_Ability
	n, _ := arb.query_abilities(sys, actor, usable[:])
	for u in usable[:n] {
		if u.fail.reason != .None {
			continue // not enough resources, requirements not met...
		}
		options: [64]arb.Target_Option
		m, _, _ := arb.query_targets(sys, actor, u.ability, options[:])
		for o in options[:m] {
			if o.fail.reason != .None || o.entity == {} {
				continue // out of range, filtered... (and, to keep it short, no place targets)
			}
			r := arb.preview_ability(sys, actor, u.ability, {entities = {o.entity}})
			score: i64
			for d in r.deltas[:r.n_deltas] {
				if d.kind == .Resource && arb.Resource_Id(d.id) == game.hp {
					lost := arb.to_int(d.before) - arb.to_int(d.after)
					score += same_side(game, d.entity, actor) ? -lost : lost
				}
			}
			if score > best.score {
				best = {u.ability, o.entity, score}
			}
		}
	}
	if best.ability == 0 {
		return
	}
	res := arb.use_ability(sys, actor, best.ability, {entities = {best.target}})
	if res.fail.reason != .None {
		fmt.println("could not use it:", res.fail.reason)
	}
}

// Presentation: the library only says what happened; the game decides how it looks.
play_cues :: proc(game: ^Game) {
	cues: [64]arb.Cue
	for {
		n, _ := arb.poll_cues(game.sys, cues[:])
		if n == 0 {
			break
		}
		for c in cues[:n] {
			#partial switch c.kind {
			case .Ability_Started: fmt.printfln("  [cue] %s starts", arb.ability_name(game.sys, c.ability))
			case .Custom:          fmt.printfln("  [cue] %s %v", arb.cue_name(game.sys, c.cue), arb.to_int(c.value))
			}
		}
	}
}

// The combat log, as an indented tree; a real game would build its own UI from the records.
print_log :: proc(game: ^Game, cursor: ^arb.Log_Cursor) {
	records: [256]arb.Log_Record
	for {
		n, _ := arb.log_read(game.sys, cursor, records[:])
		if n == 0 {
			break
		}
		arb.write_log(game.sys, os.to_stream(os.stdout), records[:n])
	}
}

side_alive :: proc(game: ^Game, side: arb.Tag_Id) -> bool {
	for e in game.entities {
		if arb.has_tag(game.sys, e, side) && arb.resource_get(game.sys, e, game.hp).i > 0 {
			return true
		}
	}
	return false
}

same_side :: proc(game: ^Game, a, b: arb.Entity) -> bool {
	return arb.has_tag(game.sys, a, game.party) == arb.has_tag(game.sys, b, game.party)
}

world_callbacks :: proc(game: ^Game) -> arb.World_Callbacks {
	return {
		user = game,
		distance = proc(user: rawptr, a, b: arb.Spot, measure: arb.Tag_Id) -> arb.Number {
			game := (^Game)(user)
			return meters(spot_cell(game, a), spot_cell(game, b)) // one measure on this board
		},
		line_of_sight = proc(user: rawptr, a, b: arb.Spot, kind: arb.Tag_Id) -> bool {
			return true // an open arena
		},
		place_of = proc(user: rawptr, e: arb.Entity) -> arb.Place {
			game := (^Game)(user)
			return cell_place(game.pos[e])
		},
		query_area = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int {
			// Spheres only, to keep it short: everyone within the radius of the place.
			game := (^Game)(user)
			n := 0
			for e in game.entities {
				if q.area == game.sphere && n < len(out) && meters(game.pos[e], place_cell(q.place)).i <= q.params[0].i {
					out[n] = e
					n += 1
				}
			}
			return n
		},
		candidate_entities = proc(user: rawptr, q: arb.Candidate_Query, out: []arb.Entity) -> int {
			// Whoever is within range (a real game asks its spatial index).
			game := (^Game)(user)
			n := 0
			for e in game.entities {
				if q.range.i == 0 || meters(game.pos[q.caster], game.pos[e]).i <= q.range.i {
					if n < len(out) {
						out[n] = e
					}
					n += 1
				}
			}
			return n
		},
		decide = proc(user: rawptr, d: ^arb.Decision) -> bool {
			// The library is locked during the call: decide, don't change anything.
			game := (^Game)(user)
			fmt.printfln("  %s reacts with %s", arb.template_name(game.sys, arb.entity_template(game.sys, d.reactor)),
				arb.status_name(game.sys, d.status))
			return true
		},
	}
}

spot_cell :: proc(game: ^Game, s: arb.Spot) -> Cell {
	return game.pos[s.entity] if s.entity != {} else place_cell(s.place)
}

// Grid distance in whole meters (the game's own geometry; the rules only see Numbers).
meters :: proc(p, q: Cell) -> arb.Number {
	return arb.num(i64(max(abs(p.x - q.x), abs(p.y - q.y))))
}

// Content from disk: every `.writ` file under content/<module>/.
Disk_Files :: struct {
	root: string,
}

disk_files :: proc(d: ^Disk_Files) -> arb.File_Provider {
	list :: proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
		d := (^Disk_Files)(user)
		paths := make([dynamic]string, 0, 16, allocator)
		walk(d.root, module, &paths, allocator)
		return paths[:], len(paths) > 0

		walk :: proc(root, dir: string, paths: ^[dynamic]string, allocator: mem.Allocator) {
			infos, _ := os.read_all_directory_by_path(strings.concatenate({root, dir}, context.temp_allocator), context.temp_allocator)
			for info in infos {
				path := strings.concatenate({dir, "/", info.name}, context.temp_allocator)
				if info.type == .Directory {
					walk(root, path, paths, allocator)
				} else if strings.has_suffix(info.name, ".writ") {
					append(paths, strings.clone(path, allocator))
				}
			}
		}
	}
	read :: proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
		d := (^Disk_Files)(user)
		data, err := os.read_entire_file_from_path(strings.concatenate({d.root, path}, context.temp_allocator), allocator)
		return data, err == nil
	}
	return {user = d, list_files = list, read_file = read}
}
```

The start of its output (the first turn's cues, then the log as a tree: the initiative rolls,
then the first goblin's attack):

```
  [cue] testbed_d20::Attack starts
  [cue] testbed_d20::fx.damage 1
#11 check testbed_d20::Initiative e1.1
#12   d20 1
#13   result total = 2
#14   outcome Rolled
#15 end
...
#36 resource e4.1 testbed_d20::action 1 -> 0
#37 ability e4.1 testbed_d20::Attack -> e1.1
#38   check testbed_d20::Attack_Roll e4.1 vs e1.1
#39     d20 18
#40     result natural = 18
#41     result total = 23
#42     result margin = 12
#43     outcome Hit
#44   end
#45   event testbed_d20::Damaged (Before)
#46     resource e1.1 testbed_d20::reaction 1 -> 0
#47     testbed_d20::Damaged.amount 4.8 -> 1.8 (testbed_d20::Parry)
#48   end
#49   resource e1.1 testbed_d20::hp 28 -> 26
#50 end
...
the party wins
```

## Internals

Arbiter is one package, and its test suite and tools (`writ_check`, `writ_gen`, `writ_fuzz`, the
benchmarks) read its insides, so these names are public. They are **not part of the API**: a
game should not use them, and they change without notice.

- **Loaded definitions** (`sys.defs`): `Defs` and its tables, `Ability_Def`, `Attribute_Def`,
  `Area_Def`, `Bucket_Def`, `Check_Def`, `Const_Def`, `Cue_Def`, `Effect_Def`, `Event_Def`,
  `Formula_Def`, `Listener_Def`, `Pipeline_Def`, `Reaction_Def`, `Resource_Def`, `Status_Def`,
  `Tag_Def`, `Template_Def`, `Clock_Def`, `Every_Def`, with `Def_Range`, `Def_String`, `Stable_Entry`,
  `Ability_Cost`, `Ability_Value`, `Anchor_Holder`, `Bucket_Op`, `Duration_Kind`, `Event_Field`,
  `Lifecycle_Event`, `Stacking`, `Status_Instances`, `Status_Modifier`, `Template_Resource`,
  `Storage_Kind`, `Rounding`; compiled procs: `Proc_Def`, `Proc_Id`, `Proc_Ctx`,
  `Proc_Flag`, `Proc_Flags`.
- **Runtime state inside `System`:** `Entity_Data`, `Entity_Flag`, `Status_Data`, `Status_End`,
  `Modifier_Data`, `Listener_Data`, `Entity_Tag`, `Action`, `Log`, `VM` and its counters
  `VM_Stats` (`sys.vm.stats`: runs and instructions, for profiling); the containers
  `Index_List`, `Link`, `Index_Iterator`, `Static_Bit_Pool`, `Dynamic_Bit_Pool` and their procs
  (`bit_pool_clear`, `bit_pool_find_0`, `bit_pool_is_1`, `bit_pool_set_0`, `bit_pool_set_1`,
  and behind them `static_bit_pool_clear`, `static_bit_pool_find_0`, `static_bit_pool_is_1`,
  `static_bit_pool_set_0`, `static_bit_pool_set_1`, `dynamic_bit_pool_init`,
  `dynamic_bit_pool_destroy`, `dynamic_bit_pool_clear`, `dynamic_bit_pool_find_0`,
  `dynamic_bit_pool_is_1`, `dynamic_bit_pool_set_0`, `dynamic_bit_pool_set_1`,
  `_bit_pool_decompose_index`); `budget_note` and `budget_fail`, which record a budget's use and
  overflow.
- **The compiler's syntax tree and tokens:** `Decl`, `Decl_Id`, `Decl_Kind`, `Expr`, `Expr_Id`,
  `Expr_Kind`, `Stmt`, `Stmt_Id`, `Stmt_Kind`, `Block_Item`, `Block_Item_Kind`, `Builtin`,
  `Field_Init`, `Listener_Phase`, `Local_Kind`, `Param`, `Resolve_State`, `Switch_Case`, `Token`,
  `Token_Kind`, `Span`.
- **Bytecode:** `Instr`, `Opcode`, `encode_abc`, `encode_abx`, `encode_asbx`, `instr_op`,
  `instr_a`, `instr_b`, `instr_c`, `instr_bx`, `instr_sbx`, and the verifier, `verify_proc` and
  `Verify_Error`.
- **Number storage and division:** `from_storage`, `to_storage` (attribute rows), `Div_Magic`,
  `div_magic`, `number_div_magic` (division by a constant, exactly `number_div`).

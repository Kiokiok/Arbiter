#+vet unused shadowing style explicit-allocators
package arbiter

import "core:slice"

/*
Probabilities: what a use does, with how likely each result is.

	r := new(arb.Probability_Result)            // ~40 KiB: keep one around
	arb.preview_probabilities(sys, r, {}, wizard, fire_bolt, {entities = {goblin}})
	crit := arb.preview_outcome_chance(r, attack_roll, crit_id)       // 0.05
	kill := arb.preview_chance_at_most(sys, r, goblin, hp, arb.num(0)) // "chance to take it to 0"
	dmg  := f64(arb.to_f64(arb.resource_get(sys, goblin, hp))) - arb.preview_expected(sys, r, goblin, hp)

**Every draw of the use is enumerated as a whole value.** A draw is one random call:
`roll(NdS)` (its total, weighted by the exact distribution of the pool, the convolution of its
dice), `range(lo, hi)` (uniform), `chance(p)` (true p, false 1 − p), `pick(w...)` (by weight).
The use runs once per combination of its draws (a "leaf"), each in a nested preview that is
rolled back: the draws are forced along a path advanced like an odometer, so a leaf that draws
less (a miss with no damage roll) is shorter. Every leaf is a real resolution: listeners,
rerolls, resistances, reactions (by policy or assumption) and later checks all count, exactly.

When the leaves would exceed `max_leaves` (ARBITER_PREVIEW_LEAVES), or a draw has too many values
to enumerate (a pool above MAX_POOL_SUPPORT totals, a range above MAX_RANGE_SUPPORT values, a
leaf of more than MAX_PATH_DRAWS draws), the result is sampled instead: `samples` runs with
random draws on the preview's RNG, each counting 1/samples (`sampled` says so).

Probabilities are f64, summed in leaf order: deterministic on IEEE platforms. They are results
for the AI, never inputs to the rules.

**Lookahead:** `preview_commit` replays one leaf inside the current preview and keeps its
writes until that preview ends: the most likely leaf, or the most likely with a given outcome.
*/

PREVIEW_LEAVES  :: #config(ARBITER_PREVIEW_LEAVES, 1024)
PREVIEW_SAMPLES :: #config(ARBITER_PREVIEW_SAMPLES, 500)
PREVIEW_POINTS  :: #config(ARBITER_PREVIEW_POINTS, 1024) // distinct (value, chance) points of one result
MAX_PATH_DRAWS  :: 64   // draws of one leaf that can be enumerated
MAX_POOL_SUPPORT  :: 512  // totals of one pool (100d6 has 501)
MAX_RANGE_SUPPORT :: 4096
MAX_PREVIEW_OUTCOMES     :: 32
MAX_PROBABILITY_INTENTS  :: 64
MAX_PROBABILITY_REACTIONS :: 32
@(private="package") POOL_CACHE        :: 8
@(private="package") MAX_LEAF_OUTCOMES :: 16

Probability_Options :: struct {
	accept_reactions: bool, // the answer to reactions without a policy (false: decline)
	max_leaves:       int,  // 0: ARBITER_PREVIEW_LEAVES
	samples:          int,  // 0: ARBITER_PREVIEW_SAMPLES
	seed:             u64,  // sampling; 0: derived from the log position
	sample:           bool, // sample even when enumeration would fit
}

Outcome_Chance :: struct {
	check:   Check_Id,
	outcome: u32, // 1..n (outcome_name)
	chance:  f64,
}

// The distribution of one value the use changes (in some leaf). `points` lists its values.
Value_Distribution :: struct {
	entity:   Entity,
	kind:     Delta_Kind,
	id:       u16,
	before:   Number,
	min, max: Number,
	mean:     f64,
	changed:  f64,  // the chance it ends up different from `before`
	complete: bool, // every value has its point (false: the point pool was full; min/mean/max are exact)
}

Dist_Point :: struct {
	value:  Number,
	chance: f64,
	key:    u16, // index in `values`
}

Intent_Chance :: struct {
	intent: Preview_Intent,
	chance: f64,
}

// A status some leaf changed: whether the entity had it before, and the chance it has it after.
Status_Chance :: struct {
	entity: Entity,
	status: Status_Id,
	before: bool,
	chance: f64,
}

Reaction_Chance :: struct {
	reaction: Preview_Reaction,
	chance:   f64,
}

// A leaf, as the indices of its draws (preview_commit replays it).
Leaf_Path :: struct {
	indices: [MAX_PATH_DRAWS]u32,
	n:       int,
	chance:  f64,
	exact:   bool, // every draw is recorded
}

Probability_Result :: struct {
	err:       Error,      // as returned
	fail:      Fail,       // the use cannot happen: nothing else is filled
	sampled:   bool,
	leaves:    int,        // runs: leaves, or samples
	total:     f64,        // the chance covered (1 up to rounding)
	used:      f64,        // the chance that `resolve` ran
	cancelled: f64,        // ...that a listener cancelled it

	outcomes:    [MAX_PREVIEW_OUTCOMES]Outcome_Chance,
	n_outcomes:  int,
	values:      [MAX_PREVIEW_DELTAS]Value_Distribution,
	n_values:    int,
	points:      [PREVIEW_POINTS]Dist_Point,
	n_points:    int,
	intents:     [MAX_PROBABILITY_INTENTS]Intent_Chance,
	n_intents:   int,
	reactions:   [MAX_PROBABILITY_REACTIONS]Reaction_Chance,
	n_reactions: int,
	statuses:    [MAX_PREVIEW_STATUS_DELTAS]Status_Chance,
	n_statuses:  int,
	truncated:   bool, // values, outcomes, intents, reactions or statuses did not fit

	// The use, for preview_commit, and the leaves it can replay: [0] the most likely leaf,
	// [1 + i] the most likely with outcomes[i].
	caster:    Entity,
	ability:   Ability_Id,
	targets:   [MAX_TARGETS]Entity,
	n_targets: int,
	place:     Place,
	args:      [MAX_EFFECT_PARAMS]Arg,
	n_args:    int,
	paths:     [MAX_PREVIEW_OUTCOMES + 1]Leaf_Path,
	stamps:    [MAX_PREVIEW_DELTAS]int, // per value: the last leaf that saw it
	masses:    [MAX_PREVIEW_DELTAS]f64, // per value: the chance of the leaves that saw it
	known:     [MAX_PREVIEW_DELTAS]bool, // per value: `before` is read
	status_stamps: [MAX_PREVIEW_STATUS_DELTAS]int,  // per status: the last leaf that changed it
	status_masses: [MAX_PREVIEW_STATUS_DELTAS]f64,  // per status: the chance of those leaves
	status_known:  [MAX_PREVIEW_STATUS_DELTAS]bool, // per status: `before` is read
}

// Runs every leaf of the use (or samples it) and aggregates them into `out`.
preview_probabilities :: proc(sys: ^System, out: ^Probability_Result, opts: Probability_Options, caster: Entity, ability: Ability_Id, targets: Targets, args: ..Arg) -> Error {
	out^ = {}
	out.err = probabilities_now(sys, out, opts, caster, ability, targets, args)
	return out.err
}

@(private="file")
probabilities_now :: proc(sys: ^System, out: ^Probability_Result, opts: Probability_Options, caster: Entity, ability: Ability_Id, targets: Targets, args: []Arg) -> Error {
	switch {
	case busy(sys):                                return .Busy
	case sys.defs == nil:                          return .Not_Loaded
	case sys.dice == .Path:                        return .Invalid_State // inside a leaf
	case sys.preview_depth >= MAX_PREVIEW_DEPTH:   return budget_fail(&sys.budgets, .Preview_Depth)
	case len(targets.entities) > MAX_TARGETS, len(args) > MAX_EFFECT_PARAMS:
		return .Invalid_Argument
	}
	out.caster, out.ability, out.place = caster, ability, targets.place
	out.n_targets = copy(out.targets[:], targets.entities)
	out.n_args = copy(out.args[:], args)

	max_leaves := opts.max_leaves > 0 ? opts.max_leaves : PREVIEW_LEAVES
	samples := opts.samples > 0 ? opts.samples : PREVIEW_SAMPLES
	seed := opts.seed != 0 ? opts.seed : (sys.log.next + 1) * 0xD1B54A32D192ED03
	path := &sys.preview.path

	if !opts.sample {
		path^ = {}
		widest: f64 = 1 // the most leaves any path seen so far implies
		for {
			ok, possible := run_leaf(sys, out, opts, 0, 0)
			if !ok {
				return .None // the use cannot happen: out.fail says why
			}
			if !possible {
				break
			}
			product: f64 = 1
			for s in path.steps[:path.n] {
				product *= f64(s.count)
			}
			widest = max(widest, product)
			if widest > f64(max_leaves) {
				break // more leaves than the cap: sample from the start
			}
			// The odometer: the deepest draw with values left moves on; deeper draws restart.
			i := path.n - 1
			for i >= 0 && path.steps[i].index + 1 >= path.steps[i].count {
				i -= 1
			}
			if i < 0 {
				finish_values(out)
				return .None
			}
			if out.leaves >= max_leaves {
				break // the estimate was low: sample
			}
			path.steps[i].index += 1
			path.n = i + 1
		}
	}

	// Sampling: start over.
	reset_aggregates(out)
	out.sampled = true
	weight := 1 / f64(samples)
	for i in 0 ..< samples {
		path^ = {sampling = true}
		if ok, _ := run_leaf(sys, out, opts, weight, seed + u64(i) * 0x9E3779B97F4A7C15); !ok {
			return .None
		}
	}
	finish_values(out)
	return .None
}

@(private="file")
reset_aggregates :: proc(out: ^Probability_Result) {
	out.leaves, out.total, out.used, out.cancelled = 0, 0, 0, 0
	out.n_outcomes, out.n_values, out.n_points, out.n_intents, out.n_reactions, out.n_statuses = 0, 0, 0, 0, 0, 0
	out.truncated = false
	out.paths = {}
	out.masses = {}
	out.known = {}
	out.status_masses = {}
	out.status_known = {}
}

/*
One leaf: the use in a nested preview with draws forced along the path (or sampled), then its
results added with `weight` (0: the product of its draws' chances). `ok` false: the use cannot
happen at all. `possible` false: this leaf cannot be enumerated (sample instead).
*/
@(private="file")
run_leaf :: proc(sys: ^System, out: ^Probability_Result, opts: Probability_Options, weight: f64, seed: u64) -> (ok, possible: bool) {
	preview_begin(sys, {accept_reactions = opts.accept_reactions, seed = max(seed, 1)})
	sys.dice = .Path
	p := &sys.preview
	p.path.pos = 0
	p.path.too_big = false
	p.n_leaf_outcomes = 0
	frame := p.frames[sys.preview_depth - 1]

	use := use_ability(sys, out.caster, out.ability, {entities = out.targets[:out.n_targets], place = out.place}, ..out.args[:out.n_args])
	path := &p.path
	if path.pos <= MAX_PATH_DRAWS {
		path.n = path.pos
	}
	if use.fail.reason != .None {
		out.fail = use.fail
		preview_end(sys)
		return false, false
	}
	if path.too_big {
		preview_end(sys)
		return true, false
	}
	w := weight
	if w == 0 {
		w = 1
		for s in path.steps[:path.n] {
			w *= s.chance
		}
	}
	leaf := out.leaves
	out.leaves += 1
	out.total += w
	if use.used {
		out.used += w
	}
	if use.cancelled {
		out.cancelled += w
	}

	// Values: what the journal says this leaf wrote, at their value now.
	defs := sys.defs
	for j in p.journal[frame.journal:p.journal_top] {
		#partial switch j.kind {
		case .Base, .Changed:
			leaf_value(sys, out, leaf, w, j.e, .Attribute, j.id)
			for d in def_list(defs, defs.attributes[j.id].dependents) {
				leaf_value(sys, out, leaf, w, j.e, .Attribute, d)
			}
		case .Resource:
			leaf_value(sys, out, leaf, w, j.e, .Resource, j.id)
		case .Status:
			leaf_status(sys, out, leaf, w, j.e, Status_Id(j.id))
		}
	}
	intents := p.intents[frame.intents:p.n_intents]
	for intent, i in intents {
		if slice.contains(intents[:i], intent) {
			continue
		}
		add_intent(out, intent, w)
	}
	reactions := p.reactions[frame.reactions:p.n_reactions]
	for r, i in reactions {
		if slice.contains(reactions[:i], r) {
			continue
		}
		add_reaction(out, r, w)
	}
	keep_path(&out.paths[0], path, w)
	for lo in p.leaf_outcomes[:p.n_leaf_outcomes] {
		if k := outcome_slot(out, lo.check, lo.outcome); k >= 0 {
			out.outcomes[k].chance += w
			keep_path(&out.paths[k + 1], path, w)
		}
	}
	preview_end(sys)

	// Values first seen in this leaf: their value before the use (we are back there).
	for &v, i in out.values[:out.n_values] {
		if !out.known[i] {
			v.before = value_now(sys, v.entity, v.kind, v.id)
			out.known[i] = true
		}
	}
	for &s, i in out.statuses[:out.n_statuses] {
		if !out.status_known[i] {
			s.before = has_status(sys, s.entity, s.status)
			out.status_known[i] = true
		}
	}
	return true, true
}

@(private="file")
leaf_status :: proc(sys: ^System, out: ^Probability_Result, leaf: int, w: f64, e: Entity, def: Status_Id) {
	k := -1
	for s, i in out.statuses[:out.n_statuses] {
		if s.entity == e && s.status == def {
			k = i
			break
		}
	}
	if k < 0 {
		if out.n_statuses >= MAX_PREVIEW_STATUS_DELTAS {
			out.truncated = true
			return
		}
		k = out.n_statuses
		out.n_statuses += 1
		out.statuses[k] = {entity = e, status = def}
		out.status_stamps[k] = -1
	}
	if out.status_stamps[k] == leaf {
		return
	}
	out.status_stamps[k] = leaf
	out.status_masses[k] += w
	if has_status(sys, e, def) {
		out.statuses[k].chance += w
	}
}

@(private="file")
leaf_value :: proc(sys: ^System, out: ^Probability_Result, leaf: int, w: f64, e: Entity, kind: Delta_Kind, id: u16) {
	k := -1
	for v, i in out.values[:out.n_values] {
		if v.entity == e && v.kind == kind && v.id == id {
			k = i
			break
		}
	}
	if k < 0 {
		if out.n_values >= MAX_PREVIEW_DELTAS {
			out.truncated = true
			return
		}
		k = out.n_values
		out.n_values += 1
		now := value_now(sys, e, kind, id)
		out.values[k] = {entity = e, kind = kind, id = id, complete = true, min = now, max = now}
		out.stamps[k] = -1
	}
	if out.stamps[k] == leaf {
		return // already counted in this leaf
	}
	out.stamps[k] = leaf
	add_point(out, k, value_now(sys, e, kind, id), w)
	out.masses[k] += w
}

@(private="file")
add_point :: proc(out: ^Probability_Result, k: int, value: Number, w: f64) {
	v := &out.values[k]
	v.min = value if value.i < v.min.i else v.min
	v.max = value if value.i > v.max.i else v.max
	v.mean += to_f64(value) * w
	for &pt in out.points[:out.n_points] {
		if int(pt.key) == k && pt.value == value {
			pt.chance += w
			return
		}
	}
	if out.n_points >= PREVIEW_POINTS {
		v.complete = false
		return
	}
	out.points[out.n_points] = {value, w, u16(k)}
	out.n_points += 1
}

// Leaves that did not touch a value left it at `before`.
@(private="file")
finish_values :: proc(out: ^Probability_Result) {
	for &s, k in out.statuses[:out.n_statuses] {
		if s.before {
			s.chance += max(out.total - out.status_masses[k], 0)
		}
		if out.total > 0 {
			s.chance /= out.total
		}
	}
	for &v, k in out.values[:out.n_values] {
		rest := out.total - out.masses[k]
		changed := out.masses[k]
		for pt in out.points[:out.n_points] {
			if int(pt.key) == k && pt.value == v.before {
				changed -= pt.chance
			}
		}
		v.changed = max(changed, 0)
		if rest > 1e-12 {
			out.masses[k] = out.total
			v.min = v.before if v.before.i < v.min.i else v.min
			v.max = v.before if v.before.i > v.max.i else v.max
			v.mean += to_f64(v.before) * rest
			found := false
			for &pt in out.points[:out.n_points] {
				if int(pt.key) == k && pt.value == v.before {
					pt.chance += rest
					found = true
				}
			}
			if !found {
				if out.n_points < PREVIEW_POINTS {
					out.points[out.n_points] = {v.before, rest, u16(k)}
					out.n_points += 1
				} else {
					v.complete = false
				}
			}
		}
		if out.total > 0 {
			v.mean /= out.total
		}
	}
}

@(private="file")
add_intent :: proc(out: ^Probability_Result, intent: Preview_Intent, w: f64) {
	for &x in out.intents[:out.n_intents] {
		if x.intent == intent {
			x.chance += w
			return
		}
	}
	if out.n_intents >= MAX_PROBABILITY_INTENTS {
		out.truncated = true
		return
	}
	out.intents[out.n_intents] = {intent, w}
	out.n_intents += 1
}

@(private="file")
add_reaction :: proc(out: ^Probability_Result, r: Preview_Reaction, w: f64) {
	for &x in out.reactions[:out.n_reactions] {
		if x.reaction == r {
			x.chance += w
			return
		}
	}
	if out.n_reactions >= MAX_PROBABILITY_REACTIONS {
		out.truncated = true
		return
	}
	out.reactions[out.n_reactions] = {r, w}
	out.n_reactions += 1
}

@(private="file")
outcome_slot :: proc(out: ^Probability_Result, check: Check_Id, outcome: u32) -> int {
	for o, i in out.outcomes[:out.n_outcomes] {
		if o.check == check && o.outcome == outcome {
			return i
		}
	}
	if out.n_outcomes >= MAX_PREVIEW_OUTCOMES {
		out.truncated = true
		return -1
	}
	out.outcomes[out.n_outcomes] = {check = check, outcome = outcome}
	out.n_outcomes += 1
	return out.n_outcomes - 1
}

// The first leaf of the highest chance wins (ties: leaf order).
@(private="file")
keep_path :: proc(lp: ^Leaf_Path, path: ^Draw_Path, w: f64) {
	if w <= lp.chance {
		return
	}
	lp.chance = w
	lp.n = path.n
	lp.exact = !path.unrecorded
	for s, i in path.steps[:path.n] {
		lp.indices[i] = s.index
	}
}

@(private="file")
value_now :: proc(sys: ^System, e: Entity, kind: Delta_Kind, id: u16) -> Number {
	return kind == .Attribute ? get(sys, e, Attribute_Id(id)) : resource_get(sys, e, Resource_Id(id))
}

// MARK: reading a result

// The chance that `e` has status `def` after the use (one of its instances, at least). Read it
// right after `preview_probabilities`: a status no leaf changed is read from the world.
preview_status_chance :: proc(sys: ^System, r: ^Probability_Result, e: Entity, def: Status_Id) -> f64 {
	for s in r.statuses[:r.n_statuses] {
		if s.entity == e && s.status == def {
			return s.chance
		}
	}
	return has_status(sys, e, def) ? 1 : 0
}

// The chance of `outcome` (1..n) the first time `check` runs in the use.
preview_outcome_chance :: proc(r: ^Probability_Result, check: Check_Id, outcome: u32) -> f64 {
	for o in r.outcomes[:r.n_outcomes] {
		if o.check == check && o.outcome == outcome {
			return o.chance
		}
	}
	return 0
}

// The distribution of a value; false if no leaf changed it.
preview_value :: proc(r: ^Probability_Result, e: Entity, kind: Delta_Kind, id: u16) -> (Value_Distribution, bool) {
	for v in r.values[:r.n_values] {
		if v.entity == e && v.kind == kind && v.id == id {
			return v, true
		}
	}
	return {}, false
}

// Its points, lowest value first: (value, chance). Returns how many were written and how many
// it has.
preview_distribution :: proc(r: ^Probability_Result, e: Entity, kind: Delta_Kind, id: u16, out: []Dist_Point) -> (written, total: int) {
	k := value_index(r, e, kind, id)
	if k < 0 {
		return 0, 0
	}
	for pt in r.points[:r.n_points] {
		if int(pt.key) == k {
			if written < len(out) {
				out[written] = pt
				written += 1
			}
			total += 1
		}
	}
	slice.sort_by(out[:written], proc(a, b: Dist_Point) -> bool { return a.value.i < b.value.i })
	return
}

// The chance that resource `res` of `e` ends at most `x` (`x = 0`: the chance to take it to 0).
// A resource no leaf changed keeps its current value.
preview_chance_at_most :: proc(sys: ^System, r: ^Probability_Result, e: Entity, res: Resource_Id, x: Number) -> f64 {
	return chance_where(sys, r, e, .Resource, u16(res), x, true)
}

preview_chance_at_least :: proc(sys: ^System, r: ^Probability_Result, e: Entity, res: Resource_Id, x: Number) -> f64 {
	return chance_where(sys, r, e, .Resource, u16(res), x, false)
}

// The expected value of resource `res` of `e` after the use.
preview_expected :: proc(sys: ^System, r: ^Probability_Result, e: Entity, res: Resource_Id) -> f64 {
	if v, ok := preview_value(r, e, .Resource, u16(res)); ok {
		return v.mean
	}
	return to_f64(resource_get(sys, e, res))
}

@(private="file")
chance_where :: proc(sys: ^System, r: ^Probability_Result, e: Entity, kind: Delta_Kind, id: u16, x: Number, at_most: bool) -> f64 {
	k := value_index(r, e, kind, id)
	if k < 0 {
		v := value_now(sys, e, kind, id)
		hit := v.i <= x.i if at_most else v.i >= x.i
		return r.total if hit else 0
	}
	sum: f64
	for pt in r.points[:r.n_points] {
		if int(pt.key) == k && (pt.value.i <= x.i if at_most else pt.value.i >= x.i) {
			sum += pt.chance
		}
	}
	return sum
}

@(private="file")
value_index :: proc(r: ^Probability_Result, e: Entity, kind: Delta_Kind, id: u16) -> int {
	for v, i in r.values[:r.n_values] {
		if v.entity == e && v.kind == kind && v.id == id {
			return i
		}
	}
	return -1
}

// MARK: lookahead

/*
Replays a leaf of `r` inside the current preview, keeping its writes until that preview ends:
the most likely leaf (`check = 0`), or the most likely with `outcome` of `check`. The world must
be as it was when `r` was computed (commit right after). `.Invalid_State` outside a preview;
`.Invalid_Argument` if no leaf has that outcome.
*/
preview_commit :: proc(sys: ^System, r: ^Probability_Result, check: Check_Id = 0, outcome: u32 = 0) -> (Use_Result, Error) {
	switch {
	case busy(sys):                           return {}, .Busy
	case sys.preview_depth == 0, sys.dice == .Path: return {}, .Invalid_State
	}
	lp: ^Leaf_Path
	if check == 0 {
		if r.leaves == 0 {
			return {}, .Invalid_Argument
		}
		lp = &r.paths[0]
	} else {
		for o, i in r.outcomes[:r.n_outcomes] {
			if o.check == check && o.outcome == outcome {
				lp = &r.paths[i + 1]
			}
		}
		if lp == nil {
			return {}, .Invalid_Argument
		}
	}
	path := &sys.preview.path
	path^ = {replay = true, n = lp.n}
	for i in 0 ..< lp.n {
		path.steps[i].index = lp.indices[i]
	}
	was := sys.dice
	sys.dice = .Path
	use := use_ability(sys, r.caster, r.ability, {entities = r.targets[:r.n_targets], place = r.place}, ..r.args[:r.n_args])
	sys.dice = was
	return use, use.err
}

// MARK: forced draws

@(private="package")
Path_Step :: struct {
	index:  u32, // the value chosen, 0 ..< count
	count:  u32,
	chance: f64,
}

@(private="package")
Draw_Path :: struct {
	steps:      [MAX_PATH_DRAWS]Path_Step,
	n:          int,  // steps known: the prefix the next run follows
	pos:        int,  // the next draw of this run
	sampling:   bool, // new draws are random (recorded)
	replay:     bool, // preview_commit: follow the steps; past them, the first value
	too_big:    bool, // this leaf cannot be enumerated
	unrecorded: bool, // a sample drew past MAX_PATH_DRAWS
}

@(private="package")
Pool_Chances :: struct {
	dice:    Dice,
	chances: [MAX_POOL_SUPPORT]f64, // total count + i
}

@(private="package")
Leaf_Outcome :: struct {
	check:   Check_Id,
	outcome: u32,
}

// The first outcome of each check in a leaf.
@(private="package")
leaf_outcome :: proc(sys: ^System, check: Check_Id, outcome: u32) {
	p := &sys.preview
	for lo in p.leaf_outcomes[:p.n_leaf_outcomes] {
		if lo.check == check {
			return
		}
	}
	if p.n_leaf_outcomes < MAX_LEAF_OUTCOMES {
		p.leaf_outcomes[p.n_leaf_outcomes] = {check, outcome}
		p.n_leaf_outcomes += 1
	}
}

// The step of the next draw, which has `count` values; nil past MAX_PATH_DRAWS. `fresh`: no
// earlier leaf chose it (enumeration starts at value 0; sampling draws it).
@(private="file")
next_step :: proc(sys: ^System, count: int) -> (s: ^Path_Step, fresh: bool) {
	p := &sys.preview.path
	if p.pos >= MAX_PATH_DRAWS {
		if !p.sampling {
			p.too_big = true
		}
		p.unrecorded = true
		p.pos += 1
		return nil, true
	}
	s = &p.steps[p.pos]
	fresh = p.pos >= p.n
	if fresh {
		s.index = 0
		p.n = p.pos + 1
	}
	s.count = u32(count)
	if s.index >= s.count {
		s.index = 0
	}
	p.pos += 1
	return s, fresh && p.sampling
}

@(private="package")
path_roll :: proc(sys: ^System, d: Dice) -> i64 {
	if d.count < 1 || d.sides < 1 {
		return 0
	}
	if v, replayed := tape_replay(sys); replayed {
		return v
	}
	lo, hi := i64(d.count), i64(d.count) * i64(d.sides)
	v := lo
	if hi > lo {
		support := hi - lo + 1
		chances, known := pool_chances(sys, d)
		s, sample := next_step(sys, int(min(support, i64(max(u32)))))
		switch {
		case s == nil || sample:
			v = rng_sum_dice(&sys.rng, lo, i64(d.sides))
			if s != nil {
				s.index = u32(v - lo)
				s.chance = known ? chances[s.index] : 0
			}
		case !known:
			sys.preview.path.too_big = true
			v = lo + i64(s.index)
		case:
			v = lo + i64(s.index)
			s.chance = chances[s.index]
		}
	}
	tape_record(sys, v)
	if sys.check_depth > 0 {
		if d.count == 1 {
			log_push(sys, {kind = .Draw, aux = u16(Draw_Kind.Die), old = i64(d.sides), new = v})
		} else {
			log_push(sys, {kind = .Draw, aux = u16(Draw_Kind.Pool), old = i64(d.count) << 32 | i64(d.sides), new = v})
		}
	}
	return v
}

@(private="package")
path_range :: proc(sys: ^System, lo, hi: i64) -> i64 {
	if v, replayed := tape_replay(sys); replayed {
		return v
	}
	v := lo
	if hi > lo {
		support := hi - lo + 1
		s, sample := next_step(sys, int(min(support, i64(max(u32)))))
		switch {
		case s == nil || sample:
			v = rng_range(&sys.rng, lo, hi)
			if s != nil {
				s.index = u32(min(v - lo, i64(max(u32))))
			}
		case support > MAX_RANGE_SUPPORT:
			sys.preview.path.too_big = true
			v = lo + i64(s.index)
		case:
			v = lo + i64(s.index)
			s.chance = 1 / f64(support)
		}
	}
	tape_record(sys, v)
	if sys.check_depth > 0 {
		log_push(sys, {kind = .Draw, aux = u16(Draw_Kind.Range), old = hi - lo, new = v})
	}
	return v
}

// chance(p): value 0 is true (chance p), 1 false. p of 0 or 1 draws nothing.
@(private="package")
path_chance :: proc(sys: ^System, p: Number) -> bool {
	if v, replayed := tape_replay(sys); replayed {
		return v != 0
	}
	threshold := clamp(p.i, 0, 65536)
	result := threshold > 0
	if threshold > 0 && threshold < 65536 {
		s, sample := next_step(sys, 2)
		switch {
		case s == nil || sample:
			result = rng_range(&sys.rng, 0, 65535) < threshold
			if s != nil {
				s.index = result ? 0 : 1
			}
		case:
			result = s.index == 0
			s.chance = result ? f64(threshold) / 65536 : f64(65536 - threshold) / 65536
		}
	}
	tape_record(sys, i64(result))
	if sys.check_depth > 0 {
		log_push(sys, {kind = .Draw, aux = u16(Draw_Kind.Chance), old = threshold, new = i64(result)})
	}
	return result
}

// pick(w...): the values are the options of positive weight, in order.
@(private="package")
path_pick :: proc(sys: ^System, weights: []Value) -> i64 {
	if v, replayed := tape_replay(sys); replayed {
		return v
	}
	total: i64
	options := 0
	only: i64
	for w, i in weights {
		if w.num.i > 0 {
			total += w.num.i
			options += 1
			only = i64(i + 1)
		}
	}
	pick := only // none (0) or the only option
	if options > 1 {
		s, sample := next_step(sys, options)
		k := -1 // the chosen option among those of positive weight
		if s == nil || sample {
			x := rng_range(&sys.rng, 0, total - 1)
			acc: i64
			for w in weights {
				if w.num.i > 0 {
					k += 1
					acc += w.num.i
					if acc > x {
						break
					}
				}
			}
			if s != nil {
				s.index = u32(k)
			}
		} else {
			k = int(s.index)
		}
		seen := -1
		for w, i in weights {
			if w.num.i > 0 {
				seen += 1
				if seen == k {
					pick = i64(i + 1)
					if s != nil && !(sample) {
						s.chance = f64(w.num.i) / f64(total)
					}
					break
				}
			}
		}
	}
	tape_record(sys, pick)
	if sys.check_depth > 0 {
		log_push(sys, {kind = .Draw, aux = u16(Draw_Kind.Pick), old = i64(len(weights)), new = pick})
	}
	return pick
}

/*
The chance of each total of pool `d` (index i: total count + i), cached. False when it has more
than MAX_POOL_SUPPORT totals. One die at a time: the distribution of k + 1 dice is the
distribution of k convolved with a uniform 1..sides, a sliding window sum.
*/
@(private="file")
pool_chances :: proc(sys: ^System, d: Dice) -> ([]f64, bool) {
	support := int(d.count) * (int(d.sides) - 1) + 1
	if support > MAX_POOL_SUPPORT || support <= 0 {
		return nil, false
	}
	p := &sys.preview
	for &c in p.pools {
		if c.dice == d {
			return c.chances[:support], true
		}
	}
	c := &p.pools[p.pool_next]
	p.pool_next = (p.pool_next + 1) % POOL_CACHE
	c.dice = d
	cur := c.chances[:]
	tmp := p.pool_scratch[:]
	s := int(d.sides)
	inv := 1 / f64(s)
	cur[0] = 1 // no dice: total 0, certain
	n := 1     // totals so far: k dice have k(s-1)+1, from k to ks
	for _ in 0 ..< d.count {
		m := n + s - 1
		window: f64
		for j in 0 ..< m {
			if j < n {
				window += cur[j]
			}
			if j - s >= 0 && j - s < n {
				window -= cur[j - s]
			}
			tmp[j] = window * inv
		}
		copy(cur[:m], tmp[:m])
		n = m
	}
	return c.chances[:support], true
}

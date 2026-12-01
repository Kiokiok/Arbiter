/*
writ_gen: well-formed random content, deterministic from a seed.

	writ_gen <seed> <count> <dir>    writes <dir>/gen/module.writ and the content files

About `count` definitions in the testbeds' mix: pipelines, attributes (base and derived),
resources and families, tag and cue trees, areas, consts and formulas, events, checks, effects,
statuses and passives (modifiers, live modifiers, anchors, listeners, reactions, hooks),
abilities of every target kind (measures, sight kinds, cover, expressions), templates and turn
rules. Everything it writes compiles: names are planned first, and references that could form
a cycle only point to earlier declarations of their kind.

`generate` is used by the fuzzer, the tests, the load-time bench and the compiler memory
measurement. With `natives`, abilities also call `@gen_bump(n: Number) -> Number` (pure), which
the caller registers.
*/
package writ_gen

import "core:fmt"
import "core:strings"

Options :: struct {
	module:  string, // default "gen"
	natives: bool,
}

File :: struct {
	path, text: string,
}

// The planned names of each kind.
@(private="file")
Plan :: struct {
	consts, formulas, pipelines, attributes, derived, resources, families, tags, cues, areas: int,
	events, checks, effects, statuses, passives, abilities, templates: int,
}

@(private="file")
Gen :: struct {
	rng:  u64,
	plan: Plan,
	opts: Options,
	b:    strings.Builder,
	// per tag root: its child names (paths `tgK.child`)
	tag_children: [dynamic][dynamic]string,
	area_params:  [dynamic][]string,
	check_two:    [dynamic]bool, // two participants
	self_abilities: [dynamic]int, // abilities targeting `self`, usable from later ones' resolve
}

// splitmix64: the same sequence on every platform and compiler version.
@(private="file")
next :: proc(g: ^Gen) -> u64 {
	g.rng += 0x9E3779B97F4A7C15
	z := g.rng
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

@(private="file")
below :: proc(g: ^Gen, n: int) -> int {
	return n <= 0 ? 0 : int(next(g) % u64(n))
}

@(private="file")
chance :: proc(g: ^Gen, percent: int) -> bool {
	return below(g, 100) < percent
}

@(private="file")
w :: proc(g: ^Gen, format: string, args: ..any) {
	fmt.sbprintf(&g.b, format, ..args)
}

generate :: proc(seed: u64, count: int, opts: Options = {}, allocator := context.allocator) -> []File {
	context.allocator = allocator
	g := Gen{rng = seed, opts = opts}
	if g.opts.module == "" {
		g.opts.module = "gen"
	}
	n := max(count, 40)
	scale :: proc(n, per_thousand: int, at_least: int) -> int {
		return max(n * per_thousand / 1000, at_least)
	}
	g.plan = Plan{
		consts     = scale(n, 70, 2),
		formulas   = scale(n, 90, 2),
		pipelines  = scale(n, 3, 1),
		// Entities have at most 127 attributes and 63 resource slots by default: the world stays
		// within them, whatever the count (content grows in abilities and statuses, not stats).
		attributes = min(scale(n, 25, 3), 90),
		derived    = min(scale(n, 10, 1), 20),
		resources  = min(scale(n, 15, 2), 30),
		families   = min(scale(n, 3, 1), 5), // at most 5 members each
		tags       = min(scale(n, 10, 2), 60),
		cues       = scale(n, 4, 1),
		areas      = scale(n, 2, 1),
		events     = scale(n, 30, 1),
		checks     = scale(n, 20, 1),
		effects    = scale(n, 150, 2),
		statuses   = scale(n, 190, 2),
		passives   = scale(n, 40, 1),
		abilities  = scale(n, 260, 2),
		templates  = scale(n, 60, 1),
	}
	files := make([dynamic]File)
	append(&files, File{fmt.aprintf("%s/module.writ", g.opts.module), fmt.aprintf("module %s\n", g.opts.module)})
	section :: proc(g: ^Gen, files: ^[dynamic]File, name: string, body: proc(g: ^Gen)) {
		g.b = strings.builder_make()
		body(g)
		append(files, File{fmt.aprintf("%s/%s.writ", g.opts.module, name), strings.to_string(g.b)})
	}
	section(&g, &files, "world", gen_world)
	section(&g, &files, "values", gen_values)
	section(&g, &files, "events", gen_events)
	section(&g, &files, "effects", gen_effects)
	section(&g, &files, "statuses", gen_statuses)
	section(&g, &files, "abilities", gen_abilities)
	section(&g, &files, "templates", gen_templates)
	return files[:]
}

// MARK: world

// The areas' values, by area (cycled): the game's board says what they mean.
@(private="file", rodata)
AREAS := [?][]string{{"radius"}, {"length", "angle"}, {"length", "width"}, {}}

@(private="file")
gen_world :: proc(g: ^Gen) {
	p := g.plan
	for i in 0 ..< p.pipelines {
		w(g, "P%d :: pipeline {{\n    flat: sum\n    percent: sum\n    best: max\n    result = (base + flat + best) * (100 + percent) / 100\n}}\n", i)
	}
	for i in 0 ..< p.attributes {
		w(g, "a%d :: attribute {{ pipeline = P%d, base = %d, min = 0, max = %d }}\n", i, below(g, p.pipelines), 1 + below(g, 15), 50 + below(g, 100))
	}
	// Derived attributes read base attributes only: no cycles.
	for i in 0 ..< p.derived {
		w(g, "der%d :: attribute {{ pipeline = P%d, derived = (self.a%d + self.a%d) / 2 }}\n", i, below(g, p.pipelines), below(g, p.attributes), below(g, p.attributes))
	}
	for i in 0 ..< p.resources {
		if chance(g, 50) {
			w(g, "r%d :: resource {{ max = %d }}\n", i, 5 + below(g, 30))
		} else {
			w(g, "r%d :: resource {{ max = self.a%d + %d }}\n", i, below(g, p.attributes), 2 + below(g, 10))
		}
	}
	for i in 0 ..< p.families {
		w(g, "fam%d :: resource[1..%d] {{ max = index + %d }}\n", i, 2 + below(g, 4), below(g, 3))
	}
	WORDS := [?]string{"fire", "cold", "stun", "holy", "dark", "small", "large", "beast", "undead", "fey", "shock", "acid"}
	for i in 0 ..< p.tags {
		kids := make([dynamic]string)
		k := 2 + below(g, 4)
		w(g, "tg%d :: tag {{ ", i)
		for j in 0 ..< k {
			name := fmt.aprintf("%s%d", WORDS[(i + j) % len(WORDS)], j)
			append(&kids, name)
			w(g, j == 0 ? "%s" : ", %s", name)
		}
		w(g, " }}\n")
		append(&g.tag_children, kids)
	}
	for i in 0 ..< p.cues {
		w(g, "fx%d :: cue {{ hit, loop {{ start, end }} }}\n", i)
	}
	for i in 0 ..< p.areas {
		params := AREAS[i % len(AREAS)]
		append(&g.area_params, params)
		w(g, "Area%d :: area", i)
		if len(params) > 0 {
			w(g, "(%s)", strings.join(params, ", "))
		}
		w(g, "\n")
	}
	w(g, "Turn_Started :: event(entity: Entity)\nTurn_Ended :: event(entity: Entity)\nRound_Ended :: event()\nGame_Time :: clock\n")
	w(g, "Order :: check<who>() -> (total) {{\n    total := who.a0 + range(0, 3)\n    #Rolled\n}}\n")
}

// MARK: values

@(private="file")
gen_values :: proc(g: ^Gen) {
	p := g.plan
	for i in 0 ..< p.consts {
		if i < 2 || chance(g, 40) {
			w(g, "C%d :: const %d\n", i, below(g, 20))
		} else {
			w(g, "C%d :: const C%d %s C%d\n", i, below(g, i), chance(g, 50) ? "+" : "*", below(g, i))
		}
	}
	for i in 0 ..< p.formulas {
		switch below(g, 3) {
		case 0:  w(g, "F%d :: formula roll(%dd%d) + C%d\n", i, 1 + below(g, 3), 4 + 2 * below(g, 5), below(g, p.consts))
		case 1:  w(g, "F%d :: formula max(C%d, %d) - min(C%d, 2)\n", i, below(g, p.consts), below(g, 9), below(g, p.consts))
		case:
			if i == 0 {
				w(g, "F%d :: formula C0 + 1\n", i)
			} else {
				w(g, "F%d :: formula F%d + range(0, %d)\n", i, below(g, i), 1 + below(g, 5))
			}
		}
	}
}

// MARK: events and checks

@(private="file")
gen_events :: proc(g: ^Gen) {
	p := g.plan
	for i in 0 ..< p.events {
		w(g, "Ev%d :: event(target: Entity, source: Entity) [amount]\n", i)
	}
	for i in 0 ..< p.checks {
		two := chance(g, 50)
		append(&g.check_two, two)
		w(g, "Chk%d :: check<a%s>(dc) [bonus] -> (total) {{\n", i, two ? ", b?" : "")
		w(g, "    total := d20 + bonus + a.a%d / 5\n", below(g, p.attributes))
		w(g, "    #Great [total >= dc + 5]\n    #Pass [total >= dc]\n    #Fail\n}}\n")
	}
}

// MARK: expressions

// A Number in an effect or listener: `t` an Entity in scope, `n` a Number in scope ("" if none).
@(private="file")
num :: proc(g: ^Gen, t, n: string, depth := 0) -> string {
	p := g.plan
	k := below(g, depth > 1 ? 5 : 9)
	switch k {
	case 0: return fmt.aprintf("%d", below(g, 10))
	case 1: return fmt.aprintf("C%d", below(g, p.consts))
	case 2: return n != "" ? n : "1"
	case 3: return fmt.aprintf("%s.a%d", t, below(g, p.attributes))
	case 4: return fmt.aprintf("%s.r%d", t, below(g, p.resources))
	case 5: return fmt.aprintf("roll(1d%d)", 4 + 2 * below(g, 4))
	case 6: return fmt.aprintf("F%d", below(g, p.formulas))
	case 7: return fmt.aprintf("(%s %s %s)", num(g, t, n, depth + 1), chance(g, 50) ? "+" : "-", num(g, t, n, depth + 1))
	case:   return fmt.aprintf("max(%s, %s)", num(g, t, n, depth + 1), num(g, t, n, depth + 1))
	}
}

@(private="file")
cond :: proc(g: ^Gen, t, n: string) -> string {
	p := g.plan
	switch below(g, 5) {
	case 0: return fmt.aprintf("%s > %d", num(g, t, n), below(g, 8))
	case 1: return fmt.aprintf("has_tag(%s, %s)", t, tag_path(g))
	case 2: return fmt.aprintf("has_status(%s, %s)", t, status_name(g, below(g, p.statuses + p.passives)))
	case 3: return fmt.aprintf("%s.r%d > 0", t, below(g, p.resources))
	case:   return fmt.aprintf("%s <= %s", num(g, t, n), num(g, t, n))
	}
}

@(private="file")
tag_path :: proc(g: ^Gen) -> string {
	i := below(g, len(g.tag_children))
	kids := g.tag_children[i]
	return fmt.aprintf("tg%d.%s", i, kids[below(g, len(kids))])
}

@(private="file")
status_name :: proc(g: ^Gen, i: int) -> string {
	p := g.plan
	return i < p.statuses ? fmt.aprintf("S%d", i) : fmt.aprintf("Pas%d", i - p.statuses)
}

// MARK: statements

// Statements changing the world, indented by `ind`; `effects_below`: effects that may be called.
@(private="file")
stmts :: proc(g: ^Gen, t, n: string, ind: string, effects_below: int, count: int, depth := 0) {
	p := g.plan
	for _ in 0 ..< count {
		switch below(g, depth > 0 ? 8 : 12) {
		case 0: w(g, "%smodify(%s.r%d, -%s)\n", ind, t, below(g, p.resources), num(g, t, n))
		case 1: w(g, "%smodify(%s.r%d, %d)\n", ind, t, below(g, p.resources), 1 + below(g, 3))
		case 2: w(g, "%sset_base(%s.a%d, %s)\n", ind, t, below(g, p.attributes), num(g, t, n))
		case 3: w(g, "%sapply_status(%s, %s, %s)\n", ind, t, status_name(g, below(g, p.statuses)), t)
		case 4: w(g, "%sremove_status(%s, %s)\n", ind, t, status_name(g, below(g, p.statuses)))
		case 5: w(g, "%s%s(%s, %s)\n", ind, chance(g, 50) ? "add_tag" : "remove_tag", t, tag_path(g))
		case 6: w(g, "%scue(%s, fx%d.hit)\n", ind, t, below(g, p.cues))
		case 7:
			if effects_below > 0 {
				w(g, "%seff%d(%s, %s)\n", ind, below(g, effects_below), t, num(g, t, n))
			} else {
				w(g, "%smodify(%s.r%d, -1)\n", ind, t, below(g, p.resources))
			}
		case 8:
			w(g, "%semit Ev%d(%s, %s) [%s] {{\n", ind, below(g, p.events), t, t, num(g, t, n))
			w(g, "%s    modify(%s.r%d, -ev.amount)\n%s}}\n", ind, t, below(g, p.resources), ind)
		case 9:
			c := below(g, p.checks)
			who := g.check_two[c] && chance(g, 50) ? fmt.aprintf("%s, %s", t, t) : t
			w(g, "%sChk%d<%s>(%s) {{\n", ind, c, who, num(g, t, n))
			w(g, "%s#Great:\n", ind)
			stmts(g, t, n, strings.concatenate({ind, "    "}), effects_below, 1, depth + 1)
			w(g, "%s#Fail:\n", ind)
			stmts(g, t, n, strings.concatenate({ind, "    "}), effects_below, 1, depth + 1)
			w(g, "%s}}\n", ind)
		case 10:
			w(g, "%sif %s {{\n", ind, cond(g, t, n))
			stmts(g, t, n, strings.concatenate({ind, "    "}), effects_below, 1 + below(g, 2), depth + 1)
			w(g, "%s}} else {{\n", ind)
			stmts(g, t, n, strings.concatenate({ind, "    "}), effects_below, 1, depth + 1)
			w(g, "%s}}\n", ind)
		case:
			w(g, "%sfor i in 1 ..= %d {{\n", ind, 1 + below(g, 3))
			w(g, "%s    modify(%s.r%d, -i)\n%s}}\n", ind, t, below(g, p.resources), ind)
		}
	}
}

// MARK: effects

@(private="file")
gen_effects :: proc(g: ^Gen) {
	for i in 0 ..< g.plan.effects {
		w(g, "eff%d :: effect(t: Entity, n: Number) {{\n", i)
		stmts(g, "t", "n", "    ", i, 1 + below(g, 3))
		w(g, "}}\n")
	}
}

// MARK: statuses

@(private="file")
gen_statuses :: proc(g: ^Gen) {
	p := g.plan
	for i in 0 ..< p.statuses + p.passives {
		passive := i >= p.statuses
		w(g, "%s :: %s {{\n", status_name(g, i), passive ? "passive" : "status")
		if !passive {
			switch below(g, 5) {
			case 0: w(g, "    duration = %d per Turn_Ended(owner)\n", 1 + below(g, 4))
			case 1: w(g, "    duration = %d per Round_Ended\n", 1 + below(g, 4))
			case 2: w(g, "    duration = 1 + stacks per Turn_Started(owner)\n")
			case 3: w(g, "    duration = %d.5 of Game_Time\n", below(g, 4))
			}
			switch below(g, 5) {
			case 0: w(g, "    stacking = .Stack\n    max_stacks = %d\n", 2 + below(g, 3))
			case 1: w(g, "    stacking = .Extend\n")
			case 2: w(g, "    stacking = .Replace\n")
			case 3: w(g, "    stacking = .Replace_If_Stronger\n    power = source.a%d\n    instances = .Shared\n", below(g, p.attributes))
			}
			if i > 0 && chance(g, 8) {
				w(g, "    ends_with = source.S%d\n", below(g, i)) // anchors point down: no cycles
			}
			if chance(g, 20) {
				w(g, "    cue = fx%d.loop\n", below(g, p.cues))
			}
		}
		if chance(g, 50) {
			w(g, "    tags {{ %s }}\n", tag_path(g))
		}
		if chance(g, 60) {
			w(g, "    modifiers {{ a%d.flat = %d", below(g, p.attributes), 1 + below(g, 3))
			if chance(g, 30) {
				w(g, ", der%d.percent = 10 * stacks", below(g, p.derived))
			}
			w(g, " }}\n")
		}
		if chance(g, 15) {
			// A live modifier reads a lower attribute than it changes: no cycles.
			hi := 1 + below(g, p.attributes - 1)
			w(g, "    live_modifiers {{ a%d.flat = $a%d / 4 }}\n", hi, below(g, hi))
		}
		if chance(g, 20) {
			w(g, "    abilities {{ Ab%d }}\n", below(g, p.abilities))
		}
		hooks := below(g, 3)
		for _ in 0 ..< hooks {
			switch below(g, 6) {
			case 0:
				if chance(g, 25) {
					w(g, "    every %d of Game_Time {{\n", 1 + below(g, 3))
				} else {
					w(g, "    on after Turn_Started when [ev.entity == owner] {{\n")
				}
				stmts(g, "owner", "", "        ", p.effects, 1)
				w(g, "    }}\n")
			case 1:
				w(g, "    on after Turn_Ended when [ev.entity == owner] {{\n")
				stmts(g, "owner", "", "        ", p.effects, 1)
				w(g, "    }}\n")
			case 2:
				w(g, "    on before Ev%d when [ev.target == owner] {{\n        ev.amount = max(ev.amount - %d, 0)\n    }}\n", below(g, p.events), 1 + below(g, 2))
			case 3:
				w(g, "    on after Ev%d when [ev.target == owner && ev.amount > 0] {{\n", below(g, p.events))
				stmts(g, "owner", "ev.amount", "        ", p.effects, 1)
				w(g, "    }}\n")
			case 4:
				w(g, "    react before Ev%d when [ev.target == owner && ev.amount > 0] {{\n        cost {{ r%d = 1 }}\n        ev.amount = floor(ev.amount / 2)\n    }}\n",
					below(g, p.events), below(g, p.resources))
			case:
				w(g, "    on after Status_Applied when [ev.target == owner] {{\n        modify($r%d, 1)\n    }}\n", below(g, p.resources))
			}
		}
		w(g, "}}\n")
	}
}

// MARK: abilities

@(private="file")
gen_abilities :: proc(g: ^Gen) {
	p := g.plan
	for i in 0 ..< p.abilities {
		w(g, "Ab%d :: ability {{\n", i)
		if chance(g, 70) {
			w(g, "    cost {{ r%d = %d", below(g, p.resources), 1 + below(g, 2))
			if chance(g, 20) {
				w(g, ", fam%d[1] = 1", below(g, p.families))
			}
			w(g, " }}\n")
		}
		if chance(g, 40) {
			w(g, "    tags {{ %s }}\n", tag_path(g))
		}
		if chance(g, 20) {
			w(g, "    ai {{ threat = %d }}\n", 1 + below(g, 3))
		}
		sight := ""
		switch below(g, 4) {
		case 0: sight = ", sight = false"
		case 1: sight = fmt.aprintf(", sight = %s", tag_path(g))
		}
		measure := chance(g, 25) ? fmt.aprintf(", measure = %s", tag_path(g)) : ""
		range := chance(g, 30) ? fmt.aprintf("%d + $a%d / 4", 2 + below(g, 6), below(g, p.attributes)) : fmt.aprintf("%d", 1 + below(g, 12))
		body_target := "target"
		switch below(g, 6) {
		case 0:
			w(g, "    target = self\n")
			body_target = "caster"
			append(&g.self_abilities, i)
		case 1:
			w(g, "    target = single(range = %s%s%s)\n    filter = target != caster\n", range, measure, sight)
		case 2:
			w(g, "    target = multi(count = %d, range = %s%s)\n    filter = target != caster\n", 2 + below(g, 3), range, measure)
		case 3:
			w(g, "    target = place(range = %s%s%s)\n    filter = place != place_of(caster)\n", range, measure, sight)
			body_target = "caster"
		case:
			a := below(g, p.areas)
			w(g, "    target = Area%d(", a)
			for name in g.area_params[a] {
				w(g, "%s = %d, ", name, 1 + below(g, 4))
			}
			w(g, "range = %s%s", range, chance(g, 30) ? ", cover = true" : "")
			w(g, ")\n")
			body_target = ""
		}
		w(g, "    resolve {{\n")
		if body_target == "" {
			w(g, "        for t in targets {{\n")
			stmts(g, "t", "", "            ", p.effects, 1 + below(g, 2))
			w(g, "        }}\n")
		} else {
			stmts(g, body_target, "", "        ", p.effects, 1 + below(g, 3))
		}
		if g.opts.natives && chance(g, 20) {
			w(g, "        modify(caster.r%d, @gen_bump(%d))\n", below(g, p.resources), below(g, 3))
		}
		// An earlier `self` ability (not this one): uses point down, so they cannot form a cycle.
		earlier := len(g.self_abilities)
		if earlier > 0 && g.self_abilities[earlier - 1] == i {
			earlier -= 1
		}
		if earlier > 0 && chance(g, 10) {
			w(g, "        Ab%d<caster>()\n", g.self_abilities[below(g, earlier)])
		}
		w(g, "    }}\n}}\n")
	}
}

// MARK: templates

@(private="file")
gen_templates :: proc(g: ^Gen) {
	p := g.plan
	for i in 0 ..< p.templates {
		w(g, "tpl%d :: template {{\n", i)
		w(g, "    tags {{ %s }}\n", tag_path(g))
		w(g, "    attributes {{ a%d = %d }}\n", below(g, p.attributes), 5 + below(g, 20))
		w(g, "    resources {{ r%d = %d }}\n", below(g, p.resources), 3 + below(g, 5))
		if chance(g, 60) {
			w(g, "    statuses {{ Pas%d }}\n", below(g, p.passives))
		}
		k := 1 + below(g, 4)
		w(g, "    abilities {{ ")
		seen := make(map[int]bool, context.temp_allocator)
		first := true
		for _ in 0 ..< k {
			a := below(g, p.abilities)
			if a in seen {
				continue
			}
			seen[a] = true
			w(g, first ? "Ab%d" : ", Ab%d", a)
			first = false
		}
		w(g, " }}\n}}\n")
	}
}

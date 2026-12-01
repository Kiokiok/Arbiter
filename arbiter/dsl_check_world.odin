#+vet unused shadowing style explicit-allocators
package arbiter

import "core:strings"

/*
Checks the declarations that describe the game world: tags, pipelines, attributes, resources
and templates. Expressions inside them go through `check_expr` with a Scope that decides which
names exist. The results are kept in the compiler's info tables (index 0 = none), whose
indices become the runtime ids: attribute info `i` is `Attribute_Id(i)`.
*/

MAX_BUCKETS :: 16

@(private="package")
Bucket_Info :: struct {
	name: string,
	op:   Bucket_Op,
	span: Span,
}

@(private="package")
Pipeline_Info :: struct {
	decl:    Decl_Id,
	buckets: []Bucket_Info,
	result:  Expr_Id,
}

@(private="package")
Attribute_Info :: struct {
	decl:         Decl_Id,
	pipeline:     u32, // index in c.pipelines
	storage:      Storage_Kind,
	rounding:     Rounding,
	default_base: i32, // in storage form
	derived:      Expr_Id,
	min, max:     Expr_Id,
	deps:         [dynamic]u32, // attributes read directly through `self.<name>` (decl ids)
	// Filled by analyze_attribute_dependencies (attribute indices):
	deps_closure:        []u32, // everything this attribute reads, directly or not, in evaluation order
	dependents_closure:  []u32, // everything that must be recomputed when this attribute changes
	resource_dependents: [dynamic]u32, // resources whose max must be re-clamped when it changes
	topo_rank:           int,
}

@(private="package")
Resource_Info :: struct {
	decl:      Decl_Id,
	member:    i64,  // family index (`spell_slot[3]` → 3)
	is_family: bool,
	min:       i32,
	max:       Expr_Id, // 0: unbounded. Shared by every member of a family.
	deps:      [dynamic]u32, // attribute decl ids read by `max`
}

@(private="package")
Tag_Info :: struct {
	path:   string, // `damage.fire`
	parent: u32,    // index in c.tags; 0 for a root
	decl:   Decl_Id,
}

@(private="package")
Template_Value :: struct {
	target: u32, // attribute or resource index
	value:  i32, // attribute: storage form; resource: whole number
}

@(private="package")
Template_Info :: struct {
	decl:       Decl_Id,
	attributes: [dynamic]Template_Value,
	tags:       [dynamic]u32,
	resources:  [dynamic]Template_Value,
	statuses:   [dynamic]u32,
	abilities:  [dynamic]u32,
}

// MARK: names inside scopes

@(private="package")
resolve_local :: proc(c: ^Compiler, s: ^Scope, name: string) -> (kind: Local_Kind, index: u8, ok: bool) {
	switch s.kind {
	case .Pipeline:
		if name == "base" {
			return .Base, 0, true
		}
		for b, i in c.pipelines[s.pipeline].buckets {
			if b.name == name {
				return .Bucket, u8(i), true
			}
		}
	case .Resource:
		if s.family && name == "index" {
			return .Index, 0, true
		}
	case .Global, .Attribute:
	}
	if s.visible != nil {
		for i := len(s.visible) - 1; i >= 0; i -= 1 {
			v := s.visible[i]
			if s.vars[v].name == name {
				return .Var, v, true
			}
		}
	}
	return .None, 0, false
}

@(private="package")
report_not_a_value :: proc(c: ^Compiler, span: Span, target: Decl_Id, s: ^Scope) {
	d := c.decls[target]
	if d.kind == .Attribute {
		if s.kind == .Attribute || s.kind == .Resource {
			report(c, .Not_Available, span, "'%s' is an attribute: read it as 'self.%s'", d.name, d.name)
		} else {
			report(c, .Not_Available, span, "'%s' is an attribute and belongs to an entity: it cannot be read here", d.name)
		}
		return
	}
	report(c, .Wrong_Kind, span, "'%s' is %s, not a value", d.name, with_article(DECL_KIND_NAME[d.kind]))
}

@(private="package")
report_unknown_member :: proc(c: ^Compiler, span: Span, name: string, module: u16) {
	best, dist := closest_decl(c, name, module, {.Attribute})
	if dist <= max(1, len(name) / 3) {
		report(c, .Unknown_Name, span, "unknown attribute '%s'; did you mean '%s'?", name, best)
	} else {
		report(c, .Unknown_Name, span, "unknown attribute '%s'", name)
	}
}

@(private="package")
closest_decl :: proc(c: ^Compiler, name: string, module: u16, kinds: bit_set[Decl_Kind]) -> (best: string, best_dist: int) {
	// Compared without the module: `Burning` finds `testbed_d20::Burning`, which is suggested in full.
	plain := name
	if at := strings.last_index(name, "::"); at >= 0 {
		plain = name[at + 2:]
	}
	best_dist = max(int)
	for i in 1 ..< len(c.decls) {
		d := c.decls[i]
		if !(d.kind in kinds) {
			continue
		}
		visible := d.home == module
		for dep in c.modules[module].deps {
			visible ||= d.home == dep
		}
		if !visible {
			continue
		}
		dist := strings.levenshtein_distance(plain, d.name, c.alloc)
		if dist < best_dist {
			best, best_dist = d.name, dist
			if d.home != module {
				best = strings.concatenate({c.modules[d.home].name, "::", d.name}, c.alloc)
			}
		}
	}
	return
}

@(private="package")
with_article :: proc(word: string) -> string {
	switch word[0] {
	case 'a', 'e', 'i', 'o', 'u': return word == "attribute" ? "an attribute" : word
	}
	switch word {
	case "const":     return "a const"
	case "formula":   return "a formula"
	case "pipeline":  return "a pipeline"
	case "resource":  return "a resource"
	case "tag":       return "a tag"
	case "template":  return "a template"
	}
	return word
}

// MARK: tags

@(private="package")
check_tag :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	root := add_tag_info(c, id, d.name, 0, d.name_span)
	c.decls[id].index = root
	if root != 0 {
		add_tag_children(c, id, d.block, d.name, root)
	}
	c.decls[id].state = .Resolved
}

@(private="file")
add_tag_children :: proc(c: ^Compiler, id: Decl_Id, items: []Block_Item, parent_path: string, parent: u32) {
	for item in items {
		if (item.kind != .Bare && item.kind != .Section) || len(item.path) != 1 {
			report(c, .Invalid_Value, item.span, "%s", "a tag lists child tag names, e.g. 'damage :: tag { fire, cold }'")
			continue
		}
		path := strings.concatenate({parent_path, ".", item.path[0]}, c.alloc)
		child := add_tag_info(c, id, path, parent, item.span)
		if child != 0 && item.kind == .Section {
			add_tag_children(c, id, item.children, path, child)
		}
	}
}

@(private="file")
add_tag_info :: proc(c: ^Compiler, id: Decl_Id, path: string, parent: u32, span: Span) -> u32 {
	module := c.decls[id].home // a tree belongs to its home module, even when extended
	if _, exists := c.modules[module].tags[path]; exists {
		report(c, .Duplicate_Field, span, "tag '%s' is declared twice", path)
		return 0
	}
	if len(c.tags) >= MAX_TAGS {
		report(c, .Too_Many_Definitions, span, "too many tags (at most %d; raise ARBITER_MAX_TAGS)", MAX_TAGS - 1)
		return 0
	}
	index := u32(len(c.tags))
	append(&c.tags, Tag_Info{path = path, parent = parent, decl = id})
	c.modules[module].tags[path] = index
	return index
}

// MARK: cues

/*
`fx :: cue { damage, fire { cast, hit, loop } }` declares the cue names `fx`, `fx.damage`,
`fx.fire`, `fx.fire.cast`, ... They only name presentation events (VFX, audio, UI) for the game:
they have their own table, cost nothing per entity, and are separate from tags.
*/
@(private="package")
Cue_Info :: struct {
	path: string, // `fx.fire.hit`
	decl: Decl_Id,
}

@(private="package")
check_cue_decl :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	root := add_cue_info(c, id, d.name, d.name_span)
	c.decls[id].index = root
	if root != 0 {
		add_cue_children(c, id, d.block, d.name)
	}
	c.decls[id].state = .Resolved
}

@(private="file")
add_cue_children :: proc(c: ^Compiler, id: Decl_Id, items: []Block_Item, parent_path: string) {
	for item in items {
		if (item.kind != .Bare && item.kind != .Section) || len(item.path) != 1 {
			report(c, .Invalid_Value, item.span, "%s", "a cue lists cue names, e.g. 'fx :: cue { hit, fire { cast, loop } }'")
			continue
		}
		path := strings.concatenate({parent_path, ".", item.path[0]}, c.alloc)
		if add_cue_info(c, id, path, item.span) != 0 && item.kind == .Section {
			add_cue_children(c, id, item.children, path)
		}
	}
}

@(private="file")
add_cue_info :: proc(c: ^Compiler, id: Decl_Id, path: string, span: Span) -> u32 {
	module := c.decls[id].home // a tree belongs to its home module, even when extended
	if _, exists := c.modules[module].cues[path]; exists {
		report(c, .Duplicate_Field, span, "cue '%s' is declared twice", path)
		return 0
	}
	if len(c.cues) >= int(max(u16)) {
		report(c, .Too_Many_Definitions, span, "too many cue names (at most %d)", int(max(u16)) - 1)
		return 0
	}
	index := u32(len(c.cues))
	append(&c.cues, Cue_Info{path = path, decl = id})
	c.modules[module].cues[path] = index
	return index
}

// MARK: pipelines

@(private="package")
check_pipeline :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	info := Pipeline_Info{decl = id}
	buckets := make([dynamic]Bucket_Info, 0, 4, c.alloc)
	has_result := false

	for item in d.block {
		name := item.path[0]
		switch {
		case item.kind == .Typed && len(item.path) == 1:
			op, ok := bucket_op_from_name(item.type_name)
			if !ok {
				report(c, .Invalid_Value, item.type_span, "unknown bucket kind '%s' (expected sum, product, max, min or last)", item.type_name)
				continue
			}
			if name == "base" || name == "result" {
				report(c, .Invalid_Value, item.span, "'%s' is reserved in a pipeline and cannot name a bucket", name)
				continue
			}
			if bucket_index(buckets[:], name) >= 0 {
				report(c, .Duplicate_Field, item.span, "bucket '%s' is declared twice", name)
				continue
			}
			if len(buckets) >= MAX_BUCKETS {
				report(c, .Too_Many_Definitions, item.span, "a pipeline has at most %d buckets", MAX_BUCKETS)
				continue
			}
			append(&buckets, Bucket_Info{name = name, op = op, span = item.span})
		case item.kind == .Field && len(item.path) == 1 && name == "result" && item.index == 0:
			if has_result {
				report(c, .Duplicate_Field, item.span, "'result' is set twice")
				continue
			}
			has_result = true
			info.result = item.value
		case item.kind == .Field:
			report(c, .Unknown_Field, item.span, "unknown pipeline field '%s' (a pipeline has buckets 'name: kind' and one 'result = ...')", name)
		case:
			report(c, .Invalid_Value, item.span, "expected a bucket ('flat: sum') or 'result = ...'")
		}
	}
	info.buckets = buckets[:]
	if !has_result {
		report(c, .Missing_Field, d.name_span, "pipeline '%s' has no 'result = ...'", d.name)
	}

	index := u32(len(c.pipelines))
	append(&c.pipelines, info)
	c.decls[id].index = index

	if has_result {
		scope := Scope{module = d.module, kind = .Pipeline, pipeline = index}
		result := info.result
		type, random := check_expr(c, &result, &scope)
		c.pipelines[index].result = result
		expect_stable_number(c, result, type, random, "a pipeline's result")
	}
	c.decls[id].state = .Resolved
}

@(private="file")
bucket_op_from_name :: proc "contextless" (name: string) -> (Bucket_Op, bool) {
	switch name {
	case "sum":     return .Sum, true
	case "product": return .Product, true
	case "max":     return .Max, true
	case "min":     return .Min, true
	case "last":    return .Last, true
	}
	return .Sum, false
}

@(private="file")
bucket_index :: proc(buckets: []Bucket_Info, name: string) -> int {
	for b, i in buckets {
		if b.name == name {
			return i
		}
	}
	return -1
}

// MARK: attributes

@(private="file")
ATTRIBUTE_FIELDS := [?]string{"pipeline", "base", "derived", "min", "max", "precision", "rounding"}

@(private="package")
check_attribute :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	if len(c.attributes) >= MAX_ATTRIBUTES {
		report(c, .Too_Many_Definitions, d.name_span, "too many attributes (at most %d; raise ARBITER_MAX_ATTRIBUTES)", MAX_ATTRIBUTES - 1)
		return
	}
	index := u32(len(c.attributes))
	append(&c.attributes, Attribute_Info{decl = id, deps = make([dynamic]u32, 0, 4, c.alloc),
		resource_dependents = make([dynamic]u32, 0, 2, c.alloc)})
	c.decls[id].index = index

	fields := collect_fields(c, d.block, ATTRIBUTE_FIELDS[:], "attribute")
	info := &c.attributes[index]

	// pipeline: mandatory, no default.
	if item, ok := fields["pipeline"]; ok {
		info.pipeline = resolve_decl_field(c, item, d.module, .Pipeline)
	} else {
		report(c, .Missing_Field, d.name_span, "attribute '%s' has no pipeline: add 'pipeline = <Name>'", d.name)
	}

	base := Number{}
	_, has_base := fields["base"]
	if item, ok := fields["base"]; ok {
		if v, folded := fold_field(c, item, d.module, "an attribute's base"); folded {
			base = v.num
		}
	}

	scope := Scope{module = d.module, kind = .Attribute, attr_deps = &info.deps}
	if item, ok := fields["derived"]; ok {
		if has_base {
			report(c, .Invalid_Value, item.span, "attribute '%s' sets both 'base' and 'derived': a derived attribute has no stored base", d.name)
		}
		info.derived = check_stable_field(c, item, &scope, "a derived attribute")
	}
	if item, ok := fields["min"]; ok {
		info.min = check_stable_field(c, item, &scope, "an attribute's min")
	}
	if item, ok := fields["max"]; ok {
		info.max = check_stable_field(c, item, &scope, "an attribute's max")
	}

	// Storage: explicit precision, otherwise fractional if a decimal shows up in base, min or max.
	info.storage = .Integral
	if item, ok := fields["precision"]; ok {
		switch enum_field(c, item, {"Integral", "Fractional"}) {
		case 1: info.storage = .Integral
		case 2: info.storage = .Fractional
		}
	} else if base.i & 0xFFFF != 0 || has_fractional_literal(c, info.min) || has_fractional_literal(c, info.max) {
		info.storage = .Fractional
	}
	info.rounding = .Floor
	if item, ok := fields["rounding"]; ok {
		switch enum_field(c, item, {"Floor", "Ceil", "Nearest"}) {
		case 1: info.rounding = .Floor
		case 2: info.rounding = .Ceil
		case 3: info.rounding = .Nearest
		}
	}
	info.default_base, _ = to_storage(base, info.storage, info.rounding)
	c.decls[id].state = .Resolved
}

@(private="file")
has_fractional_literal :: proc(c: ^Compiler, id: Expr_Id) -> bool {
	if id == 0 {
		return false
	}
	e := c.exprs[id]
	if e.kind == .Literal && e.type == .Number && e.value.num.i & 0xFFFF != 0 {
		return true
	}
	for a in e.args {
		if has_fractional_literal(c, a) {
			return true
		}
	}
	return false
}

// MARK: resources

@(private="file")
RESOURCE_FIELDS := [?]string{"max", "min"}

@(private="package")
check_resource :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	lo, hi := d.family[0], d.family[1]
	is_family := !(lo == 0 && hi == 0)
	if !is_family {
		lo, hi = 0, 0
	}
	if len(c.resources) + int(hi - lo + 1) > MAX_RESOURCES {
		report(c, .Too_Many_Definitions, d.name_span, "too many resources (at most %d; raise ARBITER_MAX_RESOURCES)", MAX_RESOURCES - 1)
		return
	}

	fields := collect_fields(c, d.block, RESOURCE_FIELDS[:], "resource")
	min_value: i32
	if item, ok := fields["min"]; ok {
		if v, folded := fold_field(c, item, d.module, "a resource's min"); folded {
			min_value = i32(clamp(number_floor(v.num), i64(min(i32)), i64(max(i32))))
		}
	}
	deps := make([dynamic]u32, 0, 4, c.alloc)
	max_expr: Expr_Id
	if item, ok := fields["max"]; ok {
		scope := Scope{module = d.module, kind = .Resource, family = is_family, attr_deps = &deps}
		max_expr = check_stable_field(c, item, &scope, "a resource's max")
	}

	c.decls[id].index = u32(len(c.resources))
	for member in lo ..= hi {
		append(&c.resources, Resource_Info{decl = id, member = member, is_family = is_family, min = min_value, max = max_expr, deps = deps})
	}
	c.decls[id].state = .Resolved
}

// The resource index of `name` or `name[member]`; 0 with an error reported if invalid.
@(private="file")
resolve_resource :: proc(c: ^Compiler, item: Block_Item, module: u16) -> u32 {
	target, found, reported := find_member(c, module, item.path[0], item.span)
	if !found || c.decls[target].kind != .Resource || len(item.path) != 1 {
		if !reported {
			report(c, .Unknown_Name, item.span, "unknown resource '%s'", strings.join(item.path, ".", c.alloc))
		}
		return 0
	}
	first := c.decls[target].index
	info := c.resources[first]
	if !info.is_family {
		if item.index != 0 {
			report(c, .Invalid_Value, item.span, "resource '%s' is not a family: it takes no '[index]'", item.path[0])
			return 0
		}
		return first
	}
	if item.index == 0 {
		report(c, .Invalid_Value, item.span, "resource '%s' is a family: pick a member, e.g. '%s[%d]'", item.path[0], item.path[0], info.member)
		return 0
	}
	scope := Scope{module = module}
	index := item.index
	type, random := check_expr(c, &index, &scope)
	if type == .Invalid {
		return 0
	}
	v, ok := fold_checked(c, index, type, random, expr_span(c, index), "a family index")
	if !ok {
		return 0
	}
	n := number_floor(v.num)
	lo := info.member
	hi := c.decls[target].family[1]
	if v.num.i & 0xFFFF != 0 || n < lo || n > hi {
		report(c, .Invalid_Value, expr_span(c, index), "'%s' has members %d to %d", item.path[0], lo, hi)
		return 0
	}
	return first + u32(n - lo)
}

// MARK: templates

@(private="file")
TEMPLATE_SECTIONS := [?]string{"tags", "attributes", "resources", "statuses", "abilities"}

@(private="package")
check_template :: proc(c: ^Compiler, id: Decl_Id) {
	d := c.decls[id]
	if len(c.templates) >= int(max(u16)) {
		report(c, .Too_Many_Definitions, d.name_span, "too many templates (at most %d)", int(max(u16)) - 1)
		return
	}
	info := Template_Info{
		decl       = id,
		attributes = make([dynamic]Template_Value, 0, 8, c.alloc),
		tags       = make([dynamic]u32, 0, 4, c.alloc),
		resources  = make([dynamic]Template_Value, 0, 4, c.alloc),
		statuses   = make([dynamic]u32, 0, 4, c.alloc),
		abilities  = make([dynamic]u32, 0, 4, c.alloc),
	}
	seen: [len(TEMPLATE_SECTIONS)]bool

	for item in d.block {
		section := -1
		for name, i in TEMPLATE_SECTIONS {
			if item.kind == .Section && len(item.path) == 1 && item.path[0] == name {
				section = i
			}
		}
		if section < 0 {
			report(c, .Unknown_Field, item.span, "unknown template section '%s' (expected %s)",
				strings.join(item.path, ".", c.alloc), "tags { ... }, attributes { ... }, resources { ... }, statuses { ... } or abilities { ... }")
			continue
		}
		if seen[section] {
			report(c, .Duplicate_Field, item.span, "section '%s' appears twice", item.path[0])
			continue
		}
		seen[section] = true

		switch section {
		case 0: // tags { a.b, c }
			for t in item.children {
				if t.kind != .Bare {
					report(c, .Invalid_Value, t.span, "%s", "the tags section lists tags, e.g. 'tags { creature.goblinoid, size.small }'")
					continue
				}
				tag := resolve_tag_path(c, t, item_module(d.module, t))
				if tag == 0 {
					continue
				}
				if contains_u32(info.tags[:], tag) {
					report(c, .Duplicate_Field, t.span, "tag '%s' is listed twice", c.tags[tag].path)
					continue
				}
				append(&info.tags, tag)
			}
		case 1: // attributes { name = value }
			for a in item.children {
				if a.kind != .Field || a.index != 0 || len(a.path) != 1 {
					report(c, .Invalid_Value, a.span, "expected 'attribute = value'")
					continue
				}
				target, found, reported := find_member(c, item_module(d.module, a), a.path[0], a.span)
				if !found || c.decls[target].kind != .Attribute {
					if !reported {
						report(c, .Unknown_Name, a.span, "unknown attribute '%s'", a.path[0])
					}
					continue
				}
				attr := c.decls[target].index
				if c.attributes[attr].derived != 0 {
					report(c, .Invalid_Value, a.span, "attribute '%s' is derived: it cannot be set", a.path[0])
					continue
				}
				if template_has(info.attributes[:], attr) {
					report(c, .Duplicate_Field, a.span, "attribute '%s' is set twice", a.path[0])
					continue
				}
				if v, ok := fold_field(c, a, item_module(d.module, a), "a template value"); ok {
					stored, _ := to_storage(v.num, c.attributes[attr].storage, c.attributes[attr].rounding)
					append(&info.attributes, Template_Value{attr, stored})
				}
			}
		case 2: // resources { name = value, family[i] = value }
			for r in item.children {
				if r.kind != .Field {
					report(c, .Invalid_Value, r.span, "expected 'resource = value'")
					continue
				}
				res := resolve_resource(c, r, item_module(d.module, r))
				if res == 0 {
					continue
				}
				if template_has(info.resources[:], res) {
					report(c, .Duplicate_Field, r.span, "resource '%s' is set twice", strings.join(r.path, ".", c.alloc))
					continue
				}
				if v, ok := fold_field(c, r, item_module(d.module, r), "a template value"); ok {
					append(&info.resources, Template_Value{res, i32(clamp(number_floor(v.num), i64(min(i32)), i64(max(i32))))})
				}
			}
		case 3: // statuses { Darkvision, Rage }
			for st in item.children {
				target, found := c.modules[item_module(d.module, st)].decls[st.path[0]]
				if st.kind != .Bare || len(st.path) != 1 || !found || c.decls[target].kind != .Status {
					name := strings.join(st.path, ".", c.alloc)
					if best, dist := closest_decl(c, name, item_module(d.module, st), {.Status}); dist <= max(1, len(name) / 3) {
						report(c, .Unknown_Name, st.span, "unknown status '%s'; did you mean '%s'?", name, best)
					} else {
						report(c, .Unknown_Name, st.span, "unknown status '%s'", name)
					}
					continue
				}
				append(&info.statuses, c.decls[target].index)
			}
		case 4: // abilities { Attack, Fire_Bolt }
			check_ability_list(c, item.children, item_module(d.module, item), &info.abilities)
		}
	}

	c.decls[id].index = u32(len(c.templates))
	append(&c.templates, info)
	c.decls[id].state = .Resolved
}

@(private="package")
resolve_tag_path :: proc(c: ^Compiler, item: Block_Item, module: u16) -> u32 {
	path := strings.join(item.path, ".", c.alloc)
	if tag, ok := find_tag(c, module, path); ok {
		return tag
	}
	if !strings.contains(path, "::") {
		for dep in c.modules[module].deps {
			if _, theirs := c.modules[dep].tags[path]; theirs {
				report(c, .Unknown_Name, item.span, "unknown tag '%s'; did you mean '%s::%s'?", path, c.modules[dep].name, path)
				return 0
			}
		}
	}
	report(c, .Unknown_Name, item.span, "unknown tag '%s'", path)
	return 0
}

// A tag path as written in `module`: its own (`damage.fire`) or a dependency's, in full
// (`testbed_d20::damage.fire`).
@(private="package")
find_tag :: proc(c: ^Compiler, module: u16, path: string) -> (u32, bool) {
	if at := strings.index(path, "::"); at >= 0 {
		for dep in c.modules[module].deps {
			if c.modules[dep].name == path[:at] {
				tag, ok := c.modules[dep].tags[path[at + 2:]]
				return tag, ok
			}
		}
		return 0, false
	}
	tag, ok := c.modules[module].tags[path]
	return tag, ok
}

@(private="file")
template_has :: proc(values: []Template_Value, target: u32) -> bool {
	for v in values {
		if v.target == target {
			return true
		}
	}
	return false
}

@(private="package")
contains_u32 :: proc(values: []u32, x: u32) -> bool {
	for v in values {
		if v == x {
			return true
		}
	}
	return false
}

// MARK: fields

// Indexes `name = value` items by name, reporting unknown and duplicate fields.
@(private="file")
collect_fields :: proc(c: ^Compiler, items: []Block_Item, known: []string, what: string) -> map[string]Block_Item {
	fields := make(map[string]Block_Item, len(items), c.alloc)
	for item in items {
		if item.kind != .Field || item.index != 0 || len(item.path) != 1 {
			report(c, .Invalid_Value, item.span, "expected 'name = value' in a %s", what)
			continue
		}
		name := item.path[0]
		is_known := false
		for k in known {
			is_known ||= k == name
		}
		if !is_known {
			best, best_dist := "", max(int)
			for k in known {
				dist := strings.levenshtein_distance(name, k, c.alloc)
				if dist < best_dist {
					best, best_dist = k, dist
				}
			}
			if best_dist <= max(1, len(name) / 3) {
				report(c, .Unknown_Field, item.span, "unknown %s field '%s'; did you mean '%s'?", what, name, best)
			} else {
				report(c, .Unknown_Field, item.span, "unknown %s field '%s' (fields: %s)", what, name, strings.join(known, ", ", c.alloc))
			}
			continue
		}
		if name in fields {
			report(c, .Duplicate_Field, item.span, "'%s' is set twice", name)
			continue
		}
		fields[name] = item
	}
	return fields
}

// `pipeline = Stat`: the value must name a declaration of `kind`. Returns its info index.
@(private="file")
resolve_decl_field :: proc(c: ^Compiler, item: Block_Item, module: u16, kind: Decl_Kind) -> u32 {
	e := c.exprs[item.value]
	if e.kind != .Name {
		report(c, .Invalid_Value, expr_span(c, item.value), "'%s' expects the name of a %s", item.path[0], DECL_KIND_NAME[kind])
		return 0
	}
	target, found := c.modules[module].decls[e.name]
	if !found {
		best, dist := closest_decl(c, e.name, module, {kind})
		if dist <= max(1, len(e.name) / 3) {
			report(c, .Unknown_Name, e.span, "unknown %s '%s'; did you mean '%s'?", DECL_KIND_NAME[kind], e.name, best)
		} else {
			report(c, .Unknown_Name, e.span, "unknown %s '%s'", DECL_KIND_NAME[kind], e.name)
		}
		return 0
	}
	if c.decls[target].kind != kind {
		report(c, .Wrong_Kind, e.span, "'%s' is %s, not %s", e.name, with_article(DECL_KIND_NAME[c.decls[target].kind]), with_article(DECL_KIND_NAME[kind]))
		return 0
	}
	return c.decls[target].index
}

// A field that must be one of `names` (`.Fractional`): returns its 1-based position, 0 if invalid.
@(private="file")
enum_field :: proc(c: ^Compiler, item: Block_Item, names: []string) -> int {
	e := c.exprs[item.value]
	if e.kind == .Enum {
		for n, i in names {
			if n == e.name {
				return i + 1
			}
		}
	}
	options := make([dynamic]string, 0, len(names), c.alloc)
	for n in names {
		append(&options, strings.concatenate({".", n}, c.alloc))
	}
	report(c, .Invalid_Value, expr_span(c, item.value), "'%s' must be one of %s", item.path[0], strings.join(options[:], ", ", c.alloc))
	return 0
}

// A field whose value is fixed at load: checked in the global scope, then folded.
@(private="package")
fold_field :: proc(c: ^Compiler, item: Block_Item, module: u16, what: string) -> (Value, bool) {
	scope := Scope{module = module}
	value := item.value
	type, random := check_expr(c, &value, &scope)
	return fold_checked(c, value, type, random, expr_span(c, value), what)
}

@(private="file")
fold_checked :: proc(c: ^Compiler, value: Expr_Id, type: Value_Type, random: bool, span: Span, what: string) -> (Value, bool) {
	if type == .Invalid {
		return {}, false
	}
	if type != .Number {
		report(c, .Type_Mismatch, span, "%s must be a number, found %s", what, type_name(type))
		return {}, false
	}
	if random {
		report(c, .Random_Not_Allowed, span, "%s must be a fixed number: it cannot roll dice or use 'range'", what)
		return {}, false
	}
	return fold_expr(c, value, span)
}

// A field evaluated at runtime (derived, min, max): a stable Number in `scope`.
@(private="file")
check_stable_field :: proc(c: ^Compiler, item: Block_Item, scope: ^Scope, what: string) -> Expr_Id {
	value := item.value
	type, random := check_expr(c, &value, scope)
	if !expect_stable_number(c, value, type, random, what) {
		return 0
	}
	return value
}

@(private="file")
expect_stable_number :: proc(c: ^Compiler, id: Expr_Id, type: Value_Type, random: bool, what: string) -> bool {
	if type == .Invalid {
		return false
	}
	if type != .Number {
		report(c, .Type_Mismatch, expr_span(c, id), "%s must be a number, found %s", what, type_name(type))
		return false
	}
	if random {
		report(c, .Random_Not_Allowed, expr_span(c, id),
			"%s must not be random (no dice or 'range'): it is recomputed whenever it is read", what)
		return false
	}
	return true
}

// MARK: dependencies

/*
Attributes read other attributes of the same entity (`self.x` in derived, min, max). This
computes, per attribute:
- deps_closure: everything it reads, directly or not, in evaluation order (a dependency comes
  before what depends on it), so a read can recompute dirty dependencies first, iteratively;
- dependents_closure: everything to mark dirty when it changes;
- resource_dependents: resources whose max reads it, directly or not.
Cycles are reported with their full path. A plain DFS is used instead of
core:container/topological_sort, which silently ignores self-dependencies (`max = self.x` on x)
and orders by map iteration.
*/
@(private="package")
analyze_attribute_dependencies :: proc(c: ^Compiler) {
	n := len(c.attributes)
	direct := make([][dynamic]u32, n, c.alloc)
	for i in 1 ..< n {
		direct[i] = make([dynamic]u32, 0, len(c.attributes[i].deps), c.alloc)
		for decl in c.attributes[i].deps {
			dep := c.decls[decl].index
			if !contains_u32(direct[i][:], dep) {
				append(&direct[i], dep)
			}
		}
	}

	// Iterative DFS: state 0 = new, 1 = on the stack, 2 = done. Post-order gives the rank.
	state := make([]u8, n, c.alloc)
	in_cycle := make([]bool, n, c.alloc)
	rank := 0
	Frame :: struct { node: u32, next: int }
	stack := make([dynamic]Frame, 0, 16, c.alloc)
	for start in 1 ..< n {
		if state[start] != 0 {
			continue
		}
		append(&stack, Frame{u32(start), 0})
		state[start] = 1
		for len(stack) > 0 {
			top := &stack[len(stack) - 1]
			deps := direct[top.node]
			if top.next < len(deps) {
				dep := deps[top.next]
				top.next += 1
				switch state[dep] {
				case 0:
					state[dep] = 1
					append(&stack, Frame{dep, 0})
				case 1:
					report_attribute_cycle(c, stack[:], dep, in_cycle)
				}
				continue
			}
			state[top.node] = 2
			c.attributes[top.node].topo_rank = rank
			rank += 1
			pop(&stack)
		}
	}
	if c.errors > 0 {
		return
	}

	// Closures, by walking the direct graph from each attribute.
	reach := make([]bool, n, c.alloc)
	for i in 1 ..< n {
		slice_fill(reach, false)
		mark_reachable(direct, u32(i), reach)
		deps := make([dynamic]u32, 0, 4, c.alloc)
		for j in 1 ..< n {
			if reach[j] && j != i {
				append(&deps, u32(j))
			}
		}
		sort_by_rank(c, deps[:])
		c.attributes[i].deps_closure = deps[:]
	}
	dependents := make([][dynamic]u32, n, c.alloc)
	for i in 1 ..< n {
		dependents[i] = make([dynamic]u32, 0, 4, c.alloc)
	}
	for i in 1 ..< n {
		for d in c.attributes[i].deps_closure {
			append(&dependents[d], u32(i))
		}
	}
	for i in 1 ..< n {
		sort_by_rank(c, dependents[i][:])
		c.attributes[i].dependents_closure = dependents[i][:]
	}

	// A resource max that reads `d` changes when `d` or anything `d` reads changes.
	for r in 1 ..< len(c.resources) {
		for decl in c.resources[r].deps {
			d := c.decls[decl].index
			add_resource_dependent(c, d, u32(r))
			for x in c.attributes[d].deps_closure {
				add_resource_dependent(c, x, u32(r))
			}
		}
	}
}

@(private="file")
report_attribute_cycle :: proc(c: ^Compiler, stack: []$F, back_to: u32, in_cycle: []bool) {
	start := 0
	for f, i in stack {
		if f.node == back_to {
			start = i
		}
	}
	// Report each cycle once.
	for f in stack[start:] {
		if in_cycle[f.node] {
			return
		}
	}
	chain := strings.builder_make(c.alloc)
	for f in stack[start:] {
		in_cycle[f.node] = true
		strings.write_string(&chain, c.decls[c.attributes[f.node].decl].name)
		strings.write_string(&chain, " -> ")
	}
	name := c.decls[c.attributes[back_to].decl].name
	strings.write_string(&chain, name)
	report(c, .Declaration_Cycle, c.decls[c.attributes[back_to].decl].name_span,
		"attribute '%s' depends on itself: %s", name, strings.to_string(chain))
}

@(private="file")
mark_reachable :: proc(direct: [][dynamic]u32, from: u32, reach: []bool) {
	for d in direct[from] {
		if !reach[d] {
			reach[d] = true
			mark_reachable(direct, d, reach)
		}
	}
}

@(private="file")
sort_by_rank :: proc(c: ^Compiler, items: []u32) {
	// Insertion sort: lists are short and the attribute count is bounded by MAX_ATTRIBUTES.
	for i in 1 ..< len(items) {
		x := items[i]
		j := i
		for j > 0 && c.attributes[items[j - 1]].topo_rank > c.attributes[x].topo_rank {
			items[j] = items[j - 1]
			j -= 1
		}
		items[j] = x
	}
}

@(private="file")
add_resource_dependent :: proc(c: ^Compiler, attr, resource: u32) {
	if !contains_u32(c.attributes[attr].resource_dependents[:], resource) {
		append(&c.attributes[attr].resource_dependents, resource)
	}
}

@(private="file")
slice_fill :: proc(s: []bool, v: bool) {
	for &x in s {
		x = v
	}
}

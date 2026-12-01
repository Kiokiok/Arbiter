#+vet unused shadowing style explicit-allocators
package arbiter

import "core:slice"
import "core:strings"

/*
Grammar (P2):

	file        = [manifest] { declaration }
	manifest    = "module" IDENT                      (module.writ only)
	declaration = IDENT "::" ( "const" expr
	                         | "formula" (expr | stmt_block)
	                         | "effect" "(" [ param { "," param } ] ")" stmt_block
	                         | "ability" [ "(" [ param { "," param } ] ")" ] block   (`resolve { ... }` inside)
	                         | ("status" | "passive") block
	                         | ("pipeline" | "attribute" | "template") block
	                         | "resource" [ "[" NUMBER ".." NUMBER "]" ] block
	                         | "tag" [ block ]
	                         | "cue" [ block ]               (`cue` is not a keyword: the builtin keeps its name)
	                         | "check" "<" IDENT [ "," IDENT [ "?" ] ] ">" fields [ "->" "(" IDENT { "," IDENT } ")" ] stmt_block )
	                           (`check` is not a keyword either; `->`: the results, locals of the body)
	                         | "event" fields
	fields      = [ "(" names ")" ] [ "[" names "]" ]   (given, then adjustable by listeners; `name` or `name: Type`)

	block = "{" { item ("," | line break) } "}"
	item  = path ( "=" expr | "[" expr "]" "=" expr | ":" IDENT | block | nothing )
	      | ("on" | "react") ["before" | "decided" | "after"] IDENT ["[" expr "]"] ["when" "[" expr "]"] stmt_block   ([priority])
	        (a `react` block may begin with `cost { resource = amount, ... }`)
	path  = NAME { "." NAME }                         (NAME: an identifier or a keyword)

	param      = IDENT ":" ("Entity" | "Number" | "Bool" | "Dice" | "Tag")
	stmt_block = "{" { statement line-break } "}"
	statement  = IDENT ":=" expr | IDENT ("=" | "+=" | "-=") expr
	           | "if" expr stmt_block [ "else" ("if" ... | stmt_block) ]
	           | "switch" expr "{" { "case" [ expr { "," expr } ] ":" { statement } } "}"
	           | "for" IDENT "in" expr ("..=" | "..<") expr stmt_block
	           | "for" IDENT "in" expr stmt_block                     (a list: `for t in targets`)
	           | "return" [ expr ]
	           | "emit" IDENT "(" [ arg { "," arg } ] ")" [ "[" arg { "," arg } "]" ] [ stmt_block ]
	             (arg: expr, or IDENT "=" expr; brackets: the adjustable fields)
	           | IDENT "." IDENT ("=" | "+=" | "-=") expr   (event fields: `ev.amount = ...`)
	           | "#" IDENT [ "[" expr "]" ]                           (check bodies: an outcome)
	           | check_call "{" { "#" IDENT { "," "#" IDENT } ":" { statement } } "}"   (an outcome block)
	           | expr                                 (a call)

	expr    = or [ "?" expr ":" expr ]                (right-associative)
	or      = and { "||" and }
	and     = eq { "&&" eq }
	eq      = rel { ("==" | "!=") rel }
	rel     = sum { ("<" | "<=" | ">" | ">=") sum }
	sum     = product { ("+" | "-") product }
	product = unary { ("*" | "/") unary }
	unary   = ("-" | "!") unary | postfix
	postfix = primary { "." IDENT | "[" expr "]" }    (`self.max_hp`, `target.spell_slot[2]`)
	primary = NUMBER | DICE | "true" | "false" | "self" | "." IDENT | "$" NAME   (`$hp`: `owner.hp`)
	        | "#" IDENT                                (an outcome)
	        | IDENT "<" path [ "," path ] ">" "(" [ expr { "," expr } ] ")" [ "[" arg { "," arg } "]" ]
	          (check_call: participants, given values, then starting values of adjustable ones)
	        | IDENT [ "(" [ arg { "," arg } ] ")" ] | "(" expr ")"   (arg: expr, or IDENT "=" expr)

Line breaks end a declaration: an operator that starts a new line (outside parentheses)
does not continue the previous expression. Break long expressions after an operator.
*/

@(private="file")
Parser :: struct {
	c:           ^Compiler,
	tokens:      []Token,
	pos:         int,
	file:        u16,
	module:      u16,
	paren_depth: int,
	decl_start:  int,  // token index where the current declaration starts
	depth:       int,  // recursion depth of the expression parser
	failed:      bool, // an error was reported in the current declaration
}

@(private="package")
parse_file :: proc(c: ^Compiler, file: u16, module: u16, tokens: []Token, is_manifest: bool) {
	p := Parser{c = c, tokens = tokens, file = file, module = module}

	if is_manifest {
		if !expect(&p, .Module, "the manifest must start with 'module <name>'") {
			return
		}
		name_tok := peek(&p)
		if !expect(&p, .Ident) {
			return
		}
		name := token_text(&p, name_tok)
		want := c.modules[module].name
		if name != want {
			report(c, .Module_Name_Mismatch, name_tok.span, "manifest declares module '%s' but it was loaded as '%s'", name, want)
		}
		end_of_line(&p)
		// `depends other`: one line per dependency, loaded first, its names written `other::X`.
		for {
			tok := peek(&p)
			if tok.kind != .Ident || token_text(&p, tok) != "depends" || p.tokens[p.pos + 1].kind != .Ident {
				break
			}
			advance(&p)
			dep := peek(&p)
			advance(&p)
			append(&c.modules[module].dep_names, Dep_Name{token_text(&p, dep), dep.span})
			end_of_line(&p)
		}
	}

	for peek(&p).kind != .EOF {
		p.failed = false
		p.decl_start = p.pos
		parse_declaration(&p)
		if p.failed {
			synchronize(&p)
		}
	}
}

@(private="file")
parse_declaration :: proc(p: ^Parser) {
	name_tok := peek(p)
	if name_tok.kind == .Ident && name_tok.newline_before {
		if kw := token_text(p, name_tok); kw == "override" || kw == "extend" {
			if _, n := qualified_at(p, p.pos + 1); n == 3 {
				if kw == "override" {
					parse_override(p)
				} else {
					parse_extend(p)
				}
				return
			}
		}
	}
	if name_tok.kind == .Module {
		error_at(p, .Expected_Declaration, name_tok.span, "'module' is only allowed at the start of module.writ")
		return
	}
	if name_tok.kind != .Ident || !name_tok.newline_before {
		error_at(p, .Expected_Declaration, name_tok.span, "expected a declaration such as 'Name :: const ...' or 'Name :: attribute ...', found %s", describe(p, name_tok))
		return
	}
	advance(p)

	d := Decl{module = p.module, home = p.module, name = token_text(p, name_tok), name_span = name_tok.span}
	if !parse_decl_body(p, &d) {
		c := p.c
		c.broken[d.name] = true
		c.broken[strings.concatenate({c.modules[p.module].name, "::", d.name}, c.alloc)] = true
		return
	}

	c := p.c
	decls := &c.modules[p.module].decls
	for dep in c.modules[p.module].deps {
		if prev, theirs := c.modules[dep].decls[d.name]; theirs && c.decls[prev].home == dep {
			report(c, .Duplicate_Declaration, name_tok.span, "'%s' is declared by module '%s': override it ('override %s::%s :: ...') or choose another name",
				d.name, c.modules[dep].name, c.modules[dep].name, d.name)
			return
		}
	}
	if prev, exists := decls[d.name]; exists {
		if c.decls[prev].module != p.module {
			report(c, .Duplicate_Declaration, name_tok.span, "'%s' is declared by the library (module %s): choose another name",
				d.name, c.modules[c.decls[prev].module].name)
		} else {
			report(c, .Duplicate_Declaration, name_tok.span, "'%s' is already declared in module '%s' (at %s)",
				d.name, c.modules[p.module].name, span_location(c, c.decls[prev].name_span))
		}
		return
	}
	id := Decl_Id(len(c.decls))
	region_append(&c.decls, d)
	decls[d.name] = id
	if d.kind == .Attribute || d.kind == .Resource {
		c.modules[p.module].members[d.name] = id // an entity field: plain after `.` and `$`
	}
}

// `override dep::X :: kind { ... }`: replaces a dependency's declaration, which keeps its name
// and stable id. Same kind; effects, checks, abilities and events keep their interface. The
// later module wins.
@(private="file")
parse_override :: proc(p: ^Parser) {
	kw := peek(p)
	advance(p)
	target, n := qualified_at(p, p.pos)
	target_span := span_join(peek(p).span, p.tokens[p.pos + n - 1].span)
	for _ in 0 ..< n {
		advance(p)
	}
	c := p.c
	d := Decl{module = p.module, name_span = target_span}
	if !parse_decl_body(p, &d) {
		return
	}
	id, found := c.modules[p.module].decls[target]
	if !found {
		report_unknown_target(p, target, target_span, "override")
		return
	}
	old := c.decls[id]
	if old.kind != d.kind || old.passive != d.passive {
		report(c, .Wrong_Kind, target_span, "'%s' is %s: an override is the same kind of declaration", target, with_article(DECL_KIND_NAME[old.kind]))
		return
	}
	if why := interface_change(old, d); why != "" {
		report(c, .Invalid_Value, target_span, "an override of '%s' keeps its %s (the content that uses it is unchanged)", target, why)
		return
	}
	if old.overridden_by != 0 {
		warn(c, .Overridden_Twice, kw.span, "'%s' is overridden by module '%s' and again here, by '%s': the later one wins",
			target, c.modules[old.overridden_by].name, c.modules[p.module].name)
	}
	d.home = old.home
	d.name = old.name
	d.index = old.index
	d.overridden_by = p.module
	c.decls[id] = d
}

// What an override changed of a declaration's interface ("" if nothing).
@(private="file")
interface_change :: proc(old, new: Decl) -> string {
	same_params :: proc(a, b: []Param, names: bool) -> bool {
		if len(a) != len(b) {
			return false
		}
		for x, i in a {
			if x.type != b[i].type || (names && x.name != b[i].name) {
				return false
			}
		}
		return true
	}
	#partial switch old.kind {
	case .Effect, .Ability:
		if !same_params(old.params, new.params, false) {
			return "parameters"
		}
	case .Event:
		if !same_params(old.params, new.params, true) || !same_params(old.factors, new.factors, true) {
			return "fields"
		}
	case .Check:
		if (old.opponent.name == "") != (new.opponent.name == "") || old.opponent_optional != new.opponent_optional ||
		   !same_params(old.params, new.params, false) || !same_params(old.factors, new.factors, true) {
			return "participants, given and adjustable values"
		}
	}
	return ""
}

// `extend dep::X { ... }`: adds to a dependency's status, passive, template, ability, tag or cue.
// Lists are appended to, named fields replaced; the new items use this module's names.
@(private="file")
parse_extend :: proc(p: ^Parser) {
	advance(p) // extend
	target, n := qualified_at(p, p.pos)
	target_span := span_join(peek(p).span, p.tokens[p.pos + n - 1].span)
	for _ in 0 ..< n {
		advance(p)
	}
	items := parse_block(p)
	if p.failed {
		return
	}
	end_of_line(p)
	c := p.c
	id, found := c.modules[p.module].decls[target]
	if !found {
		report_unknown_target(p, target, target_span, "extend")
		return
	}
	#partial switch c.decls[id].kind {
	case .Status, .Template, .Ability, .Tag, .Cue:
	case:
		report(c, .Wrong_Kind, target_span, "'%s' is %s: only statuses, passives, templates, abilities, tags and cues can be extended (override it instead)",
			target, with_article(DECL_KIND_NAME[c.decls[id].kind]))
		return
	}
	set_scope(items, p.module)
	c.decls[id].block = merge_items(c, c.decls[id].block, items)
}

// Items of an extension use the extending module's names.
@(private="file")
set_scope :: proc(items: []Block_Item, module: u16) {
	for &item in items {
		item.scope = module
		set_scope(item.children, module)
	}
}

// `extend`: fields named again replace the old ones; sections named again get the new items
// (merged the same way); everything else is appended.
@(private="file")
merge_items :: proc(c: ^Compiler, old, new: []Block_Item) -> []Block_Item {
	out := make([dynamic]Block_Item, 0, len(old) + len(new), c.alloc)
	append(&out, ..old)
	same_path :: proc(a, b: []string) -> bool {
		if len(a) != len(b) {
			return false
		}
		for x, i in a {
			if x != b[i] {
				return false
			}
		}
		return true
	}
	next: for item in new {
		#partial switch item.kind {
		case .Field, .Section, .Body:
			for &o in out {
				if o.kind == item.kind && same_path(o.path, item.path) && o.index == 0 && item.index == 0 {
					if item.kind == .Section {
						o.children = merge_items(c, o.children, item.children)
					} else {
						o = item
					}
					continue next
				}
			}
		}
		append(&out, item)
	}
	return out[:]
}

@(private="file")
report_unknown_target :: proc(p: ^Parser, target: string, span: Span, what: string) {
	c := p.c
	module := target[:strings.index(target, "::")]
	for dep in c.modules[p.module].deps {
		if c.modules[dep].name == module {
			report(c, .Unknown_Name, span, "module '%s' declares no '%s' to %s", module, target[len(module) + 2:], what)
			return
		}
	}
	report(c, .Unknown_Name, span, "'%s' is not a dependency of module '%s' (add 'depends %s' to its module.writ)", module, c.modules[p.module].name, module)
}

// `dep::Name` at token `at`: the qualified name and its token count (3), or the plain name (1).
@(private="package")
qualified_at :: proc(p: ^Parser, at: int) -> (name: string, tokens: int) {
	t := p.tokens
	if at + 2 < len(t) && t[at].kind == .Ident && t[at + 1].kind == .Colon_Colon && !t[at + 1].newline_before &&
	   t[at + 2].kind == .Ident && !t[at + 2].newline_before {
		// `Name :: check` / `Name :: cue` starting a line is a declaration, not a name.
		if second := token_text(p, t[at + 2]); !(t[at].newline_before && (second == "check" || second == "cue" || second == "area" || second == "clock")) {
			return strings.concatenate({token_text(p, t[at]), "::", second}, p.c.alloc), 3
		}
	}
	return token_text(p, t[at]), 1
}

// Whether a declaration starts at token `at`: `Name :: kind` or `override` / `extend` with a
// qualified name, at the start of a line. (`dep::effect(x)` in a body is not one.)
@(private="file")
at_declaration :: proc(p: ^Parser, at: int) -> bool {
	t := p.tokens
	tok := t[at]
	if tok.kind == .EOF {
		return true
	}
	if !tok.newline_before || tok.kind != .Ident || at + 2 >= len(t) {
		return false
	}
	if text := token_text(p, tok); text == "override" || text == "extend" {
		if _, n := qualified_at(p, at + 1); n == 3 {
			return true
		}
	}
	if t[at + 1].kind != .Colon_Colon {
		return false
	}
	#partial switch t[at + 2].kind {
	case .Const, .Formula, .Pipeline, .Attribute, .Resource, .Tag, .Template, .Effect, .Ability, .Status, .Passive, .Event:
		return true
	case .Ident: // a kind, or a misspelled one; `dep::name(...)`, `dep::name.x`... are not declarations
		if text := token_text(p, t[at + 2]); text == "check" || text == "cue" || text == "area" || text == "clock" {
			return true
		}
		if at + 3 < len(t) && !t[at + 3].newline_before {
			#partial switch t[at + 3].kind {
			case .Open_Paren, .Lt, .Dot, .Open_Bracket, .Eq, .Plus_Eq, .Minus_Eq, .Colon_Eq:
				return false
			}
		}
		return true
	}
	return false
}

// A declaration after its name: `:: kind`, then what that kind takes, to the end of the line.
@(private="file")
parse_decl_body :: proc(p: ^Parser, d: ^Decl) -> bool {
	if !expect(p, .Colon_Colon) {
		return false
	}
	kind_tok := peek(p)
	#partial switch kind_tok.kind {
	case .Const:     d.kind = .Const
	case .Formula:   d.kind = .Formula
	case .Pipeline:  d.kind = .Pipeline
	case .Attribute: d.kind = .Attribute
	case .Resource:  d.kind = .Resource
	case .Tag:       d.kind = .Tag
	case .Template:  d.kind = .Template
	case .Effect:    d.kind = .Effect
	case .Ability:   d.kind = .Ability
	case .Status:    d.kind = .Status
	case .Passive:   d.kind = .Status; d.passive = true
	case .Event:     d.kind = .Event
	case .Ident:
		switch token_text(p, kind_tok) {
		case "cue":   d.kind = .Cue
		case "check": d.kind = .Check
		case "area":  d.kind = .Area
		case "clock": d.kind = .Clock
		case "turn_rules":
			error_at(p, .Expected_Declaration, kind_tok.span, "%s", "'turn_rules' is gone: the game runs its turns (roll initiative with a check through roll_check, keep the order with set_order, and emit your own turn events)")
			return false
		case:
			error_at(p, .Expected_Declaration, kind_tok.span,
				"expected a declaration kind (const, formula, effect, ability, check, status, passive, event, pipeline, attribute, resource, tag, cue, area, clock, template), found %s", describe(p, kind_tok))
			return false
		}
	case:
		error_at(p, .Expected_Declaration, kind_tok.span,
			"expected a declaration kind (const, formula, effect, ability, check, status, passive, event, pipeline, attribute, resource, tag, cue, area, clock, template), found %s", describe(p, kind_tok))
		return false
	}
	advance(p)

	switch d.kind {
	case .Const:
		d.expr = parse_expr(p)
	case .Formula:
		if peek(p).kind == .Open_Brace && !ends_expression(p, peek(p)) {
			d.has_body = true
			d.body = parse_stmt_block(p)
		} else {
			d.expr = parse_expr(p)
		}
	case .Effect:
		d.params = parse_params(p)
		if !p.failed {
			d.body = parse_stmt_block(p)
		}
	case .Check:
		if peek(p).kind == .Open_Paren {
			error_at(p, .Expected_Token, peek(p).span, "%s", "a check names who is involved first: 'Attack_Roll :: check<attacker, defender?>(bonus) [advantage]'")
			return false
		}
		parse_participants(p, d)
		if !p.failed {
			d.params, d.factors = parse_field_lists(p)
		}
		results: Stmt
		if arrow := peek(p); !p.failed && arrow.kind == .Arrow && !arrow.newline_before {
			advance(p)
			names := parse_typed_names(p, .Open_Paren, .Close_Paren)
			fields := make([]Field_Init, len(names), p.c.alloc)
			for n, i in names {
				fields[i] = {name = n.name, span = n.span}
			}
			results = Stmt{kind = .Results, span = span_join(arrow.span, p.tokens[p.pos - 1].span), fields = fields}
		}
		if !p.failed {
			d.body = parse_stmt_block(p)
		}
		if !p.failed && results.kind == .Results {
			d.body = with_results(p, d.body, results)
		}
	case .Ability:
		if peek(p).kind == .Open_Paren {
			d.params = parse_params(p)
		}
		if !p.failed {
			d.block = parse_block(p)
		}
	case .Resource:
		if peek(p).kind == .Open_Bracket && !ends_expression(p, peek(p)) {
			d.family = parse_family_range(p)
		}
		d.block = parse_block(p)
	case .Pipeline, .Attribute, .Template, .Status:
		d.block = parse_block(p)
	case .Clock: // `Game_Time :: clock`: nothing more
	case .Area:
		// `Cone :: area(length, angle)`: names only (numbers); `Row :: area` takes none.
		if t := peek(p); t.kind == .Open_Paren && !t.newline_before {
			d.params = parse_typed_names(p, .Open_Paren, .Close_Paren)
		}
	case .Event:
		if t := peek(p); t.kind == .Open_Brace {
			error_at(p, .Expected_Token, t.span, "%s", "event fields: 'Hit :: event(target: Entity) [amount]' (in parentheses: given; in brackets: adjustable by before-listeners)")
			return false
		}
		d.params, d.factors = parse_field_lists(p)
	case .Tag, .Cue:
		if peek(p).kind == .Open_Brace && !ends_expression(p, peek(p)) {
			d.block = parse_block(p)
		}
	}
	if p.failed {
		return false
	}
	end_of_line(p)
	return !p.failed
}

// `(a: Entity, b) [c]`: values given (parentheses) and values listeners may adjust (brackets),
// each `name` or `name: Type` (default Number). Either list may be left out. Line breaks are
// allowed inside them.
@(private="file")
parse_field_lists :: proc(p: ^Parser) -> (given: []Param, adjust: []Param) {
	if t := peek(p); t.kind == .Open_Paren && !t.newline_before {
		given = parse_typed_names(p, .Open_Paren, .Close_Paren)
	}
	if t := peek(p); !p.failed && t.kind == .Open_Bracket && !t.newline_before {
		adjust = parse_typed_names(p, .Open_Bracket, .Close_Bracket)
	}
	return
}

// A check's results (`-> (natural, total)`) are computed by its body: they are taken after the
// body's statements, before its first outcome line.
@(private="file")
with_results :: proc(p: ^Parser, body: []Stmt_Id, results: Stmt) -> []Stmt_Id {
	region_append(&p.c.stmts, results)
	id := Stmt_Id(len(p.c.stmts) - 1)
	at := len(body)
	for sid, i in body {
		if p.c.stmts[sid].kind == .Outcomes {
			at = i
			break
		}
	}
	out := make([dynamic]Stmt_Id, 0, len(body) + 1, p.c.alloc)
	append(&out, ..body[:at])
	append(&out, id)
	append(&out, ..body[at:])
	return out[:]
}

@(private="file")
parse_typed_names :: proc(p: ^Parser, open, close: Token_Kind) -> []Param {
	advance(p)
	p.paren_depth += 1
	defer p.paren_depth -= 1
	out := make([dynamic]Param, 0, 4, p.c.alloc)
	for !p.failed && peek(p).kind != close {
		name := peek(p)
		if !is_name_token(name.kind) {
			error_at(p, .Expected_Token, name.span, "expected a name, found %s", describe(p, name))
			return nil
		}
		advance(p)
		param := Param{name = token_text(p, name), type = .Number, span = name.span, type_span = name.span}
		if peek(p).kind == .Colon {
			advance(p)
			type_tok := peek(p)
			type := value_type_from_name(token_text(p, type_tok))
			if type_tok.kind != .Ident || type == .Invalid {
				if token_text(p, type_tok) == "String" {
					error_at(p, .Invalid_Value, type_tok.span, "%s", "events have no String fields: strings only go to native procedures")
				} else {
					error_at(p, .Invalid_Value, type_tok.span, "unknown type %s (expected Number, Entity, Bool, Tag, Status, Resource or Ability)", describe(p, type_tok))
				}
				return nil
			}
			advance(p)
			param.type = type
			param.type_span = type_tok.span
		}
		append(&out, param)
		if peek(p).kind != .Comma {
			break
		}
		advance(p)
	}
	if !expect(p, close) {
		return nil
	}
	return out[:]
}

@(private="package")
value_type_from_name :: proc(name: string) -> Value_Type {
	switch name {
	case "Number":   return .Number
	case "Entity":   return .Entity
	case "Bool":     return .Bool
	case "Tag":      return .Tag
	case "Status":   return .Status
	case "Resource": return .Resource
	case "Ability":  return .Ability
	case "Place":    return .Place
	}
	return .Invalid
}

// `<attacker, defender?>`: who a check involves.
@(private="file")
parse_participants :: proc(p: ^Parser, d: ^Decl) {
	open := peek(p)
	if open.kind != .Lt {
		error_at(p, .Expected_Token, open.span, "%s", "a check names who is involved: 'Attack_Roll :: check<attacker, defender?>(bonus) [advantage]'")
		return
	}
	advance(p)
	for i in 0 ..< 2 {
		name := peek(p)
		if name.kind != .Ident {
			error_at(p, .Expected_Token, name.span, "expected a participant name, found %s", describe(p, name))
			return
		}
		advance(p)
		param := Param{name = token_text(p, name), type = .Entity, span = name.span, type_span = name.span}
		if i == 0 {
			d.actor = param
		} else {
			d.opponent = param
			if peek(p).kind == .Question {
				advance(p)
				d.opponent_optional = true
			}
		}
		if i == 0 && peek(p).kind == .Comma {
			advance(p)
			continue
		}
		break
	}
	expect(p, .Gt)
}

// `[1..9]`: inclusive whole-number bounds of a resource family.// `[1..9]`: inclusive whole-number bounds of a resource family.
@(private="file")
parse_family_range :: proc(p: ^Parser) -> (bounds: [2]i64) {
	open := peek(p)
	advance(p)
	for i in 0 ..< 2 {
		tok := peek(p)
		if tok.kind != .Number || tok.value.num.i & 0xFFFF != 0 {
			error_at(p, .Expected_Token, tok.span, "expected a whole number in the family range, found %s", describe(p, tok))
			return
		}
		bounds[i] = number_floor(tok.value.num)
		advance(p)
		if i == 0 && !expect(p, .Dot_Dot) {
			return
		}
	}
	close := peek(p)
	if !expect(p, .Close_Bracket) {
		return
	}
	if bounds[0] > bounds[1] || bounds[1] - bounds[0] >= MAX_RESOURCE_FAMILY {
		error_at(p, .Invalid_Value, span_join(open.span, close.span), "a resource family needs 1 to %d members, e.g. [1..9]", MAX_RESOURCE_FAMILY)
	}
	return
}

@(private="package")
MAX_RESOURCE_FAMILY :: 64

@(private="file")
parse_block :: proc(p: ^Parser) -> []Block_Item {
	if !expect(p, .Open_Brace) {
		return nil
	}
	if !enter(p) {
		return nil
	}
	defer p.depth -= 1

	// Expressions inside a block end at line breaks.
	saved_parens := p.paren_depth
	p.paren_depth = 0
	defer p.paren_depth = saved_parens

	// Gathered on a shared stack and copied out at their final length: most blocks hold one or
	// two items.
	c := p.c
	if c.block_items.allocator.procedure == nil {
		c.block_items = make([dynamic]Block_Item, 0, 64, c.alloc)
	}
	base := len(c.block_items)
	defer resize(&c.block_items, base)
	for !p.failed {
		tok := peek(p)
		if tok.kind == .Close_Brace {
			advance(p)
			return slice.clone(c.block_items[base:], c.alloc)
		}
		if at_declaration(p, p.pos) {
			error_after_previous(p, .Expected_Token, "expected '}' to close the block")
			return nil
		}
		item, ok := parse_block_item(p)
		if !ok {
			return nil
		}
		append(&c.block_items, item)

		next := peek(p)
		if next.kind == .Comma {
			advance(p)
		} else if next.kind != .Close_Brace && !next.newline_before {
			error_at(p, .Expected_Token, next.span, "expected ',', a line break or '}', found %s", describe(p, next))
			return nil
		}
	}
	return nil
}

@(private="file")
parse_block_item :: proc(p: ^Parser) -> (item: Block_Item, ok: bool) {
	first := peek(p)
	// `every N of Clock { statements }` (statuses: a periodic effect).
	if first.kind == .Ident && token_text(p, first) == "every" && p.tokens[p.pos + 1].kind != .Eq && p.tokens[p.pos + 1].kind != .Open_Brace {
		advance(p)
		item.kind = .Every
		item.path = make([]string, 1, p.c.alloc)
		item.path[0] = "every"
		item.value = parse_field_value(p)
		if p.failed {
			return {}, false
		}
		// `when [condition]`: the body runs only when it holds (the period goes on regardless).
		if tok := peek(p); tok.kind == .Ident && token_text(p, tok) == "when" {
			advance(p)
			if open := peek(p); open.kind != .Open_Bracket {
				error_at(p, .Expected_Token, open.span, "%s", "a 'when' condition goes in brackets, e.g. 'every 1 of Game_Time when [$hp > 0]'")
				return {}, false
			}
			advance(p)
			p.paren_depth += 1
			item.filter = parse_expr(p)
			p.paren_depth -= 1
			if !expect(p, .Close_Bracket) {
				return {}, false
			}
		}
		item.body = parse_stmt_block(p)
		item.span = span_join(first.span, p.tokens[p.pos - 1].span)
		return item, !p.failed
	}
	// `on [before|after] Name[priority] [when [cond]] { statements }`, `on source_lost { ... }`;
	// `react ...` likewise, with an optional `cost { }` first.
	if first.kind == .Ident && (token_text(p, first) == "on" || token_text(p, first) == "react") && p.tokens[p.pos + 1].kind == .Ident {
		item.reaction = token_text(p, first) == "react"
		advance(p)
		phase_tok := peek(p)
		if text := token_text(p, phase_tok); (text == "before" || text == "after" || text == "decided") && p.tokens[p.pos + 1].kind == .Ident {
			switch text {
			case "before":  item.phase = .Before
			case "decided": item.phase = .Decided
			case:           item.phase = .After
			}
			advance(p)
		}
		name := peek(p)
		if name.kind != .Ident {
			error_at(p, .Expected_Token, name.span, "expected an event name after '%s', found %s", item.reaction ? "react" : "on", describe(p, name))
			return {}, false
		}
		event, n := qualified_at(p, p.pos)
		for _ in 0 ..< n {
			advance(p)
		}
		path := make([]string, 1, p.c.alloc)
		path[0] = event
		item.kind = .Hook
		item.path = path
		item.span = span_join(first.span, p.tokens[p.pos - 1].span)
		// `Damaged[-10]`: the priority, right after the event name.
		if open := peek(p); open.kind == .Open_Bracket && !open.newline_before {
			advance(p)
			p.paren_depth += 1
			item.priority = parse_expr(p)
			p.paren_depth -= 1
			if !expect(p, .Close_Bracket) {
				return {}, false
			}
		}
		for !p.failed {
			tok := peek(p)
			if tok.kind != .Ident || tok.newline_before {
				break
			}
			switch token_text(p, tok) {
			case "priority":
				error_at(p, .Expected_Token, tok.span, "the priority goes in brackets after the event name, e.g. 'on before %s[-10]'", path[0])
				return {}, false
			case "when":
				if item.filter != 0 {
					error_at(p, .Duplicate_Field, tok.span, "'when' is given twice")
					return {}, false
				}
				advance(p)
				open := peek(p)
				if open.kind != .Open_Bracket {
					error_at(p, .Expected_Token, open.span, "%s", "a 'when' condition goes in brackets, e.g. 'when [ev.target == owner]'")
					return {}, false
				}
				advance(p)
				p.paren_depth += 1 // the condition may span lines
				item.filter = parse_expr(p)
				p.paren_depth -= 1
				if !expect(p, .Close_Bracket) {
					return {}, false
				}
				continue
			}
			break
		}
		if p.failed {
			return {}, false
		}
		if item.reaction {
			item.body = parse_stmt_block(p, &item.children)
		} else {
			item.body = parse_stmt_block(p)
		}
		return item, !p.failed
	}

	path := make([dynamic]string, 0, 2, p.c.alloc)
	last := first
	for {
		tok := peek(p)
		if len(path) > 0 && (tok.newline_before || tok.kind == .EOF) {
			error_after_previous(p, .Expected_Token, "expected a name after '.'")
			return {}, false
		}
		if !is_name_token(tok.kind) {
			error_at(p, .Expected_Token, tok.span, "expected a name, found %s", describe(p, tok))
			return {}, false
		}
		segment, n := qualified_at(p, p.pos)
		if len(path) > 0 {
			segment, n = token_text(p, tok), 1
		}
		append(&path, segment)
		last = p.tokens[p.pos + n - 1]
		for _ in 0 ..< n {
			advance(p)
		}
		if peek(p).kind != .Dot {
			break
		}
		advance(p)
	}
	item.path = path[:]
	item.span = span_join(first.span, last.span)

	// `resolve { statements }` (abilities): a statement body, not a block of fields.
	if len(path) == 1 && path[0] == "resolve" && peek(p).kind == .Open_Brace {
		item.kind = .Body
		item.body = parse_stmt_block(p)
		return item, !p.failed
	}

	#partial switch peek(p).kind {
	case .Eq:
		advance(p)
		item.kind = .Field
		item.value = parse_field_value(p)
	case .Open_Bracket:
		advance(p)
		item.kind = .Field
		item.index = parse_expr(p)
		if !expect(p, .Close_Bracket) || !expect(p, .Eq) {
			return {}, false
		}
		item.value = parse_expr(p)
	case .Colon:
		advance(p)
		item.kind = .Typed
		tok := peek(p)
		if !is_name_token(tok.kind) {
			error_at(p, .Expected_Token, tok.span, "expected a name after ':', found %s", describe(p, tok))
			return {}, false
		}
		item.type_name = token_text(p, tok)
		item.type_span = tok.span
		advance(p)
	case .Open_Brace:
		item.kind = .Section
		item.children = parse_block(p)
	case:
		item.kind = .Bare
	}
	return item, !p.failed
}

// Block item names may be keywords: `pipeline = Stat` names the field `pipeline`.
@(private="file")
is_name_token :: proc "contextless" (kind: Token_Kind) -> bool {
	#partial switch kind {
	case .Ident, .Module, .Const, .Formula, .Pipeline, .Attribute, .Resource, .Template, .Tag, .Status, .Effect, .Event, .Ability:
		return true
	}
	return false
}

// MARK: expressions

@(private="file")
parse_expr :: proc(p: ^Parser) -> Expr_Id {
	if !enter(p) {
		return 0
	}
	defer p.depth -= 1

	cond := parse_binary(p, 1)
	tok := peek(p)
	if tok.kind != .Question || ends_expression(p, tok) {
		return cond
	}
	advance(p)
	then_expr := parse_expr(p)
	if !expect(p, .Colon) {
		return 0
	}
	else_expr := parse_expr(p)
	return new_expr(p, .Ternary, span_join(expr_span(p.c, cond), expr_span(p.c, else_expr)), args = {cond, then_expr, else_expr})
}

@(private="file")
binary_precedence :: proc "contextless" (kind: Token_Kind) -> int {
	#partial switch kind {
	// C-family convention: relational binds tighter than equality.
	case .Or_Or:                     return 1
	case .And_And:                   return 2
	case .Eq_Eq, .Not_Eq:            return 3
	case .Lt, .Lt_Eq, .Gt, .Gt_Eq:   return 4
	case .Plus, .Minus:              return 5
	case .Star, .Slash:              return 6
	}
	return 0
}

@(private="file")
parse_binary :: proc(p: ^Parser, min_prec: int) -> Expr_Id {
	lhs := parse_unary(p)
	for !p.failed {
		op := peek(p)
		prec := binary_precedence(op.kind)
		if prec == 0 || prec < min_prec || ends_expression(p, op) {
			break
		}
		advance(p)
		rhs := parse_binary(p, prec + 1)
		lhs = new_expr(p, .Binary, span_join(expr_span(p.c, lhs), expr_span(p.c, rhs)), op = op.kind, args = {lhs, rhs})
	}
	return lhs
}

// A field's value: an expression, or `N per Event[(filter)]` / `N of Clock` (durations: P13),
// kept as a call named `per` or `of` with the count and the unit.
@(private="file")
parse_field_value :: proc(p: ^Parser) -> Expr_Id {
	value := parse_expr(p)
	tok := peek(p)
	if tok.kind != .Ident || tok.newline_before || p.failed {
		return value
	}
	word := token_text(p, tok)
	if word != "per" && word != "of" {
		return value
	}
	advance(p)
	unit := parse_unary(p)
	return new_expr(p, .Call, span_join(expr_span(p.c, value), expr_span(p.c, unit)), name = word, args = {value, unit})
}

@(private="file")
parse_unary :: proc(p: ^Parser) -> Expr_Id {
	tok := peek(p)
	if tok.kind == .Minus || tok.kind == .Not {
		if !enter(p) {
			return 0
		}
		defer p.depth -= 1
		advance(p)
		operand := parse_unary(p)
		return new_expr(p, .Unary, span_join(tok.span, expr_span(p.c, operand)), op = tok.kind, args = {operand})
	}
	return parse_postfix(p)
}

// `Attack_Roll<caster, target>(5)`: participants in angle brackets, then the given values.
@(private="file")
parse_check_call :: proc(p: ^Parser) -> Expr_Id {
	start := peek(p)
	check_name, n := qualified_at(p, p.pos)
	for _ in 0 ..< n {
		advance(p) // the name
	}
	advance(p) // <
	args := make([dynamic]Expr_Id, 2, 6, p.c.alloc) // actor, opponent, then the values
	args[0] = parse_postfix(p)
	if peek(p).kind == .Comma {
		advance(p)
		args[1] = parse_postfix(p)
	}
	if !expect(p, .Gt) || !expect(p, .Open_Paren) {
		return 0
	}
	p.paren_depth += 1
	if peek(p).kind != .Close_Paren {
		for !p.failed {
			append(&args, parse_expr(p))
			if peek(p).kind != .Comma {
				break
			}
			advance(p)
		}
	}
	p.paren_depth -= 1
	close := peek(p)
	if !expect(p, .Close_Paren) {
		return 0
	}
	split := len(args)
	names: []string
	if open := peek(p); open.kind == .Open_Bracket && !open.newline_before {
		inits := parse_arg_list(p, .Open_Bracket, .Close_Bracket)
		if p.failed {
			return 0
		}
		names = make([]string, split + len(inits), p.c.alloc)
		for init, i in inits {
			append(&args, init.expr)
			names[split + i] = init.name
		}
		close = p.tokens[p.pos - 1]
	}
	if split > int(max(u8)) {
		error_at(p, .Wrong_Argument_Count, start.span, "%s", "too many arguments")
		return 0
	}
	id := new_expr(p, .Check, span_join(start.span, close.span), name = check_name, args = args[:])
	p.c.exprs[id].arg_names = add_arg_names(p.c, names)
	p.c.exprs[id].split = u8(split)
	return id
}

@(private="file")
parse_postfix :: proc(p: ^Parser) -> Expr_Id {
	dollar := peek(p).kind == .Dollar
	e := parse_primary(p)
	if dollar && e != 0 {
		e = parse_member_index(p, e) // `$spell_slot[2]`
	}
	for !p.failed {
		dot := peek(p)
		if dot.kind != .Dot || ends_expression(p, dot) {
			break
		}
		advance(p)
		name := peek(p)
		if !is_name_token(name.kind) { // keywords too: `ev.status`
			error_at(p, .Expected_Token, name.span, "expected a name after '.', found %s", describe(p, name))
			return 0
		}
		member, n := qualified_at(p, p.pos) // `target.testbed_d20::hp`
		for _ in 0 ..< n {
			advance(p)
		}
		e = new_expr(p, .Member, span_join(expr_span(p.c, e), p.tokens[p.pos - 1].span), name = member, args = {e})
		e = parse_member_index(p, e)
	}
	return e
}

// An optional `[index]` after a member: a resource family member (`target.spell_slot[2]`).
@(private="file")
parse_member_index :: proc(p: ^Parser, member: Expr_Id) -> Expr_Id {
	open := peek(p)
	if p.failed || open.kind != .Open_Bracket || ends_expression(p, open) {
		return member
	}
	advance(p)
	p.paren_depth += 1
	index := parse_expr(p)
	p.paren_depth -= 1
	close := peek(p)
	if !expect(p, .Close_Bracket) {
		return 0
	}
	return new_expr(p, .Index, span_join(expr_span(p.c, member), close.span), args = {member, index})
}

// MARK: effects and statements

@(private="file")
parse_params :: proc(p: ^Parser) -> []Param {
	if !expect(p, .Open_Paren) {
		return nil
	}
	params := make([dynamic]Param, 0, 4, p.c.alloc)
	if peek(p).kind != .Close_Paren {
		for !p.failed {
			name := peek(p)
			if name.kind != .Ident {
				error_at(p, .Expected_Token, name.span, "expected a parameter name, found %s", describe(p, name))
				return nil
			}
			advance(p)
			if !expect(p, .Colon) {
				return nil
			}
			type_tok := peek(p)
			type: Value_Type
			if type_tok.kind == .Ident {
				switch token_text(p, type_tok) {
				case "Entity": type = .Entity
				case "Number": type = .Number
				case "Bool":   type = .Bool
				case "Dice":   type = .Dice
				case "Tag":    type = .Tag
				case "List":   type = .List
				case "Place":  type = .Place
				}
			}
			if type == .Invalid {
				if token_text(p, type_tok) == "String" {
					error_at(p, .Invalid_Value, type_tok.span, "%s", "effects and abilities cannot take strings: only native procedures do (pass a literal or a const at each call)")
				} else {
					error_at(p, .Invalid_Value, type_tok.span, "unknown parameter type %s (expected Entity, Number, Bool, Dice, Tag, Place or List)", describe(p, type_tok))
				}
				return nil
			}
			advance(p)
			append(&params, Param{name = token_text(p, name), type = type, span = name.span, type_span = type_tok.span})
			if peek(p).kind != .Comma {
				break
			}
			advance(p)
		}
	}
	if !expect(p, .Close_Paren) {
		return nil
	}
	return params[:]
}

@(private="file")
// `cost`: a reaction's body, which may begin with `cost { ... }` (parsed into it).
parse_stmt_block :: proc(p: ^Parser, cost: ^[]Block_Item = nil) -> []Stmt_Id {
	if !expect(p, .Open_Brace) {
		return nil
	}
	if t := peek(p); cost != nil && t.kind == .Ident && token_text(p, t) == "cost" && p.tokens[p.pos + 1].kind == .Open_Brace {
		advance(p)
		cost^ = parse_block(p)
		if p.failed {
			return nil
		}
	}
	if !enter(p) {
		return nil
	}
	defer p.depth -= 1
	saved_parens := p.paren_depth
	p.paren_depth = 0
	defer p.paren_depth = saved_parens

	stmts := make([dynamic]Stmt_Id, 0, 8, p.c.alloc)
	for !p.failed {
		tok := peek(p)
		if tok.kind == .Close_Brace {
			advance(p)
			return stmts[:]
		}
		if starts_declaration(p, tok) {
			error_after_previous(p, .Expected_Token, "expected '}' to close the block")
			return nil
		}
		append(&stmts, parse_statement(p))
		end_statement(p)
	}
	return nil
}

@(private="file")
starts_declaration :: proc(p: ^Parser, tok: Token) -> bool {
	return at_declaration(p, p.pos)
}

// After a statement: a line break or the closing brace.
@(private="file")
end_statement :: proc(p: ^Parser) {
	next := peek(p)
	if !p.failed && next.kind != .Close_Brace && !next.newline_before {
		error_at(p, .Expected_Token, next.span, "expected a line break after the statement, found %s", describe(p, next))
	}
}

@(private="file")
parse_statement :: proc(p: ^Parser) -> Stmt_Id {
	if !enter(p) {
		return 0
	}
	defer p.depth -= 1

	tok := peek(p)
	s := Stmt{span = tok.span}
	#partial switch tok.kind {
	case .Hash:
		parse_outcome_line(p, &s)
	case .If:
		advance(p)
		s.kind = .If
		s.expr = parse_expr(p)
		s.body = parse_stmt_block(p)
		if peek(p).kind == .Else && !p.failed {
			advance(p)
			if peek(p).kind == .If {
				nested := make([]Stmt_Id, 1, p.c.alloc)
				nested[0] = parse_statement(p)
				s.else_body = nested
			} else {
				s.else_body = parse_stmt_block(p)
			}
		}
	case .Switch:
		advance(p)
		s.kind = .Switch
		s.expr = parse_expr(p)
		s.cases = parse_switch_cases(p)
	case .For:
		advance(p)
		s.kind = .For
		name := peek(p)
		if name.kind != .Ident {
			error_at(p, .Expected_Token, name.span, "expected a loop variable name, found %s", describe(p, name))
			return 0
		}
		advance(p)
		s.name = token_text(p, name)
		s.name_span = name.span
		if !expect(p, .In) {
			return 0
		}
		s.expr = parse_expr(p)
		op := peek(p)
		if op.kind == .Open_Brace { // `for t in targets { }`
			s.body = parse_stmt_block(p)
			break
		}
		if op.kind != .Range_Incl && op.kind != .Range_Excl {
			error_at(p, .Expected_Token, op.span, "expected '..=', '..<' or a list to loop over, found %s", describe(p, op))
			return 0
		}
		advance(p)
		s.op = op.kind
		s.expr2 = parse_expr(p)
		s.body = parse_stmt_block(p)
	case .Return:
		advance(p)
		s.kind = .Return
		next := peek(p)
		if next.kind != .Close_Brace && !next.newline_before {
			s.expr = parse_expr(p)
		}
	case .Ident:
		next := p.tokens[p.pos + 1]
		if token_text(p, tok) == "cost" && next.kind == .Open_Brace {
			error_at(p, .Expected_Token, tok.span, "%s", "'cost { }' belongs to a reaction ('react ...'), as its first line")
			return 0
		}
		// `Attack_Roll<caster, target>(5) { #Crit: ... }`: an outcome block.
		if is_check_call(p, p.pos) {
			call := parse_expr(p)
			if body := peek(p); !p.failed && body.kind == .Open_Brace && !body.newline_before {
				s.kind = .Switch
				s.expr = call
				s.cases = parse_outcome_arms(p)
				break
			}
			s.kind = .Expr
			s.expr = call
			break
		}
		if token_text(p, tok) == "emit" && next.kind == .Ident {
			event, n := qualified_at(p, p.pos + 1)
			if after := p.tokens[p.pos + 1 + n]; after.kind == .Open_Brace {
				error_at(p, .Expected_Token, after.span, "event arguments go in parentheses, e.g. 'emit %s(target, 3)'", event)
				return 0
			}
			if p.tokens[p.pos + 1 + n].kind == .Open_Paren {
				parse_emit(p, &s)
				break
			}
		}
		// `ev.amount = ...`: assigning an event field.
		if next.kind == .Dot && p.tokens[p.pos + 2].kind == .Ident {
			#partial switch op := p.tokens[p.pos + 3]; op.kind {
			case .Eq, .Plus_Eq, .Minus_Eq:
				field := p.tokens[p.pos + 2]
				s.kind = .Assign
				s.op = op.kind
				s.name = strings.concatenate({token_text(p, tok), ".", token_text(p, field)}, p.c.alloc)
				s.name_span = span_join(tok.span, field.span)
				for _ in 0 ..< 4 {
					advance(p)
				}
				s.expr = parse_expr(p)
			}
			if s.kind != .Invalid {
				break
			}
		}
		#partial switch next.kind {
		case .Colon_Eq:
			s.kind = .Local
		case .Eq, .Plus_Eq, .Minus_Eq:
			s.kind = .Assign
			s.op = next.kind
		}
		if s.kind != .Invalid {
			s.name = token_text(p, tok)
			s.name_span = tok.span
			advance(p)
			advance(p)
			s.expr = parse_expr(p)
			break
		}
		fallthrough
	case:
		s.kind = .Expr
		s.expr = parse_expr(p)
	}
	if p.failed {
		return 0
	}
	if s.expr != 0 {
		s.span = span_join(s.span, expr_span(p.c, s.expr))
	}
	region_append(&p.c.stmts, s)
	return Stmt_Id(len(p.c.stmts) - 1)
}

// `#Hit [total >= vs]`: an outcome line of a check (the last has no condition).
@(private="file")
parse_outcome_line :: proc(p: ^Parser, s: ^Stmt) {
	advance(p) // #
	name := peek(p)
	if name.kind != .Ident {
		error_at(p, .Expected_Token, name.span, "expected an outcome name after '#', found %s", describe(p, name))
		return
	}
	advance(p)
	s.kind = .Outcomes
	f := Field_Init{name = token_text(p, name), span = name.span}
	if open := peek(p); open.kind == .Open_Bracket && !open.newline_before {
		advance(p)
		p.paren_depth += 1
		f.expr = parse_expr(p)
		p.paren_depth -= 1
		if !expect(p, .Close_Bracket) {
			return
		}
	}
	fields := make([]Field_Init, 1, p.c.alloc)
	fields[0] = f
	s.fields = fields
	s.span = span_join(s.span, p.tokens[p.pos - 1].span)
}

// `{ #Crit: ... #Hit, #Graze: ... }`: the arms of an outcome block (a switch on the outcome).
@(private="file")
parse_outcome_arms :: proc(p: ^Parser) -> []Switch_Case {
	advance(p) // {
	saved_parens := p.paren_depth
	p.paren_depth = 0
	defer p.paren_depth = saved_parens
	cases := make([dynamic]Switch_Case, 0, 4, p.c.alloc)
	for !p.failed {
		tok := peek(p)
		if tok.kind == .Close_Brace {
			advance(p)
			return cases[:]
		}
		if tok.kind != .Hash {
			error_at(p, .Expected_Token, tok.span, "expected an outcome ('#Hit:') or '}', found %s", describe(p, tok))
			return nil
		}
		sc := Switch_Case{span = tok.span}
		values := make([dynamic]Expr_Id, 0, 2, p.c.alloc)
		for !p.failed {
			append(&values, parse_primary(p))
			if peek(p).kind != .Comma {
				break
			}
			advance(p)
		}
		if !expect(p, .Colon) {
			return nil
		}
		sc.values = values[:]
		body := make([dynamic]Stmt_Id, 0, 4, p.c.alloc)
		for !p.failed {
			next := peek(p)
			if next.kind == .Hash || next.kind == .Close_Brace {
				break
			}
			if starts_declaration(p, next) {
				error_after_previous(p, .Expected_Token, "expected '}' to close the outcome block")
				return nil
			}
			append(&body, parse_statement(p))
			end_statement(p)
		}
		sc.body = body[:]
		append(&cases, sc)
	}
	return nil
}

// `Name<a, b>(`: a check call. Participants are simple paths (`caster`, `ev.target`, `$x`), so this
// never mistakes a comparison: `a < b > (c)` is a chained comparison, already refused.
@(private="file")
is_check_call :: proc(p: ^Parser, at: int) -> bool {
	t := p.tokens
	_, n := qualified_at(p, at)
	if t[at].kind != .Ident || t[at + n].kind != .Lt {
		return false
	}
	i := at + n + 1
	for _ in 0 ..< 2 {
		#partial switch t[i].kind {
		case .Dollar: i += 2
		case .Ident, .Self: i += 1
		case: return false
		}
		for t[i].kind == .Dot && is_name_token(t[i + 1].kind) {
			i += 2
		}
		if t[i].kind == .Comma {
			i += 1
			continue
		}
		return t[i].kind == .Gt && t[i + 1].kind == .Open_Paren
	}
	return false
}

// `emit Damaged(t, damage.fire) [3] { body }`: the given fields in parentheses, the adjustable
// ones in brackets; in each, in field order or named (`amount = 3`) after the positional ones.
// The body is optional.
@(private="file")
parse_emit :: proc(p: ^Parser, s: ^Stmt) {
	advance(p) // emit
	name := peek(p)
	event, n := qualified_at(p, p.pos)
	for _ in 0 ..< n {
		advance(p)
	}
	s.kind = .Emit
	s.name = event
	s.name_span = span_join(name.span, p.tokens[p.pos - 1].span)
	fields := make([dynamic]Field_Init, 0, 4, p.c.alloc)
	append(&fields, ..parse_arg_list(p, .Open_Paren, .Close_Paren))
	if open := peek(p); !p.failed && open.kind == .Open_Bracket && !open.newline_before {
		for init in parse_arg_list(p, .Open_Bracket, .Close_Bracket) {
			init := init
			init.adjust = true
			append(&fields, init)
		}
	}
	if p.failed {
		return
	}
	s.fields = fields[:]
	s.span = span_join(s.span, p.tokens[p.pos - 1].span)
	if body := peek(p); !p.failed && body.kind == .Open_Brace && !body.newline_before {
		s.body = parse_stmt_block(p)
		s.span = span_join(s.span, p.tokens[p.pos - 1].span)
	}
}

// `(a, b, name = c)` or `[a, name = c]`: positional arguments, then named ones.
@(private="file")
parse_arg_list :: proc(p: ^Parser, open, close: Token_Kind) -> []Field_Init {
	if !expect(p, open) {
		return nil
	}
	p.paren_depth += 1
	defer p.paren_depth -= 1
	out := make([dynamic]Field_Init, 0, 4, p.c.alloc)
	named := false
	for !p.failed && peek(p).kind != close {
		tok := peek(p)
		init := Field_Init{span = tok.span}
		if tok.kind == .Ident && p.tokens[p.pos + 1].kind == .Eq {
			init.name = token_text(p, tok)
			named = true
			advance(p)
			advance(p)
		} else if named {
			error_at(p, .Expected_Token, tok.span, "%s", "positional arguments come before named ones ('field = value')")
			return nil
		}
		init.expr = parse_expr(p)
		if init.name == "" {
			init.span = expr_span(p.c, init.expr)
		}
		append(&out, init)
		if peek(p).kind != .Comma {
			break
		}
		advance(p)
	}
	if !expect(p, close) {
		return nil
	}
	return out[:]
}

@(private="file")
parse_switch_cases :: proc(p: ^Parser) -> []Switch_Case {
	if !expect(p, .Open_Brace) {
		return nil
	}
	saved_parens := p.paren_depth
	p.paren_depth = 0
	defer p.paren_depth = saved_parens

	cases := make([dynamic]Switch_Case, 0, 4, p.c.alloc)
	for !p.failed {
		tok := peek(p)
		if tok.kind == .Close_Brace {
			advance(p)
			return cases[:]
		}
		if tok.kind != .Case {
			error_at(p, .Expected_Token, tok.span, "expected 'case' or '}' in the switch, found %s", describe(p, tok))
			return nil
		}
		advance(p)
		sc := Switch_Case{span = tok.span}
		values := make([dynamic]Expr_Id, 0, 2, p.c.alloc)
		if peek(p).kind != .Colon {
			for !p.failed {
				append(&values, parse_expr(p))
				if peek(p).kind != .Comma {
					break
				}
				advance(p)
			}
		}
		if !expect(p, .Colon) {
			return nil
		}
		sc.values = values[:]
		body := make([dynamic]Stmt_Id, 0, 4, p.c.alloc)
		for !p.failed {
			next := peek(p)
			if next.kind == .Case || next.kind == .Close_Brace {
				break
			}
			if starts_declaration(p, next) {
				error_after_previous(p, .Expected_Token, "expected '}' to close the switch")
				return nil
			}
			append(&body, parse_statement(p))
			end_statement(p)
		}
		sc.body = body[:]
		append(&cases, sc)
	}
	return nil
}

@(private="file")
parse_primary :: proc(p: ^Parser) -> Expr_Id {
	tok := peek(p)
	#partial switch tok.kind {
	case .Number:
		advance(p)
		return new_expr(p, .Literal, tok.span, value = tok.value, type = .Number)
	case .Dice:
		advance(p)
		return new_expr(p, .Literal, tok.span, value = tok.value, type = .Dice)
	case .String:
		advance(p)
		return new_expr(p, .Literal, tok.span, value = tok.value, type = .String)
	case .True, .False:
		advance(p)
		return new_expr(p, .Literal, tok.span, value = Value{b = tok.kind == .True}, type = .Bool)
	case .Self:
		advance(p)
		return new_expr(p, .Self, tok.span)
	case .Hash:
		// `#Crit`: an outcome; the name follows the `#` directly.
		advance(p)
		name := peek(p)
		if name.kind != .Ident || name.span.offset != tok.span.offset + 1 {
			error_at(p, .Expected_Token, tok.span, "%s", "'#' is followed by an outcome name, e.g. '#Hit'")
			return 0
		}
		advance(p)
		return new_expr(p, .Enum, span_join(tok.span, name.span), op = .Hash, name = token_text(p, name))
	case .At:
		// `@wild_surge(caster, 3)`: a native procedure, called like an effect.
		advance(p)
		name := peek(p)
		if name.kind != .Ident || name.span.offset != tok.span.offset + 1 {
			error_at(p, .Expected_Token, tok.span, "%s", "'@' is followed by the name of a native procedure, e.g. '@wild_surge(caster)'")
			return 0
		}
		if p.tokens[p.pos + 1].kind != .Open_Paren {
			error_at(p, .Expected_Token, name.span, "a native procedure is called with parentheses: '@%s(...)'", token_text(p, name))
			return 0
		}
		call := parse_primary(p) // the name and its arguments, as a call
		if call != 0 {
			p.c.exprs[call].op = .At
			p.c.exprs[call].span = span_join(tok.span, p.c.exprs[call].span)
		}
		return call
	case .Dollar:
		// `$hp` is `owner.hp`: the name must follow the `$` directly.
		advance(p)
		name := peek(p)
		if !is_name_token(name.kind) || name.span.offset != tok.span.offset + 1 {
			error_at(p, .Expected_Token, tok.span, "%s", "'$' is followed by an attribute or resource name, e.g. '$hp' (the owner's hp)")
			return 0
		}
		member, n := qualified_at(p, p.pos)
		for _ in 0 ..< n {
			advance(p)
		}
		owner := new_expr(p, .Name, tok.span, name = "owner", op = .Dollar)
		return new_expr(p, .Member, span_join(tok.span, p.tokens[p.pos - 1].span), name = member, args = {owner})
	case .Dot:
		advance(p)
		name := peek(p)
		if name.kind != .Ident {
			error_at(p, .Expected_Token, name.span, "expected an enum value name after '.', found %s", describe(p, name))
			return 0
		}
		advance(p)
		return new_expr(p, .Enum, span_join(tok.span, name.span), name = token_text(p, name))
	case .Ident:
		qualified, n := qualified_at(p, p.pos)
		if n == 1 && p.tokens[p.pos + 1].kind == .Colon_Colon {
			error_after_previous(p, .Expected_Expression, "expected an expression after %s", describe(p, p.tokens[p.pos - 1]))
			return 0
		}
		if token_text(p, tok) == "check" && p.tokens[p.pos + 1].kind == .Ident && p.tokens[p.pos + 2].kind == .Open_Paren {
			error_at(p, .Expected_Token, tok.span, "a check is called with its participants: '%s<caster, target>(...)'", token_text(p, p.tokens[p.pos + 1]))
			return 0
		}
		if is_check_call(p, p.pos) {
			return parse_check_call(p)
		}
		for _ in 0 ..< n {
			advance(p)
		}
		name := qualified
		name_span := span_join(tok.span, p.tokens[p.pos - 1].span)
		open := peek(p)
		if open.kind != .Open_Paren || ends_expression(p, open) {
			return new_expr(p, .Name, name_span, name = name)
		}
		advance(p)
		p.paren_depth += 1
		args := make([dynamic]Expr_Id, 0, 4, p.c.alloc)
		names: [dynamic]string
		if peek(p).kind != .Close_Paren {
			for !p.failed {
				// `range = 18`: a named argument (target descriptors).
				arg_name := ""
				if t := peek(p); t.kind == .Ident && p.tokens[p.pos + 1].kind == .Eq {
					arg_name = token_text(p, t)
					advance(p)
					advance(p)
				}
				if arg_name != "" && names == nil {
					names = make([dynamic]string, len(args), 4, p.c.alloc)
				}
				if names != nil {
					append(&names, arg_name)
				}
				append(&args, parse_expr(p))
				if peek(p).kind != .Comma {
					break
				}
				advance(p)
			}
		}
		close := peek(p)
		p.paren_depth -= 1
		if !expect(p, .Close_Paren) {
			return 0
		}
		call := new_expr(p, .Call, span_join(tok.span, close.span), name = name, args = args[:])
		if names != nil {
			p.c.exprs[call].arg_names = add_arg_names(p.c, names[:])
		}
		return call
	case .Open_Paren:
		advance(p)
		p.paren_depth += 1
		inner := parse_expr(p)
		p.paren_depth -= 1
		if !expect(p, .Close_Paren) {
			return 0
		}
		return inner
	}
	if tok.newline_before || tok.kind == .EOF {
		error_after_previous(p, .Expected_Expression, "expected an expression after %s", describe(p, p.tokens[p.pos - 1]))
	} else {
		error_at(p, .Expected_Expression, tok.span, "expected an expression, found %s", describe(p, tok))
	}
	return 0
}

// MARK: helpers

@(private="file")
new_expr :: proc(p: ^Parser, kind: Expr_Kind, span: Span, op := Token_Kind.Invalid, value := Value{},
	type := Value_Type.Invalid, name := "", args: []Expr_Id = nil) -> Expr_Id {
	c := p.c
	owned: []Expr_Id
	depth := 0
	if len(args) > 0 {
		owned = make([]Expr_Id, len(args), c.alloc)
		copy(owned, args)
		for a in args {
			depth = max(depth, int(c.exprs[a].depth))
		}
	}
	depth += 1
	if depth > MAX_EXPR_DEPTH {
		too_deep(p, span)
		return 0
	}
	region_append(&c.exprs, Expr{kind = kind, op = op, type = type, span = span, value = value, name = name, depth = u16(depth), args = owned})
	return Expr_Id(len(c.exprs) - 1)
}

// Guards the recursive parse procedures.
@(private="file")
enter :: proc(p: ^Parser) -> bool {
	if p.depth >= MAX_EXPR_DEPTH {
		too_deep(p, peek(p).span)
		return false
	}
	p.depth += 1
	return true
}

@(private="file")
too_deep :: proc(p: ^Parser, span: Span) {
	error_at(p, .Expression_Too_Complex, span, "expression is nested too deeply (more than %d levels): split it into several formulas", MAX_EXPR_DEPTH)
}

@(private="file")
peek :: proc "contextless" (p: ^Parser) -> Token {
	return p.tokens[p.pos]
}

@(private="file")
advance :: proc "contextless" (p: ^Parser) {
	if p.tokens[p.pos].kind != .EOF {
		p.pos += 1
	}
}

@(private="file")
ends_expression :: proc "contextless" (p: ^Parser, tok: Token) -> bool {
	return tok.kind == .EOF || (tok.newline_before && p.paren_depth == 0)
}

@(private="file")
expect :: proc(p: ^Parser, kind: Token_Kind, context_message := "") -> bool {
	tok := peek(p)
	if tok.kind == kind {
		advance(p)
		return true
	}
	switch {
	case context_message != "":
		error_at(p, .Expected_Token, tok.span, "%s", context_message)
	case (tok.newline_before || tok.kind == .EOF) && p.pos > 0:
		error_after_previous(p, .Expected_Token, "expected %s after %s", TOKEN_TEXT[kind], describe(p, p.tokens[p.pos - 1]))
	case:
		error_at(p, .Expected_Token, tok.span, "expected %s, found %s", TOKEN_TEXT[kind], describe(p, tok))
	}
	return false
}

// Reports at the position just after the previous token (e.g. the end of the line).
@(private="file")
error_after_previous :: proc(p: ^Parser, code: Diag_Code, format: string, args: ..any) {
	prev := p.tokens[max(p.pos - 1, 0)].span
	error_at(p, code, Span{prev.file, prev.offset + prev.len, 1}, format, ..args)
}

@(private="file")
end_of_line :: proc(p: ^Parser) {
	tok := peek(p)
	if tok.kind != .EOF && !tok.newline_before {
		error_at(p, .Expected_Token, tok.span, "expected the end of the line, found %s", describe(p, tok))
	}
}

@(private="file")
error_at :: proc(p: ^Parser, code: Diag_Code, span: Span, format: string, args: ..any) {
	if p.failed {
		return // one error per declaration: the rest is usually a consequence
	}
	p.failed = true
	if peek(p).kind == .Invalid {
		return // the lexer already reported this token
	}
	report(p.c, code, span, format, ..args)
}

// Skips to the next line that starts a declaration (`Name ::`) after the failed one.
@(private="file")
synchronize :: proc(p: ^Parser) {
	p.paren_depth = 0
	for {
		tok := peek(p)
		if tok.kind == .EOF {
			return
		}
		if p.pos > p.decl_start && at_declaration(p, p.pos) {
			return
		}
		advance(p)
	}
}

@(private="file")
token_text :: proc(p: ^Parser, tok: Token) -> string {
	src := p.c.files[p.file].text
	return src[tok.span.offset:][:tok.span.len]
}

@(private="file")
describe :: proc(p: ^Parser, tok: Token) -> string {
	#partial switch tok.kind {
	case .Ident, .Number, .Dice:
		return fmt_scratch(p.c, "'%s'", token_text(p, tok))
	}
	return TOKEN_TEXT[tok.kind]
}

@(private="package")
span_join :: proc "contextless" (a, b: Span) -> Span {
	if a.file != b.file || b.offset < a.offset {
		return a
	}
	return Span{a.file, a.offset, b.offset + b.len - a.offset}
}

@(private="package")
expr_span :: proc "contextless" (c: ^Compiler, id: Expr_Id) -> Span {
	return c.exprs[id].span
}

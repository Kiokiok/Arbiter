#+vet unused shadowing style explicit-allocators
package arbiter

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

// Supplied by the game: the library never touches the file system itself.
// Paths are '/'-separated and relative to the content root, e.g. `core/spells/fire.writ`.
File_Provider :: struct {
	user:       rawptr,
	// All `.writ` files of `module`, including the `module.writ` manifest.
	list_files: proc(user: rawptr, module: string, allocator: mem.Allocator) -> (paths: []string, ok: bool),
	read_file:  proc(user: rawptr, path: string, allocator: mem.Allocator) -> (data: []byte, ok: bool),
}

MANIFEST_FILE :: "module.writ"

/*
Compiles `modules` from source and replaces the loaded content.

On failure nothing changes: the previous content stays loaded. Diagnostics are allocated with
`diagnostics_allocator`; free them with `compile_result_destroy`.
All compiler memory is scratch (at most `scratch_reserve` bytes) released before returning;
content that needs more fails with E0404.
*/
load_content :: proc(sys: ^System, files: File_Provider, modules: []string, diagnostics_allocator: mem.Allocator, scratch_reserve := COMPILE_RESERVE) -> Compile_Result {
	if structural_error(sys) != .None || sys.action.depth > 0 || sys.native_depth > 0 {
		return compile_failure("", .Not_Now, "load_content cannot run now (inside a world callback, a preview, an async job or while a decision is pending)", diagnostics_allocator)
	}
	if sys.entity_count > 0 {
		return compile_failure("", .Not_Now, "load_content needs an empty world: destroy or unload the entities first (or save, load the content, then load the save)", diagnostics_allocator)
	}
	assert(files.list_files != nil && files.read_file != nil)

	scratch: Scratch
	if !scratch_init(&scratch, scratch_reserve) {
		return compile_failure("", .Definition_Arena_Full, "could not reserve the compiler's scratch memory", diagnostics_allocator)
	}
	defer scratch_destroy(&scratch)

	c := Compiler{sys = sys, provider = files, scratch = &scratch, alloc = scratch_allocator(&scratch, .Main)}
	compiler_init(&c)

	load_prelude(&c)
	for name in modules {
		load_module(&c, name)
	}
	// Checking runs after syntax errors too, so a module sees all its errors at once; only a
	// load that failed (a module, a manifest or a file missing, a module cycle) stops it.
	if !load_failed(&c) && !scratch.over {
		check_all(&c)
		drop_follow_on_errors(&c)
	}
	if c.errors == 0 && !scratch.over {
		emit_defs(&c)
	}
	if scratch.over {
		report_path(&c, .Definition_Arena_Full, "", "the compiler needs more than %d bytes of scratch memory for this content (load_content's scratch_reserve, by default ARBITER_COMPILE_RESERVE)", scratch_reserve)
	}
	budget_note(&sys.budgets, .Compile_Arena, scratch.peak)

	return Compile_Result{
		ok          = c.errors == 0,
		diagnostics = materialize_diagnostics(&c, diagnostics_allocator),
	}
}

// MARK: compiler state

@(private="package")
Source_File :: struct {
	path:   string,
	text:   string,
	module: u16,
}

@(private="package")
Module :: struct {
	name:    string,
	decls:   map[string]Decl_Id, // its own names, plain; its dependencies', qualified (`dep::X`)
	tags:    map[string]u32, // its own tags, `damage.fire` → index in c.tags
	cues:    map[string]u32, // `fx.fire.hit` → index in c.cues
	members: map[string]Decl_Id, // attributes and resources by plain name, its own and its dependencies' (AMBIGUOUS: several)
	deps:    [dynamic]u16,
	dep_names: [dynamic]Dep_Name, // from the manifest
	loading: bool, // its dependencies are being loaded (a cycle comes back here)
}

@(private="package")
Dep_Name :: struct {
	name: string,
	span: Span,
}

// A plain attribute or resource name that several dependencies declare.
@(private="package")
AMBIGUOUS :: Decl_Id(max(u32))

@(private="package")
Compiler :: struct {
	sys:       ^System,
	provider:  File_Provider,
	scratch:   ^Scratch,      // dsl_scratch.odin
	alloc:     mem.Allocator, // scratch: everything here dies with the compile
	files:     [dynamic]Source_File,
	modules:   [dynamic]Module,
	exprs:     [dynamic]Expr,
	stmts:     [dynamic]Stmt,
	decls:     [dynamic]Decl,
	diags:     [dynamic]Pending_Diag,
	errors:    int, // diagnostics with severity .Error
	resolving: [dynamic]Decl_Id, // declarations being checked, for cycle reports
	calls:     [dynamic]Call_Edge, // effect -> effect calls, for the recursion check
	literals:  [dynamic]u8,        // string literals, each once; the start of `Defs.strings`
	literal_index: map[string]u32, // a literal's offset in `literals`

	check_depth:    int,
	check_too_deep: bool,

	// Checked world declarations; index 0 = none. Indices become runtime ids.
	pipelines:  [dynamic]Pipeline_Info,
	attributes: [dynamic]Attribute_Info,
	resources:  [dynamic]Resource_Info,
	tags:       [dynamic]Tag_Info,
	templates:  [dynamic]Template_Info,
	statuses:   [dynamic]Status_Info,
	events:     [dynamic]Event_Info,
	abilities:  [dynamic]Ability_Info,
	areas:      [dynamic]Decl_Id, // by Area_Id (0: none)
	clocks:     [dynamic]Decl_Id, // by Clock_Id (0: none)
	broken:     map[string]bool,  // declarations that failed to parse (`X`, `module::X`): unknown names they cause are not reported
	cues:       [dynamic]Cue_Info,
	checks:     [dynamic]Check_Info,

	// Const folding reuses one Codegen and the verifier's tables (a fold inside a fold gets
	// its own Codegen).
	tokens:       [dynamic]Token, // the file being parsed (dsl_lexer.odin)
	string_buf:   [dynamic]u8,    // the string literal being lexed
	block_items:  [dynamic]Block_Item, // items of the blocks being parsed, nested blocks above their parent's
	var_pool:     [dynamic][dynamic]Var_Info, // variable lists not in use (vars_take)
	arg_names:    [dynamic][]string, // named call arguments, by Expr.arg_names (0: none)
	frame_state:  [dynamic]u8,          // compute_frames, reused
	frame_stack:  [dynamic]Frame_Visit,
	known_values: [dynamic]Value, // values codegen found known at load (Expr.known)
	fold_limited: bool,
	fold:         Codegen,
	fold_ready:   bool,
	folding:      bool,
	verify_sizes: [3][dynamic]u8, // events, abilities, natives
}

// Bounds the compiler's recursion (expressions plus chains of references) so no content can
// overflow the native stack.
@(private="package")
MAX_COMPILE_RECURSION :: 256



@(private="file")
compiler_init :: proc(c: ^Compiler) {
	c.files = make([dynamic]Source_File, 0, 64, c.alloc)
	c.modules = make([dynamic]Module, 0, 8, c.alloc)
	c.exprs = make([dynamic]Expr, 0, 4096, scratch_allocator(c.scratch, .Exprs))
	c.decls = make([dynamic]Decl, 0, 256, scratch_allocator(c.scratch, .Decls))
	c.diags = make([dynamic]Pending_Diag, 0, 16, c.alloc)
	c.resolving = make([dynamic]Decl_Id, 0, 16, c.alloc)
	c.calls = make([dynamic]Call_Edge, 0, 64, c.alloc)
	c.literals = make([dynamic]u8, 0, 256, c.alloc)
	c.literal_index = make(map[string]u32, 16, c.alloc)
	region_append(&c.exprs, Expr{}) // index 0 = none
	c.stmts = make([dynamic]Stmt, 1, 1024, scratch_allocator(c.scratch, .Stmts))
	region_append(&c.decls, Decl{state = .Resolved})
	c.pipelines = make([dynamic]Pipeline_Info, 1, 16, c.alloc)
	c.attributes = make([dynamic]Attribute_Info, 1, 64, c.alloc)
	c.resources = make([dynamic]Resource_Info, 1, 32, c.alloc)
	c.tags = make([dynamic]Tag_Info, 1, 64, c.alloc)
	c.templates = make([dynamic]Template_Info, 1, 64, c.alloc)
	c.statuses = make([dynamic]Status_Info, 1, 64, c.alloc)
	c.events = make([dynamic]Event_Info, 1, 32, c.alloc)
	c.abilities = make([dynamic]Ability_Info, 1, 32, c.alloc)
	c.areas = make([dynamic]Decl_Id, 1, 8, c.alloc)
	c.clocks = make([dynamic]Decl_Id, 1, 4, c.alloc)
	c.broken = make(map[string]bool, 8, c.alloc)
	c.cues = make([dynamic]Cue_Info, 1, 32, c.alloc)
	c.checks = make([dynamic]Check_Info, 1, 16, c.alloc)
}

// Module 0: the library's own declarations (lifecycle events), visible in every module.
@(private="file")
load_prelude :: proc(c: ^Compiler) {
	append(&c.modules, new_module(c, PRELUDE_MODULE))
	file := u16(len(c.files))
	path := PRELUDE_MODULE + "/events.writ"
	append(&c.files, Source_File{path = path, text = PRELUDE_SOURCE, module = 0})
	parse_file(c, file, 0, lex_file(c, file, PRELUDE_SOURCE), false)
}

@(private="file")
new_module :: proc(c: ^Compiler, name: string) -> Module {
	return Module{name = strings.clone(name, c.alloc), decls = make(map[string]Decl_Id, 64, c.alloc),
		tags = make(map[string]u32, 64, c.alloc), cues = make(map[string]u32, 16, c.alloc),
		members = make(map[string]Decl_Id, 32, c.alloc), deps = make([dynamic]u16, 0, 4, c.alloc),
		dep_names = make([dynamic]Dep_Name, 0, 4, c.alloc)}
}

// Loads module `name` (its dependencies first); returns its index (-1: not loaded).
@(private="file")
load_module :: proc(c: ^Compiler, name: string, needed_by: Span = {file = NO_FILE}) -> int {
	for m, i in c.modules {
		if m.name == name {
			if m.loading {
				if needed_by.file == NO_FILE {
					report_path(c, .Declaration_Cycle, name, "module '%s' depends on itself", name)
				} else {
					report(c, .Declaration_Cycle, needed_by, "module '%s' depends on itself (through its dependencies)", name)
				}
				return -1
			}
			return i
		}
	}
	if name == PRELUDE_MODULE {
		report_path(c, .Module_Not_Found, name, "module name '%s' is reserved for the library's own declarations", name)
		return -1
	}
	module := u16(len(c.modules))
	append(&c.modules, new_module(c, name))
	for decl_name, id in c.modules[0].decls {
		c.modules[module].decls[decl_name] = id
	}

	paths, listed := c.provider.list_files(c.provider.user, name, c.alloc)
	if !listed {
		if needed_by.file == NO_FILE {
			report_path(c, .Module_Not_Found, name, "module '%s' not found", name)
		} else {
			report(c, .Module_Not_Found, needed_by, "module '%s' not found (a dependency)", name)
		}
		return int(module)
	}
	slice.sort(paths)

	manifest := -1
	manifest_path := strings.concatenate({name, "/", MANIFEST_FILE}, c.alloc)
	for p, i in paths {
		if p == manifest_path {
			manifest = i
		}
	}
	if manifest < 0 {
		report_path(c, .Missing_Manifest, name, "module '%s' has no %s manifest", name, MANIFEST_FILE)
		return int(module)
	}
	// The manifest first (it names the dependencies, loaded before this module's own files),
	// then the other files in sorted order.
	load_file(c, module, paths[manifest], true)
	c.modules[module].loading = true
	for i in 0 ..< len(c.modules[module].dep_names) {
		dep_name := c.modules[module].dep_names[i]
		dep := load_module(c, dep_name.name, dep_name.span)
		if dep < 0 {
			continue
		}
		append(&c.modules[module].deps, u16(dep))
		// Its names, qualified; its attributes and resources, plain after `.` and `$` if only one
		// dependency declares each.
		for decl_name, id in c.modules[dep].decls {
			if c.decls[id].home != u16(dep) || strings.contains(decl_name, "::") {
				continue
			}
			c.modules[module].decls[strings.concatenate({dep_name.name, "::", decl_name}, c.alloc)] = id
		}
		for member, id in c.modules[dep].members {
			if id == AMBIGUOUS || c.decls[id].home != u16(dep) {
				continue
			}
			if prev, seen := c.modules[module].members[member]; seen && prev != id {
				c.modules[module].members[member] = AMBIGUOUS
			} else {
				c.modules[module].members[member] = id
			}
		}
	}
	c.modules[module].loading = false
	for p, i in paths {
		if i != manifest {
			load_file(c, module, p, false)
		}
	}
	return int(module)
}

@(private="file")
load_file :: proc(c: ^Compiler, module: u16, path: string, is_manifest: bool) {
	if c.scratch.over {
		return // reported once, at the end
	}
	if len(c.files) >= int(max(u16)) {
		report_path(c, .Too_Many_Definitions, path, "too many source files (at most %d)", int(max(u16)))
		return
	}
	data, read := c.provider.read_file(c.provider.user, path, c.alloc)
	if !read {
		report_path(c, .Unreadable_File, path, "cannot read '%s'", path)
		return
	}
	file := u16(len(c.files))
	append(&c.files, Source_File{path = strings.clone(path, c.alloc), text = string(data), module = module})
	tokens := lex_file(c, file, string(data))
	parse_file(c, file, module, tokens, is_manifest)
}

// A module, a manifest or a file missing, a module cycle: checking would only report what follows
// from it.
@(private="file")
load_failed :: proc(c: ^Compiler) -> bool {
	for d in c.diags {
		#partial switch d.code {
		case .Module_Not_Found, .Missing_Manifest, .Module_Name_Mismatch, .Unreadable_File,
		     .Declaration_Cycle: // before checking: only a module cycle
			return true
		}
	}
	return false
}

// "unknown name" errors pointing at a declaration that failed to parse: its syntax error says it.
@(private="file")
drop_follow_on_errors :: proc(c: ^Compiler) {
	if len(c.broken) == 0 {
		return
	}
	n := 0
	for d in c.diags {
		if d.code == .Unknown_Name && d.span.file != NO_FILE {
			text := c.files[d.span.file].text[d.span.offset:][:d.span.len]
			end := 0
			for end < len(text) {
				ch := text[end]
				if !(ch == '_' || ch == ':' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) {
					break
				}
				end += 1
			}
			if text[:end] in c.broken {
				c.errors -= 1
				continue
			}
		}
		c.diags[n] = d
		n += 1
	}
	resize(&c.diags, n)
}

// MARK: const folding

// Evaluates a checked, non-random expression of the global scope by compiling it to scratch
// code and running the VM, so folding uses exactly the runtime semantics.
@(private="package")
fold_expr :: proc(c: ^Compiler, expr: Expr_Id, report_at: Span) -> (value: Value, ok: bool) {
	own: Codegen
	g := &own
	if c.folding {
		codegen_init(g, c)
	} else {
		if !c.fold_ready {
			codegen_init(&c.fold, c)
			c.fold_ready = true
		}
		codegen_reset(&c.fold)
		g = &c.fold
		c.folding = true
	}
	defer if g == &c.fold {
		c.folding = false
	}
	p := gen_proc(c, g, expr, report_at) or_return
	entry := add_proc(g, p, report_at)
	flush_procs(c, g) or_return
	compute_frames(c, g) or_return
	verified_all(c, g) or_return

	sys := c.sys
	r, err := vm_run(sys, &sys.vm, &sys.rng, Code_View{g.code[:], g.consts[:], g.procs[:]}, Proc_Id(entry), nil, nil)
	if err != .None {
		report(c, .Expression_Too_Complex, report_at, "this value could not be evaluated (%v)", err)
		return {}, false
	}
	return r, true
}

// MARK: emit

// Builds every table in scratch memory, generates and verifies all procs, then copies the
// result into a fresh definition arena. Nothing loaded changes unless everything succeeds.
@(private="file")
emit_defs :: proc(c: ^Compiler) {
	g: Codegen
	codegen_init(&g, c)
	a := c.alloc

	names := strings.builder_make(a)
	strings.write_bytes(&names, c.literals[:]) // first: string literals keep their offsets
	stable: [Def_Kind][dynamic]Stable_Entry
	for kind in Def_Kind {
		stable[kind] = make([dynamic]Stable_Entry, 0, 16, a)
	}
	add_name :: proc(b: ^strings.Builder, format: string, args: ..any) -> Def_String {
		offset := len(b.buf)
		fmt.sbprintf(b, format, ..args)
		return Def_String{u32(offset), u32(len(b.buf) - offset)}
	}
	register :: proc(b: ^strings.Builder, table: ^[dynamic]Stable_Entry, name: Def_String, index: int) {
		append(table, Stable_Entry{stable_id(string(b.buf[name.offset:][:name.len])), u32(index)})
	}


	// Consts and formulas.
	constants := make([dynamic]Const_Def, 1, 64, a)
	formulas := make([dynamic]Formula_Def, 1, 64, a)
	effects := make([dynamic]Effect_Def, 1, 16, a)
	param_types := make([dynamic]Value_Type, 0, 32, a)
	for d, i in c.decls[1:] {
		module := c.modules[d.home].name
		#partial switch d.kind {
		case .Const:
			name := add_name(&names, "%s::%s", module, d.name)
			register(&names, &stable[.Const], name, len(constants))
			append(&constants, Const_Def{name = name, type = d.type, value = d.value})
		case .Formula:
			body: u32
			if d.has_body {
				body = request_proc(c, &g, Decl_Id(i + 1))
			} else {
				p, ok := gen_proc(c, &g, d.expr, d.name_span)
				if !ok {
					continue
				}
				body = add_proc(&g, p, d.name_span)
			}
			name := add_name(&names, "%s::%s", module, d.name)
			register(&names, &stable[.Formula], name, len(formulas))
			append(&formulas, Formula_Def{name = name, type = d.type, body = Proc_Id(body)})
		case .Effect:
			name := add_name(&names, "%s::%s", module, d.name)
			register(&names, &stable[.Effect], name, len(effects))
			first := len(param_types)
			for p in d.params {
				append(&param_types, p.type)
			}
			append(&effects, Effect_Def{name = name, body = Proc_Id(request_proc(c, &g, Decl_Id(i + 1))),
				params = {u32(first), u32(len(d.params))}})
		}
	}
	if len(constants) > int(max(u16)) || len(formulas) > int(max(u16)) {
		report_path(c, .Too_Many_Definitions, "", "too many consts or formulas (at most %d of each)", int(max(u16)) - 1)
		return
	}

	// Pipelines and their buckets.
	pipelines := make([dynamic]Pipeline_Def, 1, len(c.pipelines), a)
	buckets := make([dynamic]Bucket_Def, 0, 4 * len(c.pipelines), a)
	for info in c.pipelines[1:] {
		d := c.decls[info.decl]
		name := add_name(&names, "%s::%s", c.modules[d.home].name, d.name)
		register(&names, &stable[.Pipeline], name, len(pipelines))
		first := len(buckets)
		for b in info.buckets {
			append(&buckets, Bucket_Def{name = add_name(&names, "%s", b.name), op = b.op})
		}
		append(&pipelines, Pipeline_Def{name = name, buckets = {u32(first), u32(len(info.buckets))}})
	}

	// Attributes: one recompute proc each, plus their dependency lists.
	attr_lists := make([dynamic]u16, 0, 64, a)
	add_list :: proc(lists: ^[dynamic]u16, items: []u32) -> Def_Range {
		first := len(lists)
		for x in items {
			append(lists, u16(x))
		}
		return Def_Range{u32(first), u32(len(items))}
	}
	attributes := make([dynamic]Attribute_Def, 1, len(c.attributes), a)
	for info, i in c.attributes {
		if i == 0 {
			continue
		}
		d := c.decls[info.decl]
		p, ok := gen_attribute_proc(c, &g, u32(i))
		if !ok {
			continue
		}
		empty := Proc_Id(0)
		if len(c.pipelines[info.pipeline].buckets) > 0 && !c.sys.testing_no_fold {
			pe, eok := gen_attribute_proc(c, &g, u32(i), empty = true)
			if !eok {
				continue
			}
			empty = Proc_Id(add_proc(&g, pe, d.name_span))
		}
		name := add_name(&names, "%s::%s", c.modules[d.home].name, d.name)
		register(&names, &stable[.Attribute], name, len(attributes))
		append(&attributes, Attribute_Def{
			name         = name,
			pipeline     = Pipeline_Id(info.pipeline),
			storage      = info.storage,
			rounding     = info.rounding,
			derived      = info.derived != 0,
			default_base = info.default_base,
			recompute    = Proc_Id(add_proc(&g, p, d.name_span)),
			recompute_empty = empty,
			deps         = add_list(&attr_lists, info.deps_closure),
			dependents   = add_list(&attr_lists, info.dependents_closure),
			resources    = add_list(&attr_lists, info.resource_dependents[:]),
		})
	}

	// Resources: the max proc is shared by every member of a family.
	resources := make([dynamic]Resource_Def, 1, len(c.resources), a)
	last_decl: Decl_Id
	last_max: Proc_Id
	for info, i in c.resources {
		if i == 0 {
			continue
		}
		d := c.decls[info.decl]
		max_proc: Proc_Id
		if info.max != 0 {
			if info.decl == last_decl {
				max_proc = last_max
			} else if p, ok := gen_proc(c, &g, info.max, d.name_span, .Resource); ok {
				max_proc = Proc_Id(add_proc(&g, p, d.name_span))
			}
		}
		last_decl, last_max = info.decl, max_proc

		name: Def_String
		if info.is_family {
			name = add_name(&names, "%s::%s[%d]", c.modules[d.home].name, d.name, info.member)
		} else {
			name = add_name(&names, "%s::%s", c.modules[d.home].name, d.name)
		}
		register(&names, &stable[.Resource], name, len(resources))
		deps := make([dynamic]u32, 0, len(info.deps), a)
		for decl in info.deps {
			if !contains_index(deps[:], c.decls[decl].index) {
				append(&deps, c.decls[decl].index)
			}
		}
		append(&resources, Resource_Def{name = name, min = info.min, max = max_proc, member = i32(info.member),
			deps = add_list(&attr_lists, deps[:])})
	}

	// Cue names.
	cue_defs := make([dynamic]Cue_Def, 1, len(c.cues), a)
	for info in c.cues[1:] {
		name := add_name(&names, "%s::%s", c.modules[c.decls[info.decl].home].name, info.path)
		register(&names, &stable[.Cue], name, len(cue_defs))
		append(&cue_defs, Cue_Def{name = name})
	}

	// Tags.
	tags := make([dynamic]Tag_Def, 1, len(c.tags), a)
	for info in c.tags[1:] {
		name := add_name(&names, "%s::%s", c.modules[c.decls[info.decl].home].name, info.path)
		register(&names, &stable[.Tag], name, len(tags))
		append(&tags, Tag_Def{name = name, parent = Tag_Id(info.parent)})
	}

	// Events: lifecycle events (module arbiter) come first, in the order of Lifecycle_Event.
	events := make([dynamic]Event_Def, 1, len(c.events), a)
	event_fields := make([dynamic]Event_Field, 0, 32, a)
	for info in c.events[1:] {
		d := c.decls[info.decl]
		if len(info.priorities) > 256 {
			report(c, .Too_Many_Definitions, d.name_span, "listeners of '%s' use %d different priorities (at most 256)", d.name, len(info.priorities))
		}
		def := Event_Def{name = add_name(&names, "%s::%s", c.modules[d.home].name, d.name), cancellable = info.cancellable, check = Check_Id(info.check),
			subjects = info.subjects, listeners = info.listeners, phase_listeners = info.phase_listeners,
			fields = {u32(len(event_fields)), u32(len(info.fields))}}
		register(&names, &stable[.Event], def.name, len(events))
		for f in info.fields {
			append(&event_fields, Event_Field{name = add_name(&names, "%s", f.name), type = f.type, mut = f.mut})
		}
		append(&events, def)
	}
	listeners := make([dynamic]Listener_Def, 1, 16, a)
	reactions := make([dynamic]Reaction_Def, 1, 8, a)
	reaction_costs := make([dynamic]Resource_Id, 0, 8, a)
	if len(events) > MAX_EVENTS {
		report_path(c, .Too_Many_Definitions, "", "too many events (%d, at most %d; raise ARBITER_MAX_EVENTS)", len(events) - 1, MAX_EVENTS - 1)
		return
	}

	// Statuses: apply-time procs take (owner, source, stacks); live modifiers run in .Attribute.
	statuses := make([dynamic]Status_Def, 1, len(c.statuses), a)
	status_tags := make([dynamic]Tag_Id, 0, 16, a)
	status_abilities := make([dynamic]Ability_Id, 0, 8, a)
	hints := make([dynamic]AI_Hint, 0, 16, a)
	hint_keys := make([dynamic]Def_String, 0, 8, a)
	hint_key_index := make(map[string]Hint_Key, 8, a)
	add_hints :: proc(names: ^strings.Builder, hints: ^[dynamic]AI_Hint, keys: ^[dynamic]Def_String, index: ^map[string]Hint_Key, from: []Hint_Info) -> Def_Range {
		r := Def_Range{u32(len(hints)), u32(len(from))}
		for h in from {
			key, known := index[h.key]
			if !known {
				offset := len(names.buf)
				strings.write_string(names, h.key)
				append(keys, Def_String{u32(offset), u32(len(h.key))})
				key = Hint_Key(len(keys))
				index[h.key] = key
			}
			append(hints, AI_Hint{key, h.type, h.value})
		}
		return r
	}
	status_modifiers := make([dynamic]Status_Modifier, 0, 16, a)
	status_everies := make([dynamic]Every_Def, 0, 4, a)
	param_proc :: proc(c: ^Compiler, g: ^Codegen, expr: Expr_Id, span: Span) -> Proc_Id {
		if expr == 0 {
			return 0
		}
		p, ok := gen_param_proc(c, g, STATUS_PARAMS, expr, nil, false, span)
		return ok ? Proc_Id(add_proc(g, p, span)) : 0
	}
	for info in c.statuses[1:] {
		d := c.decls[info.decl]
		def := Status_Def{
			name          = add_name(&names, "%s::%s", c.modules[d.home].name, d.name),
			duration_kind = info.duration_kind,
			stacking      = info.stacking,
			instances     = info.instances,
			passive       = d.passive,
			max_stacks    = info.max_stacks,
			anchor        = Status_Id(info.anchor),
			anchor_holder = info.anchor_holder,
			cue           = Cue_Id(info.cue),
			duration      = param_proc(c, &g, info.duration, d.name_span),
			power         = param_proc(c, &g, info.power, d.name_span),
			clock         = Clock_Id(info.clock),
		}
		def.everies = {u32(len(status_everies)), u32(len(info.everies))}
		for ev in info.everies {
			body: Proc_Id
			if p, ok := gen_listener_proc(c, &g, LISTENER_PARAMS, ev.filter, ev.body, ev.span); ok {
				body = Proc_Id(add_proc(&g, p, ev.span))
			}
			append(&status_everies, Every_Def{clock = Clock_Id(ev.clock), period = param_proc(c, &g, ev.period, ev.span), body = body})
		}
		register(&names, &stable[.Status], def.name, len(statuses))
		def.tags = {u32(len(status_tags)), u32(len(info.tags))}
		for t in info.tags {
			append(&status_tags, Tag_Id(t))
		}
		def.abilities = {u32(len(status_abilities)), u32(len(info.abilities))}
		for ab in info.abilities {
			append(&status_abilities, Ability_Id(ab))
		}
		def.hints = add_hints(&names, &hints, &hint_keys, &hint_key_index, info.hints[:])
		def.modifiers = {u32(len(status_modifiers)), u32(len(info.modifiers))}
		for m in info.modifiers {
			value: Proc_Id
			if m.live {
				if p, ok := gen_proc(c, &g, m.value, m.span, .Attribute); ok {
					p.flags += {.Live}
					value = Proc_Id(add_proc(&g, p, m.span))
				}
			} else {
				value = param_proc(c, &g, m.value, m.span)
			}
			append(&status_modifiers, Status_Modifier{attribute = Attribute_Id(m.attr), bucket = m.bucket, live = m.live, value = value})
		}
		def.listeners = {u32(len(listeners)), u32(len(info.listeners))}
		for l in info.listeners {
			params := LISTENER_PARAMS + len(c.events[l.event].fields) + 1
			body: Proc_Id
			reaction := 0
			if l.reaction {
				reaction = len(reactions)
				rd := Reaction_Def{status = Status_Id(len(statuses)), listener = u16(len(listeners)), costs = {u32(len(reaction_costs)), u32(len(l.costs))}}
				for cost in l.costs {
					append(&reaction_costs, Resource_Id(cost.resource))
				}
				append(&reactions, rd)
				append(&g.reaction_sizes, u8(len(l.costs)))
			}
			if !l.tick {
				if p, ok := gen_listener_proc(c, &g, params, l.filter, l.body, l.span, reaction, l.costs[:]); ok {
					body = Proc_Id(add_proc(&g, p, l.span))
				}
			}
			append(&listeners, Listener_Def{event = Event_Id(l.event), phase = l.phase, band = listener_band(c, l),
				subject = l.subject, body = body, instance_only = l.instance_only, tick = l.tick})
		}
		append(&statuses, def)
	}
	// Checks: a body proc each, its event (emitted above) and its outcome names.
	checks := make([dynamic]Check_Def, 1, len(c.checks), a)
	check_outcomes := make([dynamic]Def_String, 0, 16, a)
	for info, ci in c.checks {
		if ci == 0 {
			continue
		}
		d := c.decls[info.decl]
		def := Check_Def{
			name         = add_name(&names, "%s::%s", c.modules[d.home].name, d.name),
			event        = Event_Id(info.event),
			n_params     = u8(len(d.params)),
			first_factor = u8(CHECK_FIXED + len(d.params)),
			first_result = u8(CHECK_FIXED + len(d.params) + len(d.factors)),
			n_results    = u8(len(info.results)),
			outcomes     = {u32(len(check_outcomes)), u32(len(info.outcomes))},
		}
		register(&names, &stable[.Check], def.name, len(checks))
		for o in info.outcomes {
			append(&check_outcomes, add_name(&names, "%s", o))
		}
		if p, ok := gen_check_body(c, &g, u32(ci)); ok {
			def.body = Proc_Id(add_proc(&g, p, d.name_span))
		}
		append(&checks, def)
	}

	// Clocks: names.
	clocks := make([dynamic]Clock_Def, 1, len(c.clocks), a)
	for id in c.clocks[1:] {
		d := c.decls[id]
		def := Clock_Def{name = add_name(&names, "%s::%s", c.modules[d.home].name, d.name)}
		register(&names, &stable[.Clock], def.name, len(clocks))
		append(&clocks, def)
	}

	// Areas: names and the names of their values.
	areas := make([dynamic]Area_Def, 1, len(c.areas), a)
	area_params := make([dynamic]Def_String, 0, 16, a)
	for id in c.areas[1:] {
		d := c.decls[id]
		def := Area_Def{name = add_name(&names, "%s::%s", c.modules[d.home].name, d.name), params = {u32(len(area_params)), u32(len(d.params))}}
		register(&names, &stable[.Area], def.name, len(areas))
		for p in d.params {
			append(&area_params, add_name(&names, "%s", p.name))
		}
		append(&areas, def)
	}

	// Abilities: every proc takes (caster, target, targets, place, params...).
	abilities := make([dynamic]Ability_Def, 1, len(c.abilities), a)
	ability_values := make([dynamic]Ability_Value, 0, 16, a)
	ability_costs := make([dynamic]Ability_Cost, 0, 16, a)
	ability_tags := make([dynamic]Tag_Id, 0, 16, a)
	for info in c.abilities[1:] {
		d := c.decls[info.decl]
		params := ABILITY_PARAMS + len(d.params)
		value_proc :: proc(c: ^Compiler, g: ^Codegen, params: int, expr: Expr_Id, span: Span) -> Proc_Id {
			if expr == 0 {
				return 0
			}
			p, ok := gen_param_proc(c, g, params, expr, nil, false, span)
			return ok ? Proc_Id(add_proc(g, p, span)) : 0
		}
		def := info.def
		def.name = add_name(&names, "%s::%s", c.modules[d.home].name, d.name)
		register(&names, &stable[.Ability], def.name, len(abilities))
		def.params = {u32(len(param_types)), u32(len(d.params))}
		for p in d.params {
			append(&param_types, p.type)
		}
		target_value :: proc(c: ^Compiler, g: ^Codegen, params: int, v: Target_Value, span: Span) -> Ability_Value {
			if v.expr == 0 {
				return {value = v.value}
			}
			p, ok := gen_param_proc(c, g, params, v.expr, nil, false, span)
			return {proc_ = ok ? Proc_Id(add_proc(g, p, span)) : 0}
		}
		def.range = target_value(c, &g, params, info.range, d.name_span)
		def.count = target_value(c, &g, params, info.count, d.name_span)
		def.area_args = {u32(len(ability_values)), u32(len(info.area_args))}
		for v in info.area_args {
			append(&ability_values, target_value(c, &g, params, v, d.name_span))
		}
		def.requires = value_proc(c, &g, params, info.requires, d.name_span)
		def.filter = value_proc(c, &g, params, info.filter, d.name_span)
		def.level = value_proc(c, &g, params, info.level, d.name_span)
		def.tags = {u32(len(ability_tags)), u32(len(info.tags))}
		for t in info.tags {
			append(&ability_tags, Tag_Id(t))
		}
		def.hints = add_hints(&names, &hints, &hint_keys, &hint_key_index, info.hints[:])
		def.costs = {u32(len(ability_costs)), u32(len(info.costs))}
		for cost in info.costs {
			append(&ability_costs, Ability_Cost{resource = Resource_Id(cost.resource), value = value_proc(c, &g, params, cost.value, d.name_span)})
		}
		if p, ok := gen_param_proc(c, &g, params, 0, info.resolve, true, d.name_span); ok {
			def.resolve = Proc_Id(add_proc(&g, p, d.name_span))
		}
		append(&abilities, def)
	}

	// Templates: a full base row each (row 0: the blank template, all defaults).
	n_attrs := len(attributes)
	template_rows := make([]i32, len(c.templates) * n_attrs, a)
	template_tags := make([dynamic]Tag_Id, 0, 16, a)
	template_resources := make([dynamic]Template_Resource, 0, 16, a)
	template_statuses := make([dynamic]Status_Id, 0, 16, a)
	template_abilities := make([dynamic]Ability_Id, 0, 16, a)
	templates := make([dynamic]Template_Def, 0, len(c.templates), a)
	for info, t in c.templates {
		row := template_rows[t * n_attrs:][:n_attrs]
		for attr in 1 ..< n_attrs {
			row[attr] = c.attributes[attr].default_base
		}
		def := Template_Def{row = u32(t * n_attrs)}
		if t > 0 {
			d := c.decls[info.decl]
			def.name = add_name(&names, "%s::%s", c.modules[d.home].name, d.name)
			register(&names, &stable[.Template], def.name, t)
			for v in info.attributes {
				row[v.target] = v.value
			}
			def.tags = {u32(len(template_tags)), u32(len(info.tags))}
			for tag in info.tags {
				append(&template_tags, Tag_Id(tag))
			}
			def.resources = {u32(len(template_resources)), u32(len(info.resources))}
			for v in info.resources {
				append(&template_resources, Template_Resource{Resource_Id(v.target), v.value})
			}
			def.statuses = {u32(len(template_statuses)), u32(len(info.statuses))}
			for st in info.statuses {
				append(&template_statuses, Status_Id(st))
			}
			def.abilities = {u32(len(template_abilities)), u32(len(info.abilities))}
			for ab in info.abilities {
				append(&template_abilities, Ability_Id(ab))
			}
		}
		append(&templates, def)
	}
	if c.errors > 0 {
		return
	}

	flush_procs(c, &g)
	if c.errors > 0 || !compute_frames(c, &g) || !verified_all(c, &g) {
		return
	}
	if len(listeners) > int(max(u16)) {
		report_path(c, .Too_Many_Definitions, "", "too many listeners (at most %d)", int(max(u16)) - 1)
		return
	}

	// Copy into a fresh arena so a failure leaves the loaded content untouched.
	arena: virtual.Arena
	if virtual.arena_init_static(&arena, DEF_ARENA_RESERVE) != nil {
		report_path(c, .Definition_Arena_Full, "", "could not reserve the definition arena (%d bytes)", DEF_ARENA_RESERVE)
		return
	}
	da := virtual.arena_allocator(&arena)
	defs, err := new(Defs, da)
	defs.code               = clone_or_fail(g.code[:], da, &err)
	defs.consts             = clone_or_fail(g.consts[:], da, &err)
	defs.procs              = clone_or_fail(g.procs[:], da, &err)
	defs.strings            = clone_or_fail(names.buf[:], da, &err)
	defs.constants          = clone_or_fail(constants[:], da, &err)
	defs.formulas           = clone_or_fail(formulas[:], da, &err)
	defs.pipelines          = clone_or_fail(pipelines[:], da, &err)
	defs.buckets            = clone_or_fail(buckets[:], da, &err)
	bucket_ids := make([dynamic]Stable_Id, len(buckets), a) // exports store buckets by name
	for b, i in buckets {
		bucket_ids[i] = stable_id(string(names.buf[b.name.offset:][:b.name.len]))
	}
	defs.bucket_ids         = clone_or_fail(bucket_ids[:], da, &err)
	defs.attributes         = clone_or_fail(attributes[:], da, &err)
	defs.resources          = clone_or_fail(resources[:], da, &err)
	defs.tags               = clone_or_fail(tags[:], da, &err)
	defs.templates          = clone_or_fail(templates[:], da, &err)
	defs.effects            = clone_or_fail(effects[:], da, &err)
	defs.statuses           = clone_or_fail(statuses[:], da, &err)
	defs.status_tags        = clone_or_fail(status_tags[:], da, &err)
	defs.status_modifiers   = clone_or_fail(status_modifiers[:], da, &err)
	defs.template_statuses  = clone_or_fail(template_statuses[:], da, &err)
	defs.template_abilities = clone_or_fail(template_abilities[:], da, &err)
	defs.status_abilities   = clone_or_fail(status_abilities[:], da, &err)
	defs.hints              = clone_or_fail(hints[:], da, &err)
	defs.hint_keys          = clone_or_fail(hint_keys[:], da, &err)
	defs.cues               = clone_or_fail(cue_defs[:], da, &err)
	defs.checks             = clone_or_fail(checks[:], da, &err)
	defs.check_outcomes     = clone_or_fail(check_outcomes[:], da, &err)
	defs.abilities          = clone_or_fail(abilities[:], da, &err)
	defs.ability_values     = clone_or_fail(ability_values[:], da, &err)
	defs.areas              = clone_or_fail(areas[:], da, &err)
	defs.clocks             = clone_or_fail(clocks[:], da, &err)
	defs.status_everies     = clone_or_fail(status_everies[:], da, &err)
	defs.area_params        = clone_or_fail(area_params[:], da, &err)
	defs.ability_tags       = clone_or_fail(ability_tags[:], da, &err)
	defs.reactions          = clone_or_fail(reactions[:], da, &err)
	defs.reaction_costs     = clone_or_fail(reaction_costs[:], da, &err)
	defs.ability_costs      = clone_or_fail(ability_costs[:], da, &err)
	defs.events             = clone_or_fail(events[:], da, &err)
	defs.event_fields       = clone_or_fail(event_fields[:], da, &err)
	defs.listeners          = clone_or_fail(listeners[:], da, &err)
	defs.param_types        = clone_or_fail(param_types[:], da, &err)
	defs.attr_lists         = clone_or_fail(attr_lists[:], da, &err)
	defs.template_rows      = clone_or_fail(template_rows, da, &err)
	defs.template_tags      = clone_or_fail(template_tags[:], da, &err)
	defs.template_resources = clone_or_fail(template_resources[:], da, &err)
	for kind in Def_Kind {
		defs.stable[kind] = clone_or_fail(stable[kind][:], da, &err)
		n := 1
		for e in stable[kind] {
			n = max(n, int(e.index) + 1)
		}
		ids := make([dynamic]Stable_Id, n, a)
		for e in stable[kind] {
			ids[e.index] = e.id
		}
		defs.stable_ids[kind] = clone_or_fail(ids[:], da, &err)
	}
	if err != nil {
		virtual.arena_destroy(&arena)
		report_path(c, .Definition_Arena_Full, "", "content does not fit the definition arena (%d bytes)", DEF_ARENA_RESERVE)
		return
	}

	if ok, what := verify_defs(defs); !ok {
		report_path(c, .Internal_Error, "", "internal compiler error: invalid definition tables (%s); please report this", what)
		virtual.arena_destroy(&arena)
		return
	}

	for kind in Def_Kind {
		table := defs.stable[kind]
		slice.sort_by(table, proc(x, y: Stable_Entry) -> bool { return x.id < y.id })
		for i in 1 ..< len(table) {
			if table[i].id == table[i - 1].id {
				report_path(c, .Stable_Id_Collision, "", "stable id collision between '%s' and '%s': rename one of them",
					stable_entry_name(defs, kind, table[i - 1]), stable_entry_name(defs, kind, table[i]))
			}
		}
	}
	if c.errors > 0 || c.scratch.over { // over: reported by load_content, nothing changes
		virtual.arena_destroy(&arena)
		return
	}

	sys := c.sys
	if sys.def_arena.curr_block != nil {
		virtual.arena_destroy(&sys.def_arena) // only the old definitions: interactive mode and the world stay
	}
	sys.def_arena = arena
	sys.defs = defs
	budget_note(&sys.budgets, .Def_Arena, int(virtual.arena_total_used(&sys.def_arena))) // the field lags the fast path
	// vm_run does not check registers per call: the largest frame is known now.
	for p in defs.procs {
		budget_note(&sys.budgets, .VM_Stack, int(p.num_regs))
	}
}

@(private="file")
contains_index :: proc(values: []u32, x: u32) -> bool {
	for v in values {
		if v == x {
			return true
		}
	}
	return false
}

// The VM runs without bounds checks: nothing reaches it without passing `verify_proc`.
@(private="file")
verified_all :: proc(c: ^Compiler, g: ^Codegen) -> bool {
	for &b in c.verify_sizes {
		if b.allocator.procedure == nil {
			b = make([dynamic]u8, 0, 64, c.alloc)
		}
	}
	resize(&c.verify_sizes[0], len(c.events))
	sizes := c.verify_sizes[0][:]
	for e, i in c.events {
		sizes[i] = 0 if i == 0 else u8(len(e.fields) + 2)
	}
	resize(&c.verify_sizes[1], len(c.abilities))
	ability_sizes := c.verify_sizes[1][:]
	for info, i in c.abilities {
		ability_sizes[i] = 0 if i == 0 else u8(2 + len(c.decls[info.decl].params))
	}
	resize(&c.verify_sizes[2], c.sys.n_natives)
	native_sizes := c.verify_sizes[2][:]
	for nat, i in c.sys.natives[:c.sys.n_natives] {
		native_sizes[i] = nat.n_params | (.Pure in nat.flags ? 0 : NATIVE_IMPURE)
	}
	ok := true
	for p, i in g.procs {
		if i == 0 {
			continue
		}
		err, pc := verify_proc(g.code[:], g.consts[:], g.procs[:], p, len(c.attributes), len(c.resources), sizes, g.reaction_sizes[:], ability_sizes, native_sizes)
		if err != .None {
			report(c, .Internal_Error, g.proc_spans[i], "internal compiler error: invalid bytecode (%v at instruction %d); please report this", err, pc)
			ok = false
		}
	}
	return ok
}

@(private="file")
stable_entry_name :: proc(defs: ^Defs, kind: Def_Kind, e: Stable_Entry) -> string {
	return def_string(defs, def_name(defs, kind, e.index))
}

@(private="file")
clone_or_fail :: proc(src: []$T, a: mem.Allocator, err: ^mem.Allocator_Error) -> []T {
	out := make_or_fail(T, len(src), a, err)
	copy(out, src)
	return out
}

@(private="file")
make_or_fail :: proc($T: typeid, n: int, a: mem.Allocator, err: ^mem.Allocator_Error) -> []T {
	out, e := make([]T, n, a)
	if e != nil {
		err^ = e
	}
	return out
}

// MARK: helpers

@(private="package")
fmt_scratch :: proc(c: ^Compiler, format: string, args: ..any) -> string {
	return fmt.aprintf(format, ..args, allocator = c.alloc)
}

@(private="package")
span_location :: proc(c: ^Compiler, s: Span) -> string {
	file := c.files[s.file]
	before := file.text[:s.offset]
	line := strings.count(before, "\n") + 1
	col := strings.rune_count(before[strings.last_index_byte(before, '\n') + 1:]) + 1
	return fmt_scratch(c, "%s:%d:%d", file.path, line, col)
}

@(private="file")
compile_failure :: proc(path: string, code: Diag_Code, message: string, allocator: mem.Allocator) -> Compile_Result {
	diags := make([]Diagnostic, 1, allocator)
	diags[0] = Diagnostic{code = code, path = strings.clone(path, allocator), message = strings.clone(message, allocator),
		source_line = strings.clone("", allocator)}
	return Compile_Result{ok = false, diagnostics = diags}
}

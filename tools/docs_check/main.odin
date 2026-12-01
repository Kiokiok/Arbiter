/*
Checks the docs against the code (P12d). Run from the repository root:

	build docs_check

1. Every public proc and type of package `arbiter` is mentioned in `docs/api-reference.md`.
2. Every call the API reference writes in code (`name(...)`) names a public `arbiter` proc, or a
   known Odin builtin.
3. Every complete Odin program in the docs' markdown files (a code block whose first line is `package ...`)
   builds with -vet -strict-style and runs, exiting 0. Programs import the library as
   `arbiter "arbiter"` and run from the repository root (they read `content/`), so each one is written
   there for the build, then removed.
4. DSL blocks whose first line is `// tutorial/<file>.writ` build the designer guide's module
   step by step: each adds to that file, and the module must compile without a diagnostic
   after every step. At the end the files must equal `content/tutorial/` (`--write-tutorial`
   writes them from the guide).
5. DSL blocks whose first line is `// from content/<path>` must appear verbatim in that file.

Prints every finding; exits 1 if there is one.
*/
package docs_check

import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:odin/parser"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import arb "../../arbiter"

Kind :: enum {
	Proc,
	Type,
}

Public :: struct {
	name: string,
	kind: Kind,
	file: string,
}

// Names the reference may write as calls that are not arbiter procs: Odin builtins and core procs,
// DSL builtins it mentions, and the example's own procs. Fields of public arbiter structs (callbacks
// such as `distance(...)`, `read_file(...)`) are accepted too.
NOT_ARBITER := []string{"new", "free", "delete", "make", "len", "cap", "append", "min", "max", "clamp",
	"abs", "size_of", "context", "assert", "panic", "print", "println", "printf", "printfln",
	"chance", "dice", "sees", "job"}

main :: proc() {
	findings := 0
	public, public_fields := collect_public("arbiter")
	reference, ok := read_text("docs/api-reference.md")
	if !ok {
		fmt.eprintln("docs_check: cannot read docs/api-reference.md (run from the repository root)")
		os.exit(1)
	}
	words := word_set(reference)

	// 1. Public names the reference never mentions.
	for p in public {
		if p.name not_in words {
			fmt.printfln("undocumented %v: %s (%s)", p.kind, p.name, p.file)
			findings += 1
		}
	}

	// 2. Calls the reference writes that are not arbiter's.
	procs: map[string]bool
	for p in public {
		if p.kind == .Proc {
			procs[p.name] = true
		}
	}
	for field in public_fields {
		procs[field] = true
	}
	for name in called_names(reference) {
		if name not_in procs && !slice.contains(NOT_ARBITER, name) {
			fmt.printfln("api-reference.md calls `%s(...)`, which is not a public arbiter proc", name)
			findings += 1
		}
	}

	// 3. Complete programs in every doc; 4 and 5, the DSL blocks.
	docs, _ := filepath.glob("docs/*.md")
	slice.sort(docs)
	n := 0
	tutorial := Tutorial{}
	for path in docs {
		text, _ := read_text(path)
		for program in programs(text) {
			n += 1
			if !build_and_run(path, n, program) {
				findings += 1
			}
		}
		findings += dsl_blocks(path, text, &tutorial)
	}
	write := len(os.args) > 1 && os.args[1] == "--write-tutorial"
	findings += tutorial_on_disk(&tutorial, write)
	fmt.printfln("docs_check: %d public names, %d programs, %d tutorial steps, %d excerpts, %d finding(s)",
		len(public), n, tutorial.steps, tutorial.excerpts, findings)
	os.exit(findings > 0 ? 1 : 0)
}

read_text :: proc(path: string) -> (string, bool) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	return string(data), err == nil
}

// Public top-level procs and types: not `@(private)`, not in a `#+private` file.
collect_public :: proc(dir: string) -> ([]Public, []string) {
	pkg, ok := parser.parse_package_from_path(dir)
	if !ok {
		fmt.eprintfln("docs_check: cannot parse package %s", dir)
		os.exit(1)
	}
	out := make([dynamic]Public)
	fields := make([dynamic]string)
	for path, file in pkg.files {
		if file_private(file) {
			continue
		}
		for decl in file.decls {
			vd, is_value := decl.derived.(^ast.Value_Decl)
			if !is_value || vd.is_mutable || len(vd.values) != 1 || len(vd.names) != 1 || has_private(vd.attributes[:]) {
				continue
			}
			ident, is_ident := vd.names[0].derived.(^ast.Ident)
			if !is_ident {
				continue
			}
			kind: Kind
			#partial switch v in vd.values[0].derived {
			case ^ast.Proc_Lit, ^ast.Proc_Group:
				kind = .Proc
			case ^ast.Struct_Type:
				kind = .Type
				for f in v.fields.list {
					for name in f.names {
						if id, named := name.derived.(^ast.Ident); named {
							append(&fields, id.name)
						}
					}
				}
			case ^ast.Enum_Type, ^ast.Union_Type, ^ast.Bit_Set_Type, ^ast.Distinct_Type, ^ast.Bit_Field_Type:
				kind = .Type
			case:
				continue
			}
			append(&out, Public{ident.name, kind, filepath.base(path)})
		}
	}
	slice.sort_by(out[:], proc(a, b: Public) -> bool { return a.name < b.name })
	return out[:], fields[:]
}

file_private :: proc(file: ^ast.File) -> bool {
	for tag in file.tags {
		if strings.has_prefix(tag.text, "#+private") {
			return true
		}
	}
	return false
}

has_private :: proc(attributes: []^ast.Attribute) -> bool {
	for attr in attributes {
		for elem in attr.elems {
			#partial switch e in elem.derived {
			case ^ast.Ident:
				if e.name == "private" {
					return true
				}
			case ^ast.Field_Value:
				if id, is_ident := e.field.derived.(^ast.Ident); is_ident && id.name == "private" {
					return true
				}
			}
		}
	}
	return false
}

is_word_char :: proc(c: u8) -> bool {
	return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

word_set :: proc(text: string) -> map[string]bool {
	words: map[string]bool
	i := 0
	for i < len(text) {
		if !is_word_char(text[i]) {
			i += 1
			continue
		}
		start := i
		for i < len(text) && is_word_char(text[i]) {
			i += 1
		}
		words[text[start:i]] = true
	}
	return words
}

// `name(` at the start of an inline code span (`arb.` allowed), outside fenced blocks.
called_names :: proc(text: string) -> []string {
	names: map[string]bool
	in_fence := false
	for line in strings.split_lines(text) {
		if strings.has_prefix(strings.trim_left_space(line), "```") {
			in_fence = !in_fence
			continue
		}
		if in_fence {
			continue
		}
		parts := strings.split(line, "`")
		for span, i in parts {
			if i % 2 == 0 {
				continue // outside a code span
			}
			s := strings.trim_prefix(span, "arb.")
			j := 0
			for j < len(s) && is_word_char(s[j]) {
				j += 1
			}
			if j > 0 && j < len(s) && s[j] == '(' && s[0] >= 'a' && s[0] <= 'z' {
				names[s[:j]] = true
			}
		}
	}
	out := make([dynamic]string)
	for name in names {
		append(&out, name)
	}
	slice.sort(out[:])
	return out[:]
}

// The ```odin blocks whose first line starts with `package`, each with the output the doc shows
// for it: the first plain ``` block after it, before the next heading (its lines, `...` aside,
// must appear in the program's output in that order).
Program :: struct {
	code:     string,
	expected: []string,
}

programs :: proc(text: string) -> []Program {
	out := make([dynamic]Program)
	lines := strings.split_lines(text)
	for i := 0; i < len(lines); i += 1 {
		if strings.trim_space(lines[i]) != "```odin" {
			continue
		}
		start := i + 1
		end := start
		for end < len(lines) && strings.trim_space(lines[end]) != "```" {
			end += 1
		}
		first := start // leading comments and blank lines may come before `package`
		for first < end && (strings.trim_space(lines[first]) == "" || strings.has_prefix(strings.trim_space(lines[first]), "//")) {
			first += 1
		}
		i = end
		if first >= end || !strings.has_prefix(lines[first], "package ") {
			continue
		}
		p := Program{code = strings.join(lines[start:end], "\n")}
		for j := end + 1; j < len(lines) && !strings.has_prefix(lines[j], "#") && strings.trim_space(lines[j]) != "```odin"; j += 1 {
			if strings.trim_space(lines[j]) != "```" {
				continue
			}
			expected := make([dynamic]string)
			for k := j + 1; k < len(lines) && strings.trim_space(lines[k]) != "```"; k += 1 {
				if l := strings.trim_right_space(lines[k]); l != "" && strings.trim_space(l) != "..." {
					append(&expected, l)
				}
			}
			p.expected = expected[:]
			break
		}
		append(&out, p)
	}
	return out[:]
}

// Whether `want` appears in `output`'s lines, in order (not necessarily adjacent).
in_order :: proc(output: string, want: []string) -> (missing: string, ok: bool) {
	got := strings.split_lines(normalize(output))
	at := 0
	for w in want {
		for at < len(got) && strings.trim_right_space(got[at]) != w {
			at += 1
		}
		if at == len(got) {
			return w, false
		}
		at += 1
	}
	return "", true
}

build_and_run :: proc(doc: string, n: int, program: Program) -> bool {
	src := fmt.aprintf("docs_check_program_%d.odin", n)
	exe := fmt.aprintf("build/docs_check_program_%d%s", n, ODIN_OS == .Windows ? ".exe" : "")
	if err := os.write_entire_file(src, transmute([]byte)program.code); err != nil {
		fmt.printfln("%s, program %d: cannot write %s", doc, n, src)
		return false
	}
	defer os.remove(src)
	os.make_directory("build")
	state, out, errs, err := os.process_exec({command = {"odin", "build", src, "-file", "-vet", "-strict-style", fmt.aprintf("-out:%s", exe)}}, context.allocator)
	if err != nil || !state.exited || state.exit_code != 0 {
		fmt.printfln("%s, program %d does not build:\n%s%s", doc, n, string(out), string(errs))
		return false
	}
	exe_path, _ := filepath.abs(exe, context.allocator) // process_exec does not resolve a relative program path
	state, out, errs, err = os.process_exec({command = {exe_path}}, context.allocator)
	if err != nil || !state.exited || state.exit_code != 0 {
		fmt.printfln("%s, program %d does not run (exit %d, %v, exited %v):\n%s%s", doc, n, state.exit_code, err, state.exited, string(out), string(errs))
		return false
	}
	if missing, ok := in_order(string(out), program.expected); !ok {
		fmt.printfln("%s, program %d: its output does not show, in order, the line the doc shows:\n    %s", doc, n, missing)
		return false
	}
	return true
}

// MARK: DSL blocks

Tutorial :: struct {
	files:    map[string]string, // tutorial/<file>.writ -> its text so far
	order:    [dynamic]string,
	steps:    int,
	excerpts: int,
}

// An ```odin block (DSL code shares the fence): its first line, the rest, where it starts.
Block :: struct {
	first: string,
	body:  string,
	line:  int,
}

dsl_blocks :: proc(doc: string, text: string, t: ^Tutorial) -> (findings: int) {
	lines := strings.split_lines(text)
	for i := 0; i < len(lines); i += 1 {
		if strings.trim_space(lines[i]) != "```odin" {
			continue
		}
		start := i + 1
		end := start
		for end < len(lines) && strings.trim_space(lines[end]) != "```" {
			end += 1
		}
		block := Block{line = start + 1}
		if start < end {
			block.first = strings.trim_space(lines[start])
			block.body = strings.join(lines[start + 1:end], "\n")
		}
		i = end
		switch {
		case strings.has_prefix(block.first, "// tutorial/"):
			path := strings.trim_prefix(block.first, "// ")
			old, seen := t.files[path]
			if !seen {
				append(&t.order, path)
			}
			t.files[path] = strings.concatenate({old, "\n" if seen else "", block.body, "\n"})
			t.steps += 1
			if msg, ok := compile_tutorial(t); !ok {
				fmt.printfln("%s:%d: the tutorial does not compile after this step:\n%s", doc, block.line, msg)
				findings += 1
			}
		case strings.has_prefix(block.first, "// from content/"):
			t.excerpts += 1
			path := strings.trim_prefix(block.first, "// from ")
			source, ok := read_text(path)
			if !ok || !strings.contains(normalize(source), normalize(block.body)) {
				fmt.printfln("%s:%d: this excerpt is not in %s as written", doc, block.line, path)
				findings += 1
			}
		}
	}
	return
}

normalize :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, "\r\n", "\n")
	return out
}

// The module so far, compiled into a fresh System: no diagnostic allowed, warnings included.
compile_tutorial :: proc(t: ^Tutorial) -> (string, bool) {
	sys := new(arb.System)
	defer free(sys)
	arb.init(sys)
	defer arb.destroy(sys)
	provider := arb.File_Provider{
		user = t,
		list_files = proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
			t := (^Tutorial)(user)
			out := make([dynamic]string, 0, len(t.order), allocator)
			prefix := strings.concatenate({module, "/"}, context.temp_allocator)
			for path in t.order {
				if strings.has_prefix(path, prefix) {
					append(&out, strings.clone(path, allocator))
				}
			}
			return out[:], len(out) > 0
		},
		read_file = proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
			t := (^Tutorial)(user)
			text, ok := t.files[path]
			return transmute([]byte)strings.clone(text, allocator), ok
		},
	}
	result := arb.load_content(sys, provider, {"tutorial"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	if result.ok && len(result.diagnostics) == 0 {
		return "", true
	}
	b := strings.builder_make()
	for d in result.diagnostics {
		arb.write_diagnostic(strings.to_writer(&b), d)
	}
	return strings.to_string(b), false
}

// The guide's final files against content/tutorial (or written there).
tutorial_on_disk :: proc(t: ^Tutorial, write: bool) -> (findings: int) {
	for path in t.order {
		disk := strings.concatenate({"content/", path})
		if write {
			os.make_directory("content/tutorial")
			if err := os.write_entire_file(disk, transmute([]byte)t.files[path]); err != nil {
				fmt.printfln("cannot write %s", disk)
				findings += 1
			}
			continue
		}
		text, ok := read_text(disk)
		if !ok || normalize(text) != t.files[path] {
			fmt.printfln("%s differs from the designer guide's final %s (rewrite it with --write-tutorial)", disk, path)
			findings += 1
		}
	}
	return
}

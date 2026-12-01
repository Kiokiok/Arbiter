#+feature dynamic-literals
package arbiter_tests

import "core:log"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import arb "../arbiter"

UPDATE_GOLDEN :: #config(ARBITER_UPDATE_GOLDEN, false)
GOLDEN_DIR    :: #directory + "/golden/"
CONTENT_DIR   :: #directory + "/../content/"

// MARK: systems

new_system :: proc(seed: u64 = 0) -> ^arb.System {
	sys := new(arb.System, context.allocator)
	arb.init(sys, seed = seed)
	sys.budgets.policy = .Return
	return sys
}

free_system :: proc(sys: ^arb.System) {
	arb.destroy(sys)
	free(sys, context.allocator)
}

// MARK: in-memory file provider

// Paths listed for a module but missing from `files` fail to read (for error tests).
Mem_Files :: struct {
	files:      map[string]string,
	unreadable: []string,
}

mem_provider :: proc(m: ^Mem_Files) -> arb.File_Provider {
	list :: proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
		m := (^Mem_Files)(user)
		prefix := strings.concatenate({module, "/"}, context.temp_allocator)
		out := make([dynamic]string, 0, 8, allocator)
		for path in m.files {
			if strings.has_prefix(path, prefix) {
				append(&out, strings.clone(path, allocator))
			}
		}
		for path in m.unreadable {
			if strings.has_prefix(path, prefix) {
				append(&out, strings.clone(path, allocator))
			}
		}
		return out[:], len(out) > 0
	}
	read :: proc(user: rawptr, path: string, allocator: mem.Allocator) -> ([]byte, bool) {
		m := (^Mem_Files)(user)
		text, ok := m.files[path]
		if !ok {
			return nil, false
		}
		return slice.clone(transmute([]byte)text, allocator), true
	}
	return {user = m, list_files = list, read_file = read}
}

// Compiles in-memory files. The result is owned by `context.allocator`.
compile_files :: proc(sys: ^arb.System, files: map[string]string, modules: []string, unreadable: []string = nil) -> arb.Compile_Result {
	m := Mem_Files{files = files, unreadable = unreadable}
	return arb.load_content(sys, mem_provider(&m), modules, context.allocator)
}

// Loads `source` as the body of module `test`; logs diagnostics and fails the test on error.
load_source :: proc(t: ^testing.T, sys: ^arb.System, source: string, loc := #caller_location) -> bool {
	files := map[string]string{
		"test/module.writ" = "module test\n",
		"test/main.writ"   = source,
	}
	defer delete(files)
	result := compile_files(sys, files, {"test"})
	defer arb.compile_result_destroy(result, context.allocator)
	if !result.ok {
		log.error(diagnostics_text(result.diagnostics, context.temp_allocator), location = loc)
		testing.fail(t, loc)
	}
	return result.ok
}

diagnostics_text :: proc(diags: []arb.Diagnostic, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	for d in diags {
		arb.write_diagnostic(strings.to_writer(&b), d)
	}
	return strings.to_string(b)
}

eval :: proc(t: ^testing.T, sys: ^arb.System, name: string, loc := #caller_location) -> arb.Value {
	id, found := arb.lookup_formula(sys, name)
	testing.expectf(t, found, "formula %s not found", name, loc = loc)
	v, err := arb.eval_formula(sys, id)
	testing.expect_value(t, err, arb.Error.None, loc = loc)
	return v
}

// MARK: on-disk content provider (tests and tools only; the library never reads files)

Disk_Files :: struct {
	root: string, // ends with '/'
}

disk_provider :: proc(d: ^Disk_Files) -> arb.File_Provider {
	list :: proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
		d := (^Disk_Files)(user)
		out := make([dynamic]string, 0, 16, allocator)
		walk(d.root, module, &out, allocator)
		return out[:], len(out) > 0

		walk :: proc(root, rel: string, out: ^[dynamic]string, allocator: mem.Allocator) {
			dir := strings.concatenate({root, rel}, context.temp_allocator)
			infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
			if err != nil {
				return
			}
			for fi in infos {
				child := strings.concatenate({rel, "/", fi.name}, context.temp_allocator)
				if fi.type == .Directory {
					walk(root, child, out, allocator)
				} else if strings.has_suffix(fi.name, ".writ") {
					append(out, strings.clone(child, allocator))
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

// MARK: golden files

// Compares `actual` with `golden/<name>`, or rewrites it with -define:ARBITER_UPDATE_GOLDEN=true.
expect_golden :: proc(t: ^testing.T, name: string, actual: string, loc := #caller_location) {
	path := strings.concatenate({GOLDEN_DIR, name}, context.temp_allocator)
	when UPDATE_GOLDEN {
		err := os.write_entire_file(path, transmute([]byte)actual)
		testing.expectf(t, err == nil, "cannot write %s: %v", path, err, loc = loc)
	} else {
		expected, err := os.read_entire_file_from_path(path, context.temp_allocator)
		if err != nil {
			testing.expectf(t, false, "missing golden file %s (run with -define:ARBITER_UPDATE_GOLDEN=true)", path, loc = loc)
			return
		}
		// Golden files may be checked out with CRLF line endings.
		normalized, _ := strings.remove_all(string(expected), "\r", context.temp_allocator)
		testing.expectf(t, normalized == actual, "%s differs:\n--- expected\n%s--- actual\n%s", name, normalized, actual, loc = loc)
	}
}

// World callbacks for tests that only need targets in range: everyone is 1 apart, in sight,
// and areas contain nobody.
near_world :: proc() -> arb.World_Callbacks {
	return {
		distance      = proc(user: rawptr, a, b: arb.Spot, measure: arb.Tag_Id) -> arb.Number { return arb.num(1) },
		line_of_sight = proc(user: rawptr, a, b: arb.Spot, kind: arb.Tag_Id) -> bool { return true },
		query_area    = proc(user: rawptr, q: arb.Area_Query, out: []arb.Entity) -> int { return 0 },
	}
}

// Gives a testbed_d20 creature its action economy and two level 1 slots back.
refill :: proc(t: ^testing.T, sys: ^arb.System, e: arb.Entity) {
	for name in ([]string{"action", "bonus_action", "reaction"}) {
		arb.resource_set(sys, e, res(t, sys, strings.concatenate({"testbed_d20::", name}, context.temp_allocator)), arb.num(1))
	}
	arb.resource_set(sys, e, res(t, sys, "testbed_d20::spell_slot[1]"), arb.num(2))
}

// Refills `caster`, then uses ability `name` on `targets`; expects it to be used.
use :: proc(t: ^testing.T, sys: ^arb.System, caster: arb.Entity, name: string, targets: ..arb.Entity, loc := #caller_location) -> arb.Use_Result {
	refill(t, sys, caster)
	id, ok := arb.lookup_ability(sys, name)
	testing.expectf(t, ok, "ability %s not found", name, loc = loc)
	r := arb.use_ability(sys, caster, id, {entities = targets})
	testing.expectf(t, r.used || r.cancelled, "%s was not used: %v", name, r.fail, loc = loc)
	return r
}

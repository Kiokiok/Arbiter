/*
writ_check: compiles content the way `load_content` does and prints its diagnostics.

	writ_check <content dir> <module>...

Modules are directories under the content dir, each with a module.writ manifest; their
dependencies load first. Diagnostics are printed in the canonical form,
`path:line:col: error E0301: message`, with the source line and a caret. The exit code is 0
when the content loads (warnings allowed), 1 on errors, 2 on bad usage.

The game's native procedures are not registered here: content that calls one reports it as
unknown.
*/
package writ_check

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import arb "../../arbiter"

main :: proc() {
	os.exit(run(os.args[1:], os.to_writer(os.stdout), os.to_writer(os.stderr)))
}

// The whole tool: diagnostics to `out`, the summary and usage errors to `errs`; the exit code.
run :: proc(args: []string, out, errs: io.Writer) -> int {
	if len(args) < 2 {
		fmt.wprintln(errs, "usage: writ_check <content dir> <module>...")
		return 2
	}
	root := args[0]
	if !os.is_dir(root) {
		fmt.wprintfln(errs, "writ_check: '%s' is not a directory", root)
		return 2
	}
	if !strings.has_suffix(root, "/") && !strings.has_suffix(root, "\\") {
		root = strings.concatenate({root, "/"}, context.temp_allocator)
	}

	sys := new(arb.System)
	defer free(sys)
	if err := arb.init(sys); err != .None {
		fmt.wprintfln(errs, "writ_check: could not initialise the library (%v)", err)
		return 2
	}
	defer arb.destroy(sys)
	sys.budgets.policy = .Return

	disk := Disk{root = root}
	result := arb.load_content(sys, provider(&disk), args[1:], context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	errors, warnings := 0, 0
	for d in result.diagnostics {
		arb.write_diagnostic(out, d)
		if d.severity == .Warning {
			warnings += 1
		} else {
			errors += 1
		}
	}
	if errors > 0 || warnings > 0 {
		fmt.wprintfln(errs, "%d error(s), %d warning(s)", errors, warnings)
	}
	return result.ok ? 0 : 1
}

Disk :: struct {
	root: string, // ends with a separator
}

// Lists a module's .writ files (paths relative to the content dir, `/`-separated) and reads them.
provider :: proc(d: ^Disk) -> arb.File_Provider {
	list :: proc(user: rawptr, module: string, allocator: mem.Allocator) -> ([]string, bool) {
		d := (^Disk)(user)
		out := make([dynamic]string, 0, 16, allocator)
		walk(d.root, module, &out, allocator)
		return out[:], len(out) > 0

		walk :: proc(root, rel: string, out: ^[dynamic]string, allocator: mem.Allocator) {
			infos, err := os.read_all_directory_by_path(strings.concatenate({root, rel}, context.temp_allocator), context.temp_allocator)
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
		d := (^Disk)(user)
		data, err := os.read_entire_file_from_path(strings.concatenate({d.root, path}, context.temp_allocator), allocator)
		return data, err == nil
	}
	return {user = d, list_files = list, read_file = read}
}

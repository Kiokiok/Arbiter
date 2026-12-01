package writ_fuzz

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import arb "../../arbiter"

main :: proc() {
	args := os.args[1:]
	if len(args) < 1 {
		fmt.eprintln("usage: writ_fuzz <content dir> [--from seed] [--cases n] [--count defs]")
		fmt.eprintln("       writ_fuzz <content dir> --replay <seed> <out dir>")
		os.exit(2)
	}
	root := strings.concatenate({args[0], "/"})
	from, cases, count := u64(1), 1000, 300
	for i := 1; i < len(args); i += 1 {
		switch args[i] {
		case "--from", "--cases", "--count", "--replay":
			if i + 1 >= len(args) {
				fmt.eprintfln("writ_fuzz: %s needs a value", args[i])
				os.exit(2)
			}
		}
		switch args[i] {
		case "--from":  from, _ = strconv.parse_u64(args[i + 1]); i += 1
		case "--cases": cases, _ = strconv.parse_int(args[i + 1]); i += 1
		case "--count": count, _ = strconv.parse_int(args[i + 1]); i += 1
		case "--replay":
			if i + 2 >= len(args) {
				fmt.eprintln("writ_fuzz: --replay <seed> <out dir>")
				os.exit(2)
			}
			seed, _ := strconv.parse_u64(args[i + 1])
			replay(root, seed, count, args[i + 2])
			return
		}
	}
	base := load_base(root)
	failures, compiled, used := 0, 0, 0
	for k in 0 ..< cases {
		seed := from + u64(k)
		free_all(context.temp_allocator)
		c := make_case(seed, base, count, context.temp_allocator)
		fmt.eprintf("\rcase %d (%v)        ", seed, c.mode) // a crash leaves its seed on screen
		r := run_case(c)
		compiled += int(r.compiled)
		used += r.used
		if r.failure != .None {
			failures += 1
			fmt.eprintfln("\ncase %d (%v): %v %s (%v); replay with --replay %d <dir>", seed, c.mode, r.failure, r.message, r.took, seed)
		}
	}
	fmt.eprintfln("\n%d cases from %d (%d compiled, %d abilities used), %d failure(s)", cases, from, compiled, used, failures)
	os.exit(failures > 0 ? 1 : 0)
}

replay :: proc(root: string, seed: u64, count: int, out: string) {
	c := make_case(seed, load_base(root), count)
	for f in c.files {
		path, _ := filepath.join({out, f.path})
		os.make_directory_all(filepath.dir(path))
		_ = os.write_entire_file(path, transmute([]byte)f.text)
	}
	fmt.printfln("case %d (%v): %d files in %s (modules: %v)", seed, c.mode, len(c.files), out, c.modules)
}

// MARK: the testbeds on disk

Disk :: struct {
	root: string, // ends with a separator
}

disk_provider :: proc(d: ^Disk) -> arb.File_Provider {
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

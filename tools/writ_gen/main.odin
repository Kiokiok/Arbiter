package writ_gen

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"

main :: proc() {
	if len(os.args) != 4 {
		fmt.eprintln("usage: writ_gen <seed> <count> <dir>")
		os.exit(2)
	}
	seed, seed_ok := strconv.parse_u64(os.args[1])
	count, count_ok := strconv.parse_int(os.args[2])
	if !seed_ok || !count_ok || count < 1 {
		fmt.eprintln("writ_gen: the seed and the count are whole numbers")
		os.exit(2)
	}
	files := generate(seed, count)
	for f in files {
		path, _ := filepath.join({os.args[3], f.path})
		os.make_directory_all(filepath.dir(path))
		if err := os.write_entire_file(path, transmute([]byte)f.text); err != nil {
			fmt.eprintfln("writ_gen: cannot write %s (%v)", path, err)
			os.exit(1)
		}
	}
	fmt.printfln("%d files in %s/gen", len(files), os.args[3])
}

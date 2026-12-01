package arbiter_tests

import "core:testing"
import arb "../arbiter"
import fuzz "../tools/writ_fuzz"
import gen "../tools/writ_gen"

// A short, fixed-seed fuzz run: generated and mutated content compiles without an internal
// error, plays the same twice, and no preview changes the world. Long runs: `writ_fuzz`.
@(test)
test_fuzz_fixed_seeds :: proc(t: ^testing.T) {
	base := fuzz.load_base(CONTENT_DIR, context.temp_allocator)
	testing.expect(t, len(base) > 10)
	compiled, used := 0, 0
	for seed in u64(1) ..= 40 {
		c := fuzz.make_case(seed, base, 150, context.temp_allocator)
		r := fuzz.run_case(c)
		testing.expectf(t, r.failure == .None, "case %d (%v): %v %s", seed, c.mode, r.failure, r.message)
		compiled += int(r.compiled)
		used += r.used
	}
	testing.expectf(t, compiled >= 20 && used >= 100, "%d compiled, %d abilities used", compiled, used)
}

// The generator's contract at the size of a base game: 5,000 definitions, no diagnostic.
@(test)
test_generated_content_compiles :: proc(t: ^testing.T) {
	files := gen.generate(42, 5000, {natives = true}, context.temp_allocator)
	sys := new_system()
	defer free_system(sys)
	testing.expect_value(t, arb.register_native(sys, "gen_bump", proc(n: arb.Number) -> arb.Number { return n }, {.Pure}), arb.Error.None)
	m := make(map[string]string, context.temp_allocator)
	for f in files {
		m[f.path] = f.text
	}
	result := compile_files(sys, m, {"gen"})
	defer arb.compile_result_destroy(result, context.allocator)
	testing.expectf(t, result.ok && len(result.diagnostics) == 0, "%s", diagnostics_text(result.diagnostics, context.temp_allocator))
	n_defs := len(sys.defs.abilities) + len(sys.defs.statuses) + len(sys.defs.effects) + len(sys.defs.formulas) + len(sys.defs.constants)
	testing.expectf(t, n_defs > 3500, "%d definitions", n_defs)
}

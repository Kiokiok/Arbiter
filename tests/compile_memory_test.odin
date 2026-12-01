package arbiter_tests

import "core:testing"
import arb "../arbiter"
import gen "../tools/writ_gen"

// The compiler's scratch limit is exact: content loads with exactly the scratch it needs, and
// one byte less fails with E0404 alone, not a crash, leaving the loaded content as it was. Far
// too little (every region past its reserve) fails the same way.
@(test)
test_compile_scratch_limit :: proc(t: ^testing.T) {
	files := gen.generate(7, 1500, {}, context.temp_allocator)
	m := make(map[string]string, context.temp_allocator)
	for f in files {
		m[f.path] = f.text
	}
	mf := Mem_Files{files = m}
	sys := new_system()
	defer free_system(sys)

	load :: proc(sys: ^arb.System, mf: ^Mem_Files, reserve: int) -> arb.Compile_Result {
		return arb.load_content(sys, mem_provider(mf), {"gen"}, context.allocator, reserve)
	}
	first := load(sys, &mf, arb.COMPILE_RESERVE)
	arb.compile_result_destroy(first, context.allocator)
	testing.expect(t, first.ok)
	need := sys.budgets.high_water[.Compile_Arena]
	defs := sys.defs

	exact := load(sys, &mf, need)
	arb.compile_result_destroy(exact, context.allocator)
	testing.expectf(t, exact.ok, "content needing %d bytes did not load with %d", need, need)
	defs = sys.defs

	for reserve in ([]int{need - 1, 64 << 10}) {
		r := load(sys, &mf, reserve)
		defer arb.compile_result_destroy(r, context.allocator)
		testing.expect(t, !r.ok)
		testing.expectf(t, len(r.diagnostics) == 1 && r.diagnostics[0].code == .Definition_Arena_Full, "reserve %d: %v", reserve, r.diagnostics)
		testing.expect(t, sys.defs == defs) // the previous content stays loaded
	}
}

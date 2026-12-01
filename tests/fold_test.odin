package arbiter_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import arb "../arbiter"
import gen "../tools/writ_gen"

/*
P12c levers a and b: values known at load are folded in Odin with the VM's own operations, and
attributes without modifiers run a folded empty-bucket proc. Folding must change no result:
random expressions (literals with edge values, consts, a run-time value so folding is partial,
every operator and foldable builtin) and generated content's attributes are evaluated with
folding and without, and compared bit for bit.
*/
@(test)
test_folding_changes_nothing :: proc(t: ^testing.T) {
	N :: 2000
	rng := u64(0x9e3779b97f4a7c15)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "C0 :: const 3\nC1 :: const -0.25\n")
	for i in 0 ..< N {
		fmt.sbprintf(&b, "F%d :: formula {{\n    x := range(1, 3)\n    return ", i)
		random_number(&b, &rng, 5)
		strings.write_string(&b, "\n}\n")
	}
	source := strings.to_string(b)

	values :: proc(t: ^testing.T, source: string, fold: bool, out: []arb.Value) -> bool {
		sys := new_system()
		defer free_system(sys)
		sys.testing_no_fold = !fold
		if !load_source(t, sys, source) {
			return false
		}
		for &v, i in out {
			id, _ := arb.lookup_formula(sys, fmt.tprintf("test::F%d", i))
			v, _ = arb.eval_formula(sys, id)
		}
		return true
	}
	folded, plain := make([]arb.Value, N, context.temp_allocator), make([]arb.Value, N, context.temp_allocator)
	if !values(t, source, true, folded) || !values(t, source, false, plain) {
		return
	}
	differ := 0
	for i in 0 ..< N {
		if folded[i].raw != plain[i].raw {
			if differ < 5 {
				testing.expectf(t, false, "F%d: folded %v, not folded %v", i, folded[i].num, plain[i].num)
			}
			differ += 1
		}
	}
	testing.expectf(t, differ == 0, "%d of %d formulas differ", differ, N)

	// Generated content: every attribute of every template, empty-bucket procs and folding.
	files := gen.generate(11, 1500, {}, context.temp_allocator)
	m := make(map[string]string, context.temp_allocator)
	for f in files {
		m[f.path] = f.text
	}
	mf := Mem_Files{files = m}
	attributes :: proc(t: ^testing.T, mf: ^Mem_Files, fold: bool) -> []arb.Number {
		sys := new_system()
		defer free_system(sys)
		sys.testing_no_fold = !fold
		r := arb.load_content(sys, mem_provider(mf), {"gen"}, context.allocator)
		defer arb.compile_result_destroy(r, context.allocator)
		testing.expect(t, r.ok)
		out := make([dynamic]arb.Number, context.temp_allocator)
		for template in 1 ..< len(sys.defs.templates) {
			e, _ := arb.spawn(sys, arb.Template_Id(template))
			for a in 1 ..< len(sys.defs.attributes) {
				append(&out, arb.get(sys, e, arb.Attribute_Id(a)))
			}
			arb.destroy_entity(sys, e)
		}
		return out[:]
	}
	with, without := attributes(t, &mf, true), attributes(t, &mf, false)
	testing.expect(t, len(with) > 100 && len(with) == len(without))
	for i in 0 ..< min(len(with), len(without)) {
		if with[i] != without[i] {
			testing.expectf(t, false, "attribute read %d: folded %v, not folded %v", i, with[i], without[i])
			break
		}
	}
}

@(private="file")
NUMBERS := [?]string{"0", "1", "-1", "2", "0.5", "7.25", "-3.75", "100", "1000000", "99999999999999", "C0", "C1", "x", "x", "x"}

@(private="file")
ARITH := [?]string{" + ", " - ", " * ", " / "}
@(private="file")
MIN_MAX := [?]string{"min(", "max("}
@(private="file")
ABS_FLOOR := [?]string{"abs(", "floor("}
@(private="file")
BOOLS := [?]string{"true", "false"}
@(private="file")
COMPARE := [?]string{" < ", " <= ", " > ", " >= ", " == ", " != "}
@(private="file")
LOGIC := [?]string{" && ", " || "}

@(private="file")
next :: proc(rng: ^u64, n: int) -> int {
	rng^ = rng^ * 6364136223846793005 + 1442695040888963407
	return int((rng^ >> 33) % u64(n))
}

@(private="file")
random_number :: proc(b: ^strings.Builder, rng: ^u64, depth: int) {
	if depth == 0 || next(rng, 4) == 0 {
		strings.write_string(b, NUMBERS[next(rng, len(NUMBERS))])
		return
	}
	switch next(rng, 11) {
	case 0, 1, 2, 3:
		strings.write_string(b, "(")
		random_number(b, rng, depth - 1)
		strings.write_string(b, ARITH[next(rng, len(ARITH))])
		random_number(b, rng, depth - 1)
		strings.write_string(b, ")")
	case 4:
		strings.write_string(b, "-(")
		random_number(b, rng, depth - 1)
		strings.write_string(b, ")")
	case 5:
		strings.write_string(b, "(")
		random_bool(b, rng, depth - 1)
		strings.write_string(b, " ? ")
		random_number(b, rng, depth - 1)
		strings.write_string(b, " : ")
		random_number(b, rng, depth - 1)
		strings.write_string(b, ")")
	case 6, 7:
		strings.write_string(b, MIN_MAX[next(rng, len(MIN_MAX))])
		random_number(b, rng, depth - 1)
		for _ in 0 ..< 1 + next(rng, 2) {
			strings.write_string(b, ", ")
			random_number(b, rng, depth - 1)
		}
		strings.write_string(b, ")")
	case 8:
		strings.write_string(b, "clamp(")
		random_number(b, rng, depth - 1)
		strings.write_string(b, ", ")
		random_number(b, rng, depth - 1)
		strings.write_string(b, ", ")
		random_number(b, rng, depth - 1)
		strings.write_string(b, ")")
	case 9, 10:
		strings.write_string(b, ABS_FLOOR[next(rng, len(ABS_FLOOR))])
		random_number(b, rng, depth - 1)
		strings.write_string(b, ")")
	}
}

@(private="file")
random_bool :: proc(b: ^strings.Builder, rng: ^u64, depth: int) {
	if depth == 0 || next(rng, 5) == 0 {
		strings.write_string(b, BOOLS[next(rng, len(BOOLS))])
		return
	}
	switch next(rng, 4) {
	case 0, 1:
		strings.write_string(b, "(")
		random_number(b, rng, depth - 1)
		strings.write_string(b, COMPARE[next(rng, len(COMPARE))])
		random_number(b, rng, depth - 1)
		strings.write_string(b, ")")
	case 2:
		strings.write_string(b, "(")
		random_bool(b, rng, depth - 1)
		strings.write_string(b, LOGIC[next(rng, len(LOGIC))])
		random_bool(b, rng, depth - 1)
		strings.write_string(b, ")")
	case 3:
		strings.write_string(b, "!(")
		random_bool(b, rng, depth - 1)
		strings.write_string(b, ")")
	}
}

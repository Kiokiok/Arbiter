#+feature dynamic-literals
package arbiter_tests

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import arb "../arbiter"

@(private="file")
Num_Case :: struct {
	src:  string,
	want: f64,
}

@(private="file")
Bool_Case :: struct {
	src:  string,
	want: bool,
}

// Every expression form (REPL-style): each case becomes `F<i> :: formula <src>`.
@(private="file")
NUMBER_CASES := []Num_Case{
	// literals
	{"0", 0}, {"42", 42}, {"1.5", 1.5}, {"0.25", 0.25}, {"50%", 0.5}, {"12.5%", 0.125}, {"100%", 1},
	// precedence and associativity
	{"1 + 2 * 3", 7}, {"(1 + 2) * 3", 9}, {"10 - 4 - 3", 3}, {"48 / 4 / 2", 6},
	{"2 * 3 + 4 * 5", 26}, {"-2 * 3", -6}, {"-(2 + 3)", -5}, {"--4", 4}, {"1 - -1", 2},
	// conventional precedence: * and / before + and -, left to right within a level
	{"2 + 2 * 3", 8}, {"2 * 3 + 2", 8}, {"2 + 3 * 4 - 6 / 2", 11}, {"20 / 2 * 5", 50},
	{"10 - 2 - 3", 5}, {"100 / 10 / 2", 5}, {"8 - 3 + 2", 7}, {"2 * 3 * 4", 24},
	{"-2 + 3", 1}, {"2 * -3", -6}, {"-2 * -3", 6}, {"-3 - -2", -1},
	// parentheses change the order
	{"(2 + 2) * 3", 12}, {"((2 + 2)) * 3", 12}, {"(2 + 2) * (3 + 1)", 16}, {"2 * (3 + 2)", 10},
	{"(2 * 3) + 2", 8}, {"10 - (2 - 3)", 11}, {"100 / (10 / 2)", 20}, {"(8 - 3) + 2", 7},
	{"-(2 + 3) * 2", -10}, {"((1 + 2) * (3 + 4)) / (5 - 2)", 7}, {"(((((1)))))", 1},
	{"(1d1 + 1) * 3", 6}, {"max(1, 2) * (3 + max(4, 1))", 14}, {"(true ? 2 : 3) + 1", 3},
	// arithmetic semantics
	{"7 / 2", 3.5}, {"-7 / 2", -3.5}, {"5 / 0", 0}, {"1.5 * 1.5", 2.25}, {"150% * 10", 15},
	// builtins
	{"min(3, 1, 2)", 1}, {"max(3, 1, 2)", 3}, {"min(-1, 1)", -1}, {"max(2.5, 2)", 2.5},
	{"clamp(5, 0, 3)", 3}, {"clamp(-5, 0, 3)", 0}, {"clamp(2, 0, 3)", 2}, {"clamp(2, 5, 3)", 3},
	{"abs(-4.5)", 4.5}, {"abs(4)", 4}, {"abs(0)", 0},
	// ternary
	{"true ? 1 : 2", 1}, {"false ? 1 : 2", 2}, {"1 < 2 ? 10 : 20", 10},
	{"false ? 1 : true ? 2 : 3", 2}, {"false ? 1 : false ? 2 : 3", 3},
	{"(true ? 2 : 3) * 10", 20},
	// names
	{"Base + 1", 11}, {"Half * 4", 2}, {"Derived", 21}, {"Scaled", 5},
	// layout: an expression continues on the next line after an operator, or inside parentheses
	{"1 +\n    2", 3}, {"(1\n    + 2)", 3}, {"max(1,\n    7)", 7},
	// deterministic dice: one-sided dice and empty pools
	{"roll(3d1)", 3}, {"d1 + d1", 2}, {"roll(dice(0, 6))", 0}, {"roll(dice(2, 0))", 0}, {"roll(dice(-3, 6))", 0},
	{"roll(dice(2.9, 1))", 2},
}

@(private="file")
BOOL_CASES := []Bool_Case{
	{"true", true}, {"false", false}, {"!true", false}, {"!!true", true},
	{"1 < 2", true}, {"2 < 1", false}, {"2 <= 2", true}, {"3 > 2", true}, {"2 >= 3", false},
	{"1 == 1", true}, {"1 == 2", false}, {"1 != 2", true}, {"0.5 == 50%", true},
	{"true == true", true}, {"true != false", true},
	{"true && false", false}, {"true || false", true}, {"false || false", false},
	{"1 < 2 && 2 < 3", true}, {"1 < 2 && 3 < 2 || true", true}, {"false && false || true", true},
	{"true || false && false", true}, // && binds tighter than ||
	{"(true || false) && false", false},
	{"!false && false", false}, {"!(false && false)", true}, // unary binds tightest
	{"Flag && Base > 5", true},
	// arithmetic before comparison, relational before equality (C-family convention)
	{"1 + 2 < 4", true}, {"2 * 3 >= 6", true}, {"1 + 2 == 3", true}, {"2 + 2 != 2 * 2", false},
	{"1 < 2 == 3 < 4", true}, {"true == 1 < 2", true}, {"1 > 2 == false", true},
	{"(1 < 2) == (3 < 4)", true}, {"1 < 2 && 3 > 2", true}, {"1 == 1 || 1 == 2 && false", true},
	// fixed range bounds are deterministic
	{"range(5, 5) == 5", true}, {"range(3.9, 3.2) == 3", true},
}

@(private="file")
SHARED_DECLS :: `
Base    :: const 10
Half    :: const 1 / 2
Derived :: formula Base * 2 + 1
Scaled  :: formula Half * Base
Flag    :: const true
`

@(test)
test_eval_every_form :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, SHARED_DECLS)
	for c, i in NUMBER_CASES {
		fmt.sbprintf(&b, "N%d :: formula %s\n", i, c.src)
	}
	for c, i in BOOL_CASES {
		fmt.sbprintf(&b, "B%d :: formula %s\n", i, c.src)
	}

	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, strings.to_string(b)) {
		return
	}

	for c, i in NUMBER_CASES {
		name := fmt.tprintf("test::N%d", i)
		id, _ := arb.lookup_formula(sys, name)
		testing.expectf(t, arb.formula_type(sys, id) == .Number, "%q: not a number", c.src)
		v := eval(t, sys, name)
		testing.expectf(t, v.num == arb.num_from_f64(c.want), "%q = %v, want %v", c.src, arb.to_f64(v.num), c.want)
	}
	for c, i in BOOL_CASES {
		v := eval(t, sys, fmt.tprintf("test::B%d", i))
		testing.expectf(t, v.b == c.want, "%q = %v, want %v", c.src, v.b, c.want)
	}
}

@(test)
test_inexact_literals_round_down :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, "Third :: const 1 / 3\nTenth :: const 0.1\nNeg :: const -1 / 3\n") {
		return
	}
	third, _ := arb.lookup_const(sys, "test::Third")
	tenth, _ := arb.lookup_const(sys, "test::Tenth")
	neg, _ := arb.lookup_const(sys, "test::Neg")
	v, _ := arb.const_value(sys, third)
	testing.expect_value(t, v.num.i, 21845)
	v, _ = arb.const_value(sys, tenth)
	testing.expect_value(t, v.num.i, 6553) // floor(0.1 * 65536)
	v, _ = arb.const_value(sys, neg)
	testing.expect_value(t, v.num.i, -21846)
}

@(test)
test_consts_are_folded :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, "A :: const 2 * B + 1\nB :: const max(3, 4)\nD :: const 2d6\nC :: formula A * 2\n") {
		return
	}
	a, found := arb.lookup_const(sys, "test::A")
	testing.expect(t, found)
	v, type := arb.const_value(sys, a)
	testing.expect_value(t, type, arb.Value_Type.Number)
	testing.expect_value(t, v.num, arb.num(9)) // declared before B: order does not matter

	d, _ := arb.lookup_const(sys, "test::D")
	v, type = arb.const_value(sys, d)
	testing.expect_value(t, type, arb.Value_Type.Dice)
	testing.expect_value(t, v.dice, arb.Dice{2, 6})

	// A formula using a const compiles to a single constant load.
	c, _ := arb.lookup_formula(sys, "test::C")
	body := sys.defs.procs[sys.defs.formulas[c].body]
	testing.expect_value(t, eval(t, sys, "test::C").num, arb.num(18))
	testing.expect(t, body.len <= 4)
}

@(test)
test_lookup :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)

	_, found := arb.lookup_formula(sys, "test::X")
	testing.expect(t, !found) // nothing loaded yet

	if !load_source(t, sys, "X :: formula 1\nK :: const 2\n") {
		return
	}
	_, found = arb.lookup_formula(sys, "test::X")
	testing.expect(t, found)
	_, found = arb.lookup_formula(sys, "X")
	testing.expect(t, !found) // names are qualified
	_, found = arb.lookup_formula(sys, "test::K")
	testing.expect(t, !found) // a const, not a formula
	_, found = arb.lookup_const(sys, "test::K")
	testing.expect(t, found)
	_, found = arb.lookup_formula(sys, "test::Missing")
	testing.expect(t, !found)
}

@(test)
test_modules_have_separate_namespaces :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	files := map[string]string{
		"alpha/module.writ"     = "module alpha\nValue :: formula 1\n",
		"beta/module.writ"      = "module beta\n",
		"beta/sub/values.writ"  = "Value :: formula 2\nOther :: formula Value + 10\n",
	}
	defer delete(files)
	result := compile_files(sys, files, {"alpha", "beta"})
	defer arb.compile_result_destroy(result, context.allocator)
	testing.expect(t, result.ok, diagnostics_text(result.diagnostics, context.temp_allocator))
	testing.expect_value(t, eval(t, sys, "alpha::Value").num, arb.num(1))
	testing.expect_value(t, eval(t, sys, "beta::Value").num, arb.num(2))
	testing.expect_value(t, eval(t, sys, "beta::Other").num, arb.num(12))
}

@(test)
test_failed_load_keeps_previous_content :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, "X :: formula 1\n") {
		return
	}

	files := map[string]string{"test/module.writ" = "module test\n", "test/main.writ" = "X :: formula oops\n"}
	defer delete(files)
	result := compile_files(sys, files, {"test"})
	testing.expect(t, !result.ok)
	arb.compile_result_destroy(result, context.allocator)
	testing.expect_value(t, eval(t, sys, "test::X").num, arb.num(1))

	if !load_source(t, sys, "Y :: formula 2\n") {
		return
	}
	_, found := arb.lookup_formula(sys, "test::X")
	testing.expect(t, !found)
	testing.expect_value(t, eval(t, sys, "test::Y").num, arb.num(2))
}

// The provider may list files in any order; the compiled output must not depend on it.
@(test)
test_compile_is_deterministic :: proc(t: ^testing.T) {
	src_a := "A1 :: formula 1 + 2\nA2 :: formula d20 > 10 ? 3 : 4\n"
	src_b := "B1 :: const 7\nB2 :: formula B1 * 2.5\n"
	code: [2][]arb.Instr
	consts: [2][]arb.Value
	systems: [2]^arb.System
	for i in 0 ..< 2 {
		files := make(map[string]string, context.allocator)
		defer delete(files)
		// Different insertion order gives a different map iteration order.
		if i == 0 {
			files["m/module.writ"] = "module m\n"
			files["m/a.writ"] = src_a
			files["m/b.writ"] = src_b
		} else {
			files["m/b.writ"] = src_b
			files["m/a.writ"] = src_a
			files["m/module.writ"] = "module m\n"
		}
		systems[i] = new_system()
		result := compile_files(systems[i], files, {"m"})
		testing.expect(t, result.ok)
		arb.compile_result_destroy(result, context.allocator)
		code[i] = systems[i].defs.code
		consts[i] = systems[i].defs.consts
	}
	defer free_system(systems[0])
	defer free_system(systems[1])
	testing.expect(t, mem.compare(mem.slice_to_bytes(code[0]), mem.slice_to_bytes(code[1])) == 0)
	testing.expect(t, mem.compare(mem.slice_to_bytes(consts[0]), mem.slice_to_bytes(consts[1])) == 0)
}

@(test)
test_eval_does_not_allocate :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, "X :: formula max(d20, d20) + roll(dice(3, 6)) * 1.5\n") {
		return
	}
	id, _ := arb.lookup_formula(sys, "test::X")

	saved, saved_temp := context.allocator, context.temp_allocator
	context.allocator = mem.panic_allocator()
	context.temp_allocator = mem.panic_allocator()
	for _ in 0 ..< 100 {
		_, err := arb.eval_formula(sys, id)
		testing.expect_value(t, err, arb.Error.None)
	}
	context.allocator, context.temp_allocator = saved, saved_temp
}

@(test)
test_instruction_budget :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	if !load_source(t, sys, "Sum :: formula d1 + d1 + d1 + d1\nMany :: formula roll(dice(1000, 6))\n") {
		return
	}
	sum, _ := arb.lookup_formula(sys, "test::Sum")
	many, _ := arb.lookup_formula(sys, "test::Many")

	_, err := arb.eval_formula(sys, sum)
	testing.expect_value(t, err, arb.Error.None)

	sys.instruction_budget = 5
	_, err = arb.eval_formula(sys, sum)
	testing.expect_value(t, err, arb.Error.Budget_Exceeded)

	// Every die counts against the budget.
	sys.instruction_budget = 500
	_, err = arb.eval_formula(sys, many)
	testing.expect_value(t, err, arb.Error.Budget_Exceeded)
	testing.expect(t, sys.budgets.overflows[.Instructions] == 2)
}

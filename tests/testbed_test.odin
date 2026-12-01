package arbiter_tests

import "core:testing"
import arb "../arbiter"

@(test)
test_testbeds_compile_from_disk :: proc(t: ^testing.T) {
	sys := new_system(seed = 11)
	defer free_system(sys)

	disk := Disk_Files{root = CONTENT_DIR}
	result := arb.load_content(sys, disk_provider(&disk), {"testbed_d20", "testbed_bands"}, context.allocator)
	defer arb.compile_result_destroy(result, context.allocator)
	// Shipped content must be clean: no errors and no warnings.
	testing.expect(t, len(result.diagnostics) == 0, diagnostics_text(result.diagnostics, context.temp_allocator))
	if !result.ok {
		return
	}

	bonus, _ := arb.lookup_const(sys, "testbed_d20::Attack_Bonus")
	v, _ := arb.const_value(sys, bonus)
	testing.expect_value(t, v.num, arb.num(5))

	for _ in 0 ..< 500 {
		hp := arb.to_int(eval(t, sys, "testbed_d20::Level_Up_Hp").num)
		testing.expect(t, hp >= 5 && hp <= 8)

		move := arb.to_int(eval(t, sys, "testbed_bands::Move_Roll").num)
		testing.expect(t, move >= 3 && move <= 13)
		severe := arb.to_int(eval(t, sys, "testbed_bands::Severe_Harm").num)
		testing.expect(t, severe >= 3 && severe <= 5)
		recovery := arb.to_f64(eval(t, sys, "testbed_bands::Recovery").num)
		testing.expect(t, recovery >= -3 && recovery <= -0.5)
	}
}

@(test)
test_instruction_encoding :: proc(t: ^testing.T) {
	for sbx in ([]i16{0, 1, -1, 32767, -32768}) {
		i := arb.encode_asbx(.Jmp, 7, sbx)
		testing.expect_value(t, arb.instr_op(i), arb.Opcode.Jmp)
		testing.expect_value(t, arb.instr_a(i), 7)
		testing.expect_value(t, arb.instr_sbx(i), sbx)
	}
	i := arb.encode_abc(.Add, 1, 2, 255)
	testing.expect_value(t, arb.instr_b(i), 2)
	testing.expect_value(t, arb.instr_c(i), 255)
	testing.expect_value(t, arb.instr_bx(arb.encode_abx(.Loadk, 0, 65535)), 65535)
}

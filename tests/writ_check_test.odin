package arbiter_tests

import "core:strings"
import "core:testing"
import writ_check "../tools/writ_check"

@(private="file")
check :: proc(args: ..string) -> (code: int, out, errs: string) {
	o := strings.builder_make(context.temp_allocator)
	e := strings.builder_make(context.temp_allocator)
	code = writ_check.run(args, strings.to_writer(&o), strings.to_writer(&e))
	return code, strings.to_string(o), strings.to_string(e)
}

@(test)
test_writ_check :: proc(t: ^testing.T) {
	// The shipped content, the mod included: clean.
	code, out, errs := check(CONTENT_DIR, "testbed_d20", "testbed_bands", "testbed_mod")
	testing.expect_value(t, code, 0)
	testing.expectf(t, out == "" && errs == "", "%s%s", out, errs)

	// Broken content: the canonical diagnostics, a summary, exit code 1.
	code, out, errs = check(#directory + "/fixtures", "broken")
	testing.expect_value(t, code, 1)
	expect_golden(t, "writ_check_broken.txt", out)
	testing.expect_value(t, errs, "1 error(s), 1 warning(s)\n")

	code, _, errs = check(CONTENT_DIR)
	testing.expect_value(t, code, 2)
	testing.expect(t, strings.has_prefix(errs, "usage:"))
	code, _, _ = check(#directory + "/nowhere", "x")
	testing.expect_value(t, code, 2)
}

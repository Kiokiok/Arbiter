package arbiter_tests

import "core:os"
import "core:strings"
import "core:testing"

// Odin's fmt reads '{' in a format string as an argument index ("{0}"), so a diagnostic
// format string must never contain an opening brace: pass such text through "%s" instead.
@(test)
test_no_braces_in_diagnostic_formats :: proc(t: ^testing.T) {
	dir := #directory + "/../arbiter/"
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	testing.expect(t, err == nil)
	callers := []string{"report(", "report_path(", "warn(", "error_at(", "error_after_previous("}
	for fi in infos {
		if !strings.has_suffix(fi.name, ".odin") {
			continue
		}
		data, _ := os.read_entire_file_from_path(fi.fullpath, context.temp_allocator)
		text := string(data)
		line_no := 0
		for line in strings.split_lines_iterator(&text) {
			line_no += 1
			for caller in callers {
				at := strings.index(line, caller)
				if at < 0 {
					continue
				}
				// The format is the first string literal after the caller's opening parenthesis.
				rest := line[at:]
				open := strings.index_byte(rest, '"')
				if open < 0 {
					continue
				}
				close := strings.index_byte(rest[open + 1:], '"')
				if close < 0 {
					continue
				}
				format := rest[open + 1:][:close]
				testing.expectf(t, !strings.contains_rune(format, '{'), "%s:%d: brace in format %q", fi.name, line_no, format)
			}
		}
	}
}

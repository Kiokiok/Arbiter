#+feature dynamic-literals
package arbiter_tests

import "core:strings"
import "core:testing"
import arb "../arbiter"

// String literals (P8b): ids of things the rules do not model, passed to natives.
@(private="file")
STRING_SOURCE :: `
hp :: resource { max = 20 }
Potion_Id :: const "potion_of_healing"
Quote     :: const "say \"hi\"\t\\"

Drink :: ability {
    target   = self
    requires = @has_item_in_inventory(caster, Potion_Id)
    resolve  {
        id := "potion_of_healing"                   // the same text: stored once
        @remove_item(caster, id)
        modify(caster.hp, 5)
    }
}
Pick :: ability {
    target  = self
    resolve { @remove_item(caster, $hp > 10 ? "elixir" : "potion_of_healing") }   // one of two literals
}
`

@(private="file")
inventory: [4]string

@(private="file")
has_item_in_inventory :: proc(sys: ^arb.System, e: arb.Entity, item: string) -> bool {
	for it in inventory {
		if it == item {
			return true
		}
	}
	return false
}

@(private="file")
remove_item :: proc(sys: ^arb.System, e: arb.Entity, item: string) {
	for &it in inventory {
		if it == item {
			it = ""
			return
		}
	}
}

@(test)
test_string_literals :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	inventory = {}
	testing.expect_value(t, arb.register_native(sys, "has_item_in_inventory", has_item_in_inventory, {.Pure}), arb.Error.None)
	testing.expect_value(t, arb.register_native(sys, "remove_item", remove_item), arb.Error.None)
	if !load_source(t, sys, STRING_SOURCE) {
		return
	}
	e := spawn_ok(t, sys)
	hp := res(t, sys, "test::hp")
	arb.resource_set(sys, e, hp, arb.num(10))
	drink, _ := arb.lookup_ability(sys, "test::Drink")
	pick, _ := arb.lookup_ability(sys, "test::Pick")

	// Without the item: refused by `requires`. With it: used, and the item is gone.
	ok, fail := arb.can_use(sys, e, drink, {})
	testing.expect(t, !ok && fail.reason == .Requirements)
	inventory[0] = "potion_of_healing"
	r := arb.use_ability(sys, e, drink, {})
	testing.expect(t, r.used)
	testing.expect_value(t, inventory[0], "")
	testing.expect_value(t, arb.to_int(arb.resource_get(sys, e, hp)), 15)

	// A choice between two literals.
	inventory[1] = "elixir"
	arb.use_ability(sys, e, pick, {})
	testing.expect_value(t, inventory[1], "")

	// String consts read from Odin; escapes decoded.
	q, _ := arb.lookup_const(sys, "test::Quote")
	v, type := arb.const_value(sys, q)
	testing.expect_value(t, type, arb.Value_Type.String)
	testing.expect_value(t, arb.string_value(sys, v), "say \"hi\"\t\\")
	p, _ := arb.lookup_const(sys, "test::Potion_Id")
	pv, _ := arb.const_value(sys, p)
	testing.expect_value(t, arb.string_value(sys, pv), "potion_of_healing")
}

// At most 1,024 bytes per literal.
@(test)
test_string_length_limit :: proc(t: ^testing.T) {
	sys := new_system()
	defer free_system(sys)
	literal :: proc(n: int) -> string {
		return strings.concatenate({"A :: const \"", strings.repeat("x", n, context.temp_allocator), "\"\n"}, context.temp_allocator)
	}
	files := map[string]string{"test/module.writ" = "module test\n", "test/main.writ" = literal(1024)}
	defer delete(files)
	r := compile_files(sys, files, {"test"})
	testing.expect(t, r.ok)
	arb.compile_result_destroy(r, context.allocator)
	files["test/main.writ"] = literal(1025)
	r = compile_files(sys, files, {"test"})
	defer arb.compile_result_destroy(r, context.allocator)
	testing.expect(t, !r.ok && len(r.diagnostics) == 1 && r.diagnostics[0].code == .Invalid_String)
}

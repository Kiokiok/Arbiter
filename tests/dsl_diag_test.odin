package arbiter_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import arb "../arbiter"

@(private="file")
MODULE_BASE :: `Stat :: pipeline { flat: sum, result = base + flat }
hp :: attribute { pipeline = Stat, base = 10 }
Bonus :: const 2
Hexed :: status { modifiers { hp.flat = -1 } }
Hurt :: effect(t: Entity) { apply_status(t, Hexed, t) }
mood :: tag { calm, angry }
grunt :: template { attributes { hp = 5 } }
`

@(private="file")
Diag_Case :: struct {
	name:       string,          // golden file: golden/diag/<name>.txt
	code:       arb.Diag_Code,   // must appear in the output
	source:     string,          // body of test/main.writ ("" = none)
	files:      []string,        // extra (path, text) pairs, flattened
	modules:    []string,        // default {"test"}
	unreadable: []string,
	loads:      bool,            // warnings only: the content must still load
}

@(private="file")
CASES := []Diag_Case{
	{name = "E0001_unexpected_character", code = .Unexpected_Character, source = "X :: const 1 ~ 2\nY :: formula 3 ` 4\n"},
	{name = "E0002_unterminated_comment", code = .Unterminated_Comment, source = "X :: const 1\n/* never /* closed */\n"},
	{name = "E0003_invalid_number", code = .Invalid_Number,
		source = "A :: const 5x\nB :: const 1234567890123456789\nC :: const 1.5d6\nD :: const 999999999999999\n"},
	{name = "E0004_invalid_dice", code = .Invalid_Dice, source = "A :: const 0d6\nB :: const d0\nC :: const 2000d6\n"},
	{name = "E0005_unterminated_string", code = .Unterminated_String,
		source = "A :: const \"no end\nB :: const \"fine\"\nC :: const \"ends with the file"},
	{name = "E0006_invalid_string", code = .Invalid_String,
		source = "A :: const \"bad \\q escape\"\nC :: const \"fine: \\\" \\\\ \\n \\t\"\n"},
	{name = "E0303_strings", code = .Type_Mismatch, source =
		"hp :: resource { max = 20 }\n" +
		"A :: const \"abc\" + 1\n" +
		"B :: const \"x\" == \"y\"\n" +
		"f :: effect(x: Entity) {\n    y := 1\n    y = \"s\"\n    modify(x.hp, \"s\")\n    switch \"a\" {\n    case \"a\":\n    }\n}\n"},
	{name = "E0307_string_parameters", code = .Invalid_Value,
		source = "e :: effect(x: Entity, s: String) { }\nEv :: event(s: String)\n"},
	{name = "E0101_expected_token", code = .Expected_Token,
		source = "A :: const (1 + 2\nB :: const max(1, 2\nC :: const true ? 1\nD : const 1\nE :: const 1 2\n"},
	{name = "E0102_expected_expression", code = .Expected_Expression, source = "A :: const 1 +\nB :: const * 2\nC :: const ()\n"},
	{name = "E0103_expected_declaration", code = .Expected_Declaration,
		source = "A :: 1\nOk1 :: const 1\n42\nOk2 :: const 2\nmodule test\nOk3 :: const 3\nB :: const 1 C :: const 2\n" +
		"Initiative :: turn_rules { initiative = 1 }\nOk4 :: const 4\n"},
	{name = "E0201_module_not_found", code = .Module_Not_Found, modules = {"missing"}},
	{name = "E0202_missing_manifest", code = .Missing_Manifest, files = {"nomanifest/a.writ", "X :: const 1\n"}, modules = {"nomanifest"}},
	{name = "E0203_module_name_mismatch", code = .Module_Name_Mismatch, files = {"wrong/module.writ", "module other\n"}, modules = {"wrong"}},
	{name = "E0204_unreadable_file", code = .Unreadable_File, unreadable = {"test/gone.writ"}},
	{name = "E0205_duplicate_declaration", code = .Duplicate_Declaration, source = "X :: const 1\nY :: const 2\nX :: formula 3\n"},
	{name = "E0301_unknown_name", code = .Unknown_Name,
		source = "Armor :: const 10\nA :: const Armr + 1\nB :: const Zzz\nC :: formula mx(1, 2)\nD :: formula rolll(2d6)\n"},
	{name = "E0302_declaration_cycle", code = .Declaration_Cycle,
		source = "A :: const B + 1\nB :: const C * 2\nC :: const A\nSelf :: formula Self + 1\n"},
	{name = "E0303_type_mismatch", code = .Type_Mismatch,
		source = "A :: const true + 1\nB :: const 1 ? 2 : 3\nC :: formula roll(5)\nD :: const true ? 1 : false\nE :: const 1 == true\nF :: const !1\nG :: const 1 && true\nH :: formula range(1, true)\nI :: const 1 < 2 < 3\n"},
	{name = "E0304_wrong_argument_count", code = .Wrong_Argument_Count, source = "A :: const abs(1, 2)\nB :: const max(1)\nC :: const clamp(1, 2)\nD :: const dice(1)\nE :: formula range(1)\nF :: formula range(1, 2, 3)\n"},
	{name = "E0305_not_constant", code = .Not_Constant, source = "Hit :: const d20 + 5\nDmg :: formula roll(2d6)\nUses :: const Dmg * 2\nPick :: const range(1, 6)\n"},
	{name = "E0306_not_callable", code = .Not_Callable, source = "Base :: const 1\nA :: const max\nB :: formula Base(2)\n"},
	// World declarations (P2).
	{name = "E0101_block_syntax", code = .Expected_Token, source =
		"Stat :: pipeline { flat: sum, result = base }\n" +
		"A :: attribute { pipeline = Stat base = 1 }\n" +
		"B :: pipeline { flat: , result = base }\n" +
		"C :: resource[1..] { max = 1 }\n" +
		"D :: template { tags { creature.\n" +
		"E :: attribute { pipeline = Stat\n" +
		"big :: resource[1..100] { max = 1 }\n"},
	{name = "E0301_unknown_world_names", code = .Unknown_Name, source =
		"Stat :: pipeline { flat: sum, result = base }\n" +
		"strength :: attribute { pipeline = Stat }\n" +
		"a :: attribute { pipeline = Stats }\n" +
		"b :: attribute { pipeline = Stat, derived = self.strenght }\n" +
		"damage :: tag { fire }\n" +
		"t :: template { tags { damage.ice }, attributes { strenght = 1 }, resources { mana = 2 } }\n"},
	{name = "E0302_attribute_cycle", code = .Declaration_Cycle, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"a :: attribute { pipeline = Stat, derived = self.b + 1 }\n" +
		"b :: attribute { pipeline = Stat, derived = self.c }\n" +
		"c :: attribute { pipeline = Stat, base = 1, max = self.a }\n" +
		"s :: attribute { pipeline = Stat, base = 1, min = self.s }\n" +  // depends on itself directly
		"fine :: attribute { pipeline = Stat, derived = self.fine2 }\n" +
		"fine2 :: attribute { pipeline = Stat, base = 3 }\n"},
	{name = "E0307_invalid_value", code = .Invalid_Value, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"a :: attribute { pipeline = Stat, precision = .Huge }\n" +
		"b :: attribute { pipeline = 42 }\n" +
		"c :: attribute { pipeline = Stat, base = 1, derived = 2 }\n" +
		"Bad :: pipeline { flat: sumx, result = base }\n" +
		"Bad2 :: pipeline { base: sum, result = base }\n" +
		"r :: resource { max = 2 }\n" +
		"slot :: resource[1..3] { max = 1 }\n" +
		"t :: template { resources { r[1] = 1, slot = 1, slot[4] = 1 }, attributes { a } }\n" +
		"e :: tag { a = 1 }\n" +
		"F :: formula .Floor\n"},
	{name = "E0308_unknown_field", code = .Unknown_Field, source =
		"Stat :: pipeline { flat: sum, result = base, extra = 1 }\n" +
		"a :: attribute { pipeline = Stat, maximum = 3 }\n" +
		"b :: attribute { pipeline = Stat, colour = 3 }\n" +
		"r :: resource { max = 1, regen = 2 }\n" +
		"t :: template { stats { } }\n"},
	{name = "E0309_duplicate_field", code = .Duplicate_Field, source =
		"Stat :: pipeline { flat: sum, flat: max, result = base, result = 1 }\n" +
		"a :: attribute { pipeline = Stat, base = 1, base = 2 }\n" +
		"damage :: tag { fire, fire }\n" +
		"t :: template { tags { damage.fire, damage.fire }, attributes { a = 1, a = 2 }, tags { } }\n"},
	{name = "E0310_missing_field", code = .Missing_Field, source =
		"Stat :: pipeline { flat: sum }\n" +
		"hp :: attribute { base = 10 }\n"},
	{name = "E0311_not_available", code = .Not_Available, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"strength :: attribute { pipeline = Stat, base = 10 }\n" +
		"F :: formula self.strength\n" +
		"G :: formula strength + 1\n" +
		"half :: attribute { pipeline = Stat, derived = strength / 2 }\n" +
		"P :: pipeline { result = self.strength }\n" +
		"H :: formula has(x)\n" +
		"hp :: resource { max = 10 }\n" +
		"x :: attribute { pipeline = Stat, max = self.hp }\n" +
		"r :: resource { max = index }\n"},
	{name = "E0312_random_not_allowed", code = .Random_Not_Allowed, source =
		"Stat :: pipeline { flat: sum, result = base + d6 }\n" +
		"Plain :: pipeline { result = base }\n" +
		"a :: attribute { pipeline = Plain, derived = range(1, 6) }\n" +
		"b :: attribute { pipeline = Plain, base = d20 + 0 }\n" +
		"r :: resource { max = roll(1d4) }\n" +
		"c :: attribute { pipeline = Plain }\n" +
		"t :: template { attributes { c = range(1, 3) } }\n"},
	{name = "E0313_wrong_kind", code = .Wrong_Kind, source =
		"Stat :: pipeline { flat: sum, result = base }\n" +
		"a :: attribute { pipeline = a2 }\n" +
		"a2 :: attribute { pipeline = Stat }\n" +
		"F :: formula Stat + 1\n" +
		"t :: template { }\n" +
		"G :: formula t\n"},
	// P11b: areas declared by the content; target descriptors, measures, sight, places.
	{name = "E0307_area_declarations", code = .Duplicate_Declaration, source =
		"Bad :: area(range, x: Entity, x)\n" +
		"Many :: area(a, b, c, d, e, f, g, h, i)\n" +
		"Fine :: area\n" +
		"X :: ability {\n    target = Fine(range = 2)\n    resolve {\n    }\n}\n" +
		"Y :: effect(t: Entity) {\n    Fine(1)\n}\n"},
	{name = "E0303_place_values", code = .Type_Mismatch, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"level :: attribute { pipeline = Stat }\n" +
		"walk :: tag { }\n" +
		"Jump :: ability {\n    target = place(range = 3 + $level, measure = walk)\n    filter = place != place_of(caster)\n    resolve {\n        x := distance(caster, place, walk)\n        y := distance(caster, 1)\n        z := sees(place, caster, 2)\n        w := place_of(place)\n        v := place == caster\n    }\n}\n" +
		"Rand :: ability {\n    target = single(range = roll(1d4))\n    resolve {\n    }\n}\n" +
		"Leap :: ability {\n    target = self\n    resolve {\n        Jump<caster, caster>()\n        here := place_of(caster)\n        Jump<caster, here>()\n    }\n}\n"},
	// P12a: errors while loading no longer stop checking; uses of a declaration that failed to
	// parse are not reported again.
	{name = "E0101_keeps_checking", code = .Expected_Token, modules = {"mod"}, files = {
		"base/module.writ", "module base\n", "base/main.writ", MODULE_BASE,
		"mod/module.writ", "module mod\ndepends base\n", "mod/main.writ",
		"Broken :: status { stacking = .Stack \n" +             // never closed: a syntax error
		"override base::Bonus :: formula 3\n" +                     // another kind: reported
		"Wrong :: const 1 + true\n" +                              // a type error: reported
		"Uses :: effect(t: Entity) { apply_status(t, Broken, t) }\n" + // Broken: not reported again
		"Typo :: effect(t: Entity) { apply_status(t, Brokn, t) }\n"}}, // a real unknown name
	// Modules (P11): `depends`, qualified names, `override`, `extend`.
	{name = "E0301_module_names", code = .Unknown_Name, modules = {"mod"}, files = {
		"base/module.writ", "module base\n", "base/main.writ", MODULE_BASE,
		"mod/module.writ", "module mod\ndepends base\n", "mod/main.writ",
		"A :: const Bonus + 1\n" +                 // a dependency's name is always qualified
		"B :: const base::Bonuss\n" +
		"C :: const other::X\n" +                  // not a dependency
		"D :: const base::Bonus + 1\n" +           // fine
		"s :: status { tags { mood.calm, base::mood.angry }, modifiers { hp.flat = 1, base::hp.flat = 1 } }\n" +
		"E :: effect(t: Entity) { apply_status(t, Hexed, t) }\n" +
		"F :: effect(t: Entity) { apply_status(t, base::Hexed, t) }\n"}},
	{name = "E0301_ambiguous_member", code = .Unknown_Name, modules = {"mod"}, files = {
		"a/module.writ", "module a\n", "a/main.writ", "P :: pipeline { flat: sum, result = base + flat }\nhp :: attribute { pipeline = P }\n",
		"b/module.writ", "module b\n", "b/main.writ", "P :: pipeline { flat: sum, result = base + flat }\nhp :: attribute { pipeline = P }\n",
		"mod/module.writ", "module mod\ndepends a\ndepends b\n", "mod/main.writ",
		"S :: status { modifiers { hp.flat = 1 } }\n" +
		"T :: status { modifiers { a::hp.flat = 1, b::hp.flat = 2 } }\n"}},
	{name = "E0201_missing_dependency", code = .Module_Not_Found, modules = {"mod"}, files = {
		"mod/module.writ", "module mod\ndepends nowhere\n", "mod/main.writ", "X :: const 1\n"}},
	{name = "E0302_module_cycle", code = .Declaration_Cycle, modules = {"x"}, files = {
		"x/module.writ", "module x\ndepends y\n", "x/main.writ", "X :: const 1\n",
		"y/module.writ", "module y\ndepends x\n", "y/main.writ", "Y :: const 1\n"}},
	{name = "E0205_dependency_redeclared", code = .Duplicate_Declaration, modules = {"mod"}, files = {
		"base/module.writ", "module base\n", "base/main.writ", MODULE_BASE,
		"mod/module.writ", "module mod\ndepends base\n", "mod/main.writ", "Bonus :: const 3\n"}},
	{name = "E0313_override_errors", code = .Wrong_Kind, modules = {"mod"}, files = {
		"base/module.writ", "module base\n", "base/main.writ", MODULE_BASE,
		"mod/module.writ", "module mod\ndepends base\n", "mod/main.writ",
		"override base::Bonus :: formula 3\n" +                      // another kind
		"override base::Hurt :: effect(t: Entity, n: Number) { }\n" + // other parameters
		"override base::Nope :: const 1\n" +
		"override other::X :: const 1\n" +
		"extend base::Bonus { }\n" +                                 // consts are overridden, not extended
		"override base::grunt :: template { attributes { hp = 6 } }\n"}}, // fine
	{name = "E0301_extension_names", code = .Unknown_Name, modules = {"mod"}, files = {
		"base/module.writ", "module base\n", "base/main.writ", MODULE_BASE,
		"mod/module.writ", "module mod\ndepends base\n", "mod/main.writ",
		"own :: tag { bright }\n" +
		// The extension uses mod's names: `mood` is base's, `own` is mod's.
		"extend base::Hexed { duration = 2 per Status_Applied(target = owner), tags { mood.calm, own.bright, base::mood.angry } }\n" +
		"extend base::grunt { attributes { hp = 7 }, statuses { Hexed } }\n"}},
	{name = "W0502_overridden_twice", code = .Overridden_Twice, loads = true, modules = {"m1", "m2"}, files = {
		"base/module.writ", "module base\n", "base/main.writ", MODULE_BASE,
		"m1/module.writ", "module m1\ndepends base\n", "m1/main.writ", "override base::Bonus :: const 3\n",
		"m2/module.writ", "module m2\ndepends base\n", "m2/main.writ", "override base::Bonus :: const 4\n"}},
	// Warnings: the content loads. Only the obvious "forgot to roll" shapes warn.
	{name = "W0501_formula_returns_dice", code = .Formula_Returns_Dice, loads = true, source =
		"Hit_Die :: const 1d8\n" +                // no warning: naming a pool is what const is for
		"Level :: const 3\n" +
		"D20 :: formula d20\n" +                  // warning
		"Two :: formula 2d6\n" +                  // warning
		"Named :: formula Hit_Die\n" +            // warning: a name of a dice value
		"Paren :: formula (d20)\n" +              // warning: parentheses change nothing
		"Pool :: formula dice(Level, 6)\n" +      // no warning: building a pool is deliberate
		"Pick :: formula Level > 2 ? d6 : d8\n" + // no warning: choosing a pool is deliberate
		"Rolled :: formula roll(d20)\n" +         // no warning: a number
		"Plus :: formula d20 + 0\n"},             // no warning: a number
	// Effects and statements (P3a).
	{name = "E0101_statement_syntax", code = .Expected_Token, source =
		"A :: effect(t: Entity) { for i 1 ..= 3 { } }\n" +
		"B :: effect(t: Entity) { for i in 1 .. 3 { } }\n" +
		"C :: effect(t: Entity) { x := 1 y := 2 }\n" +
		"D :: effect(t Entity) { }\n" +
		"E :: effect(t: Entity) {\n    x := 1\n" +
		"F :: effect() { switch 1 { x := 2 } }\n"},
	{name = "E0205_duplicate_variable", code = .Duplicate_Declaration, source =
		"A :: effect(t: Entity, t: Number) { }\n" +
		"B :: effect(n: Number) {\n    n := 2\n}\n" +
		"C :: effect() {\n    x := 1\n    if true {\n        x := 2\n    }\n}\n" +
		"D :: effect() {\n    for i in 1 ..= 2 {\n        i := 3\n    }\n}\n" +
		"E :: effect() {\n    if true {\n        y := 1\n    }\n    y := 2\n}\n"}, // fine: y's scope ended
	{name = "E0301_unknown_in_effect", code = .Unknown_Name, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"armor :: attribute { pipeline = Stat }\n" +
		"state :: tag { prone }\n" +
		"A :: effect(t: Entity) {\n    count = 1\n}\n" +
		"B :: effect(t: Entity) {\n    x := t.armr\n}\n" +
		"C :: effect(t: Entity) {\n    add_tag(t, state.stunned)\n}\n" +
		"D :: effect(t: Entity) {\n    nothing(t)\n}\n"},
	{name = "E0303_effect_types", code = .Type_Mismatch, source =
		"state :: tag { prone }\n" +
		"Hit :: effect(t: Entity, n: Number) { }\n" +
		"A :: effect(t: Entity) {\n    Hit(t, true)\n}\n" +
		"B :: effect(t: Entity) {\n    Hit(5, 1)\n}\n" +
		"C :: effect(t: Entity) {\n    return 3\n}\n" +
		"D :: effect(t: Entity) {\n    x := 1\n    x = true\n}\n" +
		"E :: effect(t: Entity) {\n    b := true\n    b += 1\n}\n" +
		"F :: effect(t: Entity) {\n    if 1 { }\n}\n" +
		"G :: effect(t: Entity) {\n    switch t { case 1: }\n}\n" +
		"H :: effect(t: Entity) {\n    switch 2 { case true: }\n}\n" +
		"I :: formula {\n    if true { return 1 }\n    return false\n}\n" +
		"J :: effect(t: Entity) {\n    add_tag(t, 3)\n}\n"},
	{name = "E0304_effect_arguments", code = .Wrong_Argument_Count, source =
		"Hit :: effect(t: Entity, n: Number) { }\n" +
		"A :: effect(t: Entity) {\n    Hit(t)\n}\n" +
		"B :: effect(t: Entity) {\n    add_tag(t)\n}\n"},
	{name = "E0307_effect_places", code = .Invalid_Value, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"str :: attribute { pipeline = Stat }\n" +
		"mod :: attribute { pipeline = Stat, derived = self.str / 2 }\n" +
		"hp :: resource { max = 10 }\n" +
		"slot :: resource[1..3] { max = 2 }\n" +
		"A :: effect(t: Entity) {\n    set_base(t.hp, 1)\n}\n" +
		"B :: effect(t: Entity) {\n    set(t.str, 1)\n}\n" +
		"C :: effect(t: Entity) {\n    modify(t.mod, 1)\n}\n" +
		"D :: effect(t: Entity) {\n    modify(t.slot, 1)\n}\n" +
		"E :: effect(t: Entity) {\n    modify(t.slot[4], 1)\n}\n" +
		"F :: effect(t: Entity, n: Number) {\n    modify(t.slot[n], 1)\n}\n" +
		"G :: effect(t: Entity) {\n    modify(5, 1)\n}\n"},
	{name = "E0311_effect_scope", code = .Not_Available, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"hp :: resource { max = 10 }\n" +
		"state :: tag { prone }\n" +
		"Hit :: effect(t: Entity) { }\n" +
		"A :: formula {\n    Hit(self)\n    return 1\n}\n" +
		"B :: formula {\n    x := 1\n    return x\n}\n" +
		"str :: attribute { pipeline = Stat, max = has_tag(self, state.prone) ? 1 : 2 }\n"},
	{name = "E0306_effect_as_value", code = .Not_Callable, source =
		"Hit :: effect(t: Entity) { }\n" +
		"A :: formula Hit + 1\n"},
	{name = "E0314_recursion", code = .Recursion, source =
		"Ping :: effect(t: Entity) {\n    Pong(t)\n}\n" +
		"Pong :: effect(t: Entity) {\n    Ping(t)\n}\n" +
		"Self_Call :: effect(t: Entity) {\n    Self_Call(t)\n}\n" +
		"Fine :: effect(t: Entity) {\n    Leaf(t)\n    Leaf(t)\n}\n" +
		"Leaf :: effect(t: Entity) { }\n"},
	{name = "E0315_not_assignable", code = .Not_Assignable, source =
		"A :: effect() {\n    for i in 1 ..= 3 {\n        i = 5\n    }\n}\n"},
	{name = "E0316_not_a_statement", code = .Not_A_Statement, source =
		"F :: formula { return 1 }\n" +
		"A :: effect() {\n    1 + 2\n}\n" +
		"B :: effect() {\n    F\n}\n" +
		"C :: effect() {\n    max(1, 2)\n}\n"},
	{name = "E0317_missing_return", code = .Missing_Return, source =
		"A :: formula {\n    x := roll(d6)\n    if x > 3 { return 1 }\n}\n" +
		"B :: formula {\n    return\n}\n" +
		"C :: formula {\n    switch roll(d4) {\n    case 1: return 1\n    case 2: return 2\n    }\n}\n" +
		"D :: formula {\n    switch roll(d4) {\n    case 1: return 1\n    case: return 2\n    }\n}\n" +   // fine: a default
		"E :: formula {\n    if true { return 1 } else { return 2 }\n}\n"},                                          // fine
	// Statuses and turn rules (P3b).
	{name = "E0301_status_unknown", code = .Unknown_Name, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"armor :: attribute { pipeline = Stat }\n" +
		"state :: tag { prone }\n" +
		"A :: status { modifiers { armr.flat = 1 } }\n" +
		"B :: status { modifiers { armor.bonus = 1 } }\n" +
		"C :: status { tags { state.stunned } }\n" +
		"t :: template { statuses { Missing } }\n"},
	{name = "E0302_status_anchor_cycle", code = .Declaration_Cycle, source =
		"Ping :: status { ends_with = source.Pong }\n" +
		"Pong :: status { ends_with = $Ping }\n" +
		"Fine :: status { ends_with = owner.Ping }\n"},
	{name = "E0302_live_modifier_cycle", code = .Declaration_Cycle, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"x :: attribute { pipeline = Stat }\n" +
		"y :: attribute { pipeline = Stat, derived = self.x * 2 }\n" +
		"Loop :: status { live_modifiers { x.flat = self.y } }\n"},           // x reads y, y reads x
	{name = "E0304_status_arguments", code = .Wrong_Argument_Count, source =
		"S :: status { }\n" +
		"A :: effect(t: Entity) {\n    apply_status(t)\n}\n" +
		"B :: effect(t: Entity) {\n    apply_status(t, S, t, t)\n}\n" +
		"C :: effect(t: Entity) {\n    remove_status(t)\n}\n"},
	{name = "E0307_status_values", code = .Invalid_Value, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"armor :: attribute { pipeline = Stat }\n" +
		"A :: status { duration = 3 }\n" +
		"B :: status { duration = minutes(3) }\n" +
		"C :: passive { duration = 1 per Status_Applied }\n" +
		"D :: status { stacking = .Merge }\n" +
		"E :: status { max_stacks = 0 }\n" +
		"F :: status { power = 2 }\n" +
		"G :: status { ends_with = source.armor }\n" +
		"G2 :: status { ends_with = target.A }\n" +
		"G3 :: status { ends_with = A }\n" +
		"H :: status { duration = turns(1) }\n" +
		"H2 :: status { duration = rounds(2) }\n" +
		"H3 :: status { duration = 2 per armor }\n" +
		"H4 :: status { duration = 2 per Status_Applied(nobody = owner) }\n" +
		"H5 :: status { duration = 2 of armor }\n" +
		"H6 :: status {\n    every 2 {\n    }\n}\n" +
		"I :: status { modifiers { armor = 1 } }\n" +
		"J :: status { flat: sum }\n" +
		"K :: status { cue = 3 }\n"},
	{name = "E0308_status_fields", code = .Unknown_Field, source =
		"S :: status { }\n" +
		"L :: status { linked_to = S }\n" +
		"A :: status { length = 1 }\n" +
		"B :: status { effects { } }\n" +
		"C :: status {\n    on turn_begin {\n    }\n}\n" +
		"T :: status { tick_on = .Turn_Start }\n" +
		"U :: status {\n    on turn_start {\n    }\n}\n"},
	{name = "E0309_status_duplicates", code = .Duplicate_Field, source =
		"A :: status { duration = 1 per Status_Applied, duration = 2 per Status_Applied }\n" +
		"B :: status {\n    on before Status_Applied[1] when [true] when [false] {\n    }\n}\n"},
	{name = "E0310_status_missing_power", code = .Missing_Field, source =
		"A :: status { stacking = .Replace_If_Stronger }\n"},
	{name = "E0311_status_scope", code = .Not_Available, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"S :: status { }\n" +
		"armor :: attribute { pipeline = Stat, max = has_status(self, S) ? 1 : 2 }\n" +
		"F :: formula {\n    apply_status(self, S)\n    return 1\n}\n" +
		"L :: status { live_modifiers { armor.flat = source.armor } }\n" +
		"x :: attribute { pipeline = Stat, derived = self == self ? 1 : 0 }\n" +
		"M :: status { live_modifiers { armor.flat = owner == owner ? 1 : 0 } }\n"},
	{name = "E0312_status_random", code = .Random_Not_Allowed, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"armor :: attribute { pipeline = Stat }\n" +
		"A :: status { live_modifiers { armor.flat = roll(1d4) } }\n" +
		"B :: status { modifiers { armor.flat = roll(1d4) } }\n"}, // fine: evaluated once, at apply

	// Events and listeners (P4a).
	{name = "E0307_event_declarations", code = .Invalid_Value, source =
		"A :: event(target: Entity, target: Number)\n" +
		"C :: event(cancelled: Bool)\n"},
	{name = "E0301_emit_errors", code = .Unknown_Name, source =
		"Hit :: event(target: Entity) [amount]\n" +
		"A :: effect(t: Entity) {\n    emit Hti(target = t) [amount = 1]\n}\n" +
		"B :: effect(t: Entity) {\n    emit Hit(target = t, kind = 2) [amount = 1]\n}\n" +
		"C :: effect(t: Entity) {\n    emit Hit(target = t)\n}\n" +
		"D :: effect(t: Entity) {\n    emit Hit(target = t, target = t) [amount = 1]\n}\n" +
		"E :: effect(t: Entity) {\n    emit Hit(target = 1) [amount = t]\n}\n" +
		"F :: effect(t: Entity) {\n    emit Hit(target = t, amount = 1)\n}\n" +
		"G :: effect(t: Entity) {\n    emit Hit(amount = 1) [target = t]\n}\n"},
	{name = "E0311_emit_scope", code = .Not_Available, source =
		"Hit :: event(target: Entity) [amount]\n" +
		"F :: formula {\n    emit Hit(target = target) [amount = 1]\n    return 1\n}\n" +
		"A :: effect(t: Entity) {\n    emit Hit(target = t) [amount = 1] {\n        return\n    }\n}\n" +
		"B :: effect(t: Entity) {\n    x := ev.amount\n}\n" +
		"C :: effect(t: Entity) {\n    end_self()\n}\n"},
	{name = "E0315_event_writes", code = .Not_Assignable, source =
		"Hit :: event(target: Entity) [amount]\n" +
		"A :: status {\n    on before Hit {\n        ev.target = owner\n    }\n}\n" +
		"B :: status {\n    on after Hit {\n        ev.amount = 1\n        ev.cancelled = true\n    }\n}\n" +
		"C :: status {\n    on before Status_Applied {\n        ev.cancelled = true\n    }\n}\n" +
		"D :: effect(t: Entity) {\n    emit Hit(target = t) [amount = 1] {\n        ev.amount = 2\n    }\n}\n" +
		"E :: effect(t: Entity) {\n    t.hp = 2\n}\n"},
	{name = "E0301_listener_errors", code = .Unknown_Name, source =
		"Hit :: event(target: Entity) [amount]\n" +
		"x :: const 1\n" +
		"A :: status {\n    on after Hti {\n    }\n}\n" +
		"B :: status {\n    on before x {\n    }\n}\n" +
		"C :: status {\n    on after Hit when [ev.amont > 1] {\n    }\n}\n" +
		"D :: status {\n    on after Hit[roll(d4)] {\n    }\n}\n" +
		"E :: status {\n    on after Hit when [ev.amount] {\n    }\n}\n" +
		"F :: status {\n    on before turn_start {\n    }\n}\n"},
	{name = "E0101_event_syntax", code = .Expected_Token, source =
		"B :: event(amount: Dice)\n" +
		"P :: status {\n    on before Status_Applied priority 5 {\n    }\n}\n" +
		"D :: event { x: Number }\n" +
		"E :: event(x = 1)\n" +
		"Hit :: event(target: Entity) [amount]\n" +
		"A :: effect(t: Entity) {\n    emit Hit{target = t, amount = 1}\n}\n" +
		"B :: effect(t: Entity) {\n    emit Hit(t) [amount = 1, 2]\n}\n" +
		"C :: status {\n    on after Hit when ev.target == owner {\n    }\n}\n" +
		"D :: status {\n    on after Hit {\n        modify($ hp, 1)\n    }\n}\n" +
		"Old :: event in (target: Entity) [amount]\n"},
	{name = "E0304_event_arguments", code = .Wrong_Argument_Count, source =
		"Hit :: event(target: Entity) [amount]\n" +
		"hp :: resource { max = 10 }\n" +
		"A :: effect(t: Entity) {\n    emit Hit(t) [1, 2]\n}\n" +
		"D :: effect(t: Entity) {\n    emit Hit(t, 1)\n}\n" +
		"B :: effect(t: Entity) {\n    emit Hit(t, target = t) [amount = 1]\n}\n" +
		"C :: effect(t: Entity) {\n    modify($hp, 1)\n}\n" +
		"S :: status {\n    on after Hit when [ev.target == owner &&\n                     ev.amount > 1] {\n        modify($hp, -ev.amount)\n    }\n}\n"},
	{name = "E0307_ability_targets", code = .Invalid_Value, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"level :: attribute { pipeline = Stat }\n" +
		"hp :: resource { max = 10 }\n" +
		"slot :: resource[1..3] { max = 2 }\n" +
		"Sphere :: area(radius)\nCone :: area(length, angle)\n" +
		"A :: ability {\n    target = everyone\n    resolve {\n    }\n}\n" +
		"B :: ability {\n    target = single(18)\n    resolve {\n    }\n}\n" +
		"C :: ability {\n    target = single(range = caster.level)\n    resolve {\n    }\n}\n" +
		"D :: ability {\n    target = multi(count = 0)\n    resolve {\n    }\n}\n" +
		"E :: ability {\n    target = single(range = -2)\n    resolve {\n    }\n}\n" +
		"F :: ability {\n    target = single(measure = 3)\n    resolve {\n    }\n}\n" +
		"G :: ability {\n    target = single(sight = 2)\n    resolve {\n    }\n}\n" +
		"H :: ability {\n    target = Cone(length = 5, angle = 90, cover = 1)\n    resolve {\n    }\n}\n" +
		"I :: ability {\n    target = Cone\n    resolve {\n    }\n}\n"},
	{name = "E0308_ability_fields", code = .Unknown_Field, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"level :: attribute { pipeline = Stat }\n" +
		"hp :: resource { max = 10 }\n" +
		"slot :: resource[1..3] { max = 2 }\n" +
"Sphere :: area(radius)\nCone :: area(length, angle)\n" +
		"A :: ability {\n    target = Cone(length = 5, radius = 2, angle = 90)\n    resolve {\n    }\n}\n" +
		"B :: ability {\n    target = self\n    range = 3\n    resolve {\n    }\n}\n" +
		"C :: ability {\n    target = single(cover = true)\n    resolve {\n    }\n}\n" +
		"D :: ability {\n    target = place(count = 2)\n    resolve {\n    }\n}\n"},
	{name = "E0310_ability_missing", code = .Missing_Field, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"level :: attribute { pipeline = Stat }\n" +
		"hp :: resource { max = 10 }\n" +
		"slot :: resource[1..3] { max = 2 }\n" +
		"A :: ability {\n    cost { hp = 1 }\n}\n" +
"Sphere :: area(radius)\nCone :: area(length, angle)\n" +
		"B :: ability {\n    target = Cone(length = 5)\n    resolve {\n    }\n}\n"},
	{name = "E0301_ability_costs", code = .Unknown_Name, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"level :: attribute { pipeline = Stat }\n" +
		"hp :: resource { max = 10 }\n" +
		"slot :: resource[1..3] { max = 2 }\n" +
		"A :: ability {\n    cost { mana = 1, slot = 1, hp[1] = 1, slot[4] = 1 }\n    target = self\n    resolve {\n    }\n}\n"},
	{name = "E0312_ability_random", code = .Random_Not_Allowed, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"level :: attribute { pipeline = Stat }\n" +
		"hp :: resource { max = 10 }\n" +
		"slot :: resource[1..3] { max = 2 }\n" +
		"A :: ability {\n    cost { hp = roll(1d4) }\n    target = self\n    filter = range(0, 1) == 1\n    resolve {\n        x := roll(1d4)\n    }\n}\n"},
	{name = "E0303_lists", code = .Type_Mismatch, source =
		"Stat :: pipeline { flat: sum, result = base + flat }\n" +
		"level :: attribute { pipeline = Stat }\n" +
		"hp :: resource { max = 10 }\n" +
		"slot :: resource[1..3] { max = 2 }\n" +
		"A :: ability {\n    target = self\n    resolve {\n        for t in 3 {\n        }\n        n := len(caster)\n        caster = target\n    }\n}\n" +
		"e :: effect(x: Entity) {\n    y := max(a = 1, 2)\n    cue(x)\n}\n"},
	{name = "E0301_cue_names", code = .Unknown_Name, source =
		"fx :: cue { hit, fire { loop } }\n" +
		"state :: tag { prone }\n" +
		"e :: effect(x: Entity) {\n    cue(x, fx.fire.hti)\n    cue(x, state.prone)\n    cue(x, fx.hit, 2)\n}\n" +
		"S :: status { cue = state.prone }\n" +
		"D :: cue { a, a, b = 1 }\n"},
	{name = "E0307_check_structure", code = .Invalid_Value, source =
		"A :: check<x> {\n    #Only\n    y := 1\n}\n" +
		"B :: check<x> {\n    #Yes\n    #No [true]\n}\n" +
		"C :: check<x> {\n    if true {\n        #Inner\n    }\n    #Only\n}\n" +
				"E :: check<x> [bad: Tag] {\n    #Only\n}\n"},
	{name = "E0310_check_missing", code = .Missing_Field, source =
		"A :: check<x> {\n    y := d20\n}\n" +
		"B :: check<x> -> (missing) {\n    #Only\n}\n"},
	{name = "E0301_check_names", code = .Unknown_Name, source =
		"Roll :: check<roller, foe?>(dc) [bonus] -> (total) {\n    total := d20 + bonus\n    #Hit [total >= dc]\n    #Miss\n}\n" +
		"Other :: check<x> {\n    #Crit [false]\n    #Plain\n}\n" +
		"e :: effect(a: Entity) {\n    c := Rol<a>(10)\n    d := Roll<a>(10)\n    b := Roll<a>(10) [bonsu = 1]\n    if d == #Critt {\n    }\n    if d == Other<a>() {\n    }\n    x := #Hit\n    Roll<a>(10) {\n    #Plain:\n    }\n    if d == .Hit {\n    }\n}\n"},
	{name = "E0311_check_scope", code = .Not_Available, source =
		"Roll :: check<roller, foe?>(dc) [bonus] -> (total) {\n    total := d20 + bonus\n    #Hit [total >= dc]\n    #Miss\n}\n" +
		"Hit_Me :: event(x)\n" +
		"F :: formula {\n    c := Roll<self>(10)\n    return 1\n}\n" +
		"A :: status {\n    on before Roll {\n        retry()\n    }\n}\n" +
		"B :: status {\n    on decided Hit_Me {\n    }\n}\n" +
		"C :: status {\n    on decided Roll {\n        ev.total = 3\n        ev.dc = 1\n    }\n}\n" +
		"D :: status {\n    on after Roll {\n        ev.bonus += 1\n        ev.outcome = #Hit\n    }\n}\n" +
		"G :: check<x> {\n    #Only\n    return\n}\n" +
		"e :: effect(a: Entity) {\n    emit Roll(a, a, 10, 0, 0, #Hit)\n}\n"},
	{name = "E0304_check_arguments", code = .Wrong_Argument_Count, source =
		"Roll :: check<roller, foe?>(dc) [bonus] -> (total) {\n    total := d20 + bonus\n    #Hit [total >= dc]\n    #Miss\n}\n" +
		"Solo :: check<x> {\n    #Only\n}\n" +
		"Duel :: check<a, b> {\n    #Only\n}\n" +
		"e :: effect(a: Entity) {\n    c := Roll<a>()\n    d := Roll<a, a>(1, 2)\n    f := Solo<a, a>()\n    g := Duel<a>()\n    h := Roll<a>(1) [1, 2]\n    i := Solo<a>() [1]\n}\n"},
	{name = "E0101_check_syntax", code = .Expected_Token, source =
		"Old :: check(vs: Number) {\n    #Only\n}\n" +
		"Older :: check<x> in (dc) {\n    out (dc)\n    out #Only\n}\n" +
		"e :: effect(a: Entity) {\n    c := check Roll(10) by a\n}\n"},
	{name = "E0311_reaction_scope", code = .Not_Available, source =
		"P :: pipeline {\n    flat: sum\n    result = base + flat\n}\n" +
		"reach :: attribute { pipeline = P, derived = distance(self, self) }\n" +
"Sphere :: area(radius)\nCone :: area(length, angle)\n" +
		"Blast :: ability {\n    target = Sphere(radius = 2)\n    resolve {\n    }\n}\n" +
		"R :: ability(n: Number) {\n    target = single(range = target.reach + n)\n    resolve {\n    }\n}\n" +
		"A :: status {\n    on after Status_Applied {\n        Blast<owner, owner>()\n    }\n}\n" +
		"F :: formula {\n    Blast<self>()\n    return 1\n}\n"},
	{name = "E0304_ability_use_arguments", code = .Wrong_Argument_Count, source =
		"Me :: ability {\n    target = self\n    resolve {\n    }\n}\n" +
		"You :: ability(n: Number) {\n    target = single()\n    resolve {\n    }\n}\n" +
		"e :: effect(a: Entity) {\n    Me<a, a>()\n    You<a>(1)\n    You<a, a>()\n}\n"},
	{name = "E0303_reaction_types", code = .Type_Mismatch, source =
		"hp :: resource { max = 10 }\n" +
		"damage :: tag { fire }\n" +
		"Many :: ability {\n    target = multi(count = 2)\n    resolve {\n    }\n}\n" +
		"A :: status {\n    react after Status_Applied when [has_tag(3, damage.fire)] {\n    }\n}\n" +
		"B :: status {\n    react after Status_Applied {\n        cost { hp = true }\n        Many<owner, owner.hp>()\n        x := sees(owner, 1)\n    }\n}\n"},
	{name = "E0312_reaction_cost_random", code = .Random_Not_Allowed, source =
		"hp :: resource { max = 10 }\n" +
		"A :: status {\n    react after Status_Applied {\n        cost { hp = roll(1d4) }\n    }\n}\n"},
	{name = "E0101_reaction_syntax", code = .Expected_Token, source =
		"hp :: resource { max = 10 }\n" +
		"A :: status {\n    on after Status_Applied {\n        cost { hp = 1 }\n    }\n}\n"},
	{name = "E0314_ability_recursion", code = .Recursion, source =
		"Echo :: ability {\n    target = self\n    resolve {\n        Echo<caster>()\n    }\n}\n"},
	{name = "E0205_reserved_names", code = .Duplicate_Declaration, source =
		"Status_Applied :: event(who: Entity)\n" +
		"Resource_Changed :: const 1\n"},
	// Generated sources (see `generated_source`):
	{name = "E0401_call_chain_too_deep", code = .Expression_Too_Complex},
	{name = "E0401_expression_too_complex", code = .Expression_Too_Complex},
	{name = "E0401_unary_too_deep", code = .Expression_Too_Complex},
	{name = "E0401_reference_chain_too_deep", code = .Expression_Too_Complex},
	{name = "E0401_reference_chain_reversed", code = .Expression_Too_Complex},
	{name = "E0401_inlining_too_large", code = .Expression_Too_Complex},
	{name = "E0402_too_many_constants", code = .Too_Many_Constants},
	{name = "E0403_too_many_definitions", code = .Too_Many_Definitions},
}

@(private="file")
generated_source :: proc(name: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	switch name {
	case "E0401_expression_too_complex":
		// Right-nested sums need one register per level.
		strings.write_string(&b, "Deep :: formula ")
		for _ in 0 ..< 300 {
			strings.write_string(&b, "1 + (")
		}
		strings.write_string(&b, "1")
		for _ in 0 ..< 300 {
			strings.write_string(&b, ")")
		}
		strings.write_string(&b, "\n")
	case "E0401_unary_too_deep":
		// Would overflow the parser's native stack without the depth limit.
		strings.write_string(&b, "Neg :: formula ")
		for _ in 0 ..< 100_000 {
			strings.write_string(&b, "-")
		}
		strings.write_string(&b, "1\n")
	case "E0401_reference_chain_too_deep":
		// A roll first: a chain of known values folds instead of inlining.
		strings.write_string(&b, "R0 :: formula roll(d20)\n")
		for i in 1 ..< 5000 {
			fmt.sbprintf(&b, "R%d :: formula R%d + 1\n", i, i - 1)
		}
	case "E0401_call_chain_too_deep":
		// 70 effects calling the next one: deeper than MAX_FRAMES (64).
		strings.write_string(&b, "E0 :: effect(t: Entity) { }\n")
		for i in 1 ..< 70 {
			fmt.sbprintf(&b, "E%d :: effect(t: Entity) {{\n    E%d(t)\n}}\n", i, i - 1)
		}
	case "E0401_reference_chain_reversed":
		// Declared last-first: the checker itself recurses through the whole chain.
		for i := 4999; i > 0; i -= 1 {
			fmt.sbprintf(&b, "R%d :: formula R%d + 1\n", i, i - 1)
		}
		strings.write_string(&b, "R0 :: formula 1\n")
	case "E0401_inlining_too_large":
		// Doubles at every level: 2^39 instructions if nothing stopped it.
		strings.write_string(&b, "X0 :: formula d6\n")
		for i in 1 ..< 40 {
			fmt.sbprintf(&b, "X%d :: formula X%d + X%d\n", i, i - 1, i - 1)
		}
	case "E0402_too_many_constants":
		// Two distinct constants per formula (a roll first, so they do not fold): 66k constants
		// from fewer than 65535 formulas.
		for i in 0 ..< 33_000 {
			fmt.sbprintf(&b, "C%d :: formula d20 + %d + %d.5\n", i, i, i)
		}
	case "E0403_too_many_definitions":
		for i in 0 ..< 65_600 {
			fmt.sbprintf(&b, "F%d :: formula 1\n", i)
		}
	}
	return strings.to_string(b)
}

@(test)
test_diagnostics_golden :: proc(t: ^testing.T) {
	covered: bit_set[arb.Diag_Code; [8]u64]
	for c in CASES {
		files := make(map[string]string, context.temp_allocator)
		modules := c.modules
		if len(modules) == 0 {
			modules = {"test"}
			files["test/module.writ"] = "module test\n"
		}
		source := c.source != "" ? c.source : generated_source(c.name)
		if source != "" {
			files["test/main.writ"] = source
		}
		for i := 0; i + 1 < len(c.files); i += 2 {
			files[c.files[i]] = c.files[i + 1]
		}

		sys := new_system()
		result := compile_files(sys, files, modules, c.unreadable)
		if c.loads {
			testing.expectf(t, result.ok, "%s: warnings must not stop loading", c.name)
			for d in result.diagnostics {
				testing.expectf(t, d.severity == .Warning, "%s: unexpected error %v", c.name, d.code)
			}
		} else {
			testing.expectf(t, !result.ok, "%s: expected errors", c.name)
		}

		found := false
		for d in result.diagnostics {
			found ||= d.code == c.code
			covered += {d.code}
		}
		testing.expectf(t, found, "%s: %v not reported", c.name, c.code)
		expect_golden(t, fmt.tprintf("diag/%s.txt", c.name), diagnostics_text(result.diagnostics, context.temp_allocator))

		arb.compile_result_destroy(result, context.allocator)
		free_system(sys)
	}

	// Codes without a case: not reachable from source with the default budgets.
	untestable := bit_set[arb.Diag_Code; [8]u64]{.Definition_Arena_Full, .Stable_Id_Collision, .Not_Now, .Internal_Error}
	for code in arb.Diag_Code {
		testing.expectf(t, code in covered || code in untestable, "no golden case reports %v", code)
	}
}

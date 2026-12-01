#+vet unused shadowing style explicit-allocators
package arbiter

import "base:intrinsics"

/*
Native procedures: plain Odin procedures the DSL calls as `@name(...)`.

	wild_surge :: proc(sys: ^arb.System, caster: arb.Entity, roll: arb.Number) {
	    if arb.to_int(roll) <= 5 {
	        arb.apply_status(sys, caster, polymorphed)
	    }
	}
	arb.register_native(sys, "wild_surge", wild_surge)          // after init, before load_content
	arb.register_native(sys, "is_flanked", is_flanked, {.Pure})

	Wild_Surge :: ability { ... resolve { @wild_surge(caster, roll(1d100)) } }

- **Signature:** an optional first parameter `sys: ^System`, then up to MAX_NATIVE_PARAMS of
  `Entity`, `Number`, `bool`, `Tag_Id`, `Status_Id`, `Ability_Id`, `Resource_Id`, `Cue_Id`,
  `Dice` or `[]Entity` (a target list, read-only), and at most one result of a scalar type
  among them. It is read at compile time: another type fails the game's build.
- **Changes** go through the ordinary API (`apply_status(sys, ...)`), so they are journaled in
  previews, recorded as intents, logged, and deliver their events, like DSL statements.
- **Randomness** must come from `roll`, `draw_range`, `draw_chance` and `draw_pick`: the same
  draws as the DSL's, so preview dice modes, `preview_probabilities` and check replays see them.
- **`.Pure` natives** only read: they may also be used where `can_use` evaluates (`filter`,
  `requires`, `cost`, `level`), check bodies and status values. While one runs, the library is
  locked (writes and draws are refused), so a native wrongly marked pure fails in testing.
  Impure natives: effects, `resolve` and listeners only. No natives in attribute, resource or
  pipeline expressions, consts or formulas.
- **While any native runs,** `load_content`, `begin_interactive`, `end_interactive`,
  `run_async`, `init` and `destroy` are refused.
- **Rules the library cannot enforce:** keep no state outside the library (previews would not
  undo it: `in_preview(sys)` lets a native skip presentation work), and touch no game data the
  main thread uses (natives run on the worker in interactive mode and async jobs).
- **Cost:** a call is charged NATIVE_COST instructions of the action's budget.
*/

MAX_NATIVES       :: #config(ARBITER_MAX_NATIVES, 64)
MAX_NATIVE_PARAMS :: 8
NATIVE_COST       :: #config(ARBITER_NATIVE_COST, 16)
@(private="package") NATIVE_NAME_BYTES :: 2048

Native_Flag :: enum u8 {
	Pure, // reads only: no changes, no draws
}
Native_Flags :: bit_set[Native_Flag; u8]

Native_Id :: distinct u16

@(private="package")
Native_Thunk :: #type proc(sys: ^System, fn: rawptr, args: [^]Value) -> Value

@(private="package")
Native :: struct {
	name:     Def_String, // in sys.native_names
	params:   [MAX_NATIVE_PARAMS]Value_Type,
	n_params: u8,
	result:   Value_Type, // .Void: none
	flags:    Native_Flags,
	fn:       rawptr,
	thunk:    Native_Thunk,
}

/*
Registers `fn` as `@name`. `.Invalid_Argument` for a name already registered or not a plain
identifier, `.Budget_Exceeded` past MAX_NATIVES. Natives stay registered across loads; one
registered after `load_content` is usable from the next load.
*/
register_native :: proc(sys: ^System, name: string, fn: $P, flags: Native_Flags = {}) -> Error
	where intrinsics.type_is_proc(P) {
	when intrinsics.type_proc_parameter_count(P) == 0 {
		return register_with(sys, name, fn, flags, 0)
	} else when intrinsics.type_proc_parameter_type(P, 0) == ^System {
		return register_with(sys, name, fn, flags, 1)
	} else {
		return register_with(sys, name, fn, flags, 0)
	}
}

// FIRST: 1 when the native takes `sys` first.
@(private="file")
register_with :: proc(sys: ^System, name: string, fn: $P, flags: Native_Flags, $FIRST: int) -> Error {
	N :: intrinsics.type_proc_parameter_count(P)
	#assert(N - FIRST <= MAX_NATIVE_PARAMS, "arbiter: a native takes at most 8 parameters besides sys")
	#assert(intrinsics.type_proc_return_count(P) <= 1, "arbiter: a native returns at most one value")

	if sys.native_depth > 0 || sys.action.depth > 0 {
		return .Invalid_State
	}
	if !native_name_ok(name) {
		return .Invalid_Argument
	}
	for nat in sys.natives[:sys.n_natives] {
		if native_name(sys, nat) == name {
			return .Invalid_Argument
		}
	}
	if sys.n_natives >= MAX_NATIVES || sys.native_names_len + len(name) > NATIVE_NAME_BYTES {
		return budget_fail(&sys.budgets, .Natives)
	}
	nat := Native{fn = rawptr(fn), flags = flags, thunk = native_thunk(P, FIRST), n_params = u8(N - FIRST)}
	when N > FIRST + 0 { nat.params[0] = native_type(intrinsics.type_proc_parameter_type(P, FIRST + 0)) }
	when N > FIRST + 1 { nat.params[1] = native_type(intrinsics.type_proc_parameter_type(P, FIRST + 1)) }
	when N > FIRST + 2 { nat.params[2] = native_type(intrinsics.type_proc_parameter_type(P, FIRST + 2)) }
	when N > FIRST + 3 { nat.params[3] = native_type(intrinsics.type_proc_parameter_type(P, FIRST + 3)) }
	when N > FIRST + 4 { nat.params[4] = native_type(intrinsics.type_proc_parameter_type(P, FIRST + 4)) }
	when N > FIRST + 5 { nat.params[5] = native_type(intrinsics.type_proc_parameter_type(P, FIRST + 5)) }
	when N > FIRST + 6 { nat.params[6] = native_type(intrinsics.type_proc_parameter_type(P, FIRST + 6)) }
	when N > FIRST + 7 { nat.params[7] = native_type(intrinsics.type_proc_parameter_type(P, FIRST + 7)) }
	when intrinsics.type_proc_return_count(P) == 1 {
		R :: intrinsics.type_proc_return_type(P, 0)
		#assert(R != []Entity, "arbiter: a native cannot return a list")
		#assert(R != string, "arbiter: a native cannot return a string (strings are literals of the content)")
		nat.result = native_type(R)
	} else {
		nat.result = .Void
	}
	nat.name = {u32(sys.native_names_len), u32(len(name))}
	copy(sys.native_names[sys.native_names_len:], name)
	sys.native_names_len += len(name)
	sys.natives[sys.n_natives] = nat
	sys.n_natives += 1
	budget_note(&sys.budgets, .Natives, sys.n_natives)
	return .None
}

native_count :: proc(sys: ^System) -> int {
	return sys.n_natives
}

// The native registered as `name` (without the `@`).
lookup_native :: proc(sys: ^System, name: string) -> (Native_Id, bool) {
	for nat, i in sys.natives[:sys.n_natives] {
		if native_name(sys, nat) == name {
			return Native_Id(i), true
		}
	}
	return 0, false
}

// Whether a preview is running: a native can skip work the game would see (VFX, sounds).
in_preview :: #force_inline proc "contextless" (sys: ^System) -> bool {
	return sys.preview_depth > 0
}

// MARK: draws for natives

// roll(d) as the DSL rolls it. 0 while the library is locked (a pure native, a world callback).
roll :: proc(sys: ^System, d: Dice) -> Number {
	if sys.in_callback || d.count < 1 || d.sides < 1 {
		return {}
	}
	switch {
	case sys.dice == .Path:   return num(path_roll(sys, d))
	case sys.dice != .Random: return fixed_roll(sys.dice, d)
	case sys.check_depth > 0: return num(checked_roll(sys, d))
	}
	return num(roll_dice(&sys.rng, d))
}

// A whole number in [lo, hi] (either order), as the DSL's `range`.
draw_range :: proc(sys: ^System, lo, hi: i64) -> Number {
	if sys.in_callback {
		return {}
	}
	lo, hi := lo, hi
	if lo > hi {
		lo, hi = hi, lo
	}
	switch {
	case sys.dice == .Path:   return num(path_range(sys, lo, hi))
	case sys.dice != .Random: return fixed_range(sys.dice, lo, hi)
	case sys.check_depth > 0: return num(checked_range(sys, lo, hi))
	}
	return num(rng_range(&sys.rng, lo, hi))
}

// True with probability p (0 to 1), as the DSL's `chance`.
draw_chance :: proc(sys: ^System, p: Number) -> bool {
	if sys.in_callback {
		return false
	}
	return draw_chance_value(sys, p)
}

// A weighted choice, 1 to len(weights) (0 if every weight is 0), as the DSL's `pick`.
draw_pick :: proc(sys: ^System, weights: []Number) -> int {
	if sys.in_callback || len(weights) == 0 {
		return 0
	}
	values: [MAX_PICK]Value
	n := min(len(weights), MAX_PICK)
	for w, i in weights[:n] {
		values[i] = {num = w}
	}
	return int(draw_pick_value(sys, values[:n]))
}

// MARK: internal

// `@name(args)`: arguments from r[a], the result into r[a].
@(private="package")
native_op :: #force_no_inline proc(sys: ^System, ins: Instr, r: [^]Value) {
	act := &sys.action
	act.remaining -= NATIVE_COST
	if act.remaining < 0 {
		action_abort(sys, .Instructions)
		return
	}
	id := int(instr_bx(ins))
	if id >= sys.n_natives {
		return
	}
	nat := &sys.natives[id]
	a := int(instr_a(ins))
	was := sys.in_callback
	if .Pure in nat.flags {
		sys.in_callback = true // reads only: the library is locked
	}
	sys.native_depth += 1
	v := nat.thunk(sys, nat.fn, r[a:])
	sys.native_depth -= 1
	sys.in_callback = was
	if nat.result != .Void {
		r[a] = v
	}
}

@(private="package")
native_name :: proc(sys: ^System, nat: Native) -> string {
	return string(sys.native_names[nat.name.offset:][:nat.name.len])
}

@(private="file")
native_name_ok :: proc(name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	for ch, i in name {
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '_':
		case '0' ..= '9':
			if i == 0 {
				return false
			}
		case:
			return false
		}
	}
	return true
}

// The DSL type of an Odin parameter type; anything else does not compile.
@(private="file")
native_type :: proc "contextless" ($T: typeid) -> Value_Type {
	when T == Entity {
		return .Entity
	} else when T == Number {
		return .Number
	} else when T == bool {
		return .Bool
	} else when T == Tag_Id {
		return .Tag
	} else when T == Status_Id {
		return .Status
	} else when T == Ability_Id {
		return .Ability
	} else when T == Resource_Id {
		return .Resource
	} else when T == Cue_Id {
		return .Cue
	} else when T == Dice {
		return .Dice
	} else when T == []Entity {
		return .List
	} else when T == string {
		return .String
	} else when T == Place {
		return .Place
	} else {
		#panic("arbiter: register_native: unsupported parameter or result type (natives take Entity, Number, bool, Tag_Id, Status_Id, Ability_Id, Resource_Id, Cue_Id, Dice, Place, []Entity or string)")
	}
}

@(private="file")
from_value :: #force_inline proc(sys: ^System, $T: typeid, v: Value) -> T {
	when T == Entity {
		return v.ent
	} else when T == Number {
		return v.num
	} else when T == bool {
		return v.b
	} else when T == Tag_Id {
		return v.tag
	} else when T == Dice {
		return v.dice
	} else when T == []Entity {
		offset, count := int(u32(v.raw)), list_count(v)
		if offset + count > TARGET_SCRATCH {
			return nil
		}
		return sys.target_buf[offset:][:count]
	} else when T == string {
		return string_value(sys, v) // a literal: valid until the next load_content
	} else when T == Place {
		return Place(v.raw)
	} else {
		return T(v.id) // Status_Id, Ability_Id, Resource_Id, Cue_Id
	}
}

@(private="file")
to_value :: #force_inline proc(x: $T) -> Value {
	when T == Entity {
		return {ent = x}
	} else when T == Number {
		return {num = x}
	} else when T == bool {
		return {b = x}
	} else when T == Tag_Id {
		return {tag = x}
	} else when T == Dice {
		return {dice = x}
	} else when T == Place {
		return {raw = u64(x)}
	} else {
		return {id = u32(x)}
	}
}

// Argument j of P: `sys` for the leading ^System, otherwise converted from the registers.
@(private="file")
native_arg :: #force_inline proc(sys: ^System, $P: typeid, $J: int, $FIRST: int, a: [^]Value) -> intrinsics.type_proc_parameter_type(P, J) {
	when J < FIRST {
		return sys
	} else {
		return from_value(sys, intrinsics.type_proc_parameter_type(P, J), a[J - FIRST])
	}
}

@(private="file")
native_thunk :: proc($P: typeid, $FIRST: int) -> Native_Thunk {
	return proc(sys: ^System, fn: rawptr, a: [^]Value) -> Value {
		f := (P)(fn)
		N :: intrinsics.type_proc_parameter_count(P)
		R :: intrinsics.type_proc_return_count(P) == 1
		x :: native_arg
		when N == 0 {
			when R { return to_value(f()) } else { f() }
		} else when N == 1 {
			when R { return to_value(f(x(sys, P, 0, FIRST, a))) } else { f(x(sys, P, 0, FIRST, a)) }
		} else when N == 2 {
			when R {
				return to_value(f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a)))
			} else {
				f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a))
			}
		} else when N == 3 {
			when R {
				return to_value(f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a)))
			} else {
				f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a))
			}
		} else when N == 4 {
			when R {
				return to_value(f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a)))
			} else {
				f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a))
			}
		} else when N == 5 {
			when R {
				return to_value(f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a),
					x(sys, P, 4, FIRST, a)))
			} else {
				f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a),
					x(sys, P, 4, FIRST, a))
			}
		} else when N == 6 {
			when R {
				return to_value(f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a),
					x(sys, P, 4, FIRST, a), x(sys, P, 5, FIRST, a)))
			} else {
				f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a),
					x(sys, P, 4, FIRST, a), x(sys, P, 5, FIRST, a))
			}
		} else when N == 7 {
			when R {
				return to_value(f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a),
					x(sys, P, 4, FIRST, a), x(sys, P, 5, FIRST, a), x(sys, P, 6, FIRST, a)))
			} else {
				f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a),
					x(sys, P, 4, FIRST, a), x(sys, P, 5, FIRST, a), x(sys, P, 6, FIRST, a))
			}
		} else when N == 8 {
			when R {
				return to_value(f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a),
					x(sys, P, 4, FIRST, a), x(sys, P, 5, FIRST, a), x(sys, P, 6, FIRST, a), x(sys, P, 7, FIRST, a)))
			} else {
				f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a),
					x(sys, P, 4, FIRST, a), x(sys, P, 5, FIRST, a), x(sys, P, 6, FIRST, a), x(sys, P, 7, FIRST, a))
			}
		} else when N == 9 {
			when R {
				return to_value(f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a),
					x(sys, P, 4, FIRST, a), x(sys, P, 5, FIRST, a), x(sys, P, 6, FIRST, a), x(sys, P, 7, FIRST, a), x(sys, P, 8, FIRST, a)))
			} else {
				f(x(sys, P, 0, FIRST, a), x(sys, P, 1, FIRST, a), x(sys, P, 2, FIRST, a), x(sys, P, 3, FIRST, a),
					x(sys, P, 4, FIRST, a), x(sys, P, 5, FIRST, a), x(sys, P, 6, FIRST, a), x(sys, P, 7, FIRST, a), x(sys, P, 8, FIRST, a))
			}
		}
		return {}
	}
}

#+vet unused shadowing style explicit-allocators
package arbiter

/*
The abilities an entity has: its template's (`abilities { }`, granted at spawn), those of its
statuses and passives while they last, and those granted from Odin or DSL effects. Grants are
counted like tags: two grants need two revokes, and a status's grant ends with the status. The
list keeps the order of first grant, so queries list abilities in a stable order.

`use_ability` does not look at this list: the game can make anyone use anything.
*/

MAX_ENTITY_ABILITIES :: #config(ARBITER_MAX_ENTITY_ABILITIES, 32) // distinct abilities per entity

@(private="package")
Ability_Grant :: struct {
	ability: Ability_Id,
	count:   u16,
}

grant_ability :: proc(sys: ^System, e: Entity, ability: Ability_Id) -> Error {
	if err := lock_error(sys); err != .None {
		return err
	}
	if !is_alive(sys, e) {
		return .Invalid_Handle
	}
	if !ability_valid(sys.defs, ability) {
		return .Invalid_Argument
	}
	if !grant_add(sys, e.idx, ability) {
		return budget_fail(&sys.budgets, .Entity_Abilities)
	}
	if !journal(sys, .Grant, e, u16(ability), 0) {
		grant_remove(sys, e.idx, ability)
		return .Budget_Exceeded
	}
	log_push(sys, {kind = .Ability_Granted, entity = e, id = u32(ability)})
	return .None
}

// Undoes one grant. `.Invalid_Argument` if `e` does not have `ability`.
revoke_ability :: proc(sys: ^System, e: Entity, ability: Ability_Id) -> Error {
	if err := lock_error(sys); err != .None {
		return err
	}
	if !is_alive(sys, e) {
		return .Invalid_Handle
	}
	if !ability_valid(sys.defs, ability) || grant_find(sys, e.idx, ability) < 0 {
		return .Invalid_Argument
	}
	at := grant_remove(sys, e.idx, ability)
	if !journal(sys, .Revoke, e, u16(ability), i32(at)) {
		grant_insert(sys, e.idx, ability, at)
		return .Budget_Exceeded
	}
	log_push(sys, {kind = .Ability_Revoked, entity = e, id = u32(ability)})
	return .None
}

has_ability :: proc(sys: ^System, e: Entity, ability: Ability_Id) -> bool {
	debug_read(sys)
	return is_alive(sys, e) && grant_find(sys, e.idx, ability) >= 0
}

// The abilities of `e`, in the order they were first granted. Returns how many were written
// and how many it has.
entity_abilities :: proc(sys: ^System, e: Entity, out: []Ability_Id) -> (written, total: int) {
	debug_read(sys)
	if !is_alive(sys, e) {
		return 0, 0
	}
	grants := sys.grants[e.idx][:sys.grant_count[e.idx]]
	for g, i in grants {
		if i < len(out) {
			out[i] = g.ability
			written += 1
		}
	}
	return written, len(grants)
}

// MARK: internal

@(private="package")
ability_valid :: #force_inline proc "contextless" (defs: ^Defs, a: Ability_Id) -> bool {
	return defs != nil && a > 0 && int(a) < len(defs.abilities)
}

@(private="package")
grant_find :: proc "contextless" (sys: ^System, idx: u32, ability: Ability_Id) -> int {
	for g, i in sys.grants[idx][:sys.grant_count[idx]] {
		if g.ability == ability {
			return i
		}
	}
	return -1
}

// One more grant of `ability`. False (nothing changed) if the list or the count is full.
@(private="package")
grant_add :: proc(sys: ^System, idx: u32, ability: Ability_Id) -> bool {
	if i := grant_find(sys, idx, ability); i >= 0 {
		g := &sys.grants[idx][i]
		if g.count == max(u16) {
			return false
		}
		g.count += 1
		return true
	}
	return grant_insert(sys, idx, ability, int(sys.grant_count[idx]))
}

// A first grant of `ability`, at position `at` of the list.
@(private="package")
grant_insert :: proc(sys: ^System, idx: u32, ability: Ability_Id, at: int) -> bool {
	n := int(sys.grant_count[idx])
	if n >= MAX_ENTITY_ABILITIES {
		return false
	}
	row := &sys.grants[idx]
	copy(row[at + 1:n + 1], row[at:n])
	row[at] = {ability, 1}
	sys.grant_count[idx] += 1
	budget_note(&sys.budgets, .Entity_Abilities, int(sys.grant_count[idx]))
	return true
}

// One grant less. Returns the position the ability was removed from when that was its last
// grant (-1: it still has some, or never had it).
@(private="package")
grant_remove :: proc(sys: ^System, idx: u32, ability: Ability_Id) -> int {
	i := grant_find(sys, idx, ability)
	if i < 0 {
		return -1
	}
	row := &sys.grants[idx]
	row[i].count -= 1
	if row[i].count > 0 {
		return -1
	}
	n := int(sys.grant_count[idx])
	copy(row[i:n - 1], row[i + 1:n])
	row[n - 1] = {} // past the count stays zero: rows are the same bytes whatever came before
	sys.grant_count[idx] -= 1
	return i
}

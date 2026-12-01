#+vet unused shadowing style explicit-allocators
package arbiter

import hm "core:container/handle_map"

/*
Hierarchical tags. Each entity has a table of the tags it holds, sorted by id, with two 8-bit
counts per tag:
- own:  adds of exactly this tag; `remove_tag` needs one to undo.
- refs: adds of this tag or any descendant; adding `damage.fire` counts for `damage.fire`
  and `damage`. The tag's bit is set while this count is above zero, so `has_tag(e, damage)`
  is one bit test. An entry leaves the table when its refs reach zero, so the table depends
  only on the counts (previews undo by operations and get the same bytes back).

So `remove_tag(e, damage)` fails (`.Invalid_Argument`) when `damage` is only present through
`damage.fire`, and counts can never be corrupted. A 256th simultaneous add of one tag (or 256
adds below one ancestor) fails with `.Budget_Exceeded` (`Tag_Refs`), as does a tag that would
need more than MAX_ENTITY_TAGS entries, its ancestors included (`Entity_Tags`).
*/

MAX_ENTITY_TAGS :: #config(ARBITER_MAX_ENTITY_TAGS, 256) // distinct tags held by one entity, ancestors included

Entity_Tag :: struct {
	tag:  Tag_Id,
	own:  u8,
	refs: u8,
}

Tag_Table :: [dynamic; MAX_ENTITY_TAGS]Entity_Tag

Tag_Set :: distinct [MAX_TAGS / 64]u64

tag_set :: proc(tags: ..Tag_Id) -> (set: Tag_Set) {
	for t in tags {
		set[t >> 6] |= 1 << (u64(t) & 63)
	}
	return
}

has_tag :: proc(sys: ^System, e: Entity, t: Tag_Id) -> bool {
	_, ok := hm.get(&sys.entities, e)
	if !ok || !tag_valid(sys.defs, t) {
		return false
	}
	return sys.tag_bits[e.idx][t >> 6] & (1 << (u64(t) & 63)) != 0
}

has_any :: proc(sys: ^System, e: Entity, set: Tag_Set) -> bool {
	_, ok := hm.get(&sys.entities, e)
	if !ok {
		return false
	}
	for word, i in set {
		if sys.tag_bits[e.idx][i] & word != 0 {
			return true
		}
	}
	return false
}

has_all :: proc(sys: ^System, e: Entity, set: Tag_Set) -> bool {
	_, ok := hm.get(&sys.entities, e)
	if !ok {
		return false
	}
	for word, i in set {
		if sys.tag_bits[e.idx][i] & word != word {
			return false
		}
	}
	return true
}

add_tag :: proc(sys: ^System, e: Entity, t: Tag_Id) -> Error {
	if err := lock_error(sys); err != .None {
		return err
	}
	_, ok := hm.get(&sys.entities, e)
	if !ok {
		return .Invalid_Handle
	}
	if !tag_valid(sys.defs, t) {
		return .Invalid_Argument
	}
	if added, over := tag_ref_add(sys, e.idx, t); !added {
		return budget_fail(&sys.budgets, over)
	}
	if !journal(sys, .Tag_Add, e, u16(t), 0) {
		tag_ref_remove(sys, e.idx, t)
		return .Budget_Exceeded
	}
	log_push(sys, {kind = .Tag_Added, entity = e, id = u32(t)})
	return .None
}

remove_tag :: proc(sys: ^System, e: Entity, t: Tag_Id) -> Error {
	if err := lock_error(sys); err != .None {
		return err
	}
	_, ok := hm.get(&sys.entities, e)
	if !ok {
		return .Invalid_Handle
	}
	if !tag_valid(sys.defs, t) || tag_own(sys, e.idx, t) == 0 {
		return .Invalid_Argument // never added (it may still be present through a descendant)
	}
	if !journal(sys, .Tag_Remove, e, u16(t), 0) {
		return .Budget_Exceeded
	}
	tag_ref_remove(sys, e.idx, t)
	log_push(sys, {kind = .Tag_Removed, entity = e, id = u32(t)})
	return .None
}

// MARK: internal

@(private="package")
tag_valid :: #force_inline proc "contextless" (defs: ^Defs, t: Tag_Id) -> bool {
	return defs != nil && t > 0 && int(t) < len(defs.tags)
}

// Where `t` is in the table, or where it would go. A scan: tables hold a few entries, and a
// scan beat both a binary search and a rank by popcounts of `tag_bits` (perf-notes,
// experiment 22). At most MAX_ENTITY_TAGS steps.
@(private="package")
tag_find :: #force_inline proc "contextless" (sys: ^System, idx: u32, t: Tag_Id) -> (int, bool) {
	tags := &sys.tag_table[idx]
	i := 0
	for i < len(tags) && tags[i].tag < t {
		i += 1
	}
	return i, i < len(tags) && tags[i].tag == t
}

// Adds of exactly `t` on the entity.
@(private="package")
tag_own :: proc "contextless" (sys: ^System, idx: u32, t: Tag_Id) -> u8 {
	i, found := tag_find(sys, idx, t)
	return sys.tag_table[idx][i].own if found else 0
}

// Undoes one `tag_ref_add` of `t`. Does nothing if `t` was not added.
@(private="package")
tag_ref_remove :: proc(sys: ^System, idx: u32, t: Tag_Id) {
	tags := &sys.tag_table[idx]
	at, found := tag_find(sys, idx, t)
	if !found || tags[at].own == 0 {
		return
	}
	tags[at].own -= 1
	tag_unref(sys, idx, t, at, 0)
}

// Takes one ref of `t` (at `at` in the table) and of its ancestors below `stop` (0: all).
@(private="file")
tag_unref :: proc(sys: ^System, idx: u32, t: Tag_Id, at: int, stop: Tag_Id) {
	defs := sys.defs
	tags := &sys.tag_table[idx]
	x, j := t, at
	for {
		tags[j].refs -= 1
		if tags[j].refs == 0 {
			tag_table_remove(tags, j)
			sys.tag_bits[idx][x >> 6] &~= 1 << (u64(x) & 63)
		}
		x = defs.tags[x].parent
		if x == stop {
			return
		}
		j, _ = tag_find(sys, idx, x)
	}
}

// Tables hold a few entries: shifting them one by one beats the generic resize and the C
// runtime's memmove and memset that `inject_at` and `ordered_remove` call.
@(private="file")
tag_table_insert :: #force_inline proc (tags: ^Tag_Table, at: int, t: Tag_Id) {
	n := len(tags)
	append(tags, Entity_Tag{})
	for k := n; k > at; k -= 1 {
		tags[k] = tags[k - 1]
	}
	tags[at] = {tag = t}
}

// The slot left behind is zeroed: the table's bytes depend on its tags only.
@(private="file")
tag_table_remove :: #force_inline proc (tags: ^Tag_Table, at: int) {
	n := len(tags) - 1
	for k in at ..< n {
		tags[k] = tags[k + 1]
	}
	tags[n] = {}
	pop(tags)
}

// Counts `t` (own and subtree) and its ancestors (subtree), one lookup each. If a count would
// overflow or the table cannot hold a new entry, what was counted is taken back and the budget
// named.
@(private="package")
tag_ref_add :: proc(sys: ^System, idx: u32, t: Tag_Id) -> (ok: bool, over: Budget) {
	defs := sys.defs
	tags := &sys.tag_table[idx]
	for x := t; x != 0; x = defs.tags[x].parent {
		j, found := tag_find(sys, idx, x)
		failed := false
		if !found {
			if len(tags) == MAX_ENTITY_TAGS {
				failed, over = true, .Entity_Tags
			} else {
				tag_table_insert(tags, j, x)
				sys.tag_bits[idx][x >> 6] |= 1 << (u64(x) & 63)
			}
		} else if tags[j].refs == max(u8) || x == t && tags[j].own == max(u8) {
			failed, over = true, .Tag_Refs
		}
		if failed {
			if x != t {
				first, _ := tag_find(sys, idx, t)
				tags[first].own -= 1
				tag_unref(sys, idx, t, first, x)
			}
			return false, over
		}
		tags[j].refs += 1
		budget_note(&sys.budgets, .Tag_Refs, int(tags[j].refs))
		if x == t {
			tags[j].own += 1
		}
	}
	budget_note(&sys.budgets, .Entity_Tags, len(tags))
	return true, {}
}

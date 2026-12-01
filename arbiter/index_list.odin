package arbiter

import hm "core:container/handle_map"

/*
Doubly linked lists by pool index: index 0 is the pool's sentinel, so it means "none". The links
of one kind of list live in their own array beside the pool (`System.mod_attr_links` …): with
4-byte links, following `next` is one load, as short a chain as a pointer, and a quarter of the
size of `core:container/intrusive/list` when the pool fits 16 bits. Order is the same.
*/
Link :: struct($I: typeid) {
	prev, next: I,
}

Index_List :: struct($I: typeid) {
	head, tail: I,
}

when MAX_STATUS_INST <= 65535 { Status_Index :: u16 } else { Status_Index :: u32 }
when MAX_MODIFIER_INST <= 65535 { Modifier_Index :: u16 } else { Modifier_Index :: u32 }
when MAX_LISTENER_INST <= 65535 { Listener_Index :: u16 } else { Listener_Index :: u32 }

Status_List   :: Index_List(Status_Index)
Status_Link   :: Link(Status_Index)
Modifier_List :: Index_List(Modifier_Index)
Modifier_Link :: Link(Modifier_Index)
Listener_List :: Index_List(Listener_Index)
Listener_Link :: Link(Listener_Index)

@(private="package")
index_of :: #force_inline proc "contextless" (item: ^$T, $I: typeid) -> I {
	return I(item.handle.idx)
}

@(private="package")
ilist_push_back :: #force_inline proc "contextless" (links: []Link($I), l: ^Index_List(I), item: ^$T) {
	i := index_of(item, I)
	links[i] = {prev = l.tail}
	if l.tail != 0 {
		links[l.tail].next = i
	} else {
		l.head = i
	}
	l.tail = i
}

// Unlinks `item`; its own link is left as it was (as `intrusive/list` did).
@(private="package")
ilist_remove :: #force_inline proc "contextless" (links: []Link($I), l: ^Index_List(I), item: ^$T) {
	n := links[index_of(item, I)]
	if n.prev != 0 {
		links[n.prev].next = n.next
	} else {
		l.head = n.next
	}
	if n.next != 0 {
		links[n.next].prev = n.prev
	} else {
		l.tail = n.prev
	}
}

@(private="package")
ilist_empty :: #force_inline proc "contextless" (l: Index_List($I)) -> bool {
	return l.head == 0
}

@(private="package")
ilist_first :: #force_inline proc "contextless" (m: ^$H/hm.Static_Handle_Map($N, $T, $HT), l: Index_List($I)) -> ^T {
	return &m.items[l.head] if l.head != 0 else nil
}

@(private="package")
ilist_len :: proc "contextless" (links: []Link($I), l: Index_List(I)) -> int {
	n := 0
	for i := l.head; i != 0; i = links[i].next {
		n += 1
	}
	return n
}

// The next item is read before the current one is returned, so the current one may be removed.
Index_Iterator :: struct($T: typeid, $I: typeid) {
	items: [^]T,
	links: [^]Link(I),
	curr:  I,
}

@(private="package")
ilist_iterator :: #force_inline proc "contextless" (m: ^$H/hm.Static_Handle_Map($N, $T, $HT), links: []Link($I), l: Index_List(I)) -> Index_Iterator(T, I) {
	return {items = &m.items[0], links = raw_data(links), curr = l.head}
}

@(private="package")
ilist_next :: #force_inline proc "contextless" (it: ^Index_Iterator($T, $I)) -> (^T, bool) {
	if it.curr == 0 {
		return nil, false
	}
	item := &it.items[it.curr]
	it.curr = it.links[it.curr].next
	return item, true
}

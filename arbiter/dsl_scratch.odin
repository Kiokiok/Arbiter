#+vet unused shadowing style explicit-allocators
package arbiter

import "core:mem"
import "core:mem/virtual"

/*
The compiler's scratch memory: a few regions, each its own virtual arena, sharing one limit.
The largest arrays (expressions, statements, declarations) get a region each, so they grow in
place: in one arena, a doubling array leaves every outgrown buffer behind.

Going over the limit never fails an allocation: the account is marked `over`, the allocation is
still served (from the region, or a fallback arena past the region's own reserve), the compiler
stops at the next file or phase and reports E0404. So no content can crash the compiler by size.
*/
@(private="package")
Scratch_Region :: enum u8 {
	Main,
	Exprs,
	Stmts,
	Decls,
	Tokens,
}

@(private="package")
Scratch :: struct {
	limit:    int,
	used:     int, // all regions, fallback excluded
	peak:     int,
	over:     bool,
	regions:  [Scratch_Region]Region,
	fallback: virtual.Arena, // growing; only past a region's reserve
	fallback_ready: bool,
}

@(private="package")
Region :: struct {
	arena:   virtual.Arena,
	scratch: ^Scratch,
	used:    int, // the furthest end of an allocation from the block's base: its usage
}

@(private="package")
scratch_init :: proc(s: ^Scratch, limit: int) -> bool {
	s.limit = limit
	for &r in s.regions {
		if virtual.arena_init_static(&r.arena, uint(limit)) != nil {
			scratch_destroy(s) // the regions not reserved are zero: destroying them does nothing
			return false
		}
		r.scratch = s
	}
	return true
}

@(private="package")
scratch_destroy :: proc(s: ^Scratch) {
	for &r in s.regions {
		virtual.arena_destroy(&r.arena)
	}
	if s.fallback_ready {
		virtual.arena_destroy(&s.fallback)
	}
}

@(private="package")
scratch_allocator :: proc(s: ^Scratch, region: Scratch_Region) -> mem.Allocator {
	return {procedure = region_proc, data = &s.regions[region]}
}

@(private="file")
region_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Region)(data)
	s := r.scratch
	// Usage is where allocations end in the region's one block (a bump allocator): neither the
	// arena's `total_used` (its fast path brings it up to date only when it changes blocks) nor
	// `arena_total_used` (a lock on every allocation, +10% compile time).
	out, err := virtual.arena_allocator_proc(&r.arena, mode, size, alignment, old, old_size, loc)
	if block := r.arena.curr_block; err == nil && block != nil && len(out) > 0 {
		base := uintptr(block.base)
		if end := uintptr(raw_data(out)) + uintptr(len(out)); end > base && end <= base + uintptr(block.reserved) {
			if u := int(end - base); u > r.used {
				s.used += u - r.used
				r.used = u
			}
		}
	}
	s.peak = max(s.peak, s.used)
	if s.used > s.limit {
		s.over = true
	}
	if err == .Out_Of_Memory && (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
		s.over = true
		if !s.fallback_ready {
			if virtual.arena_init_growing(&s.fallback) != nil {
				return nil, .Out_Of_Memory
			}
			s.fallback_ready = true
		}
		out, err = virtual.arena_allocator_proc(&s.fallback, .Alloc, size, alignment, nil, 0, loc)
		if err == nil && old != nil && (mode == .Resize || mode == .Resize_Non_Zeroed) {
			copy(out, ([^]byte)(old)[:min(old_size, size)])
		}
	}
	return out, err
}

// Appends to an array of its own region, growing by a quarter: it grows in place, so a smaller
// step costs no copy and leaves less unused at the end.
@(private="package")
region_append :: proc(a: ^[dynamic]$T, v: T) {
	if len(a) == cap(a) {
		reserve(a, cap(a) + cap(a) / 4 + 16)
	}
	append(a, v)
}

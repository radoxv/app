// Explicit caller-owned compatible archetype query cache (CachedQuery) for app.ecs.
// Caches all structurally compatible archetype indices (including currently empty archetypes)
// keyed by component bitmasks + World store identity, incrementally scanning only newly created
// archetypes without mutating &World (100% thread-safe for concurrent readers under TSan).
// Preserves strict structural_epoch invalidation and exclusive QueryCursor ownership.
module ecs

import base.errors

// CachedQuery owns a cached list of structurally compatible archetype indices for a validated
// QuerySpec bound to a single originating World. Supports both zero-alloc direct iteration
// (begin/next) and opening an independently-owned QueryCursor (open).
// Single owner; call destroy() idempotently under -gc none.
pub struct CachedQuery {
mut:
	world_id           u64
	with_mask          Mask256
	without_mask       Mask256
	matched_archetypes []int
	scanned_archetypes int
	cached_epoch       u64
	iter_epoch         u64
	iter_arch_pos      int
	iter_row_pos       int
	iter_active        bool
	initialized        bool
}

// new_cached_query validates spec against w and builds a CachedQuery over w's current archetypes.
// Never mutates w; rejects invalid or cross-world ComponentIds fail-closed.
pub fn new_cached_query(w &World, spec QuerySpec) !CachedQuery {
	if !w.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized world')
	}
	spec.validate()!
	mut with_m := Mask256{}
	mut without_m := Mask256{}
	for c in spec.with_components {
		_ = w.validate_component(c)!
		with_m.set(int(c.id))
	}
	for c in spec.without_components {
		_ = w.validate_component(c)!
		without_m.set(int(c.id))
	}
	arch_len := w.archetypes.len
	mut count := 0
	for i := 0; i < arch_len; i++ {
		if w.archetypes[i].fast_mask.matches(with_m, without_m) {
			count++
		}
	}
	mut matched := if count > 0 { []int{len: count, cap: count} } else { []int{} }
	if count > 0 {
		mut pos := 0
		for i := 0; i < arch_len; i++ {
			if w.archetypes[i].fast_mask.matches(with_m, without_m) {
				matched[pos] = i
				pos++
			}
		}
	}
	return CachedQuery{
		world_id:           w.world_uid
		with_mask:          with_m
		without_mask:       without_m
		matched_archetypes: matched
		scanned_archetypes: arch_len
		cached_epoch:       w.epoch
		iter_epoch:         0
		iter_arch_pos:      0
		iter_row_pos:       0
		iter_active:        false
		initialized:        true
	}
}

// prepare_query builds a CachedQuery bound to w for repeated query dispatch.
pub fn (w &World) prepare_query(spec QuerySpec) !CachedQuery {
	return new_cached_query(w, spec)
}

// is_valid reports whether cq is initialized.
pub fn (cq &CachedQuery) is_valid() bool {
	return cq.initialized
}

// world_id returns the originating World's store identity (0 if uninitialized).
pub fn (cq &CachedQuery) world_id() u64 {
	return if cq.initialized { cq.world_id } else { u64(0) }
}

// matched_archetype_count returns the number of structurally compatible archetypes cached in cq.
pub fn (cq &CachedQuery) matched_archetype_count() int {
	return if cq.initialized { cq.matched_archetypes.len } else { 0 }
}

// cached_epoch returns the World structural_epoch observed during the most recent build or refresh.
pub fn (cq &CachedQuery) cached_epoch() u64 {
	return if cq.initialized { cq.cached_epoch } else { u64(0) }
}

fn (cq &CachedQuery) validate_world(w &World) ! {
	if !cq.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized cached query')
	}
	if !w.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized world')
	}
	if w.world_uid != cq.world_id {
		return errors.new_literal(err_store_mismatch, .conflict, 'cached query belongs to a different world')
	}
}

// refresh incrementally scans any archetypes added to w since the previous refresh, updating
// cached_epoch without mutating w. Returns the total cached compatible archetype count.
pub fn (mut cq CachedQuery) refresh(w &World) !int {
	cq.validate_world(w)!
	arch_len := w.archetypes.len
	if arch_len > cq.scanned_archetypes {
		mut added := 0
		for i := cq.scanned_archetypes; i < arch_len; i++ {
			if w.archetypes[i].fast_mask.matches(cq.with_mask, cq.without_mask) {
				added++
			}
		}
		if added > 0 {
			old_len := cq.matched_archetypes.len
			need := old_len + added
			if need > cq.matched_archetypes.cap {
				cur_cap := cq.matched_archetypes.cap
				mut next_cap := if cur_cap == 0 { 4 } else { cur_cap * 2 }
				if next_cap < need {
					next_cap = need
				}
				mut next_arr := []int{len: old_len, cap: next_cap}
				if old_len > 0 {
					unsafe {
						vmemcpy(next_arr.data, cq.matched_archetypes.data, old_len * int(sizeof(int)))
					}
				}
				if cur_cap > 0 {
					unsafe { cq.matched_archetypes.free() }
				}
				cq.matched_archetypes = next_arr
			}
			unsafe { cq.matched_archetypes.grow_len(added) }
			mut pos := old_len
			for i := cq.scanned_archetypes; i < arch_len; i++ {
				if w.archetypes[i].fast_mask.matches(cq.with_mask, cq.without_mask) {
					cq.matched_archetypes[pos] = i
					pos++
				}
			}
		}
		cq.scanned_archetypes = arch_len
	}
	cq.cached_epoch = w.epoch
	return cq.matched_archetypes.len
}

// open refreshes cq against w and returns an independently-owned QueryCursor capturing w's
// current structural_epoch. The returned QueryCursor owns its own archetype index slice and
// does not alias cq's cache storage.
pub fn (mut cq CachedQuery) open(w &World) !QueryCursor {
	_ = cq.refresh(w)!
	mut non_empty := 0
	for i := 0; i < cq.matched_archetypes.len; i++ {
		aidx := cq.matched_archetypes[i]
		if w.archetypes[aidx].entities.len > 0 {
			non_empty++
		}
	}
	mut arch_indices := if non_empty > 0 {
		[]int{len: non_empty, cap: non_empty}
	} else {
		[]int{}
	}
	if non_empty > 0 {
		mut pos := 0
		for i := 0; i < cq.matched_archetypes.len; i++ {
			aidx := cq.matched_archetypes[i]
			if w.archetypes[aidx].entities.len > 0 {
				arch_indices[pos] = aidx
				pos++
			}
		}
	}
	return QueryCursor{
		world:          unsafe { w }
		captured_epoch: w.epoch
		arch_indices:   arch_indices
		arch_pos:       0
		row_pos:        0
		initialized:    true
	}
}

// begin refreshes cq against w and starts a zero-allocation iteration cursor capturing w's
// current structural_epoch. Any subsequent structural mutation on w invalidates next() with
// err_query_invalidated until begin() is called again.
pub fn (mut cq CachedQuery) begin(w &World) ! {
	_ = cq.refresh(w)!
	cq.iter_epoch = w.epoch
	cq.iter_arch_pos = 0
	cq.iter_row_pos = 0
	cq.iter_active = true
}

// is_iter_valid reports whether cq has an active begin() cursor whose captured epoch still matches w.
pub fn (cq &CachedQuery) is_iter_valid(w &World) bool {
	return cq.initialized && cq.iter_active && w.is_valid() && w.world_uid == cq.world_id
		&& w.epoch == cq.iter_epoch
}

// next advances the active zero-allocation iteration started by begin(w), returning (Entity{}, false)
// at completion or err_query_invalidated if w mutated structurally since begin(w).
pub fn (mut cq CachedQuery) next(w &World) !(Entity, bool) {
	if !cq.initialized || !w.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized cached query or world')
	}
	if w.world_uid != cq.world_id {
		return errors.new_literal(err_store_mismatch, .conflict, 'cached query belongs to a different world')
	}
	if !cq.iter_active {
		return errors.new_literal(err_invalid_input, .invalid_input, 'cached query iteration not started')
	}
	if w.epoch != cq.iter_epoch {
		return errors.new_literal(err_query_invalidated, .conflict, 'cached query invalidated by structural world mutation')
	}
	for cq.iter_arch_pos < cq.matched_archetypes.len {
		aidx := cq.matched_archetypes[cq.iter_arch_pos]
		arch := &w.archetypes[aidx]
		if cq.iter_row_pos < arch.entities.len {
			ent := arch.entities[cq.iter_row_pos]
			cq.iter_row_pos++
			return ent, true
		}
		cq.iter_arch_pos++
		cq.iter_row_pos = 0
	}
	return Entity{}, false
}

// destroy frees internal cached archetype indices idempotently under -gc none.
pub fn (mut cq CachedQuery) destroy() {
	if !cq.initialized {
		return
	}
	cq.initialized = false
	if cq.matched_archetypes.cap > 0 {
		unsafe { cq.matched_archetypes.free() }
	}
	cq = CachedQuery{}
}

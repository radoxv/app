module ecs

import base.errors

fn test_cached_query_validation_and_cross_world_rejection() ! {
	cfg := WorldConfig{
		max_entities:   32
		max_components: 16
		max_archetypes: 32
		wrap_policy:    .retire_slot
	}
	mut uninit_w := World{}
	if mut cq := new_cached_query(&uninit_w, QuerySpec{}) {
		cq.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	mut w1 := new_world(cfg)!
	defer {
		w1.destroy()
	}
	mut w2 := new_world(cfg)!
	defer {
		w2.destroy()
	}
	c1 := w1.register_component(ComponentDesc{
		name:        'c1'
		size_bytes:  4
		align_bytes: 4
	})!
	c2 := w2.register_component(ComponentDesc{
		name:        'c2'
		size_bytes:  4
		align_bytes: 4
	})!

	// Cross-world component in spec fails closed.
	cross_with := [c2]
	defer {
		unsafe { (&array(&cross_with)).free() }
	}
	if mut cq := w1.prepare_query(QuerySpec{ with_components: cross_with }) {
		cq.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_store_mismatch
		errors.destroy_error(err)
	}

	// Build valid CachedQuery on w1 and verify cross-world w2 fails on refresh/open/begin/next.
	w1_with := [c1]
	defer {
		unsafe { (&array(&w1_with)).free() }
	}
	mut cq := w1.prepare_query(QuerySpec{ with_components: w1_with })!
	defer {
		cq.destroy()
	}
	assert cq.is_valid()
	assert cq.world_id() != 0
	if _ := cq.refresh(&w2) {
		assert false
	} else {
		assert errors.code_of(err) == err_store_mismatch
		errors.destroy_error(err)
	}
	if mut cur := cq.open(&w2) {
		cur.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_store_mismatch
		errors.destroy_error(err)
	}
	if _ := cq.begin(&w2) {
		assert false
	} else {
		assert errors.code_of(err) == err_store_mismatch
		errors.destroy_error(err)
	}
	// next() before begin() fails closed with err_invalid_input.
	if _, _ := cq.next(&w1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// Destroyed CachedQuery fails closed and destroy() is idempotent.
	cq.destroy()
	cq.destroy()
	assert !cq.is_valid()
	if _ := cq.refresh(&w1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
}

fn test_cached_query_empty_archetype_refill_without_archetype_count_change() ! {
	mut w := new_world(WorldConfig{
		max_entities:   32
		max_components: 8
		max_archetypes: 16
		wrap_policy:    .retire_slot
	})!
	defer {
		w.destroy()
	}
	c0 := w.register_component(ComponentDesc{
		name:        'pos'
		size_bytes:  4
		align_bytes: 4
	})!
	c1 := w.register_component(ComponentDesc{
		name:        'vel'
		size_bytes:  4
		align_bytes: 4
	})!
	pay := [u8(1), 2, 3, 4]
	defer {
		unsafe { pay.free() }
	}
	e0 := w.spawn()!
	w.set_component(e0, c0, pay)!
	w.set_component(e0, c1, pay)!
	arch_cnt_before := w.archetype_count()

	with_c := [c0, c1]
	defer {
		unsafe { (&array(&with_c)).free() }
	}
	spec := QuerySpec{
		with_components: with_c
	}
	mut cq := w.prepare_query(spec)!
	defer {
		cq.destroy()
	}

	// Despawn e0 so the matching archetype becomes empty while archetype_count() stays identical!
	w.despawn(e0)!
	assert w.archetype_count() == arch_cnt_before
	cq.begin(&w)!
	_, ok_empty := cq.next(&w)!
	assert !ok_empty

	// Refill the exact same archetype WITHOUT changing archetype_count().
	e1 := w.spawn()!
	w.set_component(e1, c0, pay)!
	w.set_component(e1, c1, pay)!
	assert w.archetype_count() == arch_cnt_before

	// Both begin/next and open MUST see e1!
	cq.begin(&w)!
	got_b, has_b := cq.next(&w)!
	assert has_b && got_b.equals(e1)
	_, has_b2 := cq.next(&w)!
	assert !has_b2

	mut cur := cq.open(&w)!
	defer {
		cur.destroy()
	}
	got_o, has_o := cur.next()!
	assert has_o && got_o.equals(e1)
	_, has_o2 := cur.next()!
	assert !has_o2
}

fn remove_comp_checked(mut w World, e Entity, c ComponentId) ! {
	_ = w.remove_component(e, c)!
}

fn test_cached_query_epoch_invalidation_and_independent_cursor_ownership() ! {
	mut w := &World{}
	unsafe {
		*w = new_world(WorldConfig{
			max_entities:   32
			max_components: 8
			max_archetypes: 16
			wrap_policy:    .retire_slot
		})!
	}
	defer {
		w.destroy()
		unsafe { free(w) }
	}
	c0 := w.register_component(ComponentDesc{
		name:        'a'
		size_bytes:  4
		align_bytes: 4
	})!
	c1 := w.register_component(ComponentDesc{
		name:        'b'
		size_bytes:  4
		align_bytes: 4
	})!
	pay := [u8(7), 8, 9, 10]
	defer {
		unsafe { pay.free() }
	}
	e0 := w.spawn()!
	w.set_component(e0, c0, pay)!
	with_c := [c0]
	defer {
		unsafe { (&array(&with_c)).free() }
	}
	mut cq := w.prepare_query(QuerySpec{ with_components: with_c })!

	// Invalidation on spawn.
	cq.begin(w)!
	assert cq.is_iter_valid(w)
	e1 := w.spawn()!
	assert !cq.is_iter_valid(w)
	if _, _ := cq.next(w) {
		assert false
	} else {
		assert errors.code_of(err) == err_query_invalidated
		errors.destroy_error(err)
	}

	// Invalidation on set_component migration.
	cq.begin(w)!
	w.set_component(e1, c0, pay)!
	if _, _ := cq.next(w) {
		assert false
	} else {
		assert errors.code_of(err) == err_query_invalidated
		errors.destroy_error(err)
	}

	// Invalidation on remove_component.
	cq.begin(w)!
	remove_comp_checked(mut w, e1, c0)!
	if _, _ := cq.next(w) {
		assert false
	} else {
		assert errors.code_of(err) == err_query_invalidated
		errors.destroy_error(err)
	}

	// Invalidation on despawn.
	cq.begin(w)!
	w.despawn(e1)!
	if _, _ := cq.next(w) {
		assert false
	} else {
		assert errors.code_of(err) == err_query_invalidated
		errors.destroy_error(err)
	}

	// Independent ownership: open QueryCursor, destroy CachedQuery FIRST, then iterate & destroy cursor.
	mut cur := cq.open(w)!
	cq.destroy()
	ent, has := cur.next()!
	assert has && ent.equals(e0)
	// Also test adding c1 to e0 invalidates open cursor.
	w.set_component(e0, c1, pay)!
	if _, _ := cur.next() {
		assert false
	} else {
		assert errors.code_of(err) == err_query_invalidated
		errors.destroy_error(err)
	}
	cur.destroy()
}

fn register_indexed_component(mut w World, prefix u8, idx int, sz u32) !ComponentId {
	mut buf := []u8{len: 4, cap: 4}
	defer {
		unsafe { buf.free() }
	}
	buf[0] = prefix
	buf[1] = u8(`0` + (idx / 100) % 10)
	buf[2] = u8(`0` + (idx / 10) % 10)
	buf[3] = u8(`0` + idx % 10)
	nm := unsafe { tos(buf.data, buf.len) }
	return w.register_component(ComponentDesc{
		name:        nm
		size_bytes:  sz
		align_bytes: sz
	})
}

fn test_cached_query_256_component_mask_word_boundaries() ! {
	mut w := new_world(WorldConfig{
		max_entities:   16
		max_components: 256
		max_archetypes: 32
		wrap_policy:    .retire_slot
	})!
	defer {
		w.destroy()
	}
	mut cids := []ComponentId{cap: 256}
	defer {
		unsafe { cids.free() }
	}
	for i := 0; i < 256; i++ {
		cid := register_indexed_component(mut w, `k`, i, 1)!
		cids << cid
	}
	pay := [u8(42)]
	defer {
		unsafe { pay.free() }
	}
	e_hit := w.spawn()!
	w.set_component(e_hit, cids[0], pay)!
	w.set_component(e_hit, cids[63], pay)!
	w.set_component(e_hit, cids[64], pay)!
	w.set_component(e_hit, cids[128], pay)!
	w.set_component(e_hit, cids[255], pay)!

	e_excl := w.spawn()!
	w.set_component(e_excl, cids[0], pay)!
	w.set_component(e_excl, cids[63], pay)!
	w.set_component(e_excl, cids[64], pay)!
	w.set_component(e_excl, cids[128], pay)!
	w.set_component(e_excl, cids[191], pay)!
	w.set_component(e_excl, cids[255], pay)!

	with_c := [cids[0], cids[63], cids[64], cids[128], cids[255]]
	without_c := [cids[191]]
	defer {
		unsafe {
			(&array(&with_c)).free()
			(&array(&without_c)).free()
		}
	}
	mut cq := w.prepare_query(QuerySpec{
		with_components:    with_c
		without_components: without_c
	})!
	defer {
		cq.destroy()
	}
	cq.begin(&w)!
	got, ok := cq.next(&w)!
	assert ok && got.equals(e_hit)
	_, ok2 := cq.next(&w)!
	assert !ok2
}

fn collect_world_query(w &World, spec QuerySpec, mut out []Entity) ! {
	mut rq := &QueryCursor{}
	defer {
		rq.destroy()
		unsafe { free(rq) }
	}
	unsafe {
		*rq = w.query(spec)!
	}
	for {
		ent, has := rq.next()!
		if !has {
			break
		}
		out << ent
	}
}

fn collect_cached_open(mut cq CachedQuery, w &World, mut out []Entity) ! {
	mut oq := cq.open(w)!
	defer {
		oq.destroy()
	}
	for {
		ent, has := oq.next()!
		if !has {
			break
		}
		out << ent
	}
}

fn test_law_cached_query_differential_oracle_exact_order() ! {
	mut w := &World{}
	unsafe {
		*w = new_world(WorldConfig{
			max_entities:   128
			max_components: 8
			max_archetypes: 128
			wrap_policy:    .wrap_nonzero
		})!
	}
	defer {
		w.destroy()
		unsafe { free(w) }
	}
	mut comps := []ComponentId{cap: 6}
	defer {
		unsafe { comps.free() }
	}
	for i := 0; i < 6; i++ {
		cid := register_indexed_component(mut w, `m`, i, 4)!
		comps << cid
	}
	w0 := [comps[0]]
	w1 := [comps[0], comps[2]]
	wo1 := [comps[1]]
	w2 := [comps[3], comps[4]]
	wo2 := [comps[5]]
	defer {
		unsafe {
			(&array(&w0)).free()
			(&array(&w1)).free()
			(&array(&wo1)).free()
			(&array(&w2)).free()
			(&array(&wo2)).free()
		}
	}
	specs := [
		QuerySpec{
			with_components: w0
		},
		QuerySpec{
			with_components:    w1
			without_components: wo1
		},
		QuerySpec{
			with_components:    w2
			without_components: wo2
		},
	]
	defer {
		unsafe { (&array(&specs)).free() }
	}
	mut cqs := []CachedQuery{cap: 3}
	defer {
		for i := 0; i < cqs.len; i++ {
			cqs[i].destroy()
		}
		unsafe { cqs.free() }
	}
	for sp in specs {
		cqs << w.prepare_query(sp)!
	}

	mut live := []Entity{cap: 128}
	defer {
		unsafe { live.free() }
	}
	mut pay := []u8{len: 4, cap: 4}
	defer {
		unsafe { pay.free() }
	}
	mut ref_list := []Entity{cap: 128}
	mut iter_list := []Entity{cap: 128}
	mut open_list := []Entity{cap: 128}
	defer {
		unsafe {
			ref_list.free()
			iter_list.free()
			open_list.free()
		}
	}

	mut seed := u64(0x9876543210fedcba)
	for step := 0; step < 180; step++ {
		seed = seed * u64(6364136223846793005) + u64(1442695040888963407)
		op := int(seed % 10)
		if (op < 3 || live.len == 0) && live.len < 64 {
			e := w.spawn()!
			live << e
		} else if op == 3 && live.len > 0 {
			seed = seed * u64(6364136223846793005) + u64(1442695040888963407)
			idx := int(seed % u64(live.len))
			e := live[idx]
			w.despawn(e)!
			live[idx] = live[live.len - 1]
			live.delete_last()
		} else if op < 8 && live.len > 0 {
			seed = seed * u64(6364136223846793005) + u64(1442695040888963407)
			idx := int(seed % u64(live.len))
			ci := int((seed >> 16) % 6)
			pay[0] = u8(step & 0xff)
			w.set_component(live[idx], comps[ci], pay)!
		} else if live.len > 0 {
			seed = seed * u64(6364136223846793005) + u64(1442695040888963407)
			idx := int(seed % u64(live.len))
			ci := int((seed >> 16) % 6)
			remove_comp_checked(mut w, live[idx], comps[ci])!
		}

		// Verify 100% identical entity sequence and order for all 3 CachedQueries vs World.query!
		for qi := 0; qi < specs.len; qi++ {
			ref_list.trim(0)
			iter_list.trim(0)
			open_list.trim(0)
			collect_world_query(w, specs[qi], mut ref_list)!

			cqs[qi].begin(w)!
			for {
				ent, has := cqs[qi].next(w)!
				if !has {
					break
				}
				iter_list << ent
			}

			collect_cached_open(mut cqs[qi], w, mut open_list)!

			assert iter_list.len == ref_list.len
			assert open_list.len == ref_list.len
			for k := 0; k < ref_list.len; k++ {
				assert iter_list[k].equals(ref_list[k])
				assert open_list[k].equals(ref_list[k])
			}
		}
	}
}

struct ConcurrentQueryWorkerArg {
	world  &World
	with_c []ComponentId
	wo_c   []ComponentId
}

fn cached_query_reader_worker(arg ConcurrentQueryWorkerArg) u64 {
	mut cq := new_cached_query(arg.world, QuerySpec{
		with_components:    arg.with_c
		without_components: arg.wo_c
	}) or {
		errors.destroy_error(err)
		return 0
	}
	defer {
		cq.destroy()
	}
	mut sum := u64(0)
	for i := 0; i < 200; i++ {
		if (i & 1) == 0 {
			cq.begin(arg.world) or {
				errors.destroy_error(err)
				return 0
			}
			for {
				ent, has := cq.next(arg.world) or {
					errors.destroy_error(err)
					return 0
				}
				if !has {
					break
				}
				sum += u64(ent.index()) + 1
			}
		} else {
			mut cur := cq.open(arg.world) or {
				errors.destroy_error(err)
				return 0
			}
			for {
				ent, has := cur.next() or {
					errors.destroy_error(err)
					cur.destroy()
					return 0
				}
				if !has {
					break
				}
				sum += u64(ent.index()) + 1
			}
			cur.destroy()
		}
	}
	return sum
}

fn test_cached_query_concurrent_readers_tsan() ! {
	mut w := &World{}
	unsafe {
		*w = new_world(WorldConfig{
			max_entities:   256
			max_components: 16
			max_archetypes: 128
			wrap_policy:    .retire_slot
		})!
	}
	defer {
		w.destroy()
		unsafe { free(w) }
	}
	mut comps := []ComponentId{cap: 8}
	defer {
		unsafe { comps.free() }
	}
	for i := 0; i < 8; i++ {
		cid := register_indexed_component(mut w, `t`, i, 4)!
		comps << cid
	}
	pay := [u8(1), 2, 3, 4]
	defer {
		unsafe { pay.free() }
	}
	for a := 1; a < 64; a++ {
		e := w.spawn()!
		for b := 0; b < 6; b++ {
			if ((a >> b) & 1) != 0 {
				w.set_component(e, comps[b], pay)!
			}
		}
	}
	with_c := [comps[0], comps[1]]
	wo_c := [comps[2]]
	defer {
		unsafe {
			(&array(&with_c)).free()
			(&array(&wo_c)).free()
		}
	}
	arg := ConcurrentQueryWorkerArg{
		world:  w
		with_c: with_c
		wo_c:   wo_c
	}
	t0 := spawn cached_query_reader_worker(arg)
	t1 := spawn cached_query_reader_worker(arg)
	t2 := spawn cached_query_reader_worker(arg)
	t3 := spawn cached_query_reader_worker(arg)
	c0 := t0.wait()
	c1 := t1.wait()
	c2 := t2.wait()
	c3 := t3.wait()
	assert c0 > 0
	assert c0 == c1
	assert c1 == c2
	assert c2 == c3
}

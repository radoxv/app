module ecs

import base.context as bctx
import base.errors

fn test_world_config_and_component_desc_validation() {
	if _ := new_world(WorldConfig{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_world(WorldConfig{
		max_entities:   10
		max_components: 257
		max_archetypes: 8
		wrap_policy:    .retire_slot
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	if _ := (ComponentDesc{
		name:        'bad'
		size_bytes:  4
		align_bytes: 3
	}).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_generational_entities_and_cross_world_isolation() {
	cfg := WorldConfig{
		max_entities:   4
		max_components: 8
		max_archetypes: 8
		wrap_policy:    .retire_slot
	}
	mut w1 := new_world(cfg) or { panic('new_world w1 failed') }
	defer {
		w1.destroy()
	}
	mut w2 := new_world(cfg) or { panic('new_world w2 failed') }
	defer {
		w2.destroy()
	}

	c_pos := w1.register_component(ComponentDesc{
		name:        'pos'
		size_bytes:  8
		align_bytes: 4
	}) or { panic('register pos failed') }
	c_pos_w2 := w2.register_component(ComponentDesc{
		name:        'pos'
		size_bytes:  8
		align_bytes: 4
	}) or { panic('register pos w2 failed') }

	// Duplicate name
	if _ := w1.register_component(ComponentDesc{
		name:        'pos'
		size_bytes:  8
		align_bytes: 4
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_component
		errors.destroy_error(err)
	}

	e1 := w1.spawn() or { panic('spawn e1 failed') }
	assert w1.is_alive(e1)
	assert w1.entity_count() == 1
	w1.despawn(e1) or { panic('despawn e1 failed') }
	assert !w1.is_alive(e1)
	assert w1.get_component_bytes(e1, c_pos) == none

	mut dst := [u8(0), 0, 0, 0, 0, 0, 0, 0]
	defer {
		unsafe { dst.free() }
	}
	if _ := w1.get_component_into(e1, c_pos, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_stale_entity
		errors.destroy_error(err)
	}

	// Cross-world entity & component rejection
	e2 := w2.spawn() or { panic('spawn e2 failed') }
	if _ := w1.despawn(e2) {
		assert false
	} else {
		assert errors.code_of(err) == err_store_mismatch
		errors.destroy_error(err)
	}
	p_bytes := [u8(1), 2, 3, 4, 5, 6, 7, 8]
	defer {
		unsafe { p_bytes.free() }
	}
	e1_new := w1.spawn() or { panic('spawn e1_new failed') }
	assert e1_new.generation() != e1.generation()
	if _ := w1.set_component(e1_new, c_pos_w2, p_bytes) {
		assert false
	} else {
		assert errors.code_of(err) == err_store_mismatch
		errors.destroy_error(err)
	}
}

fn test_archetype_migration_and_query_invalidation() {
	mut w := &World{}
	unsafe {
		*w = new_world(WorldConfig{
			max_entities:   16
			max_components: 8
			max_archetypes: 16
			wrap_policy:    .retire_slot
		}) or { panic('new_world failed') }
	}
	defer {
		w.destroy()
		unsafe { free(w) }
	}
	c_a := w.register_component(ComponentDesc{
		name:        'a'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('reg a') }
	c_b := w.register_component(ComponentDesc{
		name:        'b'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('reg b') }
	c_c := w.register_component(ComponentDesc{
		name:        'c'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('reg c') }

	e0 := w.spawn() or { panic('e0') }
	e1 := w.spawn() or { panic('e1') }
	e2 := w.spawn() or { panic('e2') }

	va := [u8(10), 20, 30, 40]
	vb := [u8(50), 60, 70, 80]
	vc := [u8(90), 91, 92, 93]
	bad := [u8(1), 2]
	defer {
		unsafe {
			va.free()
			vb.free()
			vc.free()
			bad.free()
		}
	}

	if _ := w.set_component(e0, c_a, bad) {
		assert false
	} else {
		assert errors.code_of(err) == err_size_mismatch
		errors.destroy_error(err)
	}
	assert !w.has_component(e0, c_a)

	w.set_component(e0, c_a, va) or { panic('set e0 a') }
	w.set_component(e0, c_b, vb) or { panic('set e0 b') }
	// Verify c_a survived migration
	mut out_a := [u8(0), 0, 0, 0]
	defer {
		unsafe { out_a.free() }
	}
	assert w.get_component_into(e0, c_a, mut out_a) or { panic('get a') }
	assert out_a[0] == 10 && out_a[3] == 40

	// e1 has a, b, c (excluded by without: [c])
	w.set_component(e1, c_a, va) or { panic('set e1 a') }
	w.set_component(e1, c_b, vb) or { panic('set e1 b') }
	w.set_component(e1, c_c, vc) or { panic('set e1 c') }

	// e2 has a, b
	w.set_component(e2, c_a, va) or { panic('set e2 a') }
	w.set_component(e2, c_b, vb) or { panic('set e2 b') }

	with_arr := [c_a, c_b]
	without_arr := [c_c]
	defer {
		unsafe {
			(&array(&with_arr)).free()
			(&array(&without_arr)).free()
		}
	}
	mut q := &QueryCursor{}
	unsafe {
		*q = w.query(QuerySpec{
			with_components:    with_arr
			without_components: without_arr
		}) or { panic('query failed') }
	}
	assert q.is_valid()
	mut count := 0
	for {
		ent, ok := q.next() or { panic('q.next failed') }
		if !ok {
			break
		}
		assert ent.equals(e0) || ent.equals(e2)
		count++
	}
	assert count == 2
	q.destroy()
	unsafe { free(q) }

	// Open another query, mutate world structurally, verify invalidation
	mut q2 := &QueryCursor{}
	unsafe {
		*q2 = w.query(QuerySpec{
			with_components: with_arr
		}) or { panic('query2 failed') }
	}
	_ = w.spawn() or { panic('spawn e3') }
	assert !q2.is_valid()
	if _, _ := q2.next() {
		assert false
	} else {
		assert errors.code_of(err) == err_query_invalidated
		errors.destroy_error(err)
	}
	q2.destroy()
	unsafe { free(q2) }
}

struct SysLog {
mut:
	order []string
}

fn sys_push_a(mut ctx bctx.Context, mut w World, user_data voidptr) ! {
	_ = ctx
	_ = w
	mut log := unsafe { &SysLog(user_data) }
	log.order << 'sys_a'
}

fn sys_push_b(mut ctx bctx.Context, mut w World, user_data voidptr) ! {
	_ = ctx
	_ = w
	mut log := unsafe { &SysLog(user_data) }
	log.order << 'sys_b'
}

fn test_schedule_cycle_conflict_and_run() {
	mut w := new_world(WorldConfig{
		max_entities:   8
		max_components: 8
		max_archetypes: 8
		wrap_policy:    .retire_slot
	}) or { panic('new_world') }
	defer {
		w.destroy()
	}
	c_a := w.register_component(ComponentDesc{
		name:        'a'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('reg a') }

	// Cycle detection
	mut cyc := new_schedule(ScheduleConfig{
		max_systems:     4
		conflict_policy: .serialize_deterministic
	}) or { panic('new_schedule cyc') }
	defer {
		cyc.destroy()
	}
	a_after := ['b']
	b_after := ['a']
	defer {
		unsafe {
			(&array(&a_after)).free()
			(&array(&b_after)).free()
		}
	}
	cyc.add_system(SystemSpec{
		name:   'a'
		after:  a_after
		run_fn: sys_push_a
	}) or { panic('add a') }
	cyc.add_system(SystemSpec{
		name:   'b'
		after:  b_after
		run_fn: sys_push_b
	}) or { panic('add b') }
	if mut p := cyc.compile() {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cycle_detected
		errors.destroy_error(err)
	}

	// Strict conflict rejection
	writes_a := [c_a]
	defer {
		unsafe { (&array(&writes_a)).free() }
	}
	mut strict := new_schedule(ScheduleConfig{
		max_systems:     4
		conflict_policy: .reject_undeclared_conflict
	}) or { panic('new_schedule strict') }
	defer {
		strict.destroy()
	}
	strict.add_system(SystemSpec{
		name:   'sys_a'
		writes: writes_a
		run_fn: sys_push_a
	}) or { panic('strict a') }
	strict.add_system(SystemSpec{
		name:   'sys_b'
		writes: writes_a
		run_fn: sys_push_b
	}) or { panic('strict b') }
	if mut p := strict.compile() {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_access_conflict
		errors.destroy_error(err)
	}

	// Serialize deterministic separates write conflict into 2 stages and runs deterministically
	mut log := SysLog{
		order: []string{cap: 4}
	}
	defer {
		unsafe { (&array(&log.order)).free() }
	}
	mut det := new_schedule(ScheduleConfig{
		max_systems:     4
		conflict_policy: .serialize_deterministic
	}) or { panic('new_schedule det') }
	defer {
		det.destroy()
	}
	det.add_system(SystemSpec{
		name:      'sys_a'
		writes:    writes_a
		run_fn:    sys_push_a
		user_data: &log
	}) or { panic('det a') }
	det.add_system(SystemSpec{
		name:      'sys_b'
		writes:    writes_a
		run_fn:    sys_push_b
		user_data: &log
	}) or { panic('det b') }
	mut plan := det.compile() or { panic('det compile') }
	defer {
		plan.destroy()
	}
	assert plan.stage_count() == 2
	assert (plan.stage_system_at(0, 0) or { panic('0,0') }) == 'sys_a'
	assert (plan.stage_system_at(1, 0) or { panic('1,0') }) == 'sys_b'

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	stats := det.run(mut ctx, mut w) or { panic('det run') }
	assert stats.stages_executed == 2
	assert stats.systems_executed == 2
	assert log.order.len == 2 && log.order[0] == 'sys_a' && log.order[1] == 'sys_b'
}

fn sys_noop(mut ctx bctx.Context, mut w World, user_data voidptr) ! {
	_ = ctx
	_ = w
	_ = user_data
}

fn test_set_component_aliased_column_view_across_reallocations() {
	wv := new_world(WorldConfig{
		max_entities:   32
		max_components: 4
		max_archetypes: 8
		wrap_policy:    .retire_slot
	}) or { panic('new_world failed') }
	mut w := &World{}
	unsafe {
		*w = wv
	}
	defer {
		w.destroy()
		unsafe { free(w) }
	}
	pos := w.register_component(ComponentDesc{
		name:        'pos'
		size_bytes:  16
		align_bytes: 8
	}) or { panic('register pos failed') }

	e0 := w.spawn() or { panic('spawn e0 failed') }
	init_bytes := [u8(1), 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
	defer {
		unsafe { init_bytes.free() }
	}
	w.set_component(e0, pos, init_bytes) or { panic('set e0 failed') }

	mut spawned := []Entity{cap: 16}
	defer {
		unsafe { spawned.free() }
	}
	for i := 0; i < 16; i++ {
		ei := w.spawn() or { panic('spawn ei failed') }
		spawned << ei
		view := w.get_component_bytes(e0, pos) or { panic('missing e0 pos') }
		w.set_component(ei, pos, view) or { panic('aliased set_component failed') }
	}

	mut check_buf := []u8{len: 16, cap: 16}
	defer {
		unsafe { check_buf.free() }
	}
	for ei in spawned {
		assert w.get_component_into(ei, pos, mut check_buf) or { panic('get_component_into failed') }
		for j := 0; j < 16; j++ {
			assert check_buf[j] == u8(j + 1)
		}
	}
}

fn test_component_stride_and_archetype_preflight_atomicity() {
	if _ := (ComponentDesc{
		name:        'too_big'
		size_bytes:  u32(max_i32)
		align_bytes: 2
	}).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	mut w := new_world(WorldConfig{
		max_entities:   8
		max_components: 4
		max_archetypes: 3
		wrap_policy:    .retire_slot
	}) or { panic('new_world failed') }
	defer {
		w.destroy()
	}
	c_a := w.register_component(ComponentDesc{
		name:        'a'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('reg a') }
	c_b := w.register_component(ComponentDesc{
		name:        'b'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('reg b') }
	c_c := w.register_component(ComponentDesc{
		name:        'c'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('reg c') }

	e0 := w.spawn() or { panic('spawn e0') }
	va := [u8(1), 2, 3, 4]
	vb := [u8(5), 6, 7, 8]
	vc := [u8(9), 10, 11, 12]
	defer {
		unsafe {
			va.free()
			vb.free()
			vc.free()
		}
	}
	w.set_component(e0, c_a, va) or { panic('set a') }
	w.set_component(e0, c_b, vb) or { panic('set b') }
	assert w.archetype_count() == 3

	epoch_before := w.structural_epoch()
	if _ := w.set_component(e0, c_c, vc) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert w.archetype_count() == 3
	assert w.structural_epoch() == epoch_before
	assert w.has_component(e0, c_a)
	assert w.has_component(e0, c_b)
	assert !w.has_component(e0, c_c)

	if _ := w.remove_component(e0, c_a) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert w.archetype_count() == 3
	assert w.structural_epoch() == epoch_before
	assert w.has_component(e0, c_a)
	assert w.has_component(e0, c_b)
}

fn test_schedule_compile_fanout_no_leak() {
	mut sched := new_schedule(ScheduleConfig{
		max_systems:     16
		conflict_policy: .serialize_deterministic
	}) or { panic('new_schedule failed') }
	defer {
		sched.destroy()
	}
	sched.add_system(SystemSpec{
		name:   'root'
		run_fn: sys_noop
	}) or { panic('add root failed') }
	after_root := ['root']
	defer {
		unsafe { (&array(&after_root)).free() }
	}
	dep_names := [
		'dep_00',
		'dep_01',
		'dep_02',
		'dep_03',
		'dep_04',
		'dep_05',
		'dep_06',
		'dep_07',
		'dep_08',
		'dep_09',
		'dep_10',
		'dep_11',
	]
	defer {
		unsafe { (&array(&dep_names)).free() }
	}
	for name in dep_names {
		sched.add_system(SystemSpec{
			name:   name
			after:  after_root
			run_fn: sys_noop
		}) or { panic('add dep failed') }
	}
	mut plan := sched.compile() or { panic('compile fanout failed') }
	defer {
		plan.destroy()
	}
	assert plan.stage_count() == 2
	assert (plan.stage_len(0) or { panic('stage 0') }) == 1
	assert (plan.stage_len(1) or { panic('stage 1') }) == 12
}

struct CancelCount {
mut:
	calls int
}

fn sys_count_cancel(mut ctx bctx.Context, mut w World, user_data voidptr) ! {
	_ = ctx
	_ = w
	mut c := unsafe { &CancelCount(user_data) }
	c.calls++
}

fn test_schedule_run_canceled_context_fails_closed() {
	mut w := new_world(WorldConfig{
		max_entities:   8
		max_components: 4
		max_archetypes: 4
		wrap_policy:    .retire_slot
	}) or { panic('new_world') }
	defer {
		w.destroy()
	}
	mut sched := new_schedule(ScheduleConfig{
		max_systems:     4
		conflict_policy: .serialize_deterministic
	}) or { panic('new_schedule') }
	defer {
		sched.destroy()
	}
	mut cnt := &CancelCount{}
	defer {
		unsafe { free(cnt) }
	}
	sched.add_system(SystemSpec{
		name:      's1'
		run_fn:    sys_count_cancel
		user_data: cnt
	}) or { panic('add system') }

	mut root := bctx.background()
	defer {
		root.destroy()
	}
	mut cctx, mut cancel := bctx.with_cancel_bounded(mut root, 4, 4) or { panic('with_cancel') }
	defer {
		cancel.close()
		cctx.destroy()
	}
	cancel.cancel()
	if _ := sched.run(mut cctx, mut w) {
		assert false
	} else {
		assert errors.code_of(err) == err_canceled
		assert errors.category_of(err) == .canceled
		errors.destroy_error(err)
	}
	assert cnt.calls == 0
}

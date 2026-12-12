module ecs

import base.context as bctx

fn ecs_lcg(state u64) u64 {
	return state * 6364136223846793005 + 1442695040888963407
}

struct OracleEntity {
mut:
	ent   Entity
	alive bool
	has_c [4]bool
	val_c [4]u32
}

fn encode_u32(v u32, mut buf []u8) {
	buf[0] = u8(v & 0xff)
	buf[1] = u8((v >> 8) & 0xff)
	buf[2] = u8((v >> 16) & 0xff)
	buf[3] = u8((v >> 24) & 0xff)
}

fn decode_u32(buf []u8) u32 {
	return u32(buf[0]) | (u32(buf[1]) << 8) | (u32(buf[2]) << 16) | (u32(buf[3]) << 24)
}

fn test_law_slotmap_archetype_model_equivalence() {
	mut seed := u64(0xfeedfacecafebeef)
	mut w := &World{}
	unsafe {
		*w = new_world(WorldConfig{
			max_entities:   64
			max_components: 4
			max_archetypes: 16
			wrap_policy:    .wrap_nonzero
		}) or { panic('new_world failed') }
	}
	defer {
		w.destroy()
		unsafe { free(w) }
	}

	c0 := w.register_component(ComponentDesc{
		name:        'c0'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('c0') }
	c1 := w.register_component(ComponentDesc{
		name:        'c1'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('c1') }
	c2 := w.register_component(ComponentDesc{
		name:        'c2'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('c2') }
	c3 := w.register_component(ComponentDesc{
		name:        'c3'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('c3') }
	comps := [c0, c1, c2, c3]
	defer {
		unsafe { (&array(&comps)).free() }
	}

	mut model := []OracleEntity{cap: 128}
	mut retired := []Entity{cap: 128}
	defer {
		unsafe {
			model.free()
			retired.free()
		}
	}
	mut payload := []u8{len: 4, cap: 4}
	mut out_buf := []u8{len: 4, cap: 4}
	defer {
		unsafe {
			payload.free()
			out_buf.free()
		}
	}

	for step := 0; step < 120; step++ {
		seed = ecs_lcg(seed)
		op := int(seed % 10)
		mut live_count := 0
		for m in model {
			if m.alive {
				live_count++
			}
		}
		if (op < 3 || live_count == 0) && live_count < 32 {
			ent := w.spawn() or { panic('spawn failed') }
			model << OracleEntity{
				ent:   ent
				alive: true
			}
		} else if op == 3 && live_count > 0 {
			seed = ecs_lcg(seed)
			pick := int(seed % u64(model.len))
			for idx := 0; idx < model.len; idx++ {
				j := (pick + idx) % model.len
				if model[j].alive {
					w.despawn(model[j].ent) or { panic('despawn failed') }
					model[j].alive = false
					retired << model[j].ent
					break
				}
			}
		} else if op < 8 && live_count > 0 {
			seed = ecs_lcg(seed)
			pick := int(seed % u64(model.len))
			for idx := 0; idx < model.len; idx++ {
				j := (pick + idx) % model.len
				if model[j].alive {
					seed = ecs_lcg(seed)
					ci := int(seed % 4)
					seed = ecs_lcg(seed)
					val := u32(seed & 0xffffffff)
					encode_u32(val, mut payload)
					w.set_component(model[j].ent, comps[ci], payload) or { panic('set_component') }
					model[j].has_c[ci] = true
					model[j].val_c[ci] = val
					break
				}
			}
		} else if live_count > 0 {
			seed = ecs_lcg(seed)
			pick := int(seed % u64(model.len))
			for idx := 0; idx < model.len; idx++ {
				j := (pick + idx) % model.len
				if model[j].alive {
					seed = ecs_lcg(seed)
					ci := int(seed % 4)
					removed := w.remove_component(model[j].ent, comps[ci]) or { panic('remove') }
					assert removed == model[j].has_c[ci]
					model[j].has_c[ci] = false
					break
				}
			}
		}

		// Verify full model equivalence
		mut expected_alive := 0
		for m in model {
			if m.alive {
				expected_alive++
				assert w.is_alive(m.ent)
				for ci := 0; ci < 4; ci++ {
					assert w.has_component(m.ent, comps[ci]) == m.has_c[ci]
					got := w.get_component_into(m.ent, comps[ci], mut out_buf) or { panic('get_into') }
					assert got == m.has_c[ci]
					if m.has_c[ci] {
						assert decode_u32(out_buf) == m.val_c[ci]
					}
				}
			}
		}
		assert w.entity_count() == expected_alive
	}

	// Verify retired handles never resolve to live entities
	for r in retired {
		assert !w.is_alive(r)
		assert w.get_component_bytes(r, c0) == none
	}

	// Verify Query exact match for (with: [c0], without: [c2])
	with_arr := [c0]
	without_arr := [c2]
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
	mut q_count := 0
	for {
		ent, ok := q.next() or { panic('q.next') }
		if !ok {
			break
		}
		mut found := false
		for m in model {
			if m.alive && m.ent.equals(ent) {
				assert m.has_c[0] && !m.has_c[2]
				found = true
				break
			}
		}
		assert found
		q_count++
	}
	q.destroy()
	unsafe { free(q) }
	mut expected_q := 0
	for m in model {
		if m.alive && m.has_c[0] && !m.has_c[2] {
			expected_q++
		}
	}
	assert q_count == expected_q
}

fn law_sys_noop(mut ctx bctx.Context, mut w World, user_data voidptr) ! {
	_ = ctx
	_ = w
	_ = user_data
}

fn test_law_schedule_acyclicity_and_conflict_separation() {
	mut w := new_world(WorldConfig{
		max_entities:   4
		max_components: 4
		max_archetypes: 4
		wrap_policy:    .retire_slot
	}) or { panic('new_world') }
	defer {
		w.destroy()
	}
	c0 := w.register_component(ComponentDesc{
		name:        'c0'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('c0') }
	c1 := w.register_component(ComponentDesc{
		name:        'c1'
		size_bytes:  4
		align_bytes: 4
	}) or { panic('c1') }

	mut sched := new_schedule(ScheduleConfig{
		max_systems:     8
		conflict_policy: .serialize_deterministic
	}) or { panic('new_schedule') }
	defer {
		sched.destroy()
	}

	names := ['s0', 's1', 's2', 's3', 's4']
	w0 := [c0]
	r0 := [c0]
	w1 := [c1]
	a_s2 := ['s0']
	a_s3 := ['s1', 's2']
	defer {
		unsafe {
			(&array(&names)).free()
			(&array(&w0)).free()
			(&array(&r0)).free()
			(&array(&w1)).free()
			(&array(&a_s2)).free()
			(&array(&a_s3)).free()
		}
	}

	// s0 writes c0, s1 writes c0 (same topo level -> must be separated!), s2 after s0 reads c0, s3 after s1,s2 writes c1
	sched.add_system(SystemSpec{
		name:   names[0]
		writes: w0
		run_fn: law_sys_noop
	}) or { panic('s0') }
	sched.add_system(SystemSpec{
		name:   names[1]
		writes: w0
		run_fn: law_sys_noop
	}) or { panic('s1') }
	sched.add_system(SystemSpec{
		name:   names[2]
		reads:  r0
		after:  a_s2
		run_fn: law_sys_noop
	}) or { panic('s2') }
	sched.add_system(SystemSpec{
		name:   names[3]
		writes: w1
		after:  a_s3
		run_fn: law_sys_noop
	}) or { panic('s3') }

	mut plan := sched.compile() or { panic('compile failed') }
	defer {
		plan.destroy()
	}

	mut stage_of := map[string]int{}
	defer {
		unsafe { stage_of.free() }
	}
	for st := 0; st < plan.stage_count(); st++ {
		sl := plan.stage_len(st) or { panic('stage_len') }
		for i := 0; i < sl; i++ {
			nm := plan.stage_system_at(st, i) or { panic('stage_system_at') }
			stage_of[nm] = st
		}
	}
	assert stage_of['s0'] != stage_of['s1']
	assert stage_of['s0'] < stage_of['s2']
	assert stage_of['s1'] < stage_of['s3']
	assert stage_of['s2'] < stage_of['s3']
}

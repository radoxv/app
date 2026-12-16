module main

import app.ecs
import base.context as bctx
import base.errors
import drift_v
import x.json2

struct EcsDriftLog {
mut:
	items []string
}

fn ecs_drift_sys_a(mut ctx bctx.Context, mut w ecs.World, user_data voidptr) ! {
	_ = ctx
	_ = w
	if user_data != unsafe { nil } {
		mut log := unsafe { &EcsDriftLog(user_data) }
		log.items << 'sys_a'
	}
}

fn ecs_drift_sys_b(mut ctx bctx.Context, mut w ecs.World, user_data voidptr) ! {
	_ = ctx
	_ = w
	if user_data != unsafe { nil } {
		mut log := unsafe { &EcsDriftLog(user_data) }
		log.items << 'sys_b'
	}
}

fn run_ecs_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut status := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	observed_writes := []string{}

	cfg := ecs.WorldConfig{
		max_entities:   16
		max_components: 8
		max_archetypes: 16
		wrap_policy:    .retire_slot
	}

	match op {
		'ecs_zero_config' {
			if mut w := ecs.new_world(ecs.WorldConfig{}) {
				w.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ecs_invalid_align' {
			if _ := (ecs.ComponentDesc{
				name:        'bad_align'
				size_bytes:  4
				align_bytes: 3
			}).validate() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ecs_stale_entity' {
			mut w := ecs.new_world(cfg)!
			defer {
				w.destroy()
			}
			c0 := w.register_component(ecs.ComponentDesc{
				name:        'c0'
				size_bytes:  4
				align_bytes: 4
			})!
			e := w.spawn()!
			w.despawn(e)!
			bool_out = w.get_component_bytes(e, c0) == none
			mut dst := [u8(0), 0, 0, 0]
			defer {
				unsafe { dst.free() }
			}
			if _ := w.get_component_into(e, c0, mut dst) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ecs_cross_world_handle' {
			mut w1 := ecs.new_world(cfg)!
			defer {
				w1.destroy()
			}
			mut w2 := ecs.new_world(cfg)!
			defer {
				w2.destroy()
			}
			c1 := w1.register_component(ecs.ComponentDesc{
				name:        'c1'
				size_bytes:  4
				align_bytes: 4
			})!
			c2 := w2.register_component(ecs.ComponentDesc{
				name:        'c2'
				size_bytes:  4
				align_bytes: 4
			})!
			_ = c1
			e1 := w1.spawn()!
			e2 := w2.spawn()!
			mut comp_mismatch := false
			payload := [u8(1), 2, 3, 4]
			defer {
				unsafe { payload.free() }
			}
			if _ := w1.set_component(e1, c2, payload) {
				comp_mismatch = false
			} else {
				comp_mismatch = errors.code_of(err) == ecs.err_store_mismatch
				errors.destroy_error(err)
			}
			bool_out = comp_mismatch
			if _ := w1.despawn(e2) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ecs_size_mismatch' {
			mut w := ecs.new_world(cfg)!
			defer {
				w.destroy()
			}
			c0 := w.register_component(ecs.ComponentDesc{
				name:        'c0'
				size_bytes:  4
				align_bytes: 4
			})!
			e := w.spawn()!
			bad := [u8(1), 2]
			defer {
				unsafe { bad.free() }
			}
			if _ := w.set_component(e, c0, bad) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = w.has_component(e, c0)
		}
		'ecs_archetype_migration' {
			mut w := ecs.new_world(cfg)!
			defer {
				w.destroy()
			}
			c0 := w.register_component(ecs.ComponentDesc{
				name:        'c0'
				size_bytes:  4
				align_bytes: 4
			})!
			c1 := w.register_component(ecs.ComponentDesc{
				name:        'c1'
				size_bytes:  4
				align_bytes: 4
			})!
			e := w.spawn()!
			v0 := [u8(11), 22, 33, 44]
			v1 := [u8(55), 66, 77, 88]
			defer {
				unsafe {
					v0.free()
					v1.free()
				}
			}
			w.set_component(e, c0, v0)!
			w.set_component(e, c1, v1)!
			mut out0 := [u8(0), 0, 0, 0]
			defer {
				unsafe { out0.free() }
			}
			got0 := w.get_component_into(e, c0, mut out0)!
			bool_out = got0 && out0[0] == 11 && out0[1] == 22 && out0[2] == 33 && out0[3] == 44
			int_out = 2
		}
		'ecs_query_filter' {
			mut w := ecs.new_world(cfg)!
			defer {
				w.destroy()
			}
			c_a := w.register_component(ecs.ComponentDesc{
				name:        'a'
				size_bytes:  4
				align_bytes: 4
			})!
			c_b := w.register_component(ecs.ComponentDesc{
				name:        'b'
				size_bytes:  4
				align_bytes: 4
			})!
			c_c := w.register_component(ecs.ComponentDesc{
				name:        'c'
				size_bytes:  4
				align_bytes: 4
			})!
			v := [u8(1), 2, 3, 4]
			defer {
				unsafe { v.free() }
			}
			e0 := w.spawn()!
			w.set_component(e0, c_a, v)!
			w.set_component(e0, c_b, v)!
			e1 := w.spawn()!
			w.set_component(e1, c_a, v)!
			w.set_component(e1, c_b, v)!
			w.set_component(e1, c_c, v)!
			e2 := w.spawn()!
			w.set_component(e2, c_a, v)!
			w.set_component(e2, c_b, v)!

			with_arr := [c_a, c_b]
			without_arr := [c_c]
			defer {
				unsafe {
					(&array(&with_arr)).free()
					(&array(&without_arr)).free()
				}
			}
			mut q := w.query(ecs.QuerySpec{
				with_components:    with_arr
				without_components: without_arr
			})!
			defer {
				q.destroy()
			}
			mut matched := []u32{cap: 4}
			defer {
				unsafe { matched.free() }
			}
			for {
				ent, has := q.next()!
				if !has {
					break
				}
				matched << ent.index()
			}
			int_out = i64(matched.len)
			bool_out = matched.len == 2 && matched[0] == e0.index() && matched[1] == e2.index()
			text_out = '${matched[0]},${matched[1]}'
		}
		'ecs_query_invalidated' {
			mut w := ecs.new_world(cfg)!
			defer {
				w.destroy()
			}
			c_a := w.register_component(ecs.ComponentDesc{
				name:        'a'
				size_bytes:  4
				align_bytes: 4
			})!
			with_arr := [c_a]
			defer {
				unsafe { (&array(&with_arr)).free() }
			}
			mut q := w.query(ecs.QuerySpec{
				with_components: with_arr
			})!
			defer {
				q.destroy()
			}
			_ = w.spawn()!
			if _, _ := q.next() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ecs_schedule_cycle' {
			mut sched := ecs.new_schedule(ecs.ScheduleConfig{
				max_systems:     4
				conflict_policy: .serialize_deterministic
			})!
			defer {
				sched.destroy()
			}
			a_after := ['sys_b']
			b_after := ['sys_a']
			defer {
				unsafe {
					(&array(&a_after)).free()
					(&array(&b_after)).free()
				}
			}
			sched.add_system(ecs.SystemSpec{
				name:   'sys_a'
				after:  a_after
				run_fn: ecs_drift_sys_a
			})!
			sched.add_system(ecs.SystemSpec{
				name:   'sys_b'
				after:  b_after
				run_fn: ecs_drift_sys_b
			})!
			if mut p := sched.compile() {
				p.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ecs_schedule_conflict_stages' {
			mut w := ecs.new_world(cfg)!
			defer {
				w.destroy()
			}
			c_a := w.register_component(ecs.ComponentDesc{
				name:        'a'
				size_bytes:  4
				align_bytes: 4
			})!
			w_arr := [c_a]
			defer {
				unsafe { (&array(&w_arr)).free() }
			}
			mut log := EcsDriftLog{
				items: []string{cap: 4}
			}
			defer {
				unsafe { (&array(&log.items)).free() }
			}
			mut sched := ecs.new_schedule(ecs.ScheduleConfig{
				max_systems:     4
				conflict_policy: .serialize_deterministic
			})!
			defer {
				sched.destroy()
			}
			sched.add_system(ecs.SystemSpec{
				name:      'sys_a'
				writes:    w_arr
				run_fn:    ecs_drift_sys_a
				user_data: &log
			})!
			sched.add_system(ecs.SystemSpec{
				name:      'sys_b'
				writes:    w_arr
				run_fn:    ecs_drift_sys_b
				user_data: &log
			})!
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			stats := sched.run(mut bctx_val, mut w)!
			int_out = i64(stats.stages_executed)
			text_out = '${log.items[0]},${log.items[1]}'
		}
		'ecs_schedule_strict_conflict' {
			mut w := ecs.new_world(cfg)!
			defer {
				w.destroy()
			}
			c_a := w.register_component(ecs.ComponentDesc{
				name:        'a'
				size_bytes:  4
				align_bytes: 4
			})!
			w_arr := [c_a]
			defer {
				unsafe { (&array(&w_arr)).free() }
			}
			mut sched := ecs.new_schedule(ecs.ScheduleConfig{
				max_systems:     4
				conflict_policy: .reject_undeclared_conflict
			})!
			defer {
				sched.destroy()
			}
			sched.add_system(ecs.SystemSpec{
				name:   'sys_a'
				writes: w_arr
				run_fn: ecs_drift_sys_a
			})!
			sched.add_system(ecs.SystemSpec{
				name:   'sys_b'
				writes: w_arr
				run_fn: ecs_drift_sys_b
			})!
			if mut p := sched.compile() {
				p.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ecs_cached_query_parity_and_refill' {
			mut w := ecs.new_world(cfg)!
			defer {
				w.destroy()
			}
			c_a := w.register_component(ecs.ComponentDesc{
				name:        'a'
				size_bytes:  4
				align_bytes: 4
			})!
			c_b := w.register_component(ecs.ComponentDesc{
				name:        'b'
				size_bytes:  4
				align_bytes: 4
			})!
			c_c := w.register_component(ecs.ComponentDesc{
				name:        'c'
				size_bytes:  4
				align_bytes: 4
			})!
			v := [u8(1), 2, 3, 4]
			defer {
				unsafe { v.free() }
			}
			e0 := w.spawn()!
			w.set_component(e0, c_a, v)!
			w.set_component(e0, c_b, v)!
			arch_before := w.archetype_count()
			with_arr := [c_a, c_b]
			without_arr := [c_c]
			defer {
				unsafe {
					(&array(&with_arr)).free()
					(&array(&without_arr)).free()
				}
			}
			spec := ecs.QuerySpec{
				with_components:    with_arr
				without_components: without_arr
			}
			mut cq := w.prepare_query(spec)!
			defer {
				cq.destroy()
			}
			// Despawn empties the archetype without changing archetype_count, then refill it.
			w.despawn(e0)!
			e1 := w.spawn()!
			w.set_component(e1, c_a, v)!
			w.set_component(e1, c_b, v)!
			refill_same_arch_count := w.archetype_count() == arch_before
			// Also add a brand-new matching archetype (a+b+d).
			c_d := w.register_component(ecs.ComponentDesc{
				name:        'd'
				size_bytes:  4
				align_bytes: 4
			})!
			e2 := w.spawn()!
			w.set_component(e2, c_a, v)!
			w.set_component(e2, c_b, v)!
			w.set_component(e2, c_d, v)!

			mut ref_ids := []u32{cap: 4}
			mut iter_ids := []u32{cap: 4}
			mut open_ids := []u32{cap: 4}
			defer {
				unsafe {
					ref_ids.free()
					iter_ids.free()
					open_ids.free()
				}
			}
			mut rq := w.query(spec)!
			for {
				ent, has := rq.next()!
				if !has {
					break
				}
				ref_ids << ent.index()
			}
			rq.destroy()
			cq.begin(&w)!
			for {
				ent, has := cq.next(&w)!
				if !has {
					break
				}
				iter_ids << ent.index()
			}
			mut oq := cq.open(&w)!
			for {
				ent, has := oq.next()!
				if !has {
					break
				}
				open_ids << ent.index()
			}
			oq.destroy()
			bool_out = refill_same_arch_count && iter_ids.len == ref_ids.len
				&& iter_ids.len == 2 && iter_ids[0] == ref_ids[0] && iter_ids[1] == ref_ids[1]
			bool_sec = open_ids.len == ref_ids.len && open_ids[0] == ref_ids[0]
				&& open_ids[1] == ref_ids[1]
			int_out = i64(iter_ids.len)
		}
		'ecs_cached_query_invalidated' {
			mut w := ecs.new_world(cfg)!
			defer {
				w.destroy()
			}
			c_a := w.register_component(ecs.ComponentDesc{
				name:        'a'
				size_bytes:  4
				align_bytes: 4
			})!
			with_arr := [c_a]
			defer {
				unsafe { (&array(&with_arr)).free() }
			}
			mut cq := w.prepare_query(ecs.QuerySpec{
				with_components: with_arr
			})!
			defer {
				cq.destroy()
			}
			cq.begin(&w)!
			_ = w.spawn()!
			if _, _ := cq.next(&w) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ecs_cached_query_cross_world' {
			mut w1 := ecs.new_world(cfg)!
			defer {
				w1.destroy()
			}
			mut w2 := ecs.new_world(cfg)!
			defer {
				w2.destroy()
			}
			c1 := w1.register_component(ecs.ComponentDesc{
				name:        'c1'
				size_bytes:  4
				align_bytes: 4
			})!
			with_arr := [c1]
			defer {
				unsafe { (&array(&with_arr)).free() }
			}
			mut cq := w1.prepare_query(ecs.QuerySpec{
				with_components: with_arr
			})!
			defer {
				cq.destroy()
			}
			if _ := cq.begin(&w2) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['status'] = json2.Any(status)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if status != '' {
				status.free()
			}
			if text_out != '' {
				text_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_app_ecs_contract() ! {
	cases := [
		'zero-world-config-fails-closed',
		'non-power-of-two-component-align-rejected',
		'stale-despawned-entity-returns-none-and-rejects-checked-ops',
		'cross-world-entity-and-component-id-rejected',
		'component-size-mismatch-rejected-atomically',
		'archetype-migration-preserves-existing-component-bytes',
		'query-filters-with-and-without-components-exact-set-no-dups',
		'query-invalidated-immediately-on-structural-mutation',
		'schedule-rejects-dependency-cycle',
		'schedule-separates-write-conflicts-into-deterministic-stages',
		'schedule-rejects-undeclared-conflict-under-strict-policy',
		'cached-query-matches-world-query-across-empty-refill-and-new-archetypes',
		'cached-query-invalidated-immediately-on-structural-mutation',
		'cached-query-rejects-cross-world-access',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'app-ecs'
		test:     'tools.drift.tests.app_ecs_drift_test#test_app_ecs_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_ecs_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}

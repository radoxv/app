module main

import app
import base.context as bctx
import base.errors
import drift_v
import observe
import x.json2

struct DriftLog {
mut:
	items []string
}

struct DriftSvcState {
	tag              string
	log_ptr          &DriftLog = unsafe { nil }
	init_fail        bool
	start_fail       bool
	readiness_status app.HealthStatus = .healthy
	liveness_status  app.HealthStatus = .healthy
	probe_err        int
	saw_stop_dl      &bool = unsafe { nil }
}

fn d_init(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	st := unsafe { &DriftSvcState(self) }
	if st.init_fail {
		mut l := st.log_ptr
		l.items << 'i${st.tag}_fail'
		return errors.new_literal(940001, .unavailable, 'init failed')
	}
	mut l := st.log_ptr
	l.items << 'i${st.tag}'
}

fn d_start(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	st := unsafe { &DriftSvcState(self) }
	if st.start_fail {
		mut l := st.log_ptr
		l.items << 's${st.tag}_fail'
		return errors.new_literal(940002, .unavailable, 'start failed')
	}
	mut l := st.log_ptr
	l.items << 's${st.tag}'
}

fn d_stop(self voidptr, mut ctx bctx.Context) ! {
	st := unsafe { &DriftSvcState(self) }
	if st.saw_stop_dl != unsafe { nil } {
		if _ := ctx.deadline_ns() {
			unsafe {
				*st.saw_stop_dl = true
			}
		}
	}
	mut l := st.log_ptr
	l.items << 'x${st.tag}'
}

fn d_health(self voidptr, mut ctx bctx.Context, kind app.ProbeKind) !app.HealthStatus {
	_ = ctx
	st := unsafe { &DriftSvcState(self) }
	if st.probe_err != 0 {
		return errors.new_literal(st.probe_err, .unavailable, 'probe error')
	}
	if kind == .readiness {
		return st.readiness_status
	}
	return st.liveness_status
}

fn d_work_fail(mut ctx bctx.Context, user_data voidptr) ! {
	_ = ctx
	mut log := unsafe { &DriftLog(user_data) }
	log.items << 'work_fail'
	return errors.new_literal(990001, .conflict, 'work failed')
}

fn health_status_str(h app.HealthStatus) string {
	return match h {
		.healthy { 'healthy' }
		.degraded { 'degraded' }
		.unhealthy { 'unhealthy' }
		else { 'unset' }
	}
}

fn run_app_core_case(mut ctx drift_v.DriftContext, case_id string) ! {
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

	clk := observe.system_clock_ref(.system_utc)!

	match op {
		'app_zero_config' {
			if _ := app.new_app(app.AppConfig{}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'app_invalid_service' {
			mut a := app.new_app(app.AppConfig{
				max_services:        4
				shutdown_timeout_ms: 500
				shutdown_policy:     .best_effort_all
				clock:               clk
			})!
			defer {
				a.destroy()
			}
			if _ := a.register(app.ServiceRef{
				name:     'no-stop'
				start_fn: d_start
			}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'app_duplicate_service' {
			mut a := app.new_app(app.AppConfig{
				max_services:        4
				shutdown_timeout_ms: 500
				shutdown_policy:     .best_effort_all
				clock:               clk
			})!
			defer {
				a.destroy()
			}
			mut log := DriftLog{
				items: []string{cap: 4}
			}
			unsafe { log.items.flags.set(.noslices) }
			defer {
				unsafe { log.items.free() }
			}
			sa := DriftSvcState{
				tag:     'A'
				log_ptr: &log
			}
			a.register(app.ServiceRef{
				self:     &sa
				name:     'svc-a'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			})!
			if _ := a.register(app.ServiceRef{
				self:     &sa
				name:     'svc-a'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(a.service_count())
		}
		'app_lifecycle_order' {
			mut a := app.new_app(app.AppConfig{
				max_services:        4
				shutdown_timeout_ms: 250
				shutdown_policy:     .best_effort_all
				clock:               clk
			})!
			defer {
				a.destroy()
			}
			mut log := DriftLog{
				items: []string{cap: 8}
			}
			unsafe { log.items.flags.set(.noslices) }
			defer {
				unsafe { log.items.free() }
			}
			mut saw_dl := false
			sa := DriftSvcState{
				tag:         'A'
				log_ptr:     &log
				saw_stop_dl: &saw_dl
			}
			sb := DriftSvcState{
				tag:         'B'
				log_ptr:     &log
				saw_stop_dl: &saw_dl
			}
			a.register(app.ServiceRef{
				self:     &sa
				name:     'a'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			})!
			a.register(app.ServiceRef{
				self:     &sb
				name:     'b'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			})!
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			a.start(mut bctx_val)!
			_ = a.stop(mut bctx_val)!
			text_out = log.items.join(',')
			bool_out = a.uses_global_registry()
			bool_sec = saw_dl
		}
		'app_init_rollback' {
			mut a := app.new_app(app.AppConfig{
				max_services:        4
				shutdown_timeout_ms: 250
				shutdown_policy:     .best_effort_all
				clock:               clk
			})!
			defer {
				a.destroy()
			}
			mut log := DriftLog{
				items: []string{cap: 8}
			}
			unsafe { log.items.flags.set(.noslices) }
			defer {
				unsafe { log.items.free() }
			}
			sa := DriftSvcState{
				tag:     'A'
				log_ptr: &log
			}
			sb := DriftSvcState{
				tag:     'B'
				log_ptr: &log
			}
			sc := DriftSvcState{
				tag:       'C'
				log_ptr:   &log
				init_fail: true
			}
			a.register(app.ServiceRef{
				self:     &sa
				name:     'a'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			})!
			a.register(app.ServiceRef{
				self:     &sb
				name:     'b'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			})!
			a.register(app.ServiceRef{
				self:     &sc
				name:     'c'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			})!
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			if _ := a.start(mut bctx_val) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			text_out = log.items.join(',')
			int_out = i64(a.last_run_report().rolled_back_count)
		}
		'app_start_rollback' {
			mut a := app.new_app(app.AppConfig{
				max_services:        4
				shutdown_timeout_ms: 250
				shutdown_policy:     .best_effort_all
				clock:               clk
			})!
			defer {
				a.destroy()
			}
			mut log := DriftLog{
				items: []string{cap: 10}
			}
			unsafe { log.items.flags.set(.noslices) }
			defer {
				unsafe { log.items.free() }
			}
			sa := DriftSvcState{
				tag:     'A'
				log_ptr: &log
			}
			sb := DriftSvcState{
				tag:        'B'
				log_ptr:    &log
				start_fail: true
			}
			sc := DriftSvcState{
				tag:     'C'
				log_ptr: &log
			}
			a.register(app.ServiceRef{
				self:     &sa
				name:     'a'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			})!
			a.register(app.ServiceRef{
				self:     &sb
				name:     'b'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			})!
			a.register(app.ServiceRef{
				self:     &sc
				name:     'c'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			})!
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			if _ := a.start(mut bctx_val) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			text_out = log.items.join(',')
			int_out = i64(a.last_run_report().rolled_back_count)
		}
		'app_health_before_start' {
			mut a := app.new_app(app.AppConfig{
				max_services:        4
				shutdown_timeout_ms: 250
				shutdown_policy:     .best_effort_all
				clock:               clk
			})!
			defer {
				a.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			mut lv := a.check_health(mut bctx_val, .liveness)!
			defer {
				lv.destroy()
			}
			mut rd := a.check_health(mut bctx_val, .readiness)!
			defer {
				rd.destroy()
			}
			status = 'liveness:${health_status_str(lv.overall)}|readiness:${health_status_str(rd.overall)}'
		}
		'app_health_while_running' {
			mut a := app.new_app(app.AppConfig{
				max_services:        4
				shutdown_timeout_ms: 250
				shutdown_policy:     .best_effort_all
				clock:               clk
			})!
			defer {
				a.destroy()
			}
			mut log := DriftLog{
				items: []string{cap: 4}
			}
			unsafe { log.items.flags.set(.noslices) }
			defer {
				unsafe { log.items.free() }
			}
			sa := DriftSvcState{
				tag:              'A'
				log_ptr:          &log
				readiness_status: .degraded
				liveness_status:  .healthy
			}
			a.register(app.ServiceRef{
				self:      &sa
				name:      'a'
				start_fn:  d_start
				stop_fn:   d_stop
				health_fn: d_health
			})!
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			a.start(mut bctx_val)!
			mut lv := a.check_health(mut bctx_val, .liveness)!
			defer {
				lv.destroy()
			}
			mut rd := a.check_health(mut bctx_val, .readiness)!
			defer {
				rd.destroy()
			}
			status = 'liveness:${health_status_str(lv.overall)}|readiness:${health_status_str(rd.overall)}'
			int_out = i64(rd.degraded_count)
			_ = a.stop(mut bctx_val)!
		}
		'app_run_work_failure_cleanup' {
			mut a := app.new_app(app.AppConfig{
				max_services:        4
				shutdown_timeout_ms: 250
				shutdown_policy:     .best_effort_all
				clock:               clk
			})!
			defer {
				a.destroy()
			}
			mut log := DriftLog{
				items: []string{cap: 8}
			}
			unsafe { log.items.flags.set(.noslices) }
			defer {
				unsafe { log.items.free() }
			}
			sa := DriftSvcState{
				tag:     'A'
				log_ptr: &log
			}
			sb := DriftSvcState{
				tag:     'B'
				log_ptr: &log
			}
			a.register(app.ServiceRef{
				self:     &sa
				name:     'a'
				start_fn: d_start
				stop_fn:  d_stop
			})!
			a.register(app.ServiceRef{
				self:     &sb
				name:     'b'
				start_fn: d_start
				stop_fn:  d_stop
			})!
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			if _ := a.run(mut bctx_val, d_work_fail, &log) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			text_out = log.items.join(',')
		}
		'app_start_canceled' {
			mut a := app.new_app(app.AppConfig{
				max_services:        4
				shutdown_timeout_ms: 250
				shutdown_policy:     .best_effort_all
				clock:               clk
			})!
			defer {
				a.destroy()
			}
			mut log := DriftLog{
				items: []string{cap: 4}
			}
			unsafe { log.items.flags.set(.noslices) }
			defer {
				unsafe { log.items.free() }
			}
			sa := DriftSvcState{
				tag:     'A'
				log_ptr: &log
			}
			a.register(app.ServiceRef{
				self:     &sa
				name:     'a'
				init_fn:  d_init
				start_fn: d_start
				stop_fn:  d_stop
			})!
			mut root := bctx.background()
			defer {
				root.destroy()
			}
			mut cctx, mut cancel := bctx.with_cancel_bounded(mut root, 4, 4)!
			defer {
				cancel.close()
				cctx.destroy()
			}
			cancel.cancel()
			if _ := a.start(mut cctx) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(log.items.len)
		}
		'app_unset_probe' {
			mut a := app.new_app(app.AppConfig{
				max_services:        4
				shutdown_timeout_ms: 250
				shutdown_policy:     .best_effort_all
				clock:               clk
			})!
			defer {
				a.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			if _ := a.check_health(mut bctx_val, .unset) {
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

fn test_app_core_contract() ! {
	cases := [
		'zero-config-fails-closed',
		'service-without-stop-fn-rejected',
		'duplicate-service-name-rejected-atomically',
		'forward-init-start-and-reverse-stop-order',
		'partial-init-failure-rolls-back-prior-services-in-reverse',
		'partial-start-failure-rolls-back-all-initialized-services-in-reverse',
		'readiness-unhealthy-before-start-while-liveness-healthy',
		'health-probes-distinguish-liveness-and-readiness-while-running',
		'run-propagates-work-error-and-executes-reverse-stop',
		'canceled-context-aborts-start-before-services',
		'unset-probe-kind-fails-closed',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'app-core'
		test:     'tools.drift.tests.app_core_drift_test#test_app_core_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_app_core_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}

module app

import base.clock as bclock
import base.context as bctx
import base.errors
import observe
import sync

struct EventLog {
mut:
	items []string
}

struct TestSvcState {
mut:
	tag              string
	events           &EventLog = unsafe { nil }
	init_fail        bool
	start_fail       bool
	stop_fail        bool
	readiness_status HealthStatus = .healthy
	liveness_status  HealthStatus = .healthy
	probe_err_code   int
	saw_stop_dl      bool
}

fn svc_init(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	mut st := unsafe { &TestSvcState(self) }
	if st.init_fail {
		st.events.items << 'i${st.tag}_fail'
		return errors.new_literal(910001, .unavailable, 'init fail')
	}
	st.events.items << 'i${st.tag}'
}

fn svc_start(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	mut st := unsafe { &TestSvcState(self) }
	if st.start_fail {
		st.events.items << 's${st.tag}_fail'
		return errors.new_literal(910002, .unavailable, 'start fail')
	}
	st.events.items << 's${st.tag}'
}

fn svc_stop(self voidptr, mut ctx bctx.Context) ! {
	mut st := unsafe { &TestSvcState(self) }
	if _ := ctx.deadline_ns() {
		st.saw_stop_dl = true
	}
	if st.stop_fail {
		st.events.items << 'x${st.tag}_fail'
		return errors.new_literal(910003, .unavailable, 'stop fail')
	}
	st.events.items << 'x${st.tag}'
}

fn svc_health(self voidptr, mut ctx bctx.Context, kind ProbeKind) !HealthStatus {
	_ = ctx
	st := unsafe { &TestSvcState(self) }
	if st.probe_err_code != 0 {
		return errors.new_literal(st.probe_err_code, .unavailable, 'probe failed')
	}
	if kind == .readiness {
		return st.readiness_status
	}
	return st.liveness_status
}

fn make_svc(mut st TestSvcState, name string, events &EventLog, tag string) ServiceRef {
	st.tag = tag
	st.events = events
	return ServiceRef{
		self:      &st
		name:      name
		init_fn:   svc_init
		start_fn:  svc_start
		stop_fn:   svc_stop
		health_fn: svc_health
	}
}

fn make_test_clock() !observe.ClockRef {
	return observe.system_clock_ref(.system_utc)
}

fn test_zero_config_and_invalid_service_fail_closed() ! {
	if _ := new_app(AppConfig{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		assert errors.category_of(err) == .invalid_input
		errors.destroy_error(err)
	}

	clk := make_test_clock()!
	mut a := new_app(AppConfig{
		max_services:        4
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		a.destroy()
	}
	assert a.is_valid()
	assert !a.uses_global_registry()
	assert a.state() == .created

	// Missing stop_fn.
	if _ := a.register(ServiceRef{
		name:     'bad'
		start_fn: svc_start
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Whitespace in service name.
	if _ := a.register(ServiceRef{
		name:     'bad name'
		start_fn: svc_start
		stop_fn:  svc_stop
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	assert a.service_count() == 0
}

fn test_register_duplicate_and_limit_error_atomic() ! {
	clk := make_test_clock()!
	mut a := new_app(AppConfig{
		max_services:        2
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		a.destroy()
	}
	mut evs := EventLog{
		items: []string{cap: 16}
	}
	unsafe { evs.items.flags.set(.noslices) }
	defer {
		unsafe { evs.items.free() }
	}
	mut s1 := TestSvcState{}
	mut s2 := TestSvcState{}
	mut s3 := TestSvcState{}
	a.register(make_svc(mut s1, 'alpha', &evs, 'A'))!
	assert a.service_count() == 1

	if _ := a.register(make_svc(mut s2, 'alpha', &evs, 'B')) {
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_service
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}
	assert a.service_count() == 1

	a.register(make_svc(mut s2, 'beta', &evs, 'B'))!
	assert a.service_count() == 2

	if _ := a.register(make_svc(mut s3, 'gamma', &evs, 'C')) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert a.service_count() == 2
}

fn test_lifecycle_order_and_clamped_stop_deadline() ! {
	clk := make_test_clock()!
	mut a := new_app(AppConfig{
		max_services:        4
		shutdown_timeout_ms: 250
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		a.destroy()
	}
	mut evs := EventLog{
		items: []string{cap: 16}
	}
	unsafe { evs.items.flags.set(.noslices) }
	defer {
		unsafe { evs.items.free() }
	}
	mut sa := TestSvcState{}
	mut sb := TestSvcState{}
	a.register(make_svc(mut sa, 'svc-a', &evs, 'A'))!
	a.register(make_svc(mut sb, 'svc-b', &evs, 'B'))!

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}

	// Before start: liveness healthy, readiness unhealthy.
	mut l_pre := a.check_health(mut ctx, .liveness)!
	defer {
		l_pre.destroy()
	}
	assert l_pre.overall == .healthy
	mut r_pre := a.check_health(mut ctx, .readiness)!
	defer {
		r_pre.destroy()
	}
	assert r_pre.overall == .unhealthy

	a.start(mut ctx)!
	assert a.state() == .running

	rep := a.stop(mut ctx)!
	assert rep.started_count == 2
	assert rep.stopped_count == 2
	assert rep.stop_error_count == 0
	assert rep.final_state == .stopped
	assert a.state() == .stopped
	assert sa.saw_stop_dl && sb.saw_stop_dl

	joined := evs.items.join(',')
	defer {
		unsafe { joined.free() }
	}
	assert joined == 'iA,iB,sA,sB,xB,xA'

	// After stop: both liveness and readiness unhealthy.
	mut l_post := a.check_health(mut ctx, .liveness)!
	defer {
		l_post.destroy()
	}
	assert l_post.overall == .unhealthy
}

fn test_partial_init_and_start_rollback() ! {
	clk := make_test_clock()!
	// Partial init failure at C: A and B rolled back in reverse.
	mut a1 := new_app(AppConfig{
		max_services:        4
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		a1.destroy()
	}
	mut evs1 := EventLog{
		items: []string{cap: 16}
	}
	unsafe { evs1.items.flags.set(.noslices) }
	defer {
		unsafe { evs1.items.free() }
	}
	mut sa1 := TestSvcState{}
	mut sb1 := TestSvcState{}
	mut sc1 := TestSvcState{
		init_fail: true
	}
	a1.register(make_svc(mut sa1, 'a', &evs1, 'A'))!
	a1.register(make_svc(mut sb1, 'b', &evs1, 'B'))!
	a1.register(make_svc(mut sc1, 'c', &evs1, 'C'))!

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	if _ := a1.start(mut ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_start_failed
		errors.destroy_error(err)
	}
	assert a1.state() == .failed
	assert a1.last_run_report().rolled_back_count == 2
	j1 := evs1.items.join(',')
	defer {
		unsafe { j1.free() }
	}
	assert j1 == 'iA,iB,iC_fail,xB,xA'

	// Partial start failure at B: ALL 3 initialized services (C, B, A) rolled back in reverse.
	mut a2 := new_app(AppConfig{
		max_services:        4
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		a2.destroy()
	}
	mut evs2 := EventLog{
		items: []string{cap: 16}
	}
	unsafe { evs2.items.flags.set(.noslices) }
	defer {
		unsafe { evs2.items.free() }
	}
	mut sa2 := TestSvcState{}
	mut sb2 := TestSvcState{
		start_fail: true
	}
	mut sc2 := TestSvcState{}
	a2.register(make_svc(mut sa2, 'a', &evs2, 'A'))!
	a2.register(make_svc(mut sb2, 'b', &evs2, 'B'))!
	a2.register(make_svc(mut sc2, 'c', &evs2, 'C'))!

	if _ := a2.start(mut ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_start_failed
		errors.destroy_error(err)
	}
	assert a2.state() == .failed
	assert a2.last_run_report().rolled_back_count == 3
	j2 := evs2.items.join(',')
	defer {
		unsafe { j2.free() }
	}
	assert j2 == 'iA,iB,iC,sA,sB_fail,xC,xB,xA'
}

fn work_fail_cb(mut ctx bctx.Context, user_data voidptr) ! {
	_ = ctx
	mut evs := unsafe { &EventLog(user_data) }
	evs.items << 'work_fail'
	return errors.new_literal(990001, .conflict, 'work failed')
}

fn test_run_propagates_work_error_and_stops_reverse() ! {
	clk := make_test_clock()!
	mut a := new_app(AppConfig{
		max_services:        4
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		a.destroy()
	}
	mut evs := EventLog{
		items: []string{cap: 16}
	}
	unsafe { evs.items.flags.set(.noslices) }
	defer {
		unsafe { evs.items.free() }
	}
	mut sa := TestSvcState{}
	mut sb := TestSvcState{}
	a.register(make_svc(mut sa, 'a', &evs, 'A'))!
	a.register(make_svc(mut sb, 'b', &evs, 'B'))!

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	if _ := a.run(mut ctx, work_fail_cb, &evs) {
		assert false
	} else {
		assert errors.code_of(err) == 990001
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}
	assert a.state() == .stopped
	j := evs.items.join(',')
	defer {
		unsafe { j.free() }
	}
	assert j == 'iA,iB,sA,sB,work_fail,xB,xA'
}

fn test_stop_policies_and_canceled_context() ! {
	clk := make_test_clock()!
	mut a := new_app(AppConfig{
		max_services:        4
		shutdown_timeout_ms: 500
		shutdown_policy:     .stop_on_first_error
		clock:               clk
	})!
	defer {
		a.destroy()
	}
	mut evs := EventLog{
		items: []string{cap: 16}
	}
	unsafe { evs.items.flags.set(.noslices) }
	defer {
		unsafe { evs.items.free() }
	}
	mut sa := TestSvcState{}
	mut sb := TestSvcState{
		stop_fail: true
	}
	a.register(make_svc(mut sa, 'a', &evs, 'A'))!
	a.register(make_svc(mut sb, 'b', &evs, 'B'))!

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
		assert false
	} else {
		assert errors.code_of(err) == err_canceled
		errors.destroy_error(err)
	}
	assert a.state() == .created

	a.start(mut root)!
	if _ := a.stop(mut root) {
		assert false
	} else {
		assert errors.code_of(err) == err_stop_failed
		errors.destroy_error(err)
	}
	assert a.last_run_report().stop_error_count == 1
	assert a.last_run_report().stopped_count == 0
}

fn test_health_probes_aggregation_and_zero_destroy() ! {
	ts := bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	mut mc := bclock.new_manual_clock(ts, 12345)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut a := new_app(AppConfig{
		max_services:        4
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		a.destroy()
	}
	mut evs := EventLog{
		items: []string{cap: 16}
	}
	unsafe { evs.items.flags.set(.noslices) }
	defer {
		unsafe { evs.items.free() }
	}
	mut sa := TestSvcState{
		readiness_status: .degraded
	}
	mut sb := TestSvcState{
		probe_err_code: 920001
	}
	a.register(make_svc(mut sa, 'a', &evs, 'A'))!
	a.register(make_svc(mut sb, 'b', &evs, 'B'))!

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	if _ := a.check_health(mut ctx, .unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	a.start(mut ctx)!
	mut rep := a.check_health(mut ctx, .readiness)!
	defer {
		rep.destroy()
		rep.destroy() // idempotent
	}
	assert rep.is_valid()
	assert rep.overall == .unhealthy
	assert rep.degraded_count == 1
	assert rep.unhealthy_count == 1
	assert rep.checked_at_mono_ns == 12345

	a.stop(mut ctx)!
	a.destroy()
	a.destroy() // idempotent
	assert !a.is_valid()
	assert a.state() == .unset
}

struct SharedStop {
mut:
	done bool
}

struct ReaderWorkerArgs {
	app_ptr &App
	stop    &SharedStop
	mtx     &sync.Mutex
}

fn reader_worker(args ReaderWorkerArgs) {
	for {
		mut m := args.mtx
		m.lock()
		done := args.stop.done
		m.unlock()
		if done {
			break
		}
		_ = args.app_ptr.state()
		_ = args.app_ptr.service_count()
		_ = args.app_ptr.last_run_report()
	}
}

fn test_concurrent_readers_tsan_and_lsan_clean() ! {
	clk := make_test_clock()!
	mut a := &App{}
	a_val := new_app(AppConfig{
		max_services:        4
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	unsafe {
		*a = a_val
	}
	defer {
		a.destroy()
		unsafe { free(a) }
	}
	mut evs := EventLog{
		items: []string{cap: 16}
	}
	unsafe { evs.items.flags.set(.noslices) }
	defer {
		unsafe { evs.items.free() }
	}
	mut sa := TestSvcState{}
	mut sb := TestSvcState{}
	a.register(make_svc(mut sa, 'a', &evs, 'A'))!
	a.register(make_svc(mut sb, 'b', &evs, 'B'))!

	mut stop_state := &SharedStop{}
	mut flag_mtx := &sync.Mutex{}
	flag_mtx.init()
	defer {
		flag_mtx.destroy()
		unsafe {
			free(flag_mtx)
			free(stop_state)
		}
	}
	args := ReaderWorkerArgs{
		app_ptr: a
		stop:    stop_state
		mtx:     flag_mtx
	}
	mut threads := []thread{cap: 4}
	unsafe { threads.flags.set(.noslices) }
	defer {
		unsafe { threads.free() }
	}
	for _ in 0 .. 4 {
		threads << spawn reader_worker(args)
	}

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	a.start(mut ctx)!
	a.stop(mut ctx)!

	flag_mtx.lock()
	stop_state.done = true
	flag_mtx.unlock()
	for t in threads {
		t.wait()
	}
	assert a.state() == .stopped
}

fn test_owned_service_name_freed_by_caller_before_start_and_health() ! {
	clk := make_test_clock()!
	mut a := new_app(AppConfig{
		max_services:        4
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		a.destroy()
	}
	mut evs := EventLog{
		items: []string{cap: 8}
	}
	unsafe { evs.items.flags.set(.noslices) }
	defer {
		unsafe { evs.items.free() }
	}
	mut st := TestSvcState{}
	mut dyn_name := 'dyn'.clone()
	a.register(make_svc(mut st, dyn_name, &evs, 'D'))!
	unsafe { dyn_name.free() }

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	a.start(mut ctx)!
	mut rep := a.check_health(mut ctx, .readiness)!
	defer {
		rep.destroy()
	}
	assert rep.is_valid()
	assert rep.overall == .healthy
	assert rep.services.len == 1
	assert rep.services[0].name == 'dyn'

	srep := a.stop(mut ctx)!
	assert srep.stopped_count == 1
	assert srep.final_state == .stopped
}

struct ReentrantRegCtx {
mut:
	app_ptr &App = unsafe { nil }
	reg_err int
}

fn reentrant_init(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	mut rc := unsafe { &ReentrantRegCtx(self) }
	if _ := rc.app_ptr.register(ServiceRef{
		name:     'late'
		start_fn: svc_start
		stop_fn:  svc_stop
	}) {
		assert false
	} else {
		rc.reg_err = errors.code_of(err)
		errors.destroy_error(err)
	}
}

fn reentrant_noop_start(self voidptr, mut ctx bctx.Context) ! {
	_ = self
	_ = ctx
}

fn reentrant_noop_stop(self voidptr, mut ctx bctx.Context) ! {
	_ = self
	_ = ctx
}

fn test_reentrant_register_during_start_and_stop_with_full_parent_children() ! {
	clk := make_test_clock()!
	mut a := &App{}
	a_val := new_app(AppConfig{
		max_services:        4
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	unsafe {
		*a = a_val
	}
	defer {
		a.destroy()
		unsafe { free(a) }
	}
	mut rc := ReentrantRegCtx{
		app_ptr: a
	}
	a.register(ServiceRef{
		self:     &rc
		name:     'reentrant'
		init_fn:  reentrant_init
		start_fn: reentrant_noop_start
		stop_fn:  reentrant_noop_stop
	})!

	mut root := bctx.background()
	defer {
		root.destroy()
	}
	// Create a parent context with max_children=1 and saturate its child slot.
	mut parent, mut p_cancel := bctx.with_cancel_bounded(mut root, 4, 1)!
	defer {
		p_cancel.close()
		parent.destroy()
	}
	mut dummy_child, mut d_cancel := bctx.with_cancel_bounded(mut parent, 4, 1)!
	defer {
		d_cancel.close()
		dummy_child.destroy()
	}

	a.start(mut parent)!
	assert rc.reg_err == err_invalid_state
	assert a.state() == .running

	// stop() with saturated parent max_children falls back to a fresh deadline context cleanly.
	rep := a.stop(mut parent)!
	assert rep.started_count == 1
	assert rep.stopped_count == 1
	assert rep.final_state == .stopped
	assert a.state() == .stopped
}

struct StepClockState {
mut:
	ticks u64
}

fn step_clock_now_ns(user_data voidptr) u64 {
	mut st := unsafe { &StepClockState(user_data) }
	st.ticks++
	return st.ticks
}

fn noop_work_ok(mut ctx bctx.Context, user_data voidptr) ! {
	_ = ctx
	_ = user_data
}

fn noop_work_err(mut ctx bctx.Context, user_data voidptr) ! {
	_ = ctx
	_ = user_data
	return errors.new_literal(910099, .unavailable, 'work failed')
}

fn test_run_stops_services_when_deadline_expires_between_work_and_stop() ! {
	clk := make_test_clock()!

	// Case 1: work_fn succeeds; step clock crosses deadline right between ctx.is_done() and stop().
	// Trace: with_deadline(1) + start_check(2) + phase1(3) + phase2(4) + is_done(5 < 6) -> stop check(6 >= 6).
	mut sc1 := &StepClockState{}
	defer {
		unsafe { free(sc1) }
	}
	src1 := bctx.new_monotonic_source(step_clock_now_ns, voidptr(sc1), 42)!
	mut root1 := bctx.background_with_clock(src1)!
	defer {
		root1.destroy()
	}
	mut dl1, mut c1 := bctx.with_deadline_bounded(mut root1, u64(6), 4, 4)!
	defer {
		c1.close()
		dl1.destroy()
	}
	mut a1 := new_app(AppConfig{
		max_services:        2
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		a1.destroy()
	}
	mut evs1 := EventLog{
		items: []string{cap: 8}
	}
	unsafe { evs1.items.flags.set(.noslices) }
	defer {
		unsafe { evs1.items.free() }
	}
	mut st1 := TestSvcState{}
	a1.register(make_svc(mut st1, 's1', &evs1, '1'))!
	rep1 := a1.run(mut dl1, noop_work_ok, unsafe { nil })!
	assert sc1.ticks == 6 // tick 5 < 6 at is_done(), tick 6 >= 6 triggered fallback stop
	assert rep1.started_count == 1
	assert rep1.stopped_count == 1
	assert rep1.final_state == .stopped
	assert a1.state() == .stopped
	assert evs1.items.len == 3 && evs1.items[2] == 'x1'

	// Case 2: work_fn fails; step clock crosses deadline right between ctx.is_done() and stop().
	mut sc2 := &StepClockState{}
	defer {
		unsafe { free(sc2) }
	}
	src2 := bctx.new_monotonic_source(step_clock_now_ns, voidptr(sc2), 43)!
	mut root2 := bctx.background_with_clock(src2)!
	defer {
		root2.destroy()
	}
	mut dl2, mut c2 := bctx.with_deadline_bounded(mut root2, u64(6), 4, 4)!
	defer {
		c2.close()
		dl2.destroy()
	}
	mut a2 := new_app(AppConfig{
		max_services:        2
		shutdown_timeout_ms: 500
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		a2.destroy()
	}
	mut evs2 := EventLog{
		items: []string{cap: 8}
	}
	unsafe { evs2.items.flags.set(.noslices) }
	defer {
		unsafe { evs2.items.free() }
	}
	mut st2 := TestSvcState{}
	a2.register(make_svc(mut st2, 's2', &evs2, '2'))!
	if _ := a2.run(mut dl2, noop_work_err, unsafe { nil }) {
		assert false, 'work error must propagate'
	} else {
		assert errors.code_of(err) == 910099
		errors.destroy_error(err)
	}
	assert sc2.ticks == 6
	assert a2.state() == .stopped
	assert evs2.items.len == 3 && evs2.items[2] == 'x2'
}

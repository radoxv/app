// Module app provides an explicit, zero-global-state application composition root,
// ordered service lifecycle with reverse rollback on partial failure, deadline-clamped
// graceful shutdown, and semantically distinct liveness vs readiness health probes.
module app

import base.context as bctx
import base.errors
import observe
import sync

// version matches v.mod.
pub const version = '0.4.0'

// Local stable error codes for root module app (160000..160099).
pub const err_invalid_config = 160001
pub const err_uninitialized = 160002
pub const err_invalid_input = 160003
pub const err_duplicate_service = 160004
pub const err_not_found = 160005
pub const err_invalid_state = 160006
pub const err_limit_exceeded = 160007
pub const err_start_failed = 160008
pub const err_stop_failed = 160009
pub const err_canceled = 160010
pub const err_timeout = 160011
pub const err_closed = 160012

// LifecycleState tracks the explicit lifecycle phase of an App composition root.
// Zero value .unset fails closed.
pub enum LifecycleState {
	unset
	created
	initialized
	running
	stopping
	stopped
	failed
}

// ShutdownPolicy selects how App.stop behaves when a service stop callback fails.
// Zero value .unset fails closed.
pub enum ShutdownPolicy {
	unset
	best_effort_all
	stop_on_first_error
}

// ProbeKind distinguishes process liveness from traffic readiness probes.
// Zero value .unset fails closed.
pub enum ProbeKind {
	unset
	liveness
	readiness
}

// HealthStatus classifies the result of a liveness or readiness check.
// Zero value .unset fails closed.
pub enum HealthStatus {
	unset
	healthy
	degraded
	unhealthy
}

// ServiceInitFn prepares a service before any service is started.
pub type ServiceInitFn = fn (self voidptr, mut ctx bctx.Context) !

// ServiceStartFn starts an initialized service.
pub type ServiceStartFn = fn (self voidptr, mut ctx bctx.Context) !

// ServiceStopFn stops a started or partially initialized service during shutdown or rollback.
pub type ServiceStopFn = fn (self voidptr, mut ctx bctx.Context) !

// HealthCheckFn evaluates a liveness or readiness probe for a service.
pub type HealthCheckFn = fn (self voidptr, mut ctx bctx.Context, kind ProbeKind) !HealthStatus

// AppWorkFn runs the main application workload between App.start and reverse App.stop.
pub type AppWorkFn = fn (mut ctx bctx.Context, user_data voidptr) !

// ServiceRef is a borrowed vtable handle representing a constructor-injected service.
// Caller must keep self alive until App.stop() and App.destroy() complete.
pub struct ServiceRef {
pub:
	self      voidptr
	name      string
	init_fn   ServiceInitFn  = unsafe { nil }
	start_fn  ServiceStartFn = unsafe { nil }
	stop_fn   ServiceStopFn  = unsafe { nil }
	health_fn HealthCheckFn  = unsafe { nil }
}

// validate verifies non-empty safe UTF-8 name and mandatory start_fn/stop_fn callbacks.
pub fn (s ServiceRef) validate() ! {
	if s.name.len == 0 || !observe.is_valid_utf8(s.name) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid service name')
	}
	for i := 0; i < s.name.len; i++ {
		b := s.name[i]
		if b <= 0x20 || b >= 0x7f {
			return errors.new_literal(err_invalid_config, .invalid_input, 'service name contains control or whitespace byte')
		}
	}
	if s.start_fn == unsafe { nil } || s.stop_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'service requires start_fn and stop_fn')
	}
}

// AppConfig configures an App composition root with explicit limits, shutdown deadline, and clock.
// Zero value fails closed on validate().
pub struct AppConfig {
pub:
	max_services        int
	shutdown_timeout_ms u64
	shutdown_policy     ShutdownPolicy
	clock               observe.ClockRef
}

// validate verifies all AppConfig limits, policy enums, and clock validity without mutating state.
pub fn (c AppConfig) validate() ! {
	if c.max_services <= 0 || c.shutdown_timeout_ms == 0 || c.shutdown_policy == .unset
		|| !c.clock.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid app config')
	}
}

// ServiceHealth records one service's observed health probe outcome.
// Single owner of name; call destroy() idempotently under -gc none.
pub struct ServiceHealth {
pub:
	name       string
	kind       ProbeKind
	status     HealthStatus
	error_code int
mut:
	owned bool
}

// destroy releases the owned service name idempotently under -gc none.
pub fn (mut sh ServiceHealth) destroy() {
	if !sh.owned {
		return
	}
	sh.owned = false
	if sh.name.len > 0 {
		unsafe { sh.name.free() }
	}
	sh = ServiceHealth{}
}

// HealthReport aggregates liveness or readiness across the App and all registered services.
// Single owner; call destroy() idempotently under -gc none.
pub struct HealthReport {
pub:
	kind               ProbeKind
	overall            HealthStatus
	checked_at_mono_ns u64
	healthy_count      int
	degraded_count     int
	unhealthy_count    int
	services           []ServiceHealth
mut:
	initialized bool
}

// is_valid reports whether r holds an initialized HealthReport.
pub fn (r &HealthReport) is_valid() bool {
	return r.initialized && r.kind != .unset && r.overall != .unset
}

// destroy releases every ServiceHealth entry and the services slice idempotently under -gc none.
pub fn (mut r HealthReport) destroy() {
	if !r.initialized {
		return
	}
	r.initialized = false
	for i := 0; i < r.services.len; i++ {
		r.services[i].destroy()
	}
	if r.services.cap > 0 {
		unsafe { r.services.free() }
	}
	r = HealthReport{}
}

// RunReport summarizes started, stopped, rolled-back, and errored service counts for a lifecycle run.
pub struct RunReport {
pub:
	started_count     int
	stopped_count     int
	stop_error_count  int
	rolled_back_count int
	final_state       LifecycleState
}

enum ServicePhase {
	registered
	initialized
	started
	stopped
}

struct ServiceEntry {
	svc  ServiceRef
	name string
mut:
	phase ServicePhase
}

// App is an explicit composition root with zero global registry.
// Mutex-synchronized while alive; single owner calls destroy() idempotently under -gc none.
pub struct App {
mut:
	mtx           &sync.Mutex = unsafe { nil }
	cfg           AppConfig
	services      []ServiceEntry
	cur_state     LifecycleState
	starting      bool
	active_probes int
	last_report   RunReport
	initialized   bool
}

// new_app constructs a validated App in LifecycleState.created.
pub fn new_app(cfg AppConfig) !App {
	cfg.validate()!
	mut mtx := &sync.Mutex{}
	mtx.init()
	mut services := []ServiceEntry{cap: cfg.max_services}
	unsafe { services.flags.set(.noslices) }
	return App{
		mtx:         mtx
		cfg:         cfg
		services:    services
		cur_state:   .created
		initialized: true
	}
}

// is_valid reports whether a is initialized.
pub fn (a &App) is_valid() bool {
	return a.initialized && a.mtx != unsafe { nil }
}

// uses_global_registry reports whether App relies on any global service locator (always false).
pub fn (a &App) uses_global_registry() bool {
	_ = a
	return false
}

// state returns the current LifecycleState (or .unset when uninitialized), synchronized under a.mtx.
pub fn (a &App) state() LifecycleState {
	if !a.is_valid() {
		return .unset
	}
	mut m := a.mtx
	m.lock()
	st := a.cur_state
	m.unlock()
	return st
}

// service_count returns the number of registered services, synchronized under a.mtx.
pub fn (a &App) service_count() int {
	if !a.is_valid() {
		return 0
	}
	mut m := a.mtx
	m.lock()
	n := a.services.len
	m.unlock()
	return n
}

// last_run_report returns the RunReport recorded by the most recent start rollback, stop, or run,
// synchronized under a.mtx.
pub fn (a &App) last_run_report() RunReport {
	if !a.is_valid() {
		return RunReport{}
	}
	mut m := a.mtx
	m.lock()
	rep := a.last_report
	m.unlock()
	return rep
}

fn check_app_ctx(ctx &bctx.Context) ! {
	if !ctx.is_initialized() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized context')
	}
	ctx.check() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == bctx.err_deadline_exceeded {
			return errors.new_literal(err_timeout, .timeout, 'context deadline exceeded')
		}
		return errors.new_literal(err_canceled, .canceled, 'context canceled')
	}
}

fn clamped_shutdown_deadline(now_ns u64, timeout_ms u64, parent_dl ?u64) u64 {
	timeout_ns := if timeout_ms > max_u64 / u64(1_000_000) {
		max_u64
	} else {
		timeout_ms * u64(1_000_000)
	}
	mut target := if max_u64 - now_ns < timeout_ns {
		max_u64
	} else {
		now_ns + timeout_ns
	}
	if pd := parent_dl {
		if pd < target {
			target = pd
		}
	}
	return target
}

fn (mut a App) rollback_services(svcs []ServiceRef, count int) int {
	if count <= 0 {
		return 0
	}
	mut base_ctx := &bctx.Context{}
	unsafe {
		*base_ctx = bctx.background_with_clock(a.cfg.clock.mono_source()) or {
			errors.destroy_error(err)
			bctx.background()
		}
	}
	defer {
		base_ctx.destroy()
		unsafe { free(base_ctx) }
	}
	now_ns := base_ctx.clock_source().now_ns()
	dl := clamped_shutdown_deadline(now_ns, a.cfg.shutdown_timeout_ms, none)
	rb_c, mut rb_cancel := bctx.with_deadline_bounded(mut *base_ctx, dl, 4, 4) or {
		errors.destroy_error(err)
		for i := count - 1; i >= 0; i-- {
			svcs[i].stop_fn(svcs[i].self, mut *base_ctx) or { errors.destroy_error(err) }
		}
		return count
	}
	mut rb_ctx := &bctx.Context{}
	unsafe {
		*rb_ctx = rb_c
	}
	defer {
		rb_cancel.close()
		rb_ctx.destroy()
		unsafe { free(rb_ctx) }
	}
	for i := count - 1; i >= 0; i-- {
		svcs[i].stop_fn(svcs[i].self, mut *rb_ctx) or { errors.destroy_error(err) }
	}
	return count
}

// register adds a validated ServiceRef in registration order (allowed only in .created state).
// Error-atomic: rejected registrations leave registered services unchanged.
pub fn (mut a App) register(svc ServiceRef) ! {
	if !a.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized app')
	}
	svc.validate()!
	mut m := a.mtx
	m.lock()
	defer {
		m.unlock()
	}
	if a.cur_state != .created || a.starting {
		return errors.new_literal(err_invalid_state, .conflict, 'cannot register service outside created state')
	}
	if a.services.len >= a.cfg.max_services {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'service limit exceeded')
	}
	for e in a.services {
		if e.name == svc.name {
			return errors.new_literal(err_duplicate_service, .conflict, 'duplicate service name')
		}
	}
	owned_name := svc.name.clone()
	a.services << ServiceEntry{
		svc:   ServiceRef{
			...svc
			name: owned_name
		}
		name:  owned_name
		phase: .registered
	}
}

// start initializes all registered services (0..N-1) then starts them (0..N-1) in forward registration order.
// If any init_fn or start_fn fails, every service whose init_fn or start_fn succeeded (including services
// initialized prior to a start failure) receives stop_fn in exact reverse order so zero resources leak.
pub fn (mut a App) start(mut ctx bctx.Context) ! {
	if !a.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized app')
	}
	check_app_ctx(&ctx)!
	mut m := a.mtx
	m.lock()
	if a.cur_state != .created || a.starting {
		m.unlock()
		return errors.new_literal(err_invalid_state, .conflict, 'app can only start from created state')
	}
	a.starting = true
	n := a.services.len
	mut svcs := []ServiceRef{cap: n}
	unsafe { svcs.flags.set(.noslices) }
	for i := 0; i < n; i++ {
		svcs << a.services[i].svc
	}
	m.unlock()
	defer {
		unsafe { svcs.free() }
	}

	// Phase 1: forward init (0..N-1).
	for i := 0; i < n; i++ {
		check_app_ctx(&ctx) or {
			rb := a.rollback_services(svcs, i)
			m.lock()
			for j := i - 1; j >= 0; j-- {
				a.services[j].phase = .stopped
			}
			a.cur_state = .failed
			a.starting = false
			a.last_report = RunReport{
				rolled_back_count: rb
				final_state:       .failed
			}
			m.unlock()
			return err
		}
		if svcs[i].init_fn != unsafe { nil } {
			svcs[i].init_fn(svcs[i].self, mut ctx) or {
				errors.destroy_error(err)
				rb := a.rollback_services(svcs, i)
				m.lock()
				for j := i - 1; j >= 0; j-- {
					a.services[j].phase = .stopped
				}
				a.cur_state = .failed
				a.starting = false
				a.last_report = RunReport{
					rolled_back_count: rb
					final_state:       .failed
				}
				m.unlock()
				return errors.new_literal(err_start_failed, .unavailable, 'service init failed')
			}
		}
		m.lock()
		a.services[i].phase = .initialized
		m.unlock()
	}

	m.lock()
	a.cur_state = .initialized
	m.unlock()

	// Phase 2: forward start (0..N-1). On failure, roll back ALL N initialized services in reverse.
	for i := 0; i < n; i++ {
		check_app_ctx(&ctx) or {
			rb := a.rollback_services(svcs, n)
			m.lock()
			for j := n - 1; j >= 0; j-- {
				a.services[j].phase = .stopped
			}
			a.cur_state = .failed
			a.starting = false
			a.last_report = RunReport{
				started_count:     i
				rolled_back_count: rb
				final_state:       .failed
			}
			m.unlock()
			return err
		}
		svcs[i].start_fn(svcs[i].self, mut ctx) or {
			errors.destroy_error(err)
			rb := a.rollback_services(svcs, n)
			m.lock()
			for j := n - 1; j >= 0; j-- {
				a.services[j].phase = .stopped
			}
			a.cur_state = .failed
			a.starting = false
			a.last_report = RunReport{
				started_count:     i
				rolled_back_count: rb
				final_state:       .failed
			}
			m.unlock()
			return errors.new_literal(err_start_failed, .unavailable, 'service start failed')
		}
		m.lock()
		a.services[i].phase = .started
		m.unlock()
	}

	m.lock()
	a.cur_state = .running
	a.starting = false
	m.unlock()
}

// stop shuts down all started services in exact reverse registration order under shutdown_timeout_ms clamped to ctx.
pub fn (mut a App) stop(mut ctx bctx.Context) !RunReport {
	if !a.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized app')
	}
	check_app_ctx(&ctx)!
	mut m := a.mtx
	m.lock()
	if a.cur_state != .running {
		m.unlock()
		return errors.new_literal(err_invalid_state, .conflict, 'app can only stop from running state')
	}
	a.cur_state = .stopping
	for a.active_probes > 0 {
		m.unlock()
		m.lock()
	}
	n := a.services.len
	mut svcs := []ServiceRef{cap: n}
	unsafe { svcs.flags.set(.noslices) }
	mut started := []bool{cap: n}
	unsafe { started.flags.set(.noslices) }
	mut started_cnt := 0
	for i := 0; i < n; i++ {
		svcs << a.services[i].svc
		is_started := a.services[i].phase == .started
		started << is_started
		if is_started {
			started_cnt++
		}
	}
	m.unlock()
	defer {
		unsafe {
			svcs.free()
			started.free()
		}
	}

	now_ns := ctx.clock_source().now_ns()
	dl := clamped_shutdown_deadline(now_ns, a.cfg.shutdown_timeout_ms, ctx.deadline_ns())
	mut fallback_base := &bctx.Context{}
	mut has_fallback_base := false
	mut stop_ctx := &bctx.Context{}
	mut stop_cancel := bctx.Cancel{}
	mut has_stop_ctx := false
	defer {
		if has_stop_ctx {
			stop_cancel.close()
			stop_ctx.destroy()
		}
		unsafe { free(stop_ctx) }
		if has_fallback_base {
			fallback_base.destroy()
		}
		unsafe { free(fallback_base) }
	}
	if sc, s_cancel := bctx.with_deadline_bounded(mut ctx, dl, 4, 4) {
		unsafe {
			*stop_ctx = sc
		}
		stop_cancel = s_cancel
		has_stop_ctx = true
	} else {
		errors.destroy_error(err)
		unsafe {
			*fallback_base = bctx.background_with_clock(a.cfg.clock.mono_source()) or {
				errors.destroy_error(err)
				bctx.background()
			}
		}
		has_fallback_base = true
		fb_now := fallback_base.clock_source().now_ns()
		fb_dl := clamped_shutdown_deadline(fb_now, a.cfg.shutdown_timeout_ms, none)
		if sc2, s_cancel2 := bctx.with_deadline_bounded(mut *fallback_base, fb_dl, 4, 4) {
			unsafe {
				*stop_ctx = sc2
			}
			stop_cancel = s_cancel2
			has_stop_ctx = true
		} else {
			errors.destroy_error(err)
		}
	}
	mut active_stop_ctx := if has_stop_ctx { stop_ctx } else { fallback_base }

	mut stopped_cnt := 0
	mut stop_err_cnt := 0
	for i := n - 1; i >= 0; i-- {
		if !started[i] {
			continue
		}
		svcs[i].stop_fn(svcs[i].self, mut *active_stop_ctx) or {
			errors.destroy_error(err)
			stop_err_cnt++
			if a.cfg.shutdown_policy == .stop_on_first_error {
				break
			}
			continue
		}
		stopped_cnt++
		m.lock()
		a.services[i].phase = .stopped
		m.unlock()
	}

	rep := RunReport{
		started_count:    started_cnt
		stopped_count:    stopped_cnt
		stop_error_count: stop_err_cnt
		final_state:      .stopped
	}
	m.lock()
	a.last_report = rep
	a.cur_state = .stopped
	m.unlock()

	if stop_err_cnt > 0 {
		return errors.new_literal(err_stop_failed, .unavailable, 'one or more services failed to stop')
	}
	return rep
}

fn (mut a App) stop_with_fallback(mut ctx bctx.Context) !RunReport {
	if !ctx.is_done() {
		return a.stop(mut ctx) or {
			code := errors.code_of(err)
			if code == err_canceled || code == err_timeout {
				errors.destroy_error(err)
				mut fallback_ctx := bctx.background_with_clock(a.cfg.clock.mono_source()) or {
					errors.destroy_error(err)
					bctx.background()
				}
				defer {
					fallback_ctx.destroy()
				}
				return a.stop(mut fallback_ctx)
			}
			return err
		}
	}
	mut fallback_ctx := bctx.background_with_clock(a.cfg.clock.mono_source()) or {
		errors.destroy_error(err)
		bctx.background()
	}
	defer {
		fallback_ctx.destroy()
	}
	return a.stop(mut fallback_ctx)
}

// run starts all services, executes work_fn(mut ctx, user_data), and unconditionally performs reverse stop before returning.
pub fn (mut a App) run(mut ctx bctx.Context, work_fn AppWorkFn, user_data voidptr) !RunReport {
	if !a.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized app')
	}
	if work_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_input, .invalid_input, 'nil work_fn')
	}
	a.start(mut ctx)!
	work_fn(mut ctx, user_data) or {
		_ = a.stop_with_fallback(mut ctx) or {
			errors.destroy_error(err)
			RunReport{}
		}
		return err
	}
	return a.stop_with_fallback(mut ctx)
}

// check_health evaluates liveness or readiness with distinct lifecycle semantics.
// Readiness always reports .unhealthy outside .running; liveness distinguishes active phases from .stopped/.failed.
pub fn (mut a App) check_health(mut ctx bctx.Context, kind ProbeKind) !HealthReport {
	if !a.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized app')
	}
	if kind == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'unset probe kind')
	}
	check_app_ctx(&ctx)!

	mut m := a.mtx
	m.lock()
	st := a.cur_state
	n := a.services.len
	if st != .running {
		m.unlock()
		overall := if kind == .readiness {
			HealthStatus.unhealthy
		} else {
			match st {
				.created, .initialized, .stopping { HealthStatus.healthy }
				else { HealthStatus.unhealthy }
			}
		}
		checked_ns := a.cfg.clock.now_mono_ns() or {
			errors.destroy_error(err)
			u64(0)
		}
		return HealthReport{
			kind:               kind
			overall:            overall
			checked_at_mono_ns: checked_ns
			services:           []ServiceHealth{}
			initialized:        true
		}
	}
	a.active_probes++
	mut svcs := []ServiceRef{cap: n}
	unsafe { svcs.flags.set(.noslices) }
	for i := 0; i < n; i++ {
		svcs << a.services[i].svc
	}
	m.unlock()
	defer {
		m.lock()
		a.active_probes--
		m.unlock()
		unsafe { svcs.free() }
	}

	mut results := []ServiceHealth{cap: n}
	unsafe { results.flags.set(.noslices) }
	mut ok_flag := false
	defer {
		if !ok_flag {
			for i := 0; i < results.len; i++ {
				results[i].destroy()
			}
			if results.cap > 0 {
				unsafe { results.free() }
			}
		}
	}

	mut healthy_cnt := 0
	mut degraded_cnt := 0
	mut unhealthy_cnt := 0
	for i := 0; i < n; i++ {
		mut status := HealthStatus.healthy
		mut err_code := 0
		if svcs[i].health_fn != unsafe { nil } {
			probe_res := svcs[i].health_fn(svcs[i].self, mut ctx, kind) or {
				err_code = errors.code_of(err)
				errors.destroy_error(err)
				HealthStatus.unhealthy
			}
			if probe_res == .unset {
				status = .unhealthy
				if err_code == 0 {
					err_code = err_invalid_input
				}
			} else {
				status = probe_res
			}
		}
		match status {
			.healthy { healthy_cnt++ }
			.degraded { degraded_cnt++ }
			else { unhealthy_cnt++ }
		}
		svc_name := if svcs[i].name == '' { '' } else { svcs[i].name.clone() }
		results << ServiceHealth{
			name:       svc_name
			kind:       kind
			status:     status
			error_code: err_code
			owned:      true
		}
	}

	overall := if unhealthy_cnt > 0 {
		HealthStatus.unhealthy
	} else if degraded_cnt > 0 {
		HealthStatus.degraded
	} else {
		HealthStatus.healthy
	}
	checked_ns := a.cfg.clock.now_mono_ns() or {
		errors.destroy_error(err)
		u64(0)
	}
	ok_flag = true
	return HealthReport{
		kind:               kind
		overall:            overall
		checked_at_mono_ns: checked_ns
		healthy_count:      healthy_cnt
		degraded_count:     degraded_cnt
		unhealthy_count:    unhealthy_cnt
		services:           results
		initialized:        true
	}
}

// destroy releases all owned names, buffers, and mutex state idempotently under -gc none.
pub fn (mut a App) destroy() {
	if !a.initialized {
		return
	}
	a.initialized = false
	for i := 0; i < a.services.len; i++ {
		if a.services[i].name.len > 0 {
			unsafe { a.services[i].name.free() }
		}
	}
	if a.services.cap > 0 {
		unsafe { a.services.free() }
	}
	if a.mtx != unsafe { nil } {
		a.mtx.destroy()
		unsafe { free(a.mtx) }
		a.mtx = unsafe { nil }
	}
	a = App{}
}

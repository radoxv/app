// Module app provides an explicit, zero-global-state application composition root,
// ordered service lifecycle with reverse rollback on partial failure, deadline-clamped
// graceful shutdown, and semantically distinct liveness vs readiness health probes.
module app

import base.context as bctx
import base.errors
import observe
import sync

// version matches v.mod.
pub const version = '0.1.0'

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
	mtx         &sync.Mutex = unsafe { nil }
	cfg         AppConfig
	services    []ServiceEntry
	cur_state   LifecycleState
	last_report RunReport
	initialized bool
}

// new_app constructs a validated App in LifecycleState.created.
pub fn new_app(cfg AppConfig) !App {
	cfg.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'app.new_app not implemented in phase 3 interface')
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

// register adds a validated ServiceRef in registration order (allowed only in .created state).
// Error-atomic: rejected registrations leave registered services unchanged.
pub fn (mut a App) register(svc ServiceRef) ! {
	_ = a
	svc.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'app.register not implemented in phase 3 interface')
}

// start initializes all registered services (0..N-1) then starts them (0..N-1) in forward registration order.
// If any init_fn or start_fn fails, every service whose init_fn or start_fn succeeded (including services
// initialized prior to a start failure) receives stop_fn in exact reverse order so zero resources leak.
pub fn (mut a App) start(mut ctx bctx.Context) ! {
	_ = a
	_ = ctx
	return errors.new_literal(err_uninitialized, .unavailable, 'app.start not implemented in phase 3 interface')
}

// stop shuts down all started services in exact reverse registration order under shutdown_timeout_ms clamped to ctx.
pub fn (mut a App) stop(mut ctx bctx.Context) !RunReport {
	_ = a
	_ = ctx
	return errors.new_literal(err_uninitialized, .unavailable, 'app.stop not implemented in phase 3 interface')
}

// run starts all services, executes work_fn(mut ctx, user_data), and unconditionally performs reverse stop before returning.
pub fn (mut a App) run(mut ctx bctx.Context, work_fn AppWorkFn, user_data voidptr) !RunReport {
	_ = a
	_ = ctx
	_ = work_fn
	_ = user_data
	return errors.new_literal(err_uninitialized, .unavailable, 'app.run not implemented in phase 3 interface')
}

// check_health evaluates liveness or readiness with distinct lifecycle semantics.
// Readiness always reports .unhealthy outside .running; liveness distinguishes active phases from .stopped/.failed.
pub fn (mut a App) check_health(mut ctx bctx.Context, kind ProbeKind) !HealthReport {
	_ = a
	_ = ctx
	_ = kind
	return errors.new_literal(err_uninitialized, .unavailable, 'app.check_health not implemented in phase 3 interface')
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

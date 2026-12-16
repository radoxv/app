# Module `app` — Application Lifecycle & Explicit Composition

- **V6 Surface:** `app` (P2)
- **Error Code Range:** `160000..160099`
- **DRIFT Contract:** [`.drift/contracts/app-core.toml`](../../.drift/contracts/app-core.toml)
- **Runtime Imports:** `base.context as bctx`, `base.errors`, `observe`, `sync`

## Purpose

Provides an explicit, zero-global-state composition root (`App`) that wires
constructor-injected services (`ServiceRef`) through deterministic forward
`init` and `start`, reverse-order rollback on partial failure, deadline-clamped
reverse-order graceful shutdown, and semantically distinct `.liveness` vs
`.readiness` health probes.

## Error Codes

| Constant | Code | Category | Meaning |
| --- | --- | --- | --- |
| `err_invalid_config` | `160001` | `invalid_input` | Zero-value or `.unset` `AppConfig` or invalid `ServiceRef` |
| `err_uninitialized` | `160002` | `invalid_input` | Method invoked on zero-value or destroyed `App` / uninitialized `bctx.Context` |
| `err_invalid_input` | `160003` | `invalid_input` | `.unset` `ProbeKind` or invalid argument |
| `err_duplicate_service` | `160004` | `conflict` | Duplicate service name during `register()` |
| `err_not_found` | `160005` | `not_found` | Service lookup missed |
| `err_invalid_state` | `160006` | `conflict` | Lifecycle transition invalid for current `LifecycleState` |
| `err_limit_exceeded` | `160007` | `limit_exceeded` | Service count exceeds `max_services` |
| `err_start_failed` | `160008` | `unavailable` | Service `init_fn` or `start_fn` failed (prior services rolled back in reverse) |
| `err_stop_failed` | `160009` | `unavailable` | One or more services failed during `stop()` |
| `err_canceled` | `160010` | `canceled` | Context canceled during lifecycle or health check |
| `err_timeout` | `160011` | `timeout` | Context or shutdown deadline exceeded |
| `err_closed` | `160012` | `closed` | Operation rejected after `App` has been closed/destroyed |

## Public API Summary

- `pub const version = '0.4.0'`
- Enums (`.unset` first): `LifecycleState`, `ShutdownPolicy`, `ProbeKind`, `HealthStatus`
- Callbacks & vtable: `ServiceInitFn`, `ServiceStartFn`, `ServiceStopFn`, `HealthCheckFn`, `AppWorkFn`, `ServiceRef` (with `validate() !`)
- Configuration & reports: `AppConfig` (`validate() !`), `ServiceHealth`, `HealthReport`, `RunReport`
- Composition root `App`:
  - `new_app(cfg AppConfig) !App`
  - `is_valid() bool`, `uses_global_registry() bool` (always `false`)
  - `state() LifecycleState`, `service_count() int`, `last_run_report() RunReport`
  - `register(svc ServiceRef) !` (only valid in `.created` state; error-atomic)
  - `start(mut ctx bctx.Context) !` (forward `init` then forward `start`; reverse `stop` rollback on any failure)
  - `stop(mut ctx bctx.Context) !RunReport` (reverse `stop` under `shutdown_timeout_ms` deadline clamped to `ctx`)
  - `run(mut ctx bctx.Context, work_fn AppWorkFn, user_data voidptr) !RunReport` (`start`, execute `work_fn`, unconditionally reverse `stop`)
  - `check_health(mut ctx bctx.Context, kind ProbeKind) !HealthReport` (readiness returns `.unhealthy` outside `.running`; liveness distinguishes alive lifecycle states from `.failed`/`.stopped`)
  - `destroy()` (idempotent)

## Ownership, Concurrency & Honest Boundaries

- `App` borrows each `ServiceRef.self` pointer; callers must keep service state
  alive until `App.stop()` and `App.destroy()` complete.
- `App` synchronizes calls with an internal `sync.Mutex`; callers must not race
  `destroy()` against active calls.
- `App` never installs signal handlers or hidden OS threads and maintains no
  global service registry (`uses_global_registry() == false`).

# app

[![CI](https://github.com/radoxv/app/actions/workflows/ci.yml/badge.svg)](https://github.com/radoxv/app/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![7 modules](https://img.shields.io/badge/modules-7-2ea44f.svg)](#modules)
[![GitHub Sponsors](https://img.shields.io/badge/Sponsor-rad--ox-ea4aaa?logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Explicit-policy application layer for **V**: deterministic composition root and
graceful service lifecycle with distinct liveness/readiness health probes,
pure-reducer UI model with deterministic layout and WCAG accessibility checks,
CLI/TUI argument parsing with stdout/stderr separation and Unicode-width tables,
bounded media frames with windowed-sinc polyphase audio resampling and
license-gated codec adapters, generational SoA archetype ECS with mutation-safe
queries and dependency scheduling, bounded layout-aware document parsing and
token/grapheme chunking, and a fail-closed versioned sandboxed plugin host.

- **Mechanism strictly separated from policy:** zero values and `.unset` enum
  discriminants fail closed across every configuration, limit, policy, manifest,
  and coordinate space. Rejected calls never partially mutate state.
- **Progressive dogfooding, zero duplication:** directly reuses
  `base.context`, `base.errors`, `base.types`, `memory`, `memory.layout`,
  `kernels`, `codec.text`, `codec.json`, `codec.interop`, `collections.slots`,
  `collections.bitset`, `flow`, `observe`, `search.analyzer`, `state`,
  `inspect`, `security.capabilities`, `security.sandbox`, and
  `security.updates`.
- **Honest guarantee boundaries:**
  - `app` manages explicit constructor-injected `ServiceRef` composition with
    reverse-order init rollback and deadline-clamped shutdown;
    `uses_global_registry() == false`.
  - `app.ui` separates pure `state`-backed reducers from rendering, enforces
    UI thread affinity fail-closed, and validates WCAG labels on interactive
    roles; native OS windowing crosses `WindowAdapterRef`
    (`has_builtin_native_backend() == false`).
  - `app.terminal` separates stdout data from stderr diagnostics, honors
    `NO_COLOR` and non-TTY policies, computes East Asian / grapheme display
    width, diff-renders double-buffered screens, and suppresses progress output
    in machine-readable JSON mode.
  - `app.media` validates pixel strides and monotonic PTS, provides pure-V
    windowed-sinc polyphase resampling and a deterministic `RawFrameCodec`, and
    gates external FFmpeg/hardware codecs behind `DecoderAdapterRef` /
    `EncoderAdapterRef` with explicit `CodecLicenseClass` allowlists
    (`has_builtin_ffmpeg() == false`).
  - `app.ecs` backs entities with generational `collections.slots.Handle`s,
    stores components in SoA archetype tables, invalidates open `QueryCursor`s
    on any structural mutation, and compiles cycle-checked deterministic system
    stages.
  - `app.documents` bounds file ingestion without `os.stat`, extracts explicit
    page coordinate spaces and `TextSpanView`s for plain text, structured
    Markdown, and JSON pages (with `FormatAdapterRef` for external PDF/DOCX
    parsers; `has_builtin_pdf_parser() == false`), and produces
    UTF-8-boundary-preserving overlapping grapheme or `search.analyzer` token
    chunks.
  - `app.plugins` enforces SemVer, `codec.interop.AbiVersion`, SHA-256 artifact
    digests, per-call `security.capabilities.CapabilityRegistry` checks,
    mandatory `security.sandbox.Sandbox` isolation for untrusted code, explicit
    opt-in acknowledgment for trusted native plugins, and cascading capability
    revocation on unload (`uses_dlopen_as_sandbox() == false`).
- **Dual memory mode (GC default & `-gc none`):** designed and gated for **0
  leaks** under Linux GCC ASan/LSan/UBSan (`make lsan` and `make ext-probe`)
  and **0 diagnostics** under `vlint` (`make lint`).
- **Strictly acyclic Phase-07 DAG:** runtime dependencies are restricted
  exclusively to permitted Phase-07 lower-layer repositories pinned in
  [`.github/workflows/ci.yml`](.github/workflows/ci.yml) `v_deps`, audited by
  `python3 tools/check_imports.py`. Zero `vlib` name collisions (`terminal`
  coexists cleanly with `vlib/term`).

## Installation

Toolchain baselines are pinned in [`.v-version`](.v-version),
[`tools/v-commit`](tools/v-commit), [`vlint.toml`](vlint.toml), and
[`.github/workflows/ci.yml`](.github/workflows/ci.yml). Add `radoxv/app` and
its direct dependencies to your `v.mod`:

```v
Module {
	name: 'my_app'
	version: '0.1.0'
	dependencies: [
		'https://github.com/radoxv/app',
		'https://github.com/radoxv/base',
		'https://github.com/radoxv/memory',
		'https://github.com/radoxv/kernels',
		'https://github.com/radoxv/codec',
		'https://github.com/radoxv/collections',
		'https://github.com/radoxv/flow',
		'https://github.com/radoxv/observe',
		'https://github.com/radoxv/search',
		'https://github.com/radoxv/state',
		'https://github.com/radoxv/inspect',
		'https://github.com/radoxv/security',
	]
}
```

## Quick Start

Compose a service in an explicit `app.App` composition root, spawn and query an
entity in `app.ecs`, and chunk a bounded document in `app.documents` under
`-gc none`:

```v
module main

import app
import app.documents
import app.ecs
import base.clock
import base.context as bctx
import observe

struct DemoService {
mut:
	running bool
}

fn demo_start(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	mut s := unsafe { &DemoService(self) }
	s.running = true
}

fn demo_stop(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	mut s := unsafe { &DemoService(self) }
	s.running = false
}

fn demo_health(self voidptr, mut ctx bctx.Context, kind app.ProbeKind) !app.HealthStatus {
	_ = ctx
	_ = kind
	s := unsafe { &DemoService(self) }
	return if s.running { app.HealthStatus.healthy } else { app.HealthStatus.unhealthy }
}

fn run() ! {
	wall := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	mut mc := clock.new_manual_clock(wall, 1_000)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!

	mut svc := DemoService{}
	mut root := app.new_app(app.AppConfig{
		max_services:        4
		shutdown_timeout_ms: 1_000
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		root.destroy()
	}
	root.register(app.ServiceRef{
		self:      &svc
		name:      'worker'
		start_fn:  demo_start
		stop_fn:   demo_stop
		health_fn: demo_health
	})!

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	root.start(mut ctx)!
	mut health := root.check_health(mut ctx, .readiness)!
	defer {
		health.destroy()
	}
	_ = root.stop(mut ctx)!

	mut world := ecs.new_world(ecs.WorldConfig{
		max_entities:   16
		max_components: 8
		max_archetypes: 8
		wrap_policy:    .retire_slot
	})!
	defer {
		world.destroy()
	}
	pos_id := world.register_component(ecs.ComponentDesc{
		name:        'position'
		size_bytes:  8
		align_bytes: 4
	})!
	ent := world.spawn()!
	payload := [u8(1), 0, 0, 0, 2, 0, 0, 0]
	defer {
		unsafe { payload.free() }
	}
	world.set_component(ent, pos_id, payload)!

	mut chunker := documents.new_chunker(documents.ChunkerConfig{
		mode:            .grapheme_window
		window_size:     5
		overlap:         2
		max_chunks:      16
		max_input_bytes: 1024
	})!
	defer {
		chunker.destroy()
	}
	mut chunks := chunker.split('hello world')!
	defer {
		chunks.destroy()
	}
	println('ready=${health.overall} entities=${world.entity_count()} chunks=${chunks.len()}')
}

fn main() {
	run() or { panic(err) }
}
```

From the library checkout, run the bundled example with
`V_C_ERROR_BUG_REPORT_DISABLED=1 make test`.

## Modules

All 7 V6 application-layer surfaces are organized into 7 one-level modules with
disjoint error code sub-blocks inside `160000..164999`:

| Module | V6 Surface | Error Range | Specification |
| --- | --- | --- | --- |
| `app` | `app` | `160000..160099` | [`docs/modules/app.md`](docs/modules/app.md) |
| `app.ui` | `ui` | `160100..160199` | [`docs/modules/ui.md`](docs/modules/ui.md) |
| `app.terminal` | `terminal` | `160200..160299` | [`docs/modules/terminal.md`](docs/modules/terminal.md) |
| `app.media` | `media` | `160300..160399` | [`docs/modules/media.md`](docs/modules/media.md) |
| `app.ecs` | `ecs` | `160400..160499` | [`docs/modules/ecs.md`](docs/modules/ecs.md) |
| `app.documents` | `documents` | `160500..160599` | [`docs/modules/documents.md`](docs/modules/documents.md) |
| `app.plugins` | `plugins` | `160600..160699` | [`docs/modules/plugins.md`](docs/modules/plugins.md) |

## Documentation

- [Architecture & Import DAG](docs/architecture.md)
- [API Design Standard](docs/api-design.md)
- [Ownership, Lifetime (`-gc none`) & Error Atomicity](docs/ownership-lifetime.md)
- [Mathematical Laws & Independent Oracles](docs/laws.md)
- [DRIFT Behaviour Contracts](docs/contract.md) (7 contracts / 77 cases)
- [Testing Strategy](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md) · [Release Checklist](docs/release.md)
- [Changelog](CHANGELOG.md)

## Verification & Development

Native CI calls the shared `radoxv/.github` workflow pinned in
[`.github/workflows/ci.yml`](.github/workflows/ci.yml). Run the full local gate
with the pinned V compiler, `vlint`, DRIFT CLI, and Python 3.11+:

```sh
V_C_ERROR_BUG_REPORT_DISABLED=1 make check
```

Individual targets: `make check-imports`, `make check-docs`, `make ext-probe`,
`make fmt`, `make vet`, `make test`, `make lsan`, `make lint`,
`make drift-check`, `make drift-gate`, `make bridge-provenance`, and
`make package`.

### DRIFT Assurance

Authoritative behaviour contracts live in `.drift/contracts/app-*.toml`
(7 contracts / 77 cases, profile `app-api@1`). Contracts require explicit owner
review and approval via `drift approve` before release qualification. Native CI
is not a substitute for the protected DRIFT release gate; see
[evidence](docs/evidence.md) and [governance](docs/governance.md).

Repositories under `radoxv` inherit community and
[funding defaults](https://github.com/radoxv/.github/blob/main/FUNDING.yml).
Security reporting stays local for offline source packages.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT License ([`LICENSE`](LICENSE)).

# app

[![CI](https://img.shields.io/github/actions/workflow/status/radoxv/app/ci.yml?branch=main&label=CI&style=flat-square)](https://github.com/radoxv/app/actions/workflows/ci.yml)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5D87BF?style=flat-square)
[![License: MIT](https://img.shields.io/badge/license-MIT-455A64?style=flat-square)](LICENSE)
[![Sponsor](https://img.shields.io/badge/sponsor-rad--ox-EA4AAA?style=flat-square&logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Application runtime modules for V: constructor-injected service lifecycles and
health probes, pure-reducer UI models, CLI/TUI terminals, bounded media frames,
generational SoA ECS, document chunking, and capability-gated plugin hosts.

- **No global service registry:** `app.App` wires services explicitly with reverse-order rollback on startup failure and deadline-clamped shutdown.
- **Bounded & capability-gated:** media codecs check license allowlists, `app.ecs` invalidates open cursors on structural changes, and untrusted plugins require `security.sandbox.Sandbox`.
- **GC and `-gc none`:** owning worlds, chunkers, screens, and hosts clean up via `destroy()`; Linux CI checks 0 leaks under ASan/LSan/UBSan.

## Installation

Install into `VMODULES` (`v install https://github.com/radoxv/app`), or declare
direct dependencies in `v.mod` (exact tested refs including transitive deps
live in [`.github/workflows/ci.yml`](.github/workflows/ci.yml)):

<details>
<summary><code>v.mod</code> dependencies (12 entries)</summary>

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

</details>

For verified multi-module installation from pinned release tarballs, see the
[organization distribution guide](https://github.com/radoxv/.github/blob/main/README.md#ecosystem-bill-of-materials-bom-and-clean-room-smoke-test)
([`ecosystem/versions.json`](https://github.com/radoxv/.github/blob/main/ecosystem/versions.json)
and [`tools/bootstrap_vmodules.py`](https://github.com/radoxv/.github/blob/main/tools/bootstrap_vmodules.py)).

## Quick Start

Spawn an entity with a component in `app.ecs` and split UTF-8 text into
overlapping grapheme windows with `app.documents`:

```v
module main

import app.documents
import app.ecs
import base.errors

fn run() ! {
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
	world.set_component(ent, pos_id, [u8(1), 0, 0, 0, 2, 0, 0, 0])!
	assert world.entity_count() == 1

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
	assert chunks.len() > 1
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('app quick start failed')
		exit(1)
	}
}
```

See [`examples/basic/main.v`](examples/basic/main.v) for `app.App` service
composition, health probes, terminal rendering, and media/plugin flows
(verified leak-free under `-gc none` with `make lsan`).

## Modules

`app.terminal` avoids colliding with `vlib/term`.

| Module | Import | Summary |
| :--- | :--- | :--- |
| [App](docs/modules/app.md) | `import app` | Composition root `App`, `ServiceRef` lifecycle, liveness/readiness probes |
| [UI](docs/modules/ui.md) | `import app.ui` | Pure-reducer UI tree, deterministic layout, WCAG label checks, `WindowAdapterRef` |
| [Terminal](docs/modules/terminal.md) | `import app.terminal` | CLI parsing, stdout/stderr split, `NO_COLOR`, Unicode-width tables, ANSI-RLE diff-rendered screen |
| [Media](docs/modules/media.md) | `import app.media` | Stride/PTS-checked frames, polyphase windowed-sinc audio resampler, license-gated codec adapters |
| [ECS](docs/modules/ecs.md) | `import app.ecs` | Generational SoA archetype `World`, mutation-invalidated `QueryCursor`/`CachedQuery`, stage scheduler |
| [Documents](docs/modules/documents.md) | `import app.documents` | Bounded text/Markdown/JSON page ingestion, grapheme/token chunking, Myers $O(ND)$ diffing |
| [Plugins](docs/modules/plugins.md) | `import app.plugins` | SemVer/ABI/SHA-256 plugin host with capability checks and mandatory sandbox isolation |
| [Raster](docs/modules/raster.md) | `import app.raster` | Pure-V RGBA8 software SDF rasterizer, disjoint multi-rect & tile-bitmap damage, `SoftwareWindowAdapter` |

## Scope & Limits

- **No bundled OS windowing, FFmpeg, or PDF parser:** native GUI backends, external media codecs, and PDF/DOCX parsers plug in via `*AdapterRef` boundaries.
- **No `dlopen` sandboxing:** untrusted plugins require a real `security.sandbox.Sandbox` provider; native in-process plugins require explicit trusted opt-in.

## Documentation

- [Architecture & Import DAG](docs/architecture.md) · [API Design](docs/api-design.md) · [Ownership & Lifetime (`-gc none`)](docs/ownership-lifetime.md)
- [Mathematical Laws](docs/laws.md) · [Behaviour Contracts (DRIFT)](docs/contract.md) · [Testing](docs/testing.md)
- [Governance](docs/governance.md) · [Evidence](docs/evidence.md) · [Release Checklist](docs/release.md) · [Changelog](CHANGELOG.md)

## Verification & Development

Pins live in [`.v-version`](.v-version), [`tools/v-commit`](tools/v-commit),
[`vlint.toml`](vlint.toml), [`tools/drift/cli-version`](tools/drift/cli-version),
and [`.github/workflows/ci.yml`](.github/workflows/ci.yml) (8 contracts / 110
cases).

```sh
V_C_ERROR_BUG_REPORT_DISABLED=1 make check     # local verification gate (excludes TSan)
V_C_ERROR_BUG_REPORT_DISABLED=1 make check-ci  # Linux CI parity (runs make check && make tsan)
make package                                   # reproducible source archive and SHA256SUMS in .build/dist
```

<details>
<summary>Individual verification targets</summary>

`make check-imports`, `make check-docs`, `make ext-probe`, `make fmt`, `make vet`, `make test`, `make lsan`, `make tsan`, `make check-ci`, `make lint`, `make drift-check`, `make drift-gate`, and `make bridge-provenance`.

</details>

Shared CI in [`radoxv/.github`](https://github.com/radoxv/.github) runs docs
checks, native Linux/Windows tests, Linux ASan/LSan/UBSan and TSan checks,
`vlint`, and DRIFT schema validation. The mutation-backed DRIFT gate runs
locally and on protected releases.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT — see [`LICENSE`](LICENSE).

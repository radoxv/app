# Architecture & Import DAG — `radoxv/app`

`radoxv/app` is a Phase-07 application-layer repository in the V6 ecosystem
covering all assigned surfaces through **8 one-level V modules** (root `app`
plus 7 submodules) with zero `vlib` name collisions and a strictly acyclic
dependency graph.

## 1. Surface-to-Module Mapping

| Layer | Module | V6 Surface | Error Range | Responsibility |
| --- | --- | --- | --- | --- |
| 0 | `app` | `app` | `160000..160099` | Explicit composition root, ordered service init/start, reverse rollback & deadline-clamped stop, liveness/readiness health probes |
| 0 | `app.media` | `media` | `160300..160399` | Checked video/image `Frame`, `AudioBuffer` + windowed-sinc polyphase resampling, license-gated `Decoder`/`Encoder` lifecycle, `RawFrameCodec`, bounded `FramePipe` |
| 0 | `app.ecs` | `ecs` | `160400..160499` | Generational `Entity` handles, SoA archetype tables, mutation-invalidated `QueryCursor`, cycle-checked conflict-aware `Schedule` |
| 0 | `app.documents` | `documents` | `160500..160599` | Bounded document ingestion (`plain_text`, `markdown_structured`, `json_pages`, `FormatAdapterRef`), explicit `CoordSpace` & `TextSpan`, grapheme/token `Chunker` |
| 0 | `app.plugins` | `plugins` | `160600..160699` | Versioned plugin `Manifest`, SemVer & C ABI compatibility, mandatory `security.sandbox.Sandbox` isolation for untrusted plugins, per-call capabilities, cascading unload revocation |
| 1 | `app.ui` | `ui` | `160100..160199` | Pure `state`-backed model reducer separation, WCAG accessibility & contrast validation, hierarchical keyboard `FocusManager` + `ModalFocusTrap`, deterministic $O(N)$ row/column layout (`LayoutWorkspace`/`RenderFrameView`), immediate/retained `RenderList`, `ImePreedit`, pure closed-form motion & OKLab/OKLCH color math (`+math`), thread-affinity `Window` adapter |
| 1 | `app.terminal` | `terminal` | `160200..160299` | Explicit `TerminalCaps` (`NO_COLOR`, non-TTY, JSON), `Cli` parser with stdout/stderr separation, Unicode `display_width()`, `Table`, diff-rendering `Screen`, rate-limited `Progress` |
| 2 | `app.raster` | `raster` | `160700..160799` | 100% Pure-V RGBA8 software SDF rasterizer (`Surface`, `SoftwareRasterizer` with 4-corner rounded SDF, anti-aliased borders, drop shadow, rectangular clip stack, 9-slice fast path, disjoint multi-rect damage) and `SoftwareWindowAdapter` implementing `ui.WindowAdapterRef` |

Note on module naming: `app.terminal` uses directory `terminal/` rather than
`term/` so `vlib/term` is never shadowed (`build-submodule-vlib-conflict`).

## 2. Internal Import DAG

```text
Layer 0:  app    app.media    app.ecs    app.documents    app.plugins
           ^
           |
Layer 1:  app.ui    app.terminal
           ^
           |
Layer 2:  app.raster
```

Depth is strictly 2 with 0 cycles. `app.ui` remains 100% free of built-in
native or software backends (`Window.has_builtin_native_backend() == false`).
Each module can be split into an independent repository later if UI, raster,
CLI, media, ECS, documents, or plugins diverge in release cadence.

## 3. Allowed External Runtime Dependencies (Phase-07 DAG)

Direct runtime imports are restricted exclusively to the permitted Phase-07
lower layers pinned in `.github/workflows/ci.yml` `v_deps` and enforced by
`python3 tools/check_imports.py`:

- `radoxv/base`: `base.context` (`as bctx`), `base.errors`, `base.types`
- `radoxv/memory`: `memory` (checked arithmetic), `memory.layout` (`Layout`, `from_size_align`)
- `radoxv/kernels`: `kernels` (`NanPolicy`)
- `radoxv/codec`: `codec.text` (`TextView`, `GraphemeIter`, `CodepointIter`), `codec.json` (`Encoder`, `parse`, `JsonLimits`), `codec.interop` (`AbiVersion`)
- `radoxv/collections`: `collections.slots` (`Handle`, `SlotMap`, `WrapPolicy`), `collections.bitset` (`BitSet`)
- `radoxv/flow`: `flow` (`Channel`, `ChannelConfig`, `BackpressurePolicy`)
- `radoxv/observe`: `observe` (`ClockRef`, `is_valid_utf8`)
- `radoxv/search`: `search.analyzer` (`Analyzer`, `AnalyzerConfig`, `TokenStream`, `TokenMeta`)
- `radoxv/state`: `state` (`Revision`, `Effect`, `EffectSpec`, `EffectCollector`, `InvariantFn`)
- `radoxv/inspect`: `inspect` (`Digest`, `sha256_bytes`)
- `radoxv/security`: `security.capabilities`, `security.sandbox`, `security.updates`
- Audited `vlib` only: `math`, `os` (bounded open/read without `os.stat`), `strconv`, `sync`

Forbidden in production: `drift_v`, `log` (`vlib/log`), and all lateral or
upper repositories (`wire`, `iot`, `ai`, `tensor`, `compute`, `query`,
`embedded`, `energy`, `geometry`, `linalg`, `observations`, `quantum`,
`robotics`, `science`, `simulation`, `syncdata`).

## 4. Architectural Principles

1. **Zero global singletons:** `app.App` wires services strictly through
   constructor-injected `ServiceRef` values (`uses_global_registry() == false`).
2. **External native/codec/PDF/OS boundaries stay behind `*Ref` vtables:**
   GUI backends (`WindowAdapterRef`), FFmpeg/hardware codecs
   (`DecoderAdapterRef`/`EncoderAdapterRef`), PDF/DOCX parsers
   (`FormatAdapterRef`), and OS/WASI sandboxes (`sandbox.IsolationProviderRef`)
   are explicit adapters with honest capability predicates.
3. **Never use `dlopen` as a sandbox:** untrusted plugins execute exclusively
   through `security.sandbox.Sandbox`; native in-process execution requires
   explicit `.trusted_native_explicit` manifest trust, host opt-in, and
   `NativeTrustAck`.
4. **Pure logic separated from side effects:** UI state updates emit
   `state.Effect` values rather than performing I/O; CLI parsers separate
   data (`stdout`) from diagnostics (`stderr`) and suppress progress noise in
   non-TTY or JSON modes.

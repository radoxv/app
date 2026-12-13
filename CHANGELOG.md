# Changelog

All notable changes to `radoxv/app` are documented in this file.

## [Unreleased]

- Enable CI ThreadSanitizer (`run_tsan: true`) and make `make tsan` fail closed
  if any required concurrent test file is missing.

## 0.1.0

- Root module `app` (`160000..160099`): explicit constructor-injected
  composition root `App`, `ServiceRef` lifecycle (`init`/`start`/`stop` with
  full reverse rollback of all initialized services), deadline-clamped
  graceful shutdown, `run()` cleanup guard, and distinct `.liveness` vs
  `.readiness` `HealthReport` aggregation (`uses_global_registry() == false`).
- Submodule `app.ui` (`160100..160199`): pure `state`-backed reducer boundary
  (`ModelUpdateFn[S]` forwarding `state.InvariantFn[S]`), WCAG-validated
  `A11yProps` and keyboard `FocusManager`, deterministic row/column `View`
  layout with `codec.text` grapheme measurement and parent-containment checks,
  immediate/retained `RenderList` / borrowed `DrawCmdView`, and
  UI-thread-affinity-checked `open_window()` over `WindowAdapterRef`
  (`has_builtin_native_backend() == false`).
- Submodule `app.terminal` (`160200..160299`): explicit `TerminalCaps`
  honoring `NO_COLOR`, non-TTY, and machine-readable JSON mode, `Cli`
  argument parsing with strict stdout/stderr separation and stable POSIX exit
  codes (`strconv` audited `vlib` integer parsing), Unicode East Asian &
  grapheme `display_width()`, `Table` with JSON and width-bounded text
  rendering, double-buffered diff-rendering `Screen` preserving full UTF-8
  grapheme clusters, and overflow-safe monotonic rate-limited `Progress`.
- Submodule `app.media` (`160300..160399`): checked `FrameSpec` / `Frame`
  with explicit `PixelFormat`, `ColorSpace`, overflow-safe `TimeBase`, and
  `memory.layout`-checked stride, `AudioBuffer` with deterministic
  windowed-sinc polyphase `resample()` and `kernels.NanPolicy`, license-gated
  `Decoder`/`Encoder` over adapter vtables enforcing explicit `flush()`,
  reentrancy protection, and strictly monotonic PTS, built-in pure-V
  `RawFrameCodec`, and leak-free `flow.Channel`-backed `FramePipe`
  (`has_builtin_ffmpeg() == false`).
- Submodule `app.ecs` (`160400..160499`): generational `Entity` and
  world-bound `ComponentId` backed by `collections.slots.SlotMap`, alias-safe
  and error-atomic SoA archetype tables keyed by `collections.bitset.BitSet`
  and `memory.layout.Layout`, structural-epoch `QueryCursor` invalidation on
  mutation, and cycle-checked conflict-aware deterministic `Schedule` /
  `SchedulePlan`.
- Submodule `app.documents` (`160500..160599`): bounded streaming file/byte
  ingestion (zero `os.stat`, exact `max_input_bytes + 1` cap) for plain text,
  structured Markdown, `codec.json` pages with config-derived parser limits,
  and pluggable `FormatAdapterRef` (`has_builtin_pdf_parser() == false`),
  O(N) page assembly preserving leading blank lines, explicit `CoordSpace` and
  layout-aware `TextSpanView`s, and overlapping UTF-8-safe `Chunker`
  supporting `.grapheme_window` (`codec.text`) and `.token_window`
  (`search.analyzer`).
- Submodule `app.plugins` (`160600..160699`): bounded `codec.json` manifest
  parser, strict `security.updates.SemVer` and `codec.interop.AbiVersion`
  negotiation, SHA-256 artifact verification (`err_digest_mismatch`),
  mandatory `security.sandbox.Sandbox` isolation for `.untrusted_sandboxed`
  plugins, explicit `NativeTrustAck` opt-in for `.trusted_native_explicit`
  plugins, `EntryRule`-bound per-call `security.capabilities` enforcement
  outside the host lock, and terminal cascading revocation on `unload()`
  (`uses_dlopen_as_sandbox() == false`).

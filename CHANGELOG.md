# Changelog

All notable changes to `radoxv/app` are documented in this file.

## [Unreleased]

- Require 65% line coverage per executable library source file in Linux CI.

## 0.4.2

- Adopt vlint 0.5.4 and DRIFT 0.19.0, and remove temporary heap buffers from terminal output and streaming resampling.

- **Tooling (`vlint.toml`):** enable `vlint 0.3.6` rules `mem-spawn-stack-addr-leak = "error"` (`vlang/v#35004`) and `mem-uninit-voidptr-hazard = "warn"` (76/76 rules).
- **CI (`v_deps`):** sync pinned dependency refs to v0.2.3 (storage), v0.4.2 (bench), v0.5.0 (inspect).

## 0.4.1
- Hardening fixes across `app`, `app.plugins`, `app.terminal`, `app.ecs`,
  `app.ui`, and `app.raster`:
  - `app`: retry `App.stop` with a fallback deadline context inside `App.run`
    when the caller context expires or cancels between `ctx.is_done()` and
    `App.stop`'s preflight check so started services are always stopped.
  - `app.plugins`: enforce canonical `EntryRule.scope_prefix` (rejecting
    `..`, `.`, `//`, control bytes, and backslashes), count `.unloading` and
    reserved slots toward `max_plugins`, and use two-phase slot reservation so
    rejected duplicate/capacity loads never consume `CapabilityRegistry` slots
    and `Host.mtx` is never held across `CapabilityRegistry` calls.
  - `app.terminal`: free vlib `MessageError.msg` on invalid `strconv.parse_int`
    CLI integer flags under `-gc none`, remove redundant message free before
    `errors.destroy_error` in `Cli.run`, and replace UTF-16 surrogates
    (`0xD800..0xDFFF`) with `?` in `append_utf8_cp` so screen diffs emit valid
    UTF-8.
  - `app.ecs`: enforce transitive DAG reachability (bit-packed `[]u64`) under
    `ConflictPolicy.reject_undeclared_conflict` so unordered write/read-write
    conflicts across different topological levels are rejected.
  - `app.ui`: harden `eval_spring_closed_form` with log-domain scaling and
    factored `expm1` overdamped evaluation to avoid cancellation, premature
    zero cutoffs, and intermediate overflows (failing closed on non-finite
    results), and normalize `oklab_to_oklch` hue strictly into `[0, 2*pi)`.
  - `app.raster`: stage `DamageTracker.plan_damage_into` into a preallocated
    `candidate_delta` buffer so undersized `dst` rejections leave prior pending
    plans and `dst` untouched, and validate all owned pools in
    `DamageTracker.is_valid()`.

## 0.4.0

- Submodule `app.raster` (`160700..160799`):
  - Preserve exact disjoint-rectangle `DamageTracker` unchanged and add opt-in
    dirty tile bitmap damage planner (`raster/tile_damage.v`):
    `TileDamagePolicy` (`.unset`, `.per_tile`, `.coalesce_strips`),
    `TileDamageConfig` (fail-closed validation and checked grid/pool overflow
    bounds), and `TileDamageTracker` (`new_tile_damage_tracker`,
    `plan_damage_into`, `plan_rects_into`, `commit_presented`, `invalidate`,
    `resize`, `destroy`).
  - Uses row-aligned `u64` tile bitsets over a `tile_size x tile_size` grid
    with exact horizontal/vertical strip coalescing, viewport clipping,
    exact `dirty_area` accounting, multi-backbuffer history (1..4), atomic
    `full_redraw` fallback preserving `dst`, zero steady-state allocations,
    and bit-exact multi-backbuffer rendering oracle tests
    (`raster/tile_damage_test.v`).
- Submodule `app.ecs` (`160400..160499`):
  - Add 256-bit 4-word `u64` shadow bitmask matching on SoA archetypes
    (`ecs/ecs.v`) and caller-owned compatible archetype query cache
    `CachedQuery` (`ecs/query_cache.v`: `new_cached_query`,
    `World.prepare_query`, `refresh`, `open`, `begin`, `is_iter_valid`,
    `next`, `destroy`).
  - Incrementally scans only newly created archetypes without mutating `&World`
    (safe for concurrent readers under TSan), tracks compatible archetypes
    including empty ones so despawn/refill cycles preserve 100% parity without
    relying on `archetype_count()`, enforces `structural_epoch` invalidation
    (`err_query_invalidated`) and cross-world rejection (`err_store_mismatch`),
    and keeps `QueryCursor` ownership completely independent.
- Submodule `app.media` (`160300..160399`):
  - Accelerate stateless `AudioBuffer.resample` and add caller-owned
    destination `AudioBuffer.resample_f32_into` / `resample_i16_into` using
    precomputed windowed-sinc polyphase FIR lookup tables (`media/resampler.v`),
    using exact rational phase tables when `target_rate / gcd(in_rate, target_rate)`
    fits the phase cap and DC-preserving 4-point cubic interpolated tables for
    high-denominator coprime ratios (for zero-table-rebuild reuse across calls,
    use `Resampler`).
  - Add reusable & block-continuous streaming `Resampler` (`ResamplerConfig`,
    `new_resampler`, `resample_buffer`, `resample_f32_into`,
    `resample_i16_into`, `required_process_samples`, `required_flush_samples`,
    `process_f32_into`, `process_i16_into`, `flush_f32_into`, `flush_i16_into`,
    `output_pts_samples`, `reset`, `destroy`) with exact rational phase and FIR
    history continuity across arbitrary chunk boundaries, verified against an
    independent direct trigonometric oracle on both `.pcm_f32` and `.pcm_i16`.
- DRIFT contracts & TSan CI coverage (8 contracts / 110 cases):
  - Extend `.drift/contracts/app-raster.toml` (+3 additive cases: 15 total),
    `.drift/contracts/app-ecs.toml` (+3 additive cases: 14 total), and
    `.drift/contracts/app-media.toml` (+3 additive cases: 14 total) with
    matching `-gc none` bridge proofs in `tools/drift/tests/`.
  - Add `ecs/query_cache_test.v` and `media/resampler_test.v` to `make tsan`
    for concurrent reader TSan verification.

## 0.3.0

- Submodule `app.documents` (`160500..160599`):
  - Add bounded, deterministic Myers $O(ND)$ sequence, line, token, and
    multi-page document diffing (`documents/diff.v`) with zero external
    dependencies beyond existing Phase-07 imports: `DiffOpKind`, `DiffConfig`
    (fail-closed zero validation and checked $2D+1$ / coordinate overflow
    bounds), `DiffOp`, owning `DiffScript` and `DiffSequence` with idempotent
    `destroy()` under `-gc none`, `diff_sequences`, `apply_diff_sequences`,
    `diff_lines`, `apply_diff_lines` (preserving exact LF, CRLF, and absent
    trailing newlines for lossless round-trips), `diff_tokens` (over
    `search.analyzer`), and `diff_document_lines`.
  - Enforce explicit `max_items`, `max_d`, and fixed-block parity-compressed
    triangular `max_trace_bytes` caps fail-closed with `err_limit_exceeded`
    (`160506`) without geometric doubling overgrowth, verify base sequence
    length and 64-bit FNV-1a digest on `apply_diff_*`, include
    `documents/diff_test.v` in `make tsan`, and add randomized Wagner–Fischer
    $O(NM)$ DP minimality and round-trip differential oracle laws
    (`documents/documents_laws_test.v`).
- Submodule `app.terminal` (`160200..160299`):
  - Add run-length encoding of ANSI SGR style changes (`fg`/`bg` delta SGR,
    initial `\x1b[0;38;5;...` clean-entry reset) and safe same-row cursor
    elision (strictly requiring width-1 printable ASCII on both sides of an
    elided boundary and `x + 1 < min(cfg.width, caps.width)`) exclusively on
    the `use_color == true` branch of `Screen.draw_diff_into`, emitting a
    single clean `\x1b[0m` reset at frame end while keeping the `NO_COLOR`
    (`y,x:c\n`) output path intact byte-for-byte.
  - Add an independent VT/ANSI terminal emulator differential oracle
    (`terminal/terminal_test.v`, `terminal/terminal_laws_test.v`) verifying
    cell-by-cell `(cluster, width, fg, bg)` parity across wide/combining
    graphemes, wide-to-narrow overwrites, last-column writes, and error
    atomicity under `max_frame_bytes` / undersized `dst`.
- DRIFT contracts, CI & release workflows (8 contracts / 101 cases):
  - Extend `.drift/contracts/app-documents.toml` (+4 additive cases: 15 total)
    and `.drift/contracts/app-terminal.toml` (+1 additive case: 12 total) with
    matching `-gc none` bridge proofs in `tools/drift/tests/`.
  - Update `v_deps` pins in `.github/workflows/ci.yml` and enable
    `attach_drift_evidence: true` in `.github/workflows/release.yml`.

## 0.2.0

- Enable CI ThreadSanitizer (`run_tsan: true`) and make `make tsan` fail closed
  if any required concurrent test file is missing (including `ui/ui_test.v`).
- Submodule `app.ui` (`160100..160199`):
  - Add zero-heap `PaintStyle` (4 independent corner radii, border, drop shadow,
    opacity, opt-in `has_style: false` default for zero drift), $O(N)$
    `LayoutWorkspace` + borrowed `RenderFrameView` (`View.compute_layout_into`,
    `View.render_into`) with zero steady-state allocations, zero-alloc
    `Window.poll_event_into`, optional `WindowAdapterRef.present_damaged_fn`
    with transparent fallback, hierarchical `FocusManager` with nested
    `ModalFocusTrap` on `A11yRole.dialog`, and dedicated `ImePreedit` UTF-8
    composition buffer (`ui/ime.v`).
  - Add pure closed-form damped spring math (`SpringParams`, presets,
    `eval_spring_closed_form`), safeguarded Newton+bisection `eval_cubic_bezier`,
    explicit `rubber_band_offset` (`ui/motion_math.v`), separate 256-entry
    `srgb_u8_to_linear` decode LUT + piecewise `linear_to_srgb_u8`, OKLab/OKLCH
    conversions, `lerp_rgba_premul_oklab` (CSS Color 4 zero dark fringe),
    `premul_over_rgba8`, and opaque-gated WCAG 2.1 contrast helpers (`ui/color.v`,
    explicit `+math` allowlist delta).
- New Layer-2 submodule `app.raster` (`160700..160799`, `app.raster -> app.ui`):
  - Add 100% Pure-V RGBA8 software SDF rasterizer (`Surface`,
    `SoftwareRasterizer` with 4-corner rounded box SDF, anti-aliased borders,
    drop shadows, rectangular clip stack, pixel-exact 9-slice interior fast
    path, and pairwise-disjoint multi-rect damage rendering) and headless
    `SoftwareWindowAdapter` implementing `ui.WindowAdapterRef` while keeping
    `app.ui` free of built-in backends (`has_builtin_native_backend() == false`).
  - Add zero-alloc multi-backbuffer `DamageTracker` (`raster/damage.v`) with
    configurable `full_redraw_area_permille` (1..1000), explicit
    `max_split_rects` ceiling against $\Theta(n^2)$ split explosion, separated
    `commit_presented()` / `invalidate()`, randomized multi-backbuffer
    bit-exact pixel oracle tests, and reproducible 1080p A/B benchmark in
    `tools/bench/raster_damage_bench.v`.
- DRIFT contracts & proof tests (8 contracts / 96 cases):
  - Add `.drift/contracts/app-raster.toml` (12 cases) and
    `tools/drift/tests/app_raster_drift_test.v` covering `Surface`,
    `SoftwareRasterizer` SDF/9-slice/clip/damage, `SoftwareWindowAdapter`, and
    `DamageTracker`.
  - Extend `.drift/contracts/app-ui.toml` (+7 additive cases, preserving all 11
    existing approved cases) and `tools/drift/tests/app_ui_drift_test.v` for
    `PaintStyle`, `LayoutWorkspace`/`RenderFrameView`/`render_into`,
    `Window.poll_event_into`, `ModalFocusTrap`, `ImePreedit`, `motion_math`,
    and `color`/OKLab/WCAG.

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

# Mathematical Laws & Independent Oracles — `radoxv/app`

Every module pairs unit, boundary, and negative tests with law and model-based
suites (`*_laws_test.v`) driven by pinned deterministic seeds and independent
reference oracles that never share production predicates.

## 1. `app` (Root)

- **Forward-Init / Reverse-Stop Symmetry:** for any sequence of `N` registered
  services, successful `start()` invokes `init` (`0..N-1`) then `start`
  (`0..N-1`), and `stop()` invokes `stop` in exact reverse order `N-1..0` with
  a shutdown deadline clamped to `shutdown_timeout_ms`.
- **Partial-Init / Partial-Start Rollback Completeness:** if service `k` fails
  during `init`, services `k-1..0` receive `stop` in exact reverse order; if
  service `k` fails during `start`, every already-initialized service (`N-1..0`)
  receives `stop` in exact reverse order so zero init-acquired resources leak.
- **Liveness vs Readiness Separation:** outside `.running`, `.readiness` always
  reports `.unhealthy` even when `.liveness` reports `.healthy`.

## 2. `app.ui`

- **Pure Reducer Determinism & Effect Separation:** replaying the same initial
  state and `UiEvent` sequence through `ModelUpdateFn` yields identical final
  state, revision, and emitted `state.Effect` list with 0 external I/O.
- **Layout Containment & Determinism:** `View.compute_layout(vp)` produces
  identical `Rect`s across repeated invocations, and every non-overflowing child
  rect lies within its parent's inner padded bounds.
- **Focus Traversal Bijection:** stepping `focus_next` `K` times across `K`
  enabled focusable nodes visits every enabled focusable node exactly once in
  `(tab_index, insertion_order)` order, skips all disabled/non-focusable nodes,
  and wraps back to the first; `focus_prev` is the exact inverse.
- **Thread Affinity Soundness:** any call whose `thread_id_fn()` differs from
  construction-time `ui_thread_id` fails atomically with `err_thread_affinity`.

## 3. `app.terminal`

- **Stdout / Stderr Strict Disjointness:** usage errors (`unknown_command`,
  `unknown_flag`, `missing_flag_value`) always emit diagnostics exclusively to
  `stderr` with `stdout.len == 0` and `exit_code == exit_usage (2)`.
- **Display Width Additivity & Bound:** for ASCII strings, `display_width(s) == s.len`;
  for CJK wide characters, each codepoint adds `2`; combining marks add `0`;
  every rendered `Table` line satisfies `display_width(line) <= width`.
- **Screen Diff Idempotence, ANSI RLE Equivalence & Zero-Color Guarantee:**
  calling `draw_diff_into` twice without mutating the back buffer emits `0`
  bytes on the second call; under `NO_COLOR` or `.non_tty` or `.json_machine`,
  emitted bytes stay `y,x:c\n` and never contain `\x1b[`; when color is
  enabled, decoding the RLE ANSI stream on an independent VT/ANSI emulator
  reproduces the exact cell-by-cell `(cluster, width, fg, bg)` grid of the
  uncompressed emitter and ends with SGR reset (`\x1b[0m`).
- **Progress Silence & Rate-Limit Law:** under `.json_machine` or `.non_tty`,
  `Progress.update_into` emits `0` bytes for all values; in interactive human
  mode, updates separated by `< min_interval_ns` (except completion) emit `0`
  bytes.

## 4. `app.media`

- **Stride & Buffer Size Conservation:** for every valid `FrameSpec`,
  `frame.byte_len() == expected_plane_bytes(spec)` computed by an independent
  widened `u64` formula, and `Frame.copy_into` leaves `dst` untouched if
  `dst.len < frame.byte_len()`.
- **Resampling DC Preservation, Polyphase Parity & Streaming Continuity Law:**
  resampling a constant-amplitude (DC) `AudioBuffer` from `r_in` to `r_out`
  preserves output frame count `ceil(n * r_out / r_in)` and matches the DC
  constant within tolerance on all samples; precomputed polyphase tables match
  an independent direct trigonometric windowed-sinc oracle within `<= 1e-6` on
  `.pcm_f32` (machine precision on exact rational ratios) and `<= 1` LSB (`0`
  on exact rational ratios) on `.pcm_i16`; streaming `Resampler` produces
  bit-identical output across arbitrary chunk splits
  (`process(X_1)||...||process(X_k)||flush() == process(X)||flush()`) with
  monotonic `output_pts_samples`; any `NaN`/`Inf` input fails closed under
  `.reject`.
- **Monotonic PTS & Explicit Flush Law:** `Encoder.write` accepts any strictly
  increasing PTS sequence and rejects `pts <= last_pts` atomically; `close()`
  before `flush()` fails with `err_not_flushed` when `require_explicit_flush`
  is set.
- **Codec License Allowlist Law:** adapters whose `CodecLicenseClass` is absent
  from `CodecPolicy.allowed_licenses` always fail `open_*` with
  `err_license_denied`.

## 5. `app.ecs`

- **SlotMap Model Equivalence:** across seeded randomized sequences of `spawn`,
  `despawn`, `set_component`, and `remove_component`, live entity sets and
  component byte payloads match an independent dense map reference oracle.
- **Generational Stale-Handle & Cross-World Isolation:** a despawned `Entity`
  never resolves to a newly spawned entity occupying the same slot index; an
  `Entity` or `ComponentId` from World A always fails on World B with
  `err_store_mismatch`.
- **Query Invalidation & Exact Archetype Match (Direct & Cached):**
  `QueryCursor` and `CachedQuery` (`begin`/`next` and `open`) return the exact
  identical entity sequence and order for entities whose component mask
  contains all `with_components` and none of `without_components`, including
  across empty-to-non-empty archetype refills without `archetype_count()`
  changes; any structural world mutation invalidates active queries immediately
  with `err_query_invalidated`.
- **Schedule Acyclicity & Conflict Separation:** every compiled `SchedulePlan`
  obeys every `after` edge (`stage(pred) < stage(succ)`), places no two
  write-conflicting systems in the same stage, and rejects cyclic graphs with
  `err_cycle_detected`.

## 6. `app.documents`

- **Input Bound & Zero-Overflow Law:** any byte slice or file exceeding
  `max_input_bytes` fails closed with `err_limit_exceeded` before full parsing.
- **Chunker Coverage, Progress, Overlap & UTF-8 Boundary Laws:** for any valid
  non-empty UTF-8 string and `0 <= overlap < window_size`:
  1. Every chunk `[byte_start, byte_end)` falls on valid UTF-8 grapheme/char
     boundaries.
  2. `chunks[0].unit_start == 0` and `chunks.last().unit_end == total_units`.
  3. For all `k > 0`: `chunks[k].unit_start == chunks[k-1].unit_end - overlap`
     and `chunks[k].unit_end > chunks[k-1].unit_end`.
- **Coordinate Space Validity:** every extracted `TextSpanView` satisfies
  `0 <= x`, `0 <= y`, `x + width <= page_width`, and `y + height <= page_height`
  under exact rounding-safe floating-point subtraction.
- **Myers $O(ND)$ Minimality, Monotonicity & Lossless Round-Trip:** across
  seeded randomized sequence and line-text pairs (including CRLF, absent/present
  trailing newlines, empty tokens, and repetitions), `DiffScript.distance()`
  equals an independent Wagner–Fischer $O(NM)$ DP oracle, all `DiffOp` spans
  are strictly contiguous, monotonic, and coalesced, and
  `apply_diff_sequences` / `apply_diff_lines` reproduce the target identically.

## 7. `app.plugins`

- **Untrusted Isolation Invariant:** loading a `.untrusted_sandboxed` manifest
  through `load_trusted_native` or without a capable `security.sandbox`
  provider always fails closed; `uses_dlopen_as_sandbox() == false`; an
  `.os_enforced_required` host rejects any provider with
  `enforces_os_isolation == false`.
- **Version, ABI & Digest Binding:** incompatible `SemVer`, incompatible
  `AbiVersion` (major mismatch, minor downgrade, or layout hash mismatch), or a
  single-bit artifact mutation (`err_digest_mismatch`, `.corrupt`) always fails
  load atomically.
- **Per-Call EntryRule Capability & Cascading Unload Revocation:** every
  `Host.call` checks `EntryRule` allowlist, `scope_prefix`, and live
  `CapabilityRegistry.check` before invoking the provider (0 provider calls on
  denial); once `Host.unload` passes pre-checks, `orphan_callbacks == 0`, the
  capability token is permanently revoked, and every subsequent `call` fails
  with `err_plugin_unloaded`.

## 8. `app.raster`

- **Disjoint Multi-Rect & Tile-Bitmap Conservative Superset Law:** for any
  multi-backbuffer sequence (`buffer_age` in `1..history_depth`), both exact
  `DamageTracker` and opt-in `TileDamageTracker` emit strictly pairwise-disjoint,
  viewport-clipped rectangles whose union conservatively covers every dirty
  pixel in $\bigcup_{j=0}^{\text{age}-1} D_{t-j}$, with exact `dirty_area`
  conservation (`sum(rect_area) == summary.dirty_area`), untouched `dst` on
  `full_redraw` fallback or undersized-destination error, and bit-exact
  framebuffer equality against unconditional full redraws.

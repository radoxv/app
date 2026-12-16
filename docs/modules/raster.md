# Module `app.raster` — Pure-V RGBA8 Software SDF Rasterizer & Window Adapter

- **Layer:** 2 (`app.raster -> app.ui`)
- **Error Code Range:** `160700..160799`
- **DRIFT Contract:** [`.drift/contracts/app-raster.toml`](../../.drift/contracts/app-raster.toml)
- **Runtime Imports:** `app.ui`, `base.context as bctx`, `base.errors`, `math`, `memory`

## Purpose

Provides a 100% Pure-V RGBA8 software SDF rasterizer (`Surface`,
`SoftwareRasterizer`) and headless `SoftwareWindowAdapter` implementing
`app.ui.WindowAdapterRef` (`present_fn` and `present_damaged_fn`) without adding
any built-in backend to `app.ui` (`Window.has_builtin_native_backend() == false`
remains strictly unchanged).

## Error Codes

| Constant | Code | Category | Meaning |
| --- | --- | --- | --- |
| `err_invalid_config` | `160701` | `invalid_input` | Zero/negative dimensions, clip depth, damage limit, or thread ID |
| `err_uninitialized` | `160702` | `invalid_input` | Zero-value or destroyed `Surface`/`SoftwareRasterizer`/`SoftwareWindowAdapter` |
| `err_invalid_input` | `160703` | `invalid_input` | Invalid rect, pixel OOB, unset command, or invalid style |
| `err_limit_exceeded` | `160704` | `limit_exceeded` | Allocation failure, undersized copy buffer, or full event queue |
| `err_overflow` | `160705` | `limit_exceeded` | Checked `width * height` or byte-size multiplication overflow |
| `err_clip_stack_underflow` | `160706` | `invalid_input` | `clip_pop()` called on an empty clip stack |
| `err_clip_stack_overflow` | `160707` | `limit_exceeded` | `clip_push()` exceeded configured `max_clip_depth` |
| `err_damage_invalid` | `160708` | `invalid_input` | Invalid damage tracking or split configuration |
| `err_closed` | `160709` | `closed` | `SoftwareWindowAdapter` already closed |

## Public API Summary

- Framebuffer (`raster/surface.v`): `Surface` (`new_surface`, `is_valid`, `width`, `height`, `pixel_count`, `pixels_view`, `pixel_at`, `set_pixel`, `clear`, `clear_rect`, `copy_rgba8_into`, `destroy`)
- Software SDF rasterizer (`raster/raster.v`):
  - `RasterConfig` (`validate`), `DisjointRectStatus`, `ClampedRectsResult`, `RenderPassReport`
  - Pure SDF helpers: `smoothstep`, `box_distance`, `clamp_disjoint_rects`
  - `SoftwareRasterizer` (`new_software_rasterizer`, `is_valid`, `config`, `clip_push`, `clip_pop`, `clip_depth`, `current_clip`, `rasterize_box`, `render_frame`, `render_frame_damaged`, `render_list`, `destroy`)
- Headless window adapter (`raster/adapter.v`): `SoftwareAdapterConfig` (`validate`), `SoftwareWindowAdapter` (`new_software_window_adapter`, `adapter_ref`, `push_event`, `surface`, `presented_frames`, `damaged_frames`, `last_report`, `set_thread_id`, `destroy`)
- Zero-alloc multi-rect damage planner (`raster/damage.v`): `DamageConfig` (`validate`, explicit `history_depth` 1..4, `max_raw_rects`, `max_split_rects`, `max_output_rects`, `full_redraw_area_permille` 1..1000), `PaintBounds` (`validate`, `paint_style_digest`, `paint_bounds_from_cmd`, `visual_bounds_in_viewport`), `DamageFrameContext`, `DamageSummary`, `DamageTracker` (`new_damage_tracker`, `plan_damage_into`, `commit_presented`, `invalidate`, `resize`, `committed_count`, `destroy`)
- Opt-in dirty tile bitmap damage planner (`raster/tile_damage.v`): `TileDamagePolicy` (`.unset`, `.per_tile`, `.coalesce_strips`), `TileDamageConfig` (`validate`, explicit `tile_size` 1..1024, `history_depth` 1..4, `max_output_rects`, `full_redraw_area_permille` 1..1000, non-unset `policy`), `TileDamageTracker` (`new_tile_damage_tracker`, `is_valid`, `config`, `tile_cols`, `tile_rows`, `committed_count`, `plan_damage_into`, `plan_rects_into`, `commit_presented`, `invalidate`, `resize`, `destroy`)

## Honest Scope Boundaries & Ownership (`-gc none`)

- **Out of scope for this RGBA8 subset:** `DrawCmdKind.draw_text` (font
  rasterizer), glyph/image atlas UV sampling, multi-stop gradients, and
  scRGB/HDR pipelines. `.draw_text` commands are cleanly skipped without error.
- **9-slice fast path equivalence:** for opaque boxes (`opacity_u8 == 255`,
  `fill_rgba` alpha `255`), the interior row-span fast path is pixel-exact
  identical to naive per-pixel SDF evaluation.
- **Disjoint damage safety:** `render_frame_damaged` validates and clamps
  `dirty` rects to `[0, width) x [0, height)` and verifies strict pairwise
  disjointness; overlapping/invalid rects or non-opaque clear colors fall back
  atomically to a full redraw. `DamageTracker` (exact disjoint rectangle
  splitting) remains unchanged; `TileDamageTracker` is opt-in and trades
  tile-boundary overdraw for $O(\text{dirty\_rects} + \text{tile\_words})$
  planning with exact conservative superset coverage, viewport clipping, and
  strictly pairwise-disjoint output strips.
- **Manual memory (`-gc none`):** `Surface`, `SoftwareRasterizer`,
  `SoftwareWindowAdapter`, `DamageTracker`, and `TileDamageTracker` are
  single-owner types with idempotent `destroy()` and zero steady-state
  allocations per rendered frame.

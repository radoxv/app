# Module `app.ui` — Pure-Reducer UI Model, Deterministic Layout & Accessibility

- **V6 Surface:** `ui` (P2)
- **Error Code Range:** `160100..160199`
- **DRIFT Contract:** [`.drift/contracts/app-ui.toml`](../../.drift/contracts/app-ui.toml)
- **Runtime Imports:** `app`, `base.context as bctx`, `base.errors`, `codec.text`, `math`, `memory`, `state`, `sync`

## Purpose

Separates pure `state`-backed UI state transitions and declarative effects from
deterministic row/column layout, immediate/retained render command generation,
keyboard focus traversal, WCAG accessibility validation, and UI-thread-affinity
window adapter dispatch.

## Error Codes

| Constant | Code | Category | Meaning |
| --- | --- | --- | --- |
| `err_invalid_config` | `160101` | `invalid_input` | `.unset` policy/mode or non-positive config bounds |
| `err_uninitialized` | `160102` | `invalid_input` | Zero-value or destroyed `View`/`FocusManager`/`Window` |
| `err_invalid_input` | `160103` | `invalid_input` | Invalid `Rect`, UTF-8, `UiEvent`, or missing parent |
| `err_thread_affinity` | `160104` | `conflict` | `Window` invoked from a thread other than its construction UI thread |
| `err_not_found` | `160105` | `not_found` | Node ID not present in tree |
| `err_duplicate_node` | `160106` | `conflict` | Duplicate `NodeSpec.id` |
| `err_limit_exceeded` | `160107` | `limit_exceeded` | Node or text count exceeds configured ceiling |
| `err_adapter_unavailable` | `160108` | `unavailable` | Missing or incomplete `WindowAdapterRef` |
| `err_layout_overflow` | `160109` | `limit_exceeded` | Checked integer layout arithmetic overflowed `i32` or invalid negative inner box |
| `err_accessibility_invalid` | `160110` | `invalid_input` | Interactive `A11yRole` (`.button`, `.input`, `.checkbox`) missing accessible label or `.unset` role |
| `err_closed` | `160111` | `closed` | `Window` already closed |
| `err_canceled` | `160112` | `canceled` | Context canceled during `Window.poll_event` |

## Public API Summary

- Enums (`.unset` first): `EventKind` (including `.scroll_wheel`, `.ime_preedit`, `.ime_commit`), `LayoutDirection`, `SizeMode`, `AlignMode`, `RenderMode`, `A11yRole` (including `.dialog`), `DrawCmdKind`, `ImeState`
- Geometry, style & accessibility: `Rect` (`validate() !`, `contains_rect(Rect) bool`), `SizeConstraint` (`validate() !`), `PaintStyle` (`validate() !`, zero-heap RGBA8 style with `has_style: false` default), `A11yProps` (`validate() !`), `NodeSpec` (`validate() !`)
- **Pure model reducer:** `ModelUpdateFn[S]` taking `mut effects state.EffectCollector`, `apply_model_update[S](current S, rev state.Revision, event state.Event[UiEvent], cfg state.TransitionConfig, update_fn ModelUpdateFn[S], invariant state.InvariantFn[S], user_data voidptr) !state.Transition[S]`
- Layout & rendering:
  - `ViewConfig` (`validate() !`), `View` (`new_view`, `add_node`, `node_count`, `revision`, `compute_layout`, `compute_layout_into`, `render`, `render_into`, `retained_hits`, `destroy`)
  - `LayoutResult` (`len`, `rect_of`, `destroy`)
  - `LayoutWorkspace` (`new_layout_workspace`, `max_nodes`, `node_count`, `rect_at`, `destroy`) for $O(N)$ zero-alloc steady-state layout and borrowed `RenderFrameView` (`len`, `at`, `commands_view`)
  - `DrawCmdView` (borrowed view with `PaintStyle`), `RenderList` (`len`, `at(index) !DrawCmdView`, `revision`, `destroy`)
- Focus traversal & modal traps: `FocusManager` (`new_focus_manager(v &View) !FocusManager`, `focused_id() ?u32`, `focus_next() ?u32`, `focus_prev() ?u32`, `set_focus(id u32) !`, `push_modal_trap(dialog_node_id u32) !`, `pop_modal_trap() !`, `modal_trap_depth() int`, `active_modal_trap() ?ModalFocusTrap`, `destroy`)
- Dedicated IME composition buffer: `ImePreedit` (`new_ime_preedit`, `begin`, `update`, `commit_into`, `cancel`, `view`, `state`, `destroy`) and `ImePreeditView`
- Pure motion math (`ui/motion_math.v`): `SpringParams` (presets `preset_spring_snappy`, `preset_spring_bouncy`, `preset_spring_smooth`, `preset_spring_gentle`, `validate`, `dynamics`), `SpringSample`, `eval_spring_closed_form`, `eval_cubic_bezier`, `rubber_band_offset`
- Pure color & WCAG contrast math (`ui/color.v`): `srgb_u8_to_linear` (256-entry exact decode LUT), `linear_to_srgb_u8` (piecewise IEC 61966-2-1 encoding), `LinearRgb`, `Oklab`, `Oklch`, `linear_srgb_to_oklab`, `oklab_to_linear_srgb`, `oklab_to_oklch`, `oklch_to_oklab`, `lerp_rgba_premul_oklab`, `premul_over_rgba8`, `wcag_contrast_ratio`, `meets_wcag_contrast`, constants `wcag_aa_normal` (`4.5`), `wcag_aaa_normal` (`7.0`), `wcag_aa_large` (`3.0`)
- Window adapter boundary: `WindowAdapterRef` (`validate() !`, optional `present_damaged_fn`), `WindowConfig` (`validate() !`), `Window` (`open_window`, `has_builtin_native_backend() bool` always `false`, `supports_damaged_present() bool`, `ui_thread_id() u64`, `health_status() app.HealthStatus`, `poll_event`, `poll_event_into`, `present`, `present_damaged`, `close`, `destroy`)

## Ownership, Concurrency & Honest Boundaries

- Native OS windowing, GPU rendering, and platform screen-reader bridges (e.g.
  `vlang/gui`, `gg`, Win32/Cocoa/AT-SPI) live behind `WindowAdapterRef`;
  `Window.has_builtin_native_backend()` returns `false`.
- `Window` captures `thread_id_fn(self)` at creation and enforces strict UI
  thread affinity on every operation.
- Text content measurement uses `codec.text.TextView.graphemes()` with fixed
  caller-supplied glyph cell dimensions (not HarfBuzz shaping).

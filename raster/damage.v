// Zero-allocation multi-rect DamageTracker for app.raster with bounded disjoint
// rectangle splitting, configurable area-permille full-redraw policy, explicit
// multi-backbuffer history ring (1..4), and separated commit_presented()/invalidate().
module raster

import app.ui
import base.errors
import memory

// DamageConfig configures a bounded zero-alloc DamageTracker. Zero value fails closed.
pub struct DamageConfig {
pub:
	viewport                  ui.Rect
	history_depth             int
	max_raw_rects             int
	max_split_rects           int
	max_output_rects          int
	full_redraw_area_permille u16
}

// validate enforces positive viewport, history_depth in 1..4, ordered pool limits,
// and explicit full_redraw_area_permille in 1..1000 (zero hidden magic constants).
pub fn (c DamageConfig) validate() ! {
	c.viewport.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid damage viewport')
	}
	if c.viewport.width <= 0 || c.viewport.height <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'damage viewport must be positive')
	}
	if c.history_depth < 1 || c.history_depth > 4 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'damage history_depth must be in 1..4')
	}
	if c.max_raw_rects <= 0 || c.max_split_rects <= 0 || c.max_output_rects <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'damage rect limits must be positive')
	}
	if c.max_output_rects > c.max_split_rects {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_output_rects cannot exceed max_split_rects')
	}
	if c.full_redraw_area_permille < 1 || c.full_redraw_area_permille > 1000 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'full_redraw_area_permille must be in 1..1000')
	}
	hist_total := memory.checked_mul_u64(u64(c.history_depth), u64(c.max_raw_rects)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'damage history capacity overflow')
	}
	work_total := memory.checked_mul_u64(u64(c.max_split_rects), 4) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'damage split queue capacity overflow')
	}
	if hist_total > u64(max_int) || work_total > u64(max_int) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'damage pool capacity exceeds max_int')
	}
}

// PaintBounds captures the conservative visual footprint and identity metadata of one painted node.
pub struct PaintBounds {
pub:
	rect         ui.Rect
	clip         ui.Rect
	border_px    i32
	shadow_blur  i32
	shadow_off_x i32
	shadow_off_y i32
	style_digest u64
	resource_gen u64
	order_key    u32
}

// validate rejects invalid rectangles or negative border/shadow blur dimensions.
pub fn (p PaintBounds) validate() ! {
	p.rect.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_damage_invalid, .invalid_input, 'invalid paint bounds rect')
	}
	p.clip.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_damage_invalid, .invalid_input, 'invalid paint bounds clip')
	}
	if p.border_px < 0 || p.shadow_blur < 0 {
		return errors.new_literal(err_damage_invalid, .invalid_input, 'paint bounds border_px and shadow_blur must be non-negative')
	}
}

// DamageFrameContext supplies explicit per-frame backbuffer and target validity metadata.
pub struct DamageFrameContext {
pub:
	buffer_age   int
	target_valid bool
	clear_opaque bool
	revision     u64
}

// DamageSummary reports the outcome of plan_damage_into without embedding fixed arrays in !R.
pub struct DamageSummary {
pub:
	full_redraw bool
	empty       bool
	rect_count  int
	dirty_area  u64
	revision    u64
}

fn fnv1a_mix_u64(h u64, v u64) u64 {
	mut acc := h
	for shift := u64(0); shift < 64; shift += 8 {
		acc ^= (v >> shift) & 0xff
		acc *= u64(1099511628211)
	}
	return acc
}

// paint_style_digest computes a deterministic 64-bit FNV-1a digest over all fields of PaintStyle.
pub fn paint_style_digest(s ui.PaintStyle) u64 {
	mut h := u64(14695981039346656037)
	h = fnv1a_mix_u64(h, u64(s.fill_rgba))
	h = fnv1a_mix_u64(h, u64(s.border_rgba))
	h = fnv1a_mix_u64(h, u64(u32(s.border_width_px)))
	radii := (u64(s.radius_tl) << 48) | (u64(s.radius_tr) << 32) | (u64(s.radius_br) << 16) | u64(s.radius_bl)
	h = fnv1a_mix_u64(h, radii)
	h = fnv1a_mix_u64(h, u64(s.shadow_rgba))
	h = fnv1a_mix_u64(h, u64(u32(s.shadow_blur_px)))
	sh_off := (u64(u32(s.shadow_off_x_px)) << 32) | u64(u32(s.shadow_off_y_px))
	h = fnv1a_mix_u64(h, sh_off)
	flags := (u64(s.opacity_u8) << 1) | if s.has_style { u64(1) } else { u64(0) }
	h = fnv1a_mix_u64(h, flags)
	return h
}

// paint_bounds_from_cmd constructs PaintBounds from a DrawCmdView with explicit clip, resource_gen, and order_key.
pub fn paint_bounds_from_cmd(cmd ui.DrawCmdView, clip ui.Rect, resource_gen u64, order_key u32) PaintBounds {
	return PaintBounds{
		rect:         cmd.rect
		clip:         clip
		border_px:    if cmd.style.has_style { cmd.style.border_width_px } else { i32(0) }
		shadow_blur:  if cmd.style.has_style { cmd.style.shadow_blur_px } else { i32(0) }
		shadow_off_x: if cmd.style.has_style { cmd.style.shadow_off_x_px } else { i32(0) }
		shadow_off_y: if cmd.style.has_style { cmd.style.shadow_off_y_px } else { i32(0) }
		style_digest: paint_style_digest(cmd.style)
		resource_gen: resource_gen
		order_key:    order_key
	}
}

// visual_bounds_in_viewport computes the conservative integer pixel bounding box of item
// clipped to item.clip (when non-empty) and viewport, or none if empty/outside viewport.
pub fn visual_bounds_in_viewport(item PaintBounds, viewport ui.Rect) ?ui.Rect {
	if viewport.width <= 0 || viewport.height <= 0 || item.rect.width <= 0 || item.rect.height <= 0 {
		return none
	}
	rw := if item.rect.width > 1 { i64(item.rect.width) } else { i64(1) }
	rh := if item.rect.height > 1 { i64(item.rect.height) } else { i64(1) }
	mut x0 := i64(item.rect.x) - 1
	mut y0 := i64(item.rect.y) - 1
	mut x1 := i64(item.rect.x) + rw + 1
	mut y1 := i64(item.rect.y) + rh + 1
	if item.shadow_blur > 0 {
		sb := i64(item.shadow_blur)
		ox := i64(item.shadow_off_x)
		oy := i64(item.shadow_off_y)
		sx0 := i64(item.rect.x) + ox - sb - 1
		sy0 := i64(item.rect.y) + oy - sb - 1
		sx1 := i64(item.rect.x) + rw + ox + sb + 1
		sy1 := i64(item.rect.y) + rh + oy + sb + 1
		if sx0 < x0 {
			x0 = sx0
		}
		if sy0 < y0 {
			y0 = sy0
		}
		if sx1 > x1 {
			x1 = sx1
		}
		if sy1 > y1 {
			y1 = sy1
		}
	}
	if item.clip.width > 0 && item.clip.height > 0 {
		cx0 := i64(item.clip.x) - 1
		cy0 := i64(item.clip.y) - 1
		cx1 := i64(item.clip.x) + i64(item.clip.width) + 1
		cy1 := i64(item.clip.y) + i64(item.clip.height) + 1
		if cx0 > x0 {
			x0 = cx0
		}
		if cy0 > y0 {
			y0 = cy0
		}
		if cx1 < x1 {
			x1 = cx1
		}
		if cy1 < y1 {
			y1 = cy1
		}
	}
	vx0 := i64(viewport.x)
	vy0 := i64(viewport.y)
	vx1 := vx0 + i64(viewport.width)
	vy1 := vy0 + i64(viewport.height)
	if x0 < vx0 {
		x0 = vx0
	}
	if y0 < vy0 {
		y0 = vy0
	}
	if x1 > vx1 {
		x1 = vx1
	}
	if y1 > vy1 {
		y1 = vy1
	}
	if x1 <= x0 || y1 <= y0 {
		return none
	}
	return ui.Rect{
		x:      i32(x0)
		y:      i32(y0)
		width:  i32(x1 - x0)
		height: i32(y1 - y0)
	}
}

fn paint_bounds_differs(a PaintBounds, b PaintBounds) bool {
	return a.rect != b.rect || a.clip != b.clip || a.border_px != b.border_px
		|| a.shadow_blur != b.shadow_blur || a.shadow_off_x != b.shadow_off_x
		|| a.shadow_off_y != b.shadow_off_y || a.style_digest != b.style_digest
		|| a.resource_gen != b.resource_gen || a.order_key != b.order_key
}

fn rect_area_u64(r ui.Rect) u64 {
	if r.width <= 0 || r.height <= 0 {
		return 0
	}
	return u64(r.width) * u64(r.height)
}

fn rects_overlap_half_open(a ui.Rect, b ui.Rect) bool {
	ax0 := i64(a.x)
	ay0 := i64(a.y)
	ax1 := ax0 + i64(a.width)
	ay1 := ay0 + i64(a.height)
	bx0 := i64(b.x)
	by0 := i64(b.y)
	bx1 := bx0 + i64(b.width)
	by1 := by0 + i64(b.height)
	return ax0 < bx1 && bx0 < ax1 && ay0 < by1 && by0 < ay1
}

fn rect_union_bounds(a ui.Rect, b ui.Rect) ui.Rect {
	ax0 := i64(a.x)
	ay0 := i64(a.y)
	ax1 := ax0 + i64(a.width)
	ay1 := ay0 + i64(a.height)
	bx0 := i64(b.x)
	by0 := i64(b.y)
	bx1 := bx0 + i64(b.width)
	by1 := by0 + i64(b.height)
	ux0 := if ax0 < bx0 { ax0 } else { bx0 }
	uy0 := if ay0 < by0 { ay0 } else { by0 }
	ux1 := if ax1 > bx1 { ax1 } else { bx1 }
	uy1 := if ay1 > by1 { ay1 } else { by1 }
	return ui.Rect{
		x:      i32(ux0)
		y:      i32(uy0)
		width:  i32(ux1 - ux0)
		height: i32(uy1 - uy0)
	}
}

fn rects_exact_adjacent_ui(a ui.Rect, b ui.Rect) bool {
	ax0 := i64(a.x)
	ay0 := i64(a.y)
	ax1 := ax0 + i64(a.width)
	ay1 := ay0 + i64(a.height)
	bx0 := i64(b.x)
	by0 := i64(b.y)
	bx1 := bx0 + i64(b.width)
	by1 := by0 + i64(b.height)
	return (ay0 == by0 && ay1 == by1 && (ax1 == bx0 || bx1 == ax0))
		|| (ax0 == bx0 && ax1 == bx1 && (ay1 == by0 || by1 == ay0))
}

fn rect_before_ui(a ui.Rect, b ui.Rect) bool {
	if a.y != b.y {
		return a.y < b.y
	}
	if a.x != b.x {
		return a.x < b.x
	}
	if a.height != b.height {
		return a.height < b.height
	}
	return a.width < b.width
}

fn exceeds_area_permille(dirty_area u64, viewport ui.Rect, permille u16) bool {
	vp_area := u64(viewport.width) * u64(viewport.height)
	if vp_area == 0 {
		return true
	}
	pm := u64(permille)
	q := vp_area / 1000
	rem := vp_area % 1000
	threshold := q * pm + (rem * pm + 999) / 1000
	return dirty_area >= threshold
}

// DamageTracker plans pairwise-disjoint multi-rect screen damage across double/triple/quad
// backbuffers using strictly preallocated pools (0 steady-state allocations).
// Single owner; call commit_presented() only after a successful present and invalidate()
// on resize, device-lost, or failed present. Call destroy() idempotently under -gc none.
pub struct DamageTracker {
mut:
	cfg                DamageConfig
	history_rects      memory.Buffer[ui.Rect]
	history_counts     memory.Buffer[int]
	history_full       memory.Buffer[bool]
	head               int
	committed_frames   u64
	invalidated        bool
	pending_delta      memory.Buffer[ui.Rect]
	candidate_delta    memory.Buffer[ui.Rect]
	pending_delta_len  int
	pending_delta_full bool
	pending_revision   u64
	has_pending        bool
	split_pool         memory.Buffer[ui.Rect]
	work_queue         memory.Buffer[ui.Rect]
	initialized        bool
}

// new_damage_tracker allocates all history ring and disjoint-split scratch pools upfront.
pub fn new_damage_tracker(cfg DamageConfig) !DamageTracker {
	cfg.validate()!
	hist_total := cfg.history_depth * cfg.max_raw_rects
	work_total := cfg.max_split_rects * 4

	mut history_rects := memory.buffer[ui.Rect](hist_total) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'damage history_rects allocation failed')
	}
	mut history_counts := memory.buffer[int](cfg.history_depth) or {
		errors.destroy_error(err)
		history_rects.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'damage history_counts allocation failed')
	}
	mut history_full := memory.buffer[bool](cfg.history_depth) or {
		errors.destroy_error(err)
		history_counts.destroy()
		history_rects.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'damage history_full allocation failed')
	}
	history_full.fill(true) or {
		errors.destroy_error(err)
		history_full.destroy()
		history_counts.destroy()
		history_rects.destroy()
		return errors.new_literal(err_damage_invalid, .invalid_input, 'damage history_full init failed')
	}
	mut pending_delta := memory.buffer[ui.Rect](cfg.max_raw_rects) or {
		errors.destroy_error(err)
		history_full.destroy()
		history_counts.destroy()
		history_rects.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'damage pending_delta allocation failed')
	}
	mut candidate_delta := memory.buffer[ui.Rect](cfg.max_raw_rects) or {
		errors.destroy_error(err)
		pending_delta.destroy()
		history_full.destroy()
		history_counts.destroy()
		history_rects.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'damage candidate_delta allocation failed')
	}
	mut split_pool := memory.buffer[ui.Rect](cfg.max_split_rects) or {
		errors.destroy_error(err)
		candidate_delta.destroy()
		pending_delta.destroy()
		history_full.destroy()
		history_counts.destroy()
		history_rects.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'damage split_pool allocation failed')
	}
	work_queue := memory.buffer[ui.Rect](work_total) or {
		errors.destroy_error(err)
		split_pool.destroy()
		candidate_delta.destroy()
		pending_delta.destroy()
		history_full.destroy()
		history_counts.destroy()
		history_rects.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'damage work_queue allocation failed')
	}
	return DamageTracker{
		cfg:                cfg
		history_rects:      history_rects
		history_counts:     history_counts
		history_full:       history_full
		head:               0
		committed_frames:   0
		invalidated:        true
		pending_delta:      pending_delta
		candidate_delta:    candidate_delta
		pending_delta_len:  0
		pending_delta_full: true
		pending_revision:   0
		has_pending:        false
		split_pool:         split_pool
		work_queue:         work_queue
		initialized:        true
	}
}

// is_valid reports whether t owns live pools.
pub fn (t &DamageTracker) is_valid() bool {
	return t.initialized && t.history_rects.is_valid() && t.history_counts.is_valid()
		&& t.history_full.is_valid() && t.pending_delta.is_valid()
		&& t.candidate_delta.is_valid() && t.split_pool.is_valid() && t.work_queue.is_valid()
}

// config returns the current DamageConfig (reflecting any resize()).
pub fn (t &DamageTracker) config() DamageConfig {
	return t.cfg
}

// committed_count returns the number of successfully committed frames since init or last invalidate().
pub fn (t &DamageTracker) committed_count() u64 {
	return if t.is_valid() { t.committed_frames } else { u64(0) }
}

// invalidate discards all committed history and pending state (call on device-lost, resize, or failed present).
pub fn (mut t DamageTracker) invalidate() {
	if !t.is_valid() {
		return
	}
	t.head = 0
	t.committed_frames = 0
	t.invalidated = true
	t.has_pending = false
	t.pending_delta_len = 0
	t.pending_delta_full = true
	t.history_counts.fill(0) or { errors.destroy_error(err) }
	t.history_full.fill(true) or { errors.destroy_error(err) }
}

// resize updates the tracked viewport and invalidates history whenever the viewport changes.
pub fn (mut t DamageTracker) resize(new_viewport ui.Rect) ! {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized damage tracker')
	}
	new_viewport.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid resize viewport')
	}
	if new_viewport.width <= 0 || new_viewport.height <= 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'resize viewport must be positive')
	}
	if new_viewport != t.cfg.viewport {
		t.cfg = DamageConfig{
			viewport:                  new_viewport
			history_depth:             t.cfg.history_depth
			max_raw_rects:             t.cfg.max_raw_rects
			max_split_rects:           t.cfg.max_split_rects
			max_output_rects:          t.cfg.max_output_rects
			full_redraw_area_permille: t.cfg.full_redraw_area_permille
		}
		t.invalidate()
	}
}

fn (mut t DamageTracker) append_candidate_rect(r ui.Rect, mut cand_len &int) bool {
	if r.width <= 0 || r.height <= 0 {
		return true
	}
	cur_len := unsafe { *cand_len }
	for i := 0; i < cur_len; i++ {
		existing := t.candidate_delta.at(i) or {
			errors.destroy_error(err)
			return false
		}
		if existing == r {
			return true
		}
	}
	if cur_len >= t.cfg.max_raw_rects {
		return false
	}
	t.candidate_delta.set(cur_len, r) or {
		errors.destroy_error(err)
		return false
	}
	unsafe {
		*cand_len = cur_len + 1
	}
	return true
}

fn (mut t DamageTracker) record_candidate_item_bounds(item PaintBounds, mut cand_len &int) bool {
	if vb := visual_bounds_in_viewport(item, t.cfg.viewport) {
		return t.append_candidate_rect(vb, mut cand_len)
	}
	return true
}

fn (mut t DamageTracker) compute_current_delta(prev []PaintBounds, next []PaintBounds) (int, bool) {
	mut cand_len := 0
	if prev.len == next.len {
		for i := 0; i < prev.len; i++ {
			if !paint_bounds_differs(prev[i], next[i]) {
				continue
			}
			if !t.record_candidate_item_bounds(prev[i], mut &cand_len)
				|| !t.record_candidate_item_bounds(next[i], mut &cand_len) {
				return 0, true
			}
		}
		return cand_len, false
	}
	min_len := if prev.len < next.len { prev.len } else { next.len }
	mut prefix := 0
	for prefix < min_len && !paint_bounds_differs(prev[prefix], next[prefix]) {
		prefix++
	}
	mut suffix := 0
	for suffix < prev.len - prefix && suffix < next.len - prefix
		&& !paint_bounds_differs(prev[prev.len - 1 - suffix], next[next.len - 1 - suffix]) {
		suffix++
	}
	for i := prefix; i < prev.len - suffix; i++ {
		if !t.record_candidate_item_bounds(prev[i], mut &cand_len) {
			return 0, true
		}
	}
	for j := prefix; j < next.len - suffix; j++ {
		if !t.record_candidate_item_bounds(next[j], mut &cand_len) {
			return 0, true
		}
	}
	return cand_len, false
}

fn (mut t DamageTracker) publish_candidate_pending(cand_len int, cand_full bool, revision u64) ! {
	if !cand_full {
		for i := 0; i < cand_len; i++ {
			r := t.candidate_delta.at(i)!
			t.pending_delta.set(i, r)!
		}
	}
	t.pending_delta_len = if cand_full { 0 } else { cand_len }
	t.pending_delta_full = cand_full
	t.pending_revision = revision
	t.has_pending = true
}

fn merge_adjacent_in_buf(mut pool memory.Buffer[ui.Rect], n_in int) int {
	mut n := n_in
	for {
		mut merged_any := false
		for i := 0; i < n && !merged_any; i++ {
			ri := pool.at(i) or {
				errors.destroy_error(err)
				return n
			}
			for j := i + 1; j < n; j++ {
				rj := pool.at(j) or {
					errors.destroy_error(err)
					return n
				}
				if rects_exact_adjacent_ui(ri, rj) {
					pool.set(i, rect_union_bounds(ri, rj)) or {
						errors.destroy_error(err)
						return n
					}
					n--
					if j < n {
						last := pool.at(n) or {
							errors.destroy_error(err)
							return n
						}
						pool.set(j, last) or {
							errors.destroy_error(err)
							return n
						}
					}
					merged_any = true
					break
				}
			}
		}
		if !merged_any {
			break
		}
	}
	return n
}

fn absorb_overlaps_in_buf(mut pool memory.Buffer[ui.Rect], n_in int, initial ui.Rect) int {
	mut n := n_in
	mut merged := initial
	for {
		mut absorbed := false
		for k := 0; k < n; k++ {
			rk := pool.at(k) or {
				errors.destroy_error(err)
				return n
			}
			if rects_overlap_half_open(merged, rk) {
				merged = rect_union_bounds(merged, rk)
				n--
				if k < n {
					last := pool.at(n) or {
						errors.destroy_error(err)
						return n
					}
					pool.set(k, last) or {
						errors.destroy_error(err)
						return n
					}
				}
				absorbed = true
				break
			}
		}
		if !absorbed {
			break
		}
	}
	pool.set(n, merged) or { errors.destroy_error(err) }
	return n + 1
}

fn coalesce_one_pair_in_buf(mut pool memory.Buffer[ui.Rect], n_in int) int {
	mut n := n_in
	if n < 2 {
		return n
	}
	mut bi := 0
	mut bj := 1
	mut best_bloat := ~u64(0)
	for i := 0; i < n; i++ {
		ri := pool.at(i) or {
			errors.destroy_error(err)
			return n
		}
		ai := rect_area_u64(ri)
		for j := i + 1; j < n; j++ {
			rj := pool.at(j) or {
				errors.destroy_error(err)
				return n
			}
			u := rect_union_bounds(ri, rj)
			ua := rect_area_u64(u)
			sum := ai + rect_area_u64(rj)
			bloat := if ua > sum { ua - sum } else { u64(0) }
			if bloat < best_bloat {
				best_bloat = bloat
				bi = i
				bj = j
			}
		}
	}
	r_bi := pool.at(bi) or {
		errors.destroy_error(err)
		return n
	}
	r_bj := pool.at(bj) or {
		errors.destroy_error(err)
		return n
	}
	merged := rect_union_bounds(r_bi, r_bj)
	n--
	if bj < n {
		last := pool.at(n) or {
			errors.destroy_error(err)
			return n
		}
		pool.set(bj, last) or { errors.destroy_error(err) }
	}
	n--
	if bi < n {
		last := pool.at(n) or {
			errors.destroy_error(err)
			return n
		}
		pool.set(bi, last) or { errors.destroy_error(err) }
	}
	return absorb_overlaps_in_buf(mut pool, n, merged)
}

// Inserts rect into t.split_pool maintaining strict pairwise disjointness.
// Returns (new_len, overflowed). When overflowed is true, caller MUST fall back atomically to full_redraw.
fn (mut t DamageTracker) insert_disjoint_bounded(n_in int, r ui.Rect) (int, bool) {
	if r.width <= 0 || r.height <= 0 {
		return n_in, false
	}
	mut n := n_in
	work_cap := t.work_queue.len()
	max_split := t.cfg.max_split_rects
	t.work_queue.set(0, r) or {
		errors.destroy_error(err)
		return 0, true
	}
	mut w_len := 1
	for w_len > 0 {
		w_len--
		cur := t.work_queue.at(w_len) or {
			errors.destroy_error(err)
			return 0, true
		}
		mut covered := false
		mut ov_idx := -1
		for i := 0; i < n; i++ {
			pi := t.split_pool.at(i) or {
				errors.destroy_error(err)
				return 0, true
			}
			if pi.contains_rect(cur) {
				covered = true
				break
			}
			if ov_idx < 0 && rects_overlap_half_open(cur, pi) {
				ov_idx = i
			}
		}
		if covered {
			continue
		}
		if ov_idx >= 0 {
			b := t.split_pool.at(ov_idx) or {
				errors.destroy_error(err)
				return 0, true
			}
			if cur.contains_rect(b) {
				n--
				if ov_idx < n {
					last := t.split_pool.at(n) or {
						errors.destroy_error(err)
						return 0, true
					}
					t.split_pool.set(ov_idx, last) or {
						errors.destroy_error(err)
						return 0, true
					}
				}
				if w_len >= work_cap {
					return 0, true
				}
				t.work_queue.set(w_len, cur) or {
					errors.destroy_error(err)
					return 0, true
				}
				w_len++
				continue
			}
			cx0 := i64(cur.x)
			cy0 := i64(cur.y)
			cx1 := cx0 + i64(cur.width)
			cy1 := cy0 + i64(cur.height)
			bx0 := i64(b.x)
			by0 := i64(b.y)
			bx1 := bx0 + i64(b.width)
			by1 := by0 + i64(b.height)
			ix0 := if cx0 > bx0 { cx0 } else { bx0 }
			iy0 := if cy0 > by0 { cy0 } else { by0 }
			ix1 := if cx1 < bx1 { cx1 } else { bx1 }
			iy1 := if cy1 < by1 { cy1 } else { by1 }

			mut pc := 0
			if cy0 < iy0 {
				pc++
			}
			if iy1 < cy1 {
				pc++
			}
			if cx0 < ix0 {
				pc++
			}
			if ix1 < cx1 {
				pc++
			}
			if w_len + pc > work_cap {
				// Hard bound against Theta(n^2) split explosion -> atomic fallback to full_redraw.
				return 0, true
			}
			if cy0 < iy0 {
				t.work_queue.set(w_len, ui.Rect{
					x:      i32(cx0)
					y:      i32(cy0)
					width:  i32(cx1 - cx0)
					height: i32(iy0 - cy0)
				}) or {
					errors.destroy_error(err)
					return 0, true
				}
				w_len++
			}
			if iy1 < cy1 {
				t.work_queue.set(w_len, ui.Rect{
					x:      i32(cx0)
					y:      i32(iy1)
					width:  i32(cx1 - cx0)
					height: i32(cy1 - iy1)
				}) or {
					errors.destroy_error(err)
					return 0, true
				}
				w_len++
			}
			if cx0 < ix0 {
				t.work_queue.set(w_len, ui.Rect{
					x:      i32(cx0)
					y:      i32(iy0)
					width:  i32(ix0 - cx0)
					height: i32(iy1 - iy0)
				}) or {
					errors.destroy_error(err)
					return 0, true
				}
				w_len++
			}
			if ix1 < cx1 {
				t.work_queue.set(w_len, ui.Rect{
					x:      i32(ix1)
					y:      i32(iy0)
					width:  i32(cx1 - ix1)
					height: i32(iy1 - iy0)
				}) or {
					errors.destroy_error(err)
					return 0, true
				}
				w_len++
			}
			continue
		}
		if n >= max_split {
			n = merge_adjacent_in_buf(mut t.split_pool, n)
			if n >= max_split {
				// Hard bound against Theta(n^2) split explosion -> atomic fallback to full_redraw.
				return 0, true
			}
		}
		t.split_pool.set(n, cur) or {
			errors.destroy_error(err)
			return 0, true
		}
		n++
	}
	return n, false
}

// plan_damage_into computes pairwise-disjoint damage rectangles covering the union of current
// frame delta D_t and historical deltas D_{t-1} .. D_{t-(buffer_age-1)} directly into dst
// with zero steady-state allocations. Does NOT commit history; call commit_presented() after
// a successful present (or invalidate() on failure). On fallback to full_redraw, dst is untouched.
// On error, dst and any previously staged pending plan remain untouched; callers falling back
// to an untracked full redraw after an error should call invalidate() instead of commit_presented().
pub fn (mut t DamageTracker) plan_damage_into(ctx DamageFrameContext, prev []PaintBounds, next []PaintBounds, mut dst []ui.Rect) !DamageSummary {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized damage tracker')
	}
	for item in prev {
		item.validate()!
	}
	for item in next {
		item.validate()!
	}
	if ctx.buffer_age < 0 {
		return errors.new_literal(err_damage_invalid, .invalid_input, 'buffer_age must be non-negative')
	}

	// Compute current frame delta D_t (prev -> next) into candidate_delta without mutating pending state.
	mut cand_len := 0
	mut current_delta_full := t.invalidated
	if !current_delta_full {
		cand_len, current_delta_full = t.compute_current_delta(prev, next)
	}

	// Check whether backbuffer age and target preconditions allow partial damage.
	if !ctx.target_valid || !ctx.clear_opaque || current_delta_full || ctx.buffer_age < 1
		|| ctx.buffer_age > t.cfg.history_depth || u64(ctx.buffer_age - 1) > t.committed_frames {
		t.publish_candidate_pending(cand_len, current_delta_full, ctx.revision)!
		return DamageSummary{
			full_redraw: true
			empty:       false
			rect_count:  0
			dirty_area:  rect_area_u64(t.cfg.viewport)
			revision:    ctx.revision
		}
	}

	// Verify all required prior history slots (j = 1 .. buffer_age-1) are non-full.
	h := t.cfg.history_depth
	for j := 1; j < ctx.buffer_age; j++ {
		slot := (t.head - j + h) % h
		is_full := t.history_full.at(slot) or {
			errors.destroy_error(err)
			t.publish_candidate_pending(cand_len, current_delta_full, ctx.revision)!
			return DamageSummary{
				full_redraw: true
				dirty_area:  rect_area_u64(t.cfg.viewport)
				revision:    ctx.revision
			}
		}
		if is_full {
			t.publish_candidate_pending(cand_len, current_delta_full, ctx.revision)!
			return DamageSummary{
				full_redraw: true
				empty:       false
				rect_count:  0
				dirty_area:  rect_area_u64(t.cfg.viewport)
				revision:    ctx.revision
			}
		}
	}

	// Build strict pairwise-disjoint union D_t^(age) >= Union_{j=0..age-1} D_{t-j}.
	mut pool_len := 0
	mut overflowed := false
	for i := 0; i < cand_len; i++ {
		r := t.candidate_delta.at(i)!
		pool_len, overflowed = t.insert_disjoint_bounded(pool_len, r)
		if overflowed {
			t.publish_candidate_pending(cand_len, current_delta_full, ctx.revision)!
			return DamageSummary{
				full_redraw: true
				empty:       false
				rect_count:  0
				dirty_area:  rect_area_u64(t.cfg.viewport)
				revision:    ctx.revision
			}
		}
	}
	for j := 1; j < ctx.buffer_age; j++ {
		slot := (t.head - j + h) % h
		cnt := t.history_counts.at(slot)!
		base := slot * t.cfg.max_raw_rects
		for i := 0; i < cnt; i++ {
			r := t.history_rects.at(base + i)!
			pool_len, overflowed = t.insert_disjoint_bounded(pool_len, r)
			if overflowed {
				t.publish_candidate_pending(cand_len, current_delta_full, ctx.revision)!
				return DamageSummary{
					full_redraw: true
					empty:       false
					rect_count:  0
					dirty_area:  rect_area_u64(t.cfg.viewport)
					revision:    ctx.revision
				}
			}
		}
	}

	if pool_len == 0 {
		t.publish_candidate_pending(cand_len, current_delta_full, ctx.revision)!
		return DamageSummary{
			full_redraw: false
			empty:       true
			rect_count:  0
			dirty_area:  0
			revision:    ctx.revision
		}
	}

	pool_len = merge_adjacent_in_buf(mut t.split_pool, pool_len)
	for pool_len > t.cfg.max_output_rects {
		pool_len = coalesce_one_pair_in_buf(mut t.split_pool, pool_len)
	}
	pool_len = merge_adjacent_in_buf(mut t.split_pool, pool_len)

	mut total_area := u64(0)
	for i := 0; i < pool_len; i++ {
		r := t.split_pool.at(i)!
		total_area += rect_area_u64(r)
	}
	if total_area == 0 {
		t.publish_candidate_pending(cand_len, current_delta_full, ctx.revision)!
		return DamageSummary{
			full_redraw: false
			empty:       true
			rect_count:  0
			dirty_area:  0
			revision:    ctx.revision
		}
	}
	if exceeds_area_permille(total_area, t.cfg.viewport, t.cfg.full_redraw_area_permille) {
		t.publish_candidate_pending(cand_len, current_delta_full, ctx.revision)!
		return DamageSummary{
			full_redraw: true
			empty:       false
			rect_count:  0
			dirty_area:  rect_area_u64(t.cfg.viewport)
			revision:    ctx.revision
		}
	}
	if dst.len < pool_len {
		// Reject atomically without disturbing dst or any previously staged pending plan.
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'destination rect slice shorter than planned damage count')
	}

	// Deterministic insertion sort by (y, x, height, width).
	for i := 1; i < pool_len; i++ {
		key := t.split_pool.at(i)!
		mut j := i - 1
		for j >= 0 {
			cur := t.split_pool.at(j)!
			if rect_before_ui(key, cur) {
				t.split_pool.set(j + 1, cur)!
				j--
			} else {
				break
			}
		}
		t.split_pool.set(j + 1, key)!
	}
	t.publish_candidate_pending(cand_len, current_delta_full, ctx.revision)!
	for i := 0; i < pool_len; i++ {
		dst[i] = t.split_pool.at(i)!
	}
	return DamageSummary{
		full_redraw: false
		empty:       false
		rect_count:  pool_len
		dirty_area:  total_area
		revision:    ctx.revision
	}
}

// commit_presented commits the pending frame delta produced by the most recent successful plan_damage_into
// into the history ring. Call ONLY after the frame has been successfully presented.
pub fn (mut t DamageTracker) commit_presented() ! {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized damage tracker')
	}
	if !t.has_pending {
		return errors.new_literal(err_damage_invalid, .invalid_input, 'no pending damage plan to commit')
	}
	slot := t.head
	t.history_full.set(slot, t.pending_delta_full)!
	if t.pending_delta_full {
		t.history_counts.set(slot, 0)!
	} else {
		t.history_counts.set(slot, t.pending_delta_len)!
		base := slot * t.cfg.max_raw_rects
		for i := 0; i < t.pending_delta_len; i++ {
			r := t.pending_delta.at(i)!
			t.history_rects.set(base + i, r)!
		}
	}
	t.head = (t.head + 1) % t.cfg.history_depth
	t.committed_frames++
	t.invalidated = false
	t.has_pending = false
	t.pending_delta_len = 0
}

// destroy releases all history and scratch pools idempotently under -gc none.
pub fn (mut t DamageTracker) destroy() {
	if !t.initialized {
		return
	}
	t.initialized = false
	t.history_rects.destroy()
	t.history_counts.destroy()
	t.history_full.destroy()
	t.pending_delta.destroy()
	t.candidate_delta.destroy()
	t.split_pool.destroy()
	t.work_queue.destroy()
	t = DamageTracker{}
}

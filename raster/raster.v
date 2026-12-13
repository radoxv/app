// Pure-V RGBA8 subset port of software SDF box rasterization with 4 independent corner radii,
// anti-aliased borders, drop shadows, rectangular clip stack, 9-slice interior row-span fast path,
// and pairwise-disjoint multi-rect damage rendering.
//
// Out of scope for this RGBA8 subset: draw_text (font rasterizer), glyph/image atlas UV sampling,
// multi-stop gradients, and scRGB/HDR pipelines. DrawCmdKind.draw_text commands are safely skipped.
module raster

import app.ui
import base.errors
import math
import memory

// DisjointRectStatus classifies the outcome of clamp_disjoint_rects. Zero value .unset fails closed.
pub enum DisjointRectStatus {
	unset
	invalid_fallback_full
	valid_disjoint
	noop_empty
}

// ClampedRectsResult reports the validation status and count of clamped disjoint damage rectangles.
pub struct ClampedRectsResult {
pub:
	status DisjointRectStatus
	count  int
}

// RenderPassReport summarizes how a damaged frame render pass executed.
pub struct RenderPassReport {
pub:
	used_partial_damage bool
	rects_rendered      int
	full_redraw         bool
}

// RasterConfig configures a bounded SoftwareRasterizer. Zero value fails closed on validate().
pub struct RasterConfig {
pub:
	max_clip_depth   int
	max_damage_rects int
	clear_rgba       u32
}

// validate enforces positive clip stack and damage rect limits.
pub fn (c RasterConfig) validate() ! {
	if c.max_clip_depth <= 0 || c.max_damage_rects <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'raster config requires positive max_clip_depth and max_damage_rects')
	}
}

fn clamp_f32(x f32, lo f32, hi f32) f32 {
	if x < lo {
		return lo
	}
	if x > hi {
		return hi
	}
	return x
}

fn abs_f32(x f32) f32 {
	return if x < 0.0 { -x } else { x }
}

fn min_f32(a f32, b f32) f32 {
	return if a < b { a } else { b }
}

fn max_f32(a f32, b f32) f32 {
	return if a > b { a } else { b }
}

fn floor_clamp_int(v f64, lo int, hi int) int {
	if lo >= hi || !(v > f64(lo)) {
		return lo
	}
	if v >= f64(hi) {
		return hi
	}
	return int(math.floor(v))
}

fn ceil_clamp_int(v f64, lo int, hi int) int {
	if lo >= hi || !(v > f64(lo)) {
		return lo
	}
	if v >= f64(hi) {
		return hi
	}
	return int(math.ceil(v))
}

fn round_u8_f32(v f32) u32 {
	cl := clamp_f32(v, 0.0, 1.0)
	return u32(math.round(f64(cl) * 255.0))
}

// smoothstep computes cubic Hermite interpolation in [0, 1] over [lo, hi].
pub fn smoothstep(lo f32, hi f32, x f32) f32 {
	if hi <= lo {
		return if x < lo { f32(0.0) } else { f32(1.0) }
	}
	t := clamp_f32((x - lo) / (hi - lo), 0.0, 1.0)
	return t * t * (3.0 - 2.0 * t)
}

// box_distance evaluates the signed distance field of a centered axis-aligned box with
// half-extents (hw, hh) and 4 independent corner radii (top-left, top-right, bottom-right, bottom-left).
pub fn box_distance(x f32, y f32, hw f32, hh f32, rtl f32, rtr f32, rbr f32, rbl f32) f32 {
	r_sel := if y < 0.0 {
		if x < 0.0 { rtl } else { rtr }
	} else {
		if x >= 0.0 { rbr } else { rbl }
	}
	r := min_f32(max_f32(r_sel, 0.0), min_f32(hw, hh))
	qx := abs_f32(x) - hw + r
	qy := abs_f32(y) - hh + r
	ox := if qx > 0.0 { qx } else { f32(0.0) }
	oy := if qy > 0.0 { qy } else { f32(0.0) }
	corner := if ox > 0.0 && oy > 0.0 { f32(math.hypot(f64(ox), f64(oy))) } else { ox + oy }
	inside := min_f32(max_f32(qx, qy), 0.0)
	return inside + corner - r
}

// clamp_disjoint_rects validates and clamps 1..max_rects damage rectangles to [0, width) x [0, height)
// and enforces strict pairwise disjointness over half-open intervals.
// Returns .noop_empty when rects is a single (0x0) rect, .valid_disjoint when all clamped rects
// are non-empty and pairwise disjoint, or .invalid_fallback_full otherwise.
pub fn clamp_disjoint_rects(rects []ui.Rect, width i32, height i32, max_rects int, mut out_clamped []ui.Rect) !ClampedRectsResult {
	if width <= 0 || height <= 0 || max_rects <= 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'clamp_disjoint_rects requires positive width, height, max_rects')
	}
	if rects.len == 0 || rects.len > max_rects || out_clamped.len < rects.len {
		return ClampedRectsResult{
			status: .invalid_fallback_full
			count:  0
		}
	}
	if rects.len == 1 && rects[0].width == 0 && rects[0].height == 0 {
		return ClampedRectsResult{
			status: .noop_empty
			count:  0
		}
	}
	w64 := i64(width)
	h64 := i64(height)
	for i := 0; i < rects.len; i++ {
		r := rects[i]
		if r.width <= 0 || r.height <= 0 {
			return ClampedRectsResult{
				status: .invalid_fallback_full
				count:  0
			}
		}
		mut rx0 := i64(r.x)
		mut ry0 := i64(r.y)
		mut rx1 := rx0 + i64(r.width)
		mut ry1 := ry0 + i64(r.height)
		if rx0 < 0 {
			rx0 = 0
		}
		if ry0 < 0 {
			ry0 = 0
		}
		if rx1 > w64 {
			rx1 = w64
		}
		if ry1 > h64 {
			ry1 = h64
		}
		if rx1 <= rx0 || ry1 <= ry0 {
			return ClampedRectsResult{
				status: .invalid_fallback_full
				count:  0
			}
		}
		out_clamped[i] = ui.Rect{
			x:      i32(rx0)
			y:      i32(ry0)
			width:  i32(rx1 - rx0)
			height: i32(ry1 - ry0)
		}
	}
	for a := 0; a < rects.len; a++ {
		ra := out_clamped[a]
		ax0 := i64(ra.x)
		ay0 := i64(ra.y)
		ax1 := ax0 + i64(ra.width)
		ay1 := ay0 + i64(ra.height)
		for b := a + 1; b < rects.len; b++ {
			rb := out_clamped[b]
			bx0 := i64(rb.x)
			by0 := i64(rb.y)
			bx1 := bx0 + i64(rb.width)
			by1 := by0 + i64(rb.height)
			if ax0 < bx1 && bx0 < ax1 && ay0 < by1 && by0 < ay1 {
				return ClampedRectsResult{
					status: .invalid_fallback_full
					count:  0
				}
			}
		}
	}
	return ClampedRectsResult{
		status: .valid_disjoint
		count:  rects.len
	}
}

fn clamp_disjoint_into_buf(rects []ui.Rect, width i32, height i32, max_rects int, mut out_buf memory.Buffer[ui.Rect]) !ClampedRectsResult {
	if width <= 0 || height <= 0 || max_rects <= 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'clamp_disjoint_rects requires positive width, height, max_rects')
	}
	if rects.len == 0 || rects.len > max_rects || out_buf.len() < rects.len {
		return ClampedRectsResult{
			status: .invalid_fallback_full
			count:  0
		}
	}
	if rects.len == 1 && rects[0].width == 0 && rects[0].height == 0 {
		return ClampedRectsResult{
			status: .noop_empty
			count:  0
		}
	}
	w64 := i64(width)
	h64 := i64(height)
	for i := 0; i < rects.len; i++ {
		r := rects[i]
		if r.width <= 0 || r.height <= 0 {
			return ClampedRectsResult{
				status: .invalid_fallback_full
				count:  0
			}
		}
		mut rx0 := i64(r.x)
		mut ry0 := i64(r.y)
		mut rx1 := rx0 + i64(r.width)
		mut ry1 := ry0 + i64(r.height)
		if rx0 < 0 {
			rx0 = 0
		}
		if ry0 < 0 {
			ry0 = 0
		}
		if rx1 > w64 {
			rx1 = w64
		}
		if ry1 > h64 {
			ry1 = h64
		}
		if rx1 <= rx0 || ry1 <= ry0 {
			return ClampedRectsResult{
				status: .invalid_fallback_full
				count:  0
			}
		}
		out_buf.set(i, ui.Rect{
			x:      i32(rx0)
			y:      i32(ry0)
			width:  i32(rx1 - rx0)
			height: i32(ry1 - ry0)
		})!
	}
	for a := 0; a < rects.len; a++ {
		ra := out_buf.at(a)!
		ax0 := i64(ra.x)
		ay0 := i64(ra.y)
		ax1 := ax0 + i64(ra.width)
		ay1 := ay0 + i64(ra.height)
		for b := a + 1; b < rects.len; b++ {
			rb := out_buf.at(b)!
			bx0 := i64(rb.x)
			by0 := i64(rb.y)
			bx1 := bx0 + i64(rb.width)
			by1 := by0 + i64(rb.height)
			if ax0 < bx1 && bx0 < ax1 && ay0 < by1 && by0 < ay1 {
				return ClampedRectsResult{
					status: .invalid_fallback_full
					count:  0
				}
			}
		}
	}
	return ClampedRectsResult{
		status: .valid_disjoint
		count:  rects.len
	}
}

fn intersect_rects(a ui.Rect, b ui.Rect) ui.Rect {
	ax0 := i64(a.x)
	ay0 := i64(a.y)
	ax1 := ax0 + i64(a.width)
	ay1 := ay0 + i64(a.height)
	bx0 := i64(b.x)
	by0 := i64(b.y)
	bx1 := bx0 + i64(b.width)
	by1 := by0 + i64(b.height)
	ix0 := if ax0 > bx0 { ax0 } else { bx0 }
	iy0 := if ay0 > by0 { ay0 } else { by0 }
	ix1 := if ax1 < bx1 { ax1 } else { bx1 }
	iy1 := if ay1 < by1 { ay1 } else { by1 }
	if ix1 <= ix0 || iy1 <= iy0 {
		return ui.Rect{
			x:      i32(ix0)
			y:      i32(iy0)
			width:  0
			height: 0
		}
	}
	return ui.Rect{
		x:      i32(ix0)
		y:      i32(iy0)
		width:  i32(ix1 - ix0)
		height: i32(iy1 - iy0)
	}
}

// SoftwareRasterizer executes bounded RGBA8 SDF box rasterization with preallocated clip
// and damage scratch buffers (0 steady-state allocations).
// Single owner; call destroy() idempotently under -gc none.
pub struct SoftwareRasterizer {
mut:
	cfg             RasterConfig
	clip_stack      memory.Buffer[ui.Rect]
	clip_len        int
	clamped_scratch memory.Buffer[ui.Rect]
	initialized     bool
}

// new_software_rasterizer constructs a SoftwareRasterizer with preallocated scratch buffers.
pub fn new_software_rasterizer(cfg RasterConfig) !SoftwareRasterizer {
	cfg.validate()!
	mut clip_stack := memory.buffer[ui.Rect](cfg.max_clip_depth) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'raster clip stack allocation failed')
	}
	clamped_scratch := memory.buffer[ui.Rect](cfg.max_damage_rects) or {
		errors.destroy_error(err)
		clip_stack.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'raster damage scratch allocation failed')
	}
	return SoftwareRasterizer{
		cfg:             cfg
		clip_stack:      clip_stack
		clip_len:        0
		clamped_scratch: clamped_scratch
		initialized:     true
	}
}

// is_valid reports whether r owns live scratch storage.
pub fn (r &SoftwareRasterizer) is_valid() bool {
	return r.initialized && r.clip_stack.is_valid() && r.clamped_scratch.is_valid()
}

// config returns the validated RasterConfig of r.
pub fn (r &SoftwareRasterizer) config() RasterConfig {
	return r.cfg
}

// clip_depth returns the current rectangular clip stack depth.
pub fn (r &SoftwareRasterizer) clip_depth() int {
	return if r.is_valid() { r.clip_len } else { 0 }
}

// current_clip returns the active intersected rectangular clip, or none if stack is empty.
pub fn (r &SoftwareRasterizer) current_clip() ?ui.Rect {
	if !r.is_valid() || r.clip_len == 0 {
		return none
	}
	return r.clip_stack.at(r.clip_len - 1) or {
		errors.destroy_error(err)
		return none
	}
}

// clip_push validates rect, intersects it with any active clip, and pushes onto the clip stack.
pub fn (mut r SoftwareRasterizer) clip_push(rect ui.Rect) ! {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized rasterizer')
	}
	rect.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid clip rect')
	}
	if r.clip_len >= r.cfg.max_clip_depth {
		return errors.new_literal(err_clip_stack_overflow, .limit_exceeded, 'clip stack overflow')
	}
	eff := if r.clip_len > 0 {
		prev := r.clip_stack.at(r.clip_len - 1)!
		intersect_rects(prev, rect)
	} else {
		rect
	}
	r.clip_stack.set(r.clip_len, eff)!
	r.clip_len++
}

// clip_pop pops the topmost rectangular clip, failing closed on empty stack.
pub fn (mut r SoftwareRasterizer) clip_pop() ! {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized rasterizer')
	}
	if r.clip_len == 0 {
		return errors.new_literal(err_clip_stack_underflow, .invalid_input, 'clip stack underflow')
	}
	r.clip_len--
}

// rasterize_box draws one styled RGBA8 SDF box (fill, anti-aliased border, drop shadow,
// 4 independent corner radii, opacity) into surface clipped to damage and any active clip_push rect.
// Setting use_fast_path=false disables the 9-slice interior row-span optimization for pixel-exact testing.
pub fn (mut r SoftwareRasterizer) rasterize_box(mut surface Surface, rect ui.Rect, style ui.PaintStyle, damage ui.Rect, use_fast_path bool) ! {
	if !r.is_valid() || !surface.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized rasterizer or surface')
	}
	rect.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid box rect')
	}
	damage.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid damage rect')
	}
	style.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid paint style')
	}
	if !style.has_style || rect.width <= 0 || rect.height <= 0 || style.opacity_u8 == 0 {
		return
	}

	fill_a_u8 := u8(style.fill_rgba & 0xff)
	border_a_u8 := u8(style.border_rgba & 0xff)
	shadow_a_u8 := u8(style.shadow_rgba & 0xff)
	has_border := style.border_width_px > 0 && border_a_u8 > 0
	has_shadow := style.shadow_blur_px > 0 && shadow_a_u8 > 0
	if fill_a_u8 == 0 && !has_border && !has_shadow {
		return
	}

	sw := int(surface.w)
	sh := int(surface.h)
	dx0 := floor_clamp_int(f64(damage.x), 0, sw)
	dy0 := floor_clamp_int(f64(damage.y), 0, sh)
	dx1 := ceil_clamp_int(f64(i64(damage.x) + i64(damage.width)), 0, sw)
	dy1 := ceil_clamp_int(f64(i64(damage.y) + i64(damage.height)), 0, sh)
	if dx0 >= dx1 || dy0 >= dy1 {
		return
	}

	rx := f32(rect.x)
	ry := f32(rect.y)
	rw := f32(rect.width)
	rh := f32(rect.height)
	bw := if has_border { f32(style.border_width_px) } else { f32(0.0) }
	sh_blur := if has_shadow { f32(style.shadow_blur_px) } else { f32(0.0) }
	sh_off_x := f32(style.shadow_off_x_px)
	sh_off_y := f32(style.shadow_off_y_px)
	rtl := f32(style.radius_tl)
	rtr := f32(style.radius_tr)
	rbr := f32(style.radius_br)
	rbl := f32(style.radius_bl)

	mut bx0 := f64(rx) - 1.0
	mut by0 := f64(ry) - 1.0
	mut bx1 := f64(rx) + f64(max_f32(rw, 1.0)) + 1.0
	mut by1 := f64(ry) + f64(max_f32(rh, 1.0)) + 1.0
	if has_shadow {
		sx_lo := f64(rx) + f64(sh_off_x) - f64(sh_blur) - 1.0
		sy_lo := f64(ry) + f64(sh_off_y) - f64(sh_blur) - 1.0
		sx_hi := f64(rx) + f64(max_f32(rw, 1.0)) + f64(sh_off_x) + f64(sh_blur) + 1.0
		sy_hi := f64(ry) + f64(max_f32(rh, 1.0)) + f64(sh_off_y) + f64(sh_blur) + 1.0
		if sx_lo < bx0 {
			bx0 = sx_lo
		}
		if sy_lo < by0 {
			by0 = sy_lo
		}
		if sx_hi > bx1 {
			bx1 = sx_hi
		}
		if sy_hi > by1 {
			by1 = sy_hi
		}
	}
	mut x0 := floor_clamp_int(bx0, dx0, dx1)
	mut y0 := floor_clamp_int(by0, dy0, dy1)
	mut x1 := ceil_clamp_int(bx1, dx0, dx1)
	mut y1 := ceil_clamp_int(by1, dy0, dy1)

	mut has_clip := false
	mut clip_x0 := f32(0.0)
	mut clip_y0 := f32(0.0)
	mut clip_x1 := f32(0.0)
	mut clip_y1 := f32(0.0)
	if r.clip_len > 0 {
		cr := r.clip_stack.at(r.clip_len - 1)!
		if cr.width <= 0 || cr.height <= 0 {
			return
		}
		has_clip = true
		clip_x0 = f32(cr.x)
		clip_y0 = f32(cr.y)
		clip_x1 = f32(i64(cr.x) + i64(cr.width))
		clip_y1 = f32(i64(cr.y) + i64(cr.height))
		sx0 := floor_clamp_int(f64(cr.x), dx0, dx1)
		sy0 := floor_clamp_int(f64(cr.y), dy0, dy1)
		sx1 := ceil_clamp_int(f64(i64(cr.x) + i64(cr.width)), dx0, dx1)
		sy1 := ceil_clamp_int(f64(i64(cr.y) + i64(cr.height)), dy0, dy1)
		if sx0 > x0 {
			x0 = sx0
		}
		if sy0 > y0 {
			y0 = sy0
		}
		if sx1 < x1 {
			x1 = sx1
		}
		if sy1 < y1 {
			y1 = sy1
		}
	}
	if x0 >= x1 || y0 >= y1 {
		return
	}

	box_hw := max_f32(rw * 0.5, 0.5)
	box_hh := max_f32(rh * 0.5, 0.5)

	// 9-slice interior row-span fast path (mathematically pixel-exact with naive SDF).
	mut solid_fast := false
	mut edge_inset := f32(0.5)
	mut corner_inset := f32(0.5)
	mut in_fy0 := f32(0.0)
	mut in_fy1 := f32(-1.0)
	mut mid_fy0 := f32(0.0)
	mut mid_fy1 := f32(-1.0)
	mut mid_ix0 := x0
	mut mid_ix1 := x0
	mut cap_ix0 := x0
	mut cap_ix1 := x0
	if use_fast_path && style.opacity_u8 == 255 && fill_a_u8 == 255 {
		max_r := min_f32(max_f32(max_f32(rtl, rtr), max_f32(rbr, rbl)), min_f32(box_hw,
			box_hh))
		edge_inset = bw + 1.0
		corner_inset = max_f32(max_r, bw) + 1.0
		if rw > 2.0 * edge_inset && rh > 2.0 * edge_inset {
			solid_fast = true
			in_fy0 = ry + edge_inset
			in_fy1 = ry + rh - edge_inset
			mid_fy0 = ry + corner_inset
			mid_fy1 = ry + rh - corner_inset
			mid_ix0 = ceil_clamp_int(f64(rx) + f64(edge_inset) - 0.5, x0, x1)
			mid_ix1 = floor_clamp_int(f64(rx) + f64(rw) - f64(edge_inset) + 0.5, x0, x1)
			cap_ix0 = ceil_clamp_int(f64(rx) + f64(corner_inset) - 0.5, x0, x1)
			cap_ix1 = floor_clamp_int(f64(rx) + f64(rw) - f64(corner_inset) + 0.5, x0,
				x1)
			if has_clip {
				sc_ix0 := ceil_clamp_int(f64(clip_x0), x0, x1)
				sc_ix1 := floor_clamp_int(f64(clip_x1), x0, x1)
				if sc_ix0 > mid_ix0 {
					mid_ix0 = sc_ix0
				}
				if sc_ix1 < mid_ix1 {
					mid_ix1 = sc_ix1
				}
				if sc_ix0 > cap_ix0 {
					cap_ix0 = sc_ix0
				}
				if sc_ix1 < cap_ix1 {
					cap_ix1 = sc_ix1
				}
			}
		}
	}

	fill_r := f32((style.fill_rgba >> 24) & 0xff) / 255.0
	fill_g := f32((style.fill_rgba >> 16) & 0xff) / 255.0
	fill_b := f32((style.fill_rgba >> 8) & 0xff) / 255.0
	fill_a := f32(fill_a_u8) / 255.0

	border_r := f32((style.border_rgba >> 24) & 0xff) / 255.0
	border_g := f32((style.border_rgba >> 16) & 0xff) / 255.0
	border_b := f32((style.border_rgba >> 8) & 0xff) / 255.0
	border_a := f32(border_a_u8) / 255.0

	sh_r := f32((style.shadow_rgba >> 24) & 0xff) / 255.0
	sh_g := f32((style.shadow_rgba >> 16) & 0xff) / 255.0
	sh_b := f32((style.shadow_rgba >> 8) & 0xff) / 255.0
	sh_a := f32(shadow_a_u8) / 255.0

	opacity := f32(style.opacity_u8) / 255.0
	opaque_color := style.fill_rgba

	mut mv := surface.pixels.as_mut_view() or {
		errors.destroy_error(err)
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized surface')
	}
	raw := unsafe { &u32(mv.raw_mut_ptr()) }

	for y := y0; y < y1; y++ {
		py := f32(y) + 0.5
		if has_clip && (py < clip_y0 || py > clip_y1) {
			continue
		}
		row_base := y * sw
		mut interior_row := false
		mut row_ix0 := x0
		mut row_ix1 := x0
		if solid_fast && py >= in_fy0 && py <= in_fy1 {
			mid_row := py >= mid_fy0 && py <= mid_fy1
			row_ix0 = if mid_row { mid_ix0 } else { cap_ix0 }
			row_ix1 = if mid_row { mid_ix1 } else { cap_ix1 }
			if row_ix1 > row_ix0 {
				interior_row = true
			}
		}
		dy := py - ry - box_hh
		for x := x0; x < x1; x++ {
			if interior_row && x == row_ix0 {
				for col := row_ix0; col < row_ix1; col++ {
					unsafe {
						raw[row_base + col] = opaque_color
					}
				}
				x = row_ix1 - 1
				continue
			}
			px := f32(x) + 0.5
			if has_clip && (px < clip_x0 || px > clip_x1) {
				continue
			}
			dx := px - rx - box_hw
			d := box_distance(dx, dy, box_hw, box_hh, rtl, rtr, rbr, rbl)
			outer := f32(1.0) - smoothstep(-0.5, 0.5, d)
			inner := if has_border { f32(1.0) - smoothstep(-0.5, 0.5, d + bw) } else { f32(1.0) }
			inv_inner := f32(1.0) - inner
			body_r := border_r * inv_inner + fill_r * inner
			body_g := border_g * inv_inner + fill_g * inner
			body_b := border_b * inv_inner + fill_b * inner
			body_a := border_a * inv_inner + fill_a * inner
			alpha := body_a * outer

			mut shadow := f32(0.0)
			if has_shadow && alpha < 1.0 {
				ds := box_distance(dx - sh_off_x, dy - sh_off_y, box_hw, box_hh, rtl,
					rtr, rbr, rbl)
				shadow = sh_a * (f32(1.0) - smoothstep(-sh_blur, sh_blur, ds))
			}
			inv_alpha := f32(1.0) - alpha
			c_a := (alpha + shadow * inv_alpha) * opacity
			if c_a <= 0.001 {
				continue
			}
			c_r := (body_r * alpha + sh_r * shadow * inv_alpha) * opacity
			c_g := (body_g * alpha + sh_g * shadow * inv_alpha) * opacity
			c_b := (body_b * alpha + sh_b * shadow * inv_alpha) * opacity

			old := unsafe { raw[row_base + x] }
			dst_r := f32((old >> 24) & 0xff) / 255.0
			dst_g := f32((old >> 16) & 0xff) / 255.0
			dst_b := f32((old >> 8) & 0xff) / 255.0
			dst_a := f32(old & 0xff) / 255.0
			inv_ca := f32(1.0) - c_a
			out_r := round_u8_f32(c_r + dst_r * inv_ca)
			out_g := round_u8_f32(c_g + dst_g * inv_ca)
			out_b := round_u8_f32(c_b + dst_b * inv_ca)
			out_a := round_u8_f32(c_a + dst_a * inv_ca)
			unsafe {
				raw[row_base + x] = (out_r << 24) | (out_g << 16) | (out_b << 8) | out_a
			}
		}
	}
}

fn (mut r SoftwareRasterizer) execute_cmd(mut surface Surface, cmd ui.DrawCmdView, damage ui.Rect, mut last_fill_node &u32) ! {
	match cmd.kind {
		.fill_rect {
			if cmd.style.has_style {
				r.rasterize_box(mut surface, cmd.rect, cmd.style, damage, true)!
				unsafe {
					*last_fill_node = cmd.node_id
				}
			} else {
				unsafe {
					*last_fill_node = 0
				}
			}
		}
		.draw_border {
			prev_id := unsafe { *last_fill_node }
			unsafe {
				*last_fill_node = 0
			}
			// Avoid double-drawing when immediately preceded by styled .fill_rect for the same node.
			if cmd.style.has_style && (prev_id == 0 || prev_id != cmd.node_id) {
				border_only := ui.PaintStyle{
					fill_rgba:       0
					border_rgba:     cmd.style.border_rgba
					border_width_px: cmd.style.border_width_px
					radius_tl:       cmd.style.radius_tl
					radius_tr:       cmd.style.radius_tr
					radius_br:       cmd.style.radius_br
					radius_bl:       cmd.style.radius_bl
					opacity_u8:      cmd.style.opacity_u8
					has_style:       true
				}
				r.rasterize_box(mut surface, cmd.rect, border_only, damage, true)!
			}
		}
		.clip_push {
			unsafe {
				*last_fill_node = 0
			}
			r.clip_push(cmd.rect)!
		}
		.clip_pop {
			unsafe {
				*last_fill_node = 0
			}
			r.clip_pop()!
		}
		.draw_text {
			// Font rasterization / glyph atlas UV sampling is explicitly out of scope for RGBA8 subset.
			unsafe {
				*last_fill_node = 0
			}
		}
		.unset {
			return errors.new_literal(err_invalid_input, .invalid_input, 'unset draw command kind')
		}
	}
}

fn (mut r SoftwareRasterizer) render_frame_into_rect(mut surface Surface, frame &ui.RenderFrameView, damage ui.Rect) ! {
	r.clip_len = 0
	surface.clear_rect(damage, r.cfg.clear_rgba)!
	cnt := frame.len()
	mut last_fill_node := u32(0)
	for i := 0; i < cnt; i++ {
		cmd := frame.at(i) or {
			errors.destroy_error(err)
			r.clip_len = 0
			return errors.new_literal(err_invalid_input, .invalid_input, 'failed reading frame command')
		}
		r.execute_cmd(mut surface, cmd, damage, mut &last_fill_node) or {
			r.clip_len = 0
			return err
		}
	}
	r.clip_len = 0
}

// render_frame clears the full surface to cfg.clear_rgba and rasterizes every command in frame.
pub fn (mut r SoftwareRasterizer) render_frame(mut surface Surface, frame &ui.RenderFrameView) ! {
	if !r.is_valid() || !surface.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized rasterizer or surface')
	}
	if !frame.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'uninitialized render frame view')
	}
	full := ui.Rect{
		x:      0
		y:      0
		width:  surface.w
		height: surface.h
	}
	r.render_frame_into_rect(mut surface, frame, full)!
}

// render_frame_damaged renders frame using pairwise-disjoint clamped dirty rects when possible.
// Falls back atomically to a full redraw when full_redraw is true, cfg.clear_rgba is non-opaque,
// or dirty rects are invalid/overlapping/exceed max_damage_rects. Returns RenderPassReport.
pub fn (mut r SoftwareRasterizer) render_frame_damaged(mut surface Surface, frame &ui.RenderFrameView, dirty []ui.Rect, full_redraw bool) !RenderPassReport {
	if !r.is_valid() || !surface.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized rasterizer or surface')
	}
	if !frame.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'uninitialized render frame view')
	}
	full := ui.Rect{
		x:      0
		y:      0
		width:  surface.w
		height: surface.h
	}
	if full_redraw || (r.cfg.clear_rgba & 0xff) != 0xff {
		r.render_frame_into_rect(mut surface, frame, full)!
		return RenderPassReport{
			used_partial_damage: false
			rects_rendered:      1
			full_redraw:         true
		}
	}
	res := clamp_disjoint_into_buf(dirty, surface.w, surface.h, r.cfg.max_damage_rects, mut
		r.clamped_scratch)!
	match res.status {
		.noop_empty {
			return RenderPassReport{
				used_partial_damage: true
				rects_rendered:      0
				full_redraw:         false
			}
		}
		.valid_disjoint {
			for i := 0; i < res.count; i++ {
				dr := r.clamped_scratch.at(i)!
				r.render_frame_into_rect(mut surface, frame, dr)!
			}
			return RenderPassReport{
				used_partial_damage: true
				rects_rendered:      res.count
				full_redraw:         false
			}
		}
		else {
			r.render_frame_into_rect(mut surface, frame, full)!
			return RenderPassReport{
				used_partial_damage: false
				rects_rendered:      1
				full_redraw:         true
			}
		}
	}
}

// render_list clears surface to cfg.clear_rgba and rasterizes an owning ui.RenderList.
pub fn (mut r SoftwareRasterizer) render_list(mut surface Surface, list &ui.RenderList) ! {
	if !r.is_valid() || !surface.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized rasterizer or surface')
	}
	if !list.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'uninitialized render list')
	}
	full := ui.Rect{
		x:      0
		y:      0
		width:  surface.w
		height: surface.h
	}
	r.clip_len = 0
	surface.clear_rect(full, r.cfg.clear_rgba)!
	cnt := list.len()
	mut last_fill_node := u32(0)
	for i := 0; i < cnt; i++ {
		cmd := list.at(i) or {
			errors.destroy_error(err)
			r.clip_len = 0
			return errors.new_literal(err_invalid_input, .invalid_input, 'failed reading render list command')
		}
		r.execute_cmd(mut surface, cmd, full, mut &last_fill_node) or {
			r.clip_len = 0
			return err
		}
	}
	r.clip_len = 0
}

// destroy releases preallocated clip and damage scratch buffers idempotently under -gc none.
pub fn (mut r SoftwareRasterizer) destroy() {
	if !r.initialized {
		return
	}
	r.initialized = false
	r.clip_stack.destroy()
	r.clamped_scratch.destroy()
	r = SoftwareRasterizer{}
}

module raster

import app.ui
import base.errors

struct DamagePrng {
mut:
	s u64
}

fn (mut r DamagePrng) next() u64 {
	mut x := r.s
	x ^= x >> 12
	x ^= x << 25
	x ^= x >> 27
	r.s = x
	return x * u64(0x2545F4914F6CDD1D)
}

fn (mut r DamagePrng) int_n(n int) int {
	return int(r.next() % u64(n))
}

struct SceneBox {
mut:
	id    u32
	rect  ui.Rect
	style ui.PaintStyle
}

fn build_scene_bounds(boxes []SceneBox, mut out []PaintBounds) {
	for i := 0; i < boxes.len; i++ {
		b := boxes[i]
		out[i] = PaintBounds{
			rect:         b.rect
			border_px:    b.style.border_width_px
			shadow_blur:  b.style.shadow_blur_px
			shadow_off_x: b.style.shadow_off_x_px
			shadow_off_y: b.style.shadow_off_y_px
			style_digest: paint_style_digest(b.style)
			resource_gen: 1
			order_key:    u32(i)
		}
	}
}

fn rasterize_scene_into_rect(mut rast SoftwareRasterizer, mut surf Surface, boxes []SceneBox, damage ui.Rect, clear_rgba u32) ! {
	surf.clear_rect(damage, clear_rgba)!
	for b in boxes {
		rast.rasterize_box(mut surf, b.rect, b.style, damage, true)!
	}
}

fn assert_pixels_identical(a &Surface, b &Surface) ! {
	va := a.pixels_view()
	vb := b.pixels_view()
	assert va.is_valid() && vb.is_valid()
	assert va.len() == vb.len()
	for i := 0; i < va.len(); i++ {
		pa := va.at(i)!
		pb := vb.at(i)!
		assert pa == pb
	}
}

// Verifies every integer pixel (x, y) inside r is covered by at least one rect in cover[0..count).
fn rect_covered_by_disjoint_set(r ui.Rect, cover []ui.Rect, count int) bool {
	for y := r.y; y < r.y + r.height; y++ {
		for x := r.x; x < r.x + r.width; x++ {
			mut hit := false
			for k := 0; k < count; k++ {
				c := cover[k]
				if x >= c.x && x < c.x + c.width && y >= c.y && y < c.y + c.height {
					hit = true
					break
				}
			}
			if !hit {
				return false
			}
		}
	}
	return true
}

fn test_damage_config_validation_and_split_overflow_fallback() ! {
	// Zero config fails closed.
	if _ := new_damage_tracker(DamageConfig{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	// Out-of-range permille and history_depth fail closed.
	if _ := new_damage_tracker(DamageConfig{
		viewport:                  ui.Rect{ width: 100, height: 100 }
		history_depth:             5
		max_raw_rects:             16
		max_split_rects:           16
		max_output_rects:          4
		full_redraw_area_permille: 600
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_damage_tracker(DamageConfig{
		viewport:                  ui.Rect{ width: 100, height: 100 }
		history_depth:             2
		max_raw_rects:             16
		max_split_rects:           16
		max_output_rects:          4
		full_redraw_area_permille: 0
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Explicit max_split_rects ceiling triggers atomic fallback to full_redraw with untouched dst.
	mut dt := new_damage_tracker(DamageConfig{
		viewport:                  ui.Rect{ x: 0, y: 0, width: 200, height: 200 }
		history_depth:             2
		max_raw_rects:             32
		max_split_rects:           3
		max_output_rects:          2
		full_redraw_area_permille: 900
	})!
	defer {
		dt.destroy()
	}

	mut empty_prev := []PaintBounds{}
	mut base := []PaintBounds{len: 6}
	unsafe { base.flags.set(.noslices) }
	defer {
		unsafe { base.free() }
	}
	mut next := []PaintBounds{len: 6}
	unsafe { next.flags.set(.noslices) }
	defer {
		unsafe { next.free() }
	}
	for i := 0; i < 6; i++ {
		base[i] = PaintBounds{
			rect:         ui.Rect{ x: i32(i * 25), y: i32(i * 25), width: 12, height: 12 }
			style_digest: 1
			order_key:    u32(i)
		}
		next[i] = PaintBounds{
			rect:         ui.Rect{ x: i32(i * 25), y: i32(i * 25), width: 12, height: 12 }
			style_digest: 2
			order_key:    u32(i)
		}
	}
	sentinel := ui.Rect{
		x:      777
		y:      888
		width:  9
		height: 9
	}
	mut dst := []ui.Rect{len: 4, init: sentinel}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}

	// Commit frame 0 (initial full).
	s0 := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   0
		target_valid: true
		clear_opaque: true
		revision:     1
	}, empty_prev, base, mut dst)!
	assert s0.full_redraw
	assert dst[0] == sentinel
	dt.commit_presented()!

	// Frame 1: 6 disjoint dirty boxes exceed max_split_rects=3 -> atomic fallback to full_redraw, dst untouched!
	s1 := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     2
	}, base, next, mut dst)!
	assert s1.full_redraw
	assert s1.rect_count == 0
	assert dst[0] == sentinel

	// Uncommitted frame followed by invalidate leaves no pending plan.
	dt.invalidate()
	if _ := dt.commit_presented() {
		assert false
	} else {
		assert errors.code_of(err) == err_damage_invalid
		errors.destroy_error(err)
	}
	dt.destroy()
	dt.destroy() // idempotent
}

fn test_damage_area_permille_policy_and_failed_present_rollback() ! {
	vp := ui.Rect{
		x:      0
		y:      0
		width:  100
		height: 100
	}
	// Configure explicit 25% (250 permille) full-redraw threshold (proves zero magic 60%).
	mut dt := new_damage_tracker(DamageConfig{
		viewport:                  vp
		history_depth:             2
		max_raw_rects:             16
		max_split_rects:           16
		max_output_rects:          4
		full_redraw_area_permille: 250
	})!
	defer {
		dt.destroy()
	}

	mut prev := []PaintBounds{len: 1}
	unsafe { prev.flags.set(.noslices) }
	defer {
		unsafe { prev.free() }
	}
	mut next := []PaintBounds{len: 1}
	unsafe { next.flags.set(.noslices) }
	defer {
		unsafe { next.free() }
	}
	// Box 60x50 -> 3000 px > 2500 px (25%), would have been partial under a hardcoded 60% rule!
	prev[0] = PaintBounds{
		rect:         ui.Rect{ x: 10, y: 10, width: 60, height: 50 }
		style_digest: 10
	}
	next[0] = PaintBounds{
		rect:         ui.Rect{ x: 10, y: 10, width: 60, height: 50 }
		style_digest: 20
	}
	mut dst := []ui.Rect{len: 4}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}

	_ = dt.plan_damage_into(DamageFrameContext{
		buffer_age:   0
		target_valid: true
		clear_opaque: true
		revision:     1
	}, prev, prev, mut dst)!
	dt.commit_presented()!

	// Simulate failed present: do NOT call commit_presented(), verify committed_count stays 1.
	s_over := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     2
	}, prev, next, mut dst)!
	assert s_over.full_redraw
	assert dt.committed_count() == 1

	// Small 10x10 box -> ~144 px << 2500 px -> partial damage!
	prev[0] = PaintBounds{
		rect:         ui.Rect{ x: 10, y: 10, width: 10, height: 10 }
		style_digest: 10
	}
	next[0] = PaintBounds{
		rect:         ui.Rect{ x: 10, y: 10, width: 10, height: 10 }
		style_digest: 20
	}
	s_small := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     3
	}, prev, next, mut dst)!
	assert !s_small.full_redraw
	assert !s_small.empty
	assert s_small.rect_count == 1
	dt.commit_presented()!
	assert dt.committed_count() == 2
}

fn run_multibackbuffer_oracle(num_buffers int, seed u64) ! {
	vw := i32(160)
	vh := i32(120)
	vp := ui.Rect{
		x:      0
		y:      0
		width:  vw
		height: vh
	}
	clear_rgba := u32(0x10141cff)
	num_boxes := 12

	mut prng := DamagePrng{
		s: seed
	}
	mut rast := new_software_rasterizer(RasterConfig{
		max_clip_depth:   4
		max_damage_rects: 4
		clear_rgba:       clear_rgba
	})!
	defer {
		rast.destroy()
	}

	mut dt := new_damage_tracker(DamageConfig{
		viewport:                  vp
		history_depth:             num_buffers
		max_raw_rects:             32
		max_split_rects:           32
		max_output_rects:          4
		full_redraw_area_permille: 700
	})!
	defer {
		dt.destroy()
	}

	// Allocate num_buffers backbuffers + 1 full-redraw oracle surface.
	mut oracle := new_surface(vw, vh)!
	defer {
		oracle.destroy()
	}
	mut backbufs := []Surface{cap: num_buffers}
	unsafe { backbufs.flags.set(.noslices) }
	defer {
		for i := 0; i < backbufs.len; i++ {
			backbufs[i].destroy()
		}
		unsafe { backbufs.free() }
	}
	mut last_drawn_frame := []int{len: num_buffers, init: -1}
	unsafe { last_drawn_frame.flags.set(.noslices) }
	defer {
		unsafe { last_drawn_frame.free() }
	}
	for _ in 0 .. num_buffers {
		backbufs << new_surface(vw, vh)!
	}

	mut boxes := []SceneBox{len: num_boxes}
	unsafe { boxes.flags.set(.noslices) }
	defer {
		unsafe { boxes.free() }
	}
	for i := 0; i < num_boxes; i++ {
		boxes[i] = SceneBox{
			id:    u32(i + 1)
			rect:  ui.Rect{
				x:      i32(4 + (i % 4) * 38)
				y:      i32(4 + (i / 4) * 38)
				width:  28
				height: 24
			}
			style: ui.PaintStyle{
				fill_rgba:       (u32(40 + i * 17) << 24) | (u32(90 + i * 11) << 16) | (u32(200 - i * 9) << 8) | 0xff
				border_rgba:     0xffffffff
				border_width_px: i32(i % 3)
				radius_tl:       u16((i * 2) % 8)
				radius_tr:       u16((i * 3) % 8)
				radius_br:       u16((i * 4) % 8)
				radius_bl:       u16((i * 5) % 8)
				shadow_rgba:     if i % 3 == 0 { u32(0x00000088) } else { u32(0) }
				shadow_blur_px:  if i % 3 == 0 { i32(3) } else { i32(0) }
				shadow_off_x_px: 2
				shadow_off_y_px: 2
				opacity_u8:      255
				has_style:       true
			}
		}
	}

	mut prev_bounds := []PaintBounds{len: num_boxes}
	unsafe { prev_bounds.flags.set(.noslices) }
	defer {
		unsafe { prev_bounds.free() }
	}
	mut next_bounds := []PaintBounds{len: num_boxes}
	unsafe { next_bounds.flags.set(.noslices) }
	defer {
		unsafe { next_bounds.free() }
	}
	build_scene_bounds(boxes, mut next_bounds)

	// Record per-frame true changed bounds for verifying D_t^(age) >= Union_{j=0..age-1} D_{t-j}.
	max_frames := 24
	mut frame_delta_bounds := []ui.Rect{len: max_frames * 4}
	unsafe { frame_delta_bounds.flags.set(.noslices) }
	defer {
		unsafe { frame_delta_bounds.free() }
	}
	mut frame_delta_counts := []int{len: max_frames}
	unsafe { frame_delta_counts.flags.set(.noslices) }
	defer {
		unsafe { frame_delta_counts.free() }
	}

	mut dst := []ui.Rect{len: 4}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}
	mut partial_hits := 0

	for f := 0; f < max_frames; f++ {
		buf_idx := f % num_buffers
		age := if last_drawn_frame[buf_idx] < 0 { 0 } else { f - last_drawn_frame[buf_idx] }

		// Mutate 1..2 random boxes (position or style_digest) on frames > 0.
		mut dcnt := 0
		if f > 0 {
			for i := 0; i < num_boxes; i++ {
				prev_bounds[i] = next_bounds[i]
			}
			// Exercise periodic invalidation on frame 14 to test recovery.
			if f == 14 {
				dt.invalidate()
				for k := 0; k < num_buffers; k++ {
					last_drawn_frame[k] = -1
				}
			}
			mut_cnt := 1 + prng.int_n(2)
			for _ in 0 .. mut_cnt {
				idx := prng.int_n(num_boxes)
				if prng.int_n(2) == 0 {
					// Mutate fill color (style_digest change).
					new_r := u32(30 + prng.int_n(220))
					new_g := u32(30 + prng.int_n(220))
					new_b := u32(30 + prng.int_n(220))
					boxes[idx].style = ui.PaintStyle{
						fill_rgba:       (new_r << 24) | (new_g << 16) | (new_b << 8) | 0xff
						border_rgba:     boxes[idx].style.border_rgba
						border_width_px: boxes[idx].style.border_width_px
						radius_tl:       boxes[idx].style.radius_tl
						radius_tr:       boxes[idx].style.radius_tr
						radius_br:       boxes[idx].style.radius_br
						radius_bl:       boxes[idx].style.radius_bl
						shadow_rgba:     boxes[idx].style.shadow_rgba
						shadow_blur_px:  boxes[idx].style.shadow_blur_px
						shadow_off_x_px: boxes[idx].style.shadow_off_x_px
						shadow_off_y_px: boxes[idx].style.shadow_off_y_px
						opacity_u8:      255
						has_style:       true
					}
				} else {
					// Move box within viewport.
					boxes[idx].rect = ui.Rect{
						x:      i32(4 + prng.int_n(int(vw) - 36))
						y:      i32(4 + prng.int_n(int(vh) - 32))
						width:  boxes[idx].rect.width
						height: boxes[idx].rect.height
					}
				}
			}
			build_scene_bounds(boxes, mut next_bounds)
			for i := 0; i < num_boxes; i++ {
				if !paint_bounds_differs(prev_bounds[i], next_bounds[i]) {
					continue
				}
				if vb_old := visual_bounds_in_viewport(prev_bounds[i], vp) {
					if dcnt < 4 {
						frame_delta_bounds[f * 4 + dcnt] = vb_old
						dcnt++
					}
				}
				if vb_new := visual_bounds_in_viewport(next_bounds[i], vp) {
					if dcnt < 4 {
						frame_delta_bounds[f * 4 + dcnt] = vb_new
						dcnt++
					}
				}
			}
			frame_delta_counts[f] = dcnt
		}

		eff_age := if last_drawn_frame[buf_idx] < 0 { 0 } else { age }
		summary := if f == 0 {
			dt.plan_damage_into(DamageFrameContext{
				buffer_age:   0
				target_valid: true
				clear_opaque: true
				revision:     u64(f + 1)
			}, []PaintBounds{}, next_bounds, mut dst)!
		} else {
			dt.plan_damage_into(DamageFrameContext{
				buffer_age:   eff_age
				target_valid: true
				clear_opaque: true
				revision:     u64(f + 1)
			}, prev_bounds, next_bounds, mut dst)!
		}

		// Render oracle via unconditional full redraw.
		rasterize_scene_into_rect(mut rast, mut oracle, boxes, vp, clear_rgba)!

		// Render target backbuffer via DamageTracker plan.
		if summary.full_redraw {
			rasterize_scene_into_rect(mut rast, mut backbufs[buf_idx], boxes, vp, clear_rgba)!
		} else if !summary.empty {
			partial_hits++
			// Verify strict pairwise disjointness of planned rects.
			for a := 0; a < summary.rect_count; a++ {
				for b := a + 1; b < summary.rect_count; b++ {
					assert !rects_overlap_half_open(dst[a], dst[b])
				}
			}
			// Verify geometric invariant: D_t^(age) >= Union_{j=0..age-1} D_{t-j}.
			for j := 0; j < eff_age; j++ {
				fj := f - j
				for k := 0; k < frame_delta_counts[fj]; k++ {
					req := frame_delta_bounds[fj * 4 + k]
					assert rect_covered_by_disjoint_set(req, dst, summary.rect_count)
				}
			}
			for k := 0; k < summary.rect_count; k++ {
				rasterize_scene_into_rect(mut rast, mut backbufs[buf_idx], boxes, dst[k],
					clear_rgba)!
			}
		}

		// Commit presented frame and assert 100% bit-exact pixel equality with full-redraw oracle!
		dt.commit_presented()!
		last_drawn_frame[buf_idx] = f
		assert_pixels_identical(unsafe { &backbufs[buf_idx] }, &oracle)!
	}
	assert partial_hits > 0
}

fn test_damage_oracle_bit_exact_double_and_triple_buffering() ! {
	// Single-buffer (age=1), double-buffer (age=2), and triple-buffer (age=3) randomized scenes.
	run_multibackbuffer_oracle(1, u64(0x1111222233334444))!
	run_multibackbuffer_oracle(2, u64(0x5555666677778888))!
	run_multibackbuffer_oracle(3, u64(0x9999aaaabbbbcccc))!
}

fn test_damage_resize_forces_full_redraw_then_recovers() ! {
	mut dt := new_damage_tracker(DamageConfig{
		viewport:                  ui.Rect{ x: 0, y: 0, width: 100, height: 100 }
		history_depth:             2
		max_raw_rects:             8
		max_split_rects:           8
		max_output_rects:          4
		full_redraw_area_permille: 600
	})!
	defer {
		dt.destroy()
	}
	mut prev := []PaintBounds{len: 1}
	unsafe { prev.flags.set(.noslices) }
	defer {
		unsafe { prev.free() }
	}
	prev[0] = PaintBounds{
		rect:         ui.Rect{ x: 5, y: 5, width: 10, height: 10 }
		style_digest: 1
	}
	mut dst := []ui.Rect{len: 4}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}

	_ = dt.plan_damage_into(DamageFrameContext{
		buffer_age:   0
		target_valid: true
		clear_opaque: true
		revision:     1
	}, prev, prev, mut dst)!
	dt.commit_presented()!

	// Resize invalidates history and forces full_redraw.
	dt.resize(ui.Rect{ x: 0, y: 0, width: 200, height: 150 })!
	s_after_resize := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     2
	}, prev, prev, mut dst)!
	assert s_after_resize.full_redraw
	dt.commit_presented()!

	// Subsequent unchanged frame with age=1 reports empty (0 rects, no redraw needed).
	s_idle := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     3
	}, prev, prev, mut dst)!
	assert !s_idle.full_redraw
	assert s_idle.empty
	assert s_idle.rect_count == 0
	dt.commit_presented()!
}

fn test_damage_undersized_dst_preserves_prior_pending_plan() ! {
	mut dt := new_damage_tracker(DamageConfig{
		viewport:                  ui.Rect{ x: 0, y: 0, width: 100, height: 100 }
		history_depth:             2
		max_raw_rects:             8
		max_split_rects:           8
		max_output_rects:          4
		full_redraw_area_permille: 600
	})!
	defer {
		dt.destroy()
	}
	mut f0 := []PaintBounds{len: 1}
	mut f1 := []PaintBounds{len: 1}
	mut f2 := []PaintBounds{len: 1}
	unsafe {
		f0.flags.set(.noslices)
		f1.flags.set(.noslices)
		f2.flags.set(.noslices)
	}
	defer {
		unsafe {
			f0.free()
			f1.free()
			f2.free()
		}
	}
	f0[0] = PaintBounds{
		rect:         ui.Rect{ x: 5, y: 5, width: 10, height: 10 }
		style_digest: 1
	}
	f1[0] = PaintBounds{
		rect:         ui.Rect{ x: 25, y: 5, width: 10, height: 10 }
		style_digest: 2
	}
	f2[0] = PaintBounds{
		rect:         ui.Rect{ x: 45, y: 5, width: 10, height: 10 }
		style_digest: 3
	}
	mut dst := []ui.Rect{len: 4}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}
	// Seed history with an initial committed full frame.
	_ = dt.plan_damage_into(DamageFrameContext{
		buffer_age:   0
		target_valid: true
		clear_opaque: true
		revision:     1
	}, f0, f0, mut dst)!
	dt.commit_presented()!

	// Stage valid partial damage plan for f0 -> f1 (2 rects).
	s1 := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     2
	}, f0, f1, mut dst)!
	assert !s1.full_redraw && s1.rect_count == 2

	// Rejected call with undersized dst (len 1 < 2) must be error-atomic: leave sentinel dst and pending plan intact.
	sentinel := ui.Rect{
		x:      77
		y:      88
		width:  9
		height: 11
	}
	mut tiny := []ui.Rect{len: 1, init: sentinel}
	unsafe { tiny.flags.set(.noslices) }
	defer {
		unsafe { tiny.free() }
	}
	if _ := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     3
	}, f1, f2, mut tiny)
	{
		assert false, 'undersized dst must fail with err_limit_exceeded'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert tiny[0] == sentinel

	// Zero-length dst must also fail atomically for nonempty partial damage without disturbing pending state.
	mut zero_dst := []ui.Rect{}
	if _ := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     3
	}, f1, f2, mut zero_dst)
	{
		assert false, 'zero-length dst must fail on nonempty partial damage'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Previously staged valid plan for f0 -> f1 must still commit cleanly and remain intact in history!
	dt.commit_presented()!
	assert dt.committed_count() == 2

	// Next frame with age=2 must include f0 -> f1's committed rects (2 rects covering x=5 and x=25), NOT f1 -> f2!
	s_check := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   2
		target_valid: true
		clear_opaque: true
		revision:     4
	}, f1, f1, mut dst)!
	assert !s_check.full_redraw && s_check.rect_count == 2
	assert dst[0].x == 4 && dst[1].x == 24
	dt.commit_presented()!

	// Zero-length dst succeeds cleanly for empty damage and for full-redraw fallback.
	s_empty := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     5
	}, f1, f1, mut zero_dst)!
	assert !s_empty.full_redraw && s_empty.empty && s_empty.rect_count == 0
	dt.commit_presented()!

	s_full := dt.plan_damage_into(DamageFrameContext{
		buffer_age:   0
		target_valid: true
		clear_opaque: true
		revision:     6
	}, f1, f2, mut zero_dst)!
	assert s_full.full_redraw && !s_full.empty && s_full.rect_count == 0
	dt.commit_presented()!
}

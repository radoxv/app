module raster

import app.ui
import base.errors

struct TileDamagePrng {
mut:
	s u64
}

fn (mut r TileDamagePrng) next() u64 {
	mut x := r.s
	x ^= x >> 12
	x ^= x << 25
	x ^= x >> 27
	r.s = x
	return x * u64(0x2545F4914F6CDD1D)
}

fn (mut r TileDamagePrng) int_n(n int) int {
	return int(r.next() % u64(n))
}

struct TileSceneBox {
mut:
	id    u32
	rect  ui.Rect
	style ui.PaintStyle
}

fn tile_build_scene_bounds(boxes []TileSceneBox, mut out []PaintBounds) {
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

fn tile_rasterize_scene_into_rect(mut rast SoftwareRasterizer, mut surf Surface, boxes []TileSceneBox, damage ui.Rect, clear_rgba u32) ! {
	surf.clear_rect(damage, clear_rgba)!
	for b in boxes {
		rast.rasterize_box(mut surf, b.rect, b.style, damage, true)!
	}
}

fn tile_assert_pixels_identical(a &Surface, b &Surface) ! {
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

fn tile_rect_covered_by_disjoint_set(r ui.Rect, cover []ui.Rect, count int) bool {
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

fn test_tile_damage_config_validation_fails_closed() {
	if mut t := new_tile_damage_tracker(TileDamageConfig{}) {
		t.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	vp := ui.Rect{
		x:      0
		y:      0
		width:  128
		height: 128
	}
	// Unset policy fails closed.
	if mut t := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  vp
		tile_size:                 16
		history_depth:             2
		max_output_rects:          32
		full_redraw_area_permille: 600
		policy:                    .unset
	}) {
		t.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	// Bad tile_size (0 or >1024).
	if mut t := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  vp
		tile_size:                 0
		history_depth:             2
		max_output_rects:          32
		full_redraw_area_permille: 600
		policy:                    .coalesce_strips
	}) {
		t.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if mut t := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  vp
		tile_size:                 2048
		history_depth:             2
		max_output_rects:          32
		full_redraw_area_permille: 600
		policy:                    .coalesce_strips
	}) {
		t.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	// Bad history_depth (0 or 5), permille (0 or 1001), max_output_rects (0).
	if mut t := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  vp
		tile_size:                 16
		history_depth:             5
		max_output_rects:          32
		full_redraw_area_permille: 600
		policy:                    .coalesce_strips
	}) {
		t.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if mut t := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  vp
		tile_size:                 16
		history_depth:             2
		max_output_rects:          32
		full_redraw_area_permille: 0
		policy:                    .coalesce_strips
	}) {
		t.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	// Huge grid fails closed with err_overflow.
	if mut t := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  ui.Rect{ x: 0, y: 0, width: 1_000_000, height: 1_000_000 }
		tile_size:                 1
		history_depth:             2
		max_output_rects:          32
		full_redraw_area_permille: 600
		policy:                    .coalesce_strips
	}) {
		t.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		errors.destroy_error(err)
	}
	// Strip scratch bound enforced consistently at validate() for wide 1-row viewports.
	if mut t := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  ui.Rect{ x: 0, y: 0, width: 1_000_000, height: 1 }
		tile_size:                 1
		history_depth:             1
		max_output_rects:          32
		full_redraw_area_permille: 600
		policy:                    .coalesce_strips
	}) {
		t.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		errors.destroy_error(err)
	}
}

fn test_tile_damage_uninitialized_invalidate_and_dst_atomicity() ! {
	mut z := TileDamageTracker{}
	assert !z.is_valid()
	assert z.tile_cols() == 0
	assert z.tile_rows() == 0
	assert z.committed_count() == 0
	sentinel := ui.Rect{
		x:      9
		y:      9
		width:  9
		height: 9
	}
	mut dst := []ui.Rect{len: 8, init: sentinel}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}
	if _ := z.plan_rects_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
	}, []ui.Rect{}, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := z.commit_presented() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	z.destroy()

	vp := ui.Rect{
		x:      0
		y:      0
		width:  128
		height: 128
	}
	mut tt := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  vp
		tile_size:                 16
		history_depth:             2
		max_output_rects:          16
		full_redraw_area_permille: 400
		policy:                    .coalesce_strips
	})!
	defer {
		tt.destroy()
	}
	assert tt.tile_cols() == 8
	assert tt.tile_rows() == 8

	// Commit without plan fails closed.
	if _ := tt.commit_presented() {
		assert false
	} else {
		assert errors.code_of(err) == err_damage_invalid
		errors.destroy_error(err)
	}

	// Prime frame 0 (full redraw) and commit.
	s0 := tt.plan_rects_into(DamageFrameContext{
		buffer_age:   0
		target_valid: true
		clear_opaque: true
		revision:     1
	}, []ui.Rect{}, mut dst)!
	assert s0.full_redraw
	assert dst[0] == sentinel
	tt.commit_presented()!
	assert tt.committed_count() == 1

	// Undersized dst fails atomically with err_limit_exceeded and clears pending.
	mut tiny_dst := []ui.Rect{len: 1, init: sentinel}
	unsafe { tiny_dst.flags.set(.noslices) }
	defer {
		unsafe { tiny_dst.free() }
	}
	mut two_rects := []ui.Rect{len: 2}
	unsafe { two_rects.flags.set(.noslices) }
	defer {
		unsafe { two_rects.free() }
	}
	two_rects[0] = ui.Rect{
		x:      2
		y:      2
		width:  4
		height: 4
	}
	two_rects[1] = ui.Rect{
		x:      80
		y:      80
		width:  4
		height: 4
	}
	if _ := tt.plan_rects_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     2
	}, two_rects, mut tiny_dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert tiny_dst[0] == sentinel
	if _ := tt.commit_presented() {
		assert false
	} else {
		assert errors.code_of(err) == err_damage_invalid
		errors.destroy_error(err)
	}

	// Valid plan A followed by rejected replan B (undersized dst) preserves pending plan A atomically.
	mut one_rect := []ui.Rect{len: 1}
	unsafe { one_rect.flags.set(.noslices) }
	defer {
		unsafe { one_rect.free() }
	}
	one_rect[0] = ui.Rect{
		x:      16
		y:      16
		width:  8
		height: 8
	}
	sa := tt.plan_rects_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     21
	}, one_rect, mut dst)!
	assert !sa.full_redraw && sa.rect_count == 1
	if _ := tt.plan_rects_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     22
	}, two_rects, mut tiny_dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert tiny_dst[0] == sentinel
	// Plan A is still pending and commits cleanly.
	tt.commit_presented()!
	assert tt.committed_count() == 2

	// Area permille fallback leaves dst untouched.
	dst[0] = sentinel
	mut big := []ui.Rect{len: 1}
	unsafe { big.flags.set(.noslices) }
	defer {
		unsafe { big.free() }
	}
	big[0] = ui.Rect{
		x:      0
		y:      0
		width:  96
		height: 96
	}
	s_area := tt.plan_rects_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     3
	}, big, mut dst)!
	assert s_area.full_redraw
	assert s_area.rect_count == 0
	assert dst[0] == sentinel

	// Invalid dirty rect fails atomically.
	mut bad := []ui.Rect{len: 1}
	unsafe { bad.flags.set(.noslices) }
	defer {
		unsafe { bad.free() }
	}
	bad[0] = ui.Rect{
		x:      0
		y:      0
		width:  -5
		height: 10
	}
	if _ := tt.plan_rects_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     4
	}, bad, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_damage_invalid
		errors.destroy_error(err)
	}

	// Invalidate resets committed_count to 0 and rejects unplanned commit.
	tt.invalidate()
	assert tt.committed_count() == 0
	if _ := tt.commit_presented() {
		assert false
	} else {
		assert errors.code_of(err) == err_damage_invalid
		errors.destroy_error(err)
	}
}

fn verify_multiword_viewport_case(vp ui.Rect, pol TileDamagePolicy) ! {
	mut tt := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  vp
		tile_size:                 8
		history_depth:             2
		max_output_rects:          2048
		full_redraw_area_permille: 1000
		policy:                    pol
	})!
	defer {
		tt.destroy()
	}
	mut dst := []ui.Rect{len: 2048}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}
	_ = tt.plan_rects_into(DamageFrameContext{
		buffer_age:   0
		target_valid: true
		clear_opaque: true
		revision:     1
	}, []ui.Rect{}, mut dst)!
	tt.commit_presented()!

	// Rects spanning bit 63->64 word boundary, full word 0..127, and right/bottom clipped edge.
	mut dirty := []ui.Rect{len: 4}
	unsafe { dirty.flags.set(.noslices) }
	defer {
		unsafe { dirty.free() }
	}
	dirty[0] = ui.Rect{
		x:      vp.x + 500
		y:      vp.y + 0
		width:  40
		height: 20
	}
	dirty[1] = ui.Rect{
		x:      vp.x + 0
		y:      vp.y + 16
		width:  vp.width
		height: 10
	}
	dirty[2] = ui.Rect{
		x:      vp.x + vp.width - 5
		y:      vp.y + vp.height - 5
		width:  20
		height: 20
	}
	dirty[3] = ui.Rect{
		x:      vp.x + 12
		y:      vp.y + 0
		width:  10
		height: 16
	}
	sum := tt.plan_rects_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     2
	}, dirty, mut dst)!
	assert !sum.empty
	if !sum.full_redraw {
		mut area_sum := u64(0)
		for a := 0; a < sum.rect_count; a++ {
			ra := dst[a]
			assert vp.contains_rect(ra)
			area_sum += rect_area_u64(ra)
			if a > 0 {
				assert rect_before_ui(dst[a - 1], ra)
			}
			for b := a + 1; b < sum.rect_count; b++ {
				assert !rects_overlap_half_open(ra, dst[b])
			}
		}
		assert area_sum == sum.dirty_area
		// Every dirty pixel clipped to viewport must be covered!
		for dr in dirty {
			mut rx0 := i64(dr.x)
			mut ry0 := i64(dr.y)
			mut rx1 := rx0 + i64(dr.width)
			mut ry1 := ry0 + i64(dr.height)
			if rx0 < i64(vp.x) {
				rx0 = i64(vp.x)
			}
			if ry0 < i64(vp.y) {
				ry0 = i64(vp.y)
			}
			if rx1 > i64(vp.x) + i64(vp.width) {
				rx1 = i64(vp.x) + i64(vp.width)
			}
			if ry1 > i64(vp.y) + i64(vp.height) {
				ry1 = i64(vp.y) + i64(vp.height)
			}
			if rx1 > rx0 && ry1 > ry0 {
				clipped := ui.Rect{
					x:      i32(rx0)
					y:      i32(ry0)
					width:  i32(rx1 - rx0)
					height: i32(ry1 - ry0)
				}
				assert tile_rect_covered_by_disjoint_set(clipped, dst, sum.rect_count)
			}
		}
	}
	tt.commit_presented()!
}

fn test_tile_damage_multiword_word_boundaries_and_non_aligned_viewport() ! {
	// Exercise cols > 64 (words_per_row = 3), exact 64-col multiple, and non-zero viewport origin.
	viewports := [
		ui.Rect{
			x:      -12
			y:      7
			width:  1050
			height: 91
		},
		ui.Rect{
			x:      0
			y:      0
			width:  512
			height: 64
		},
		ui.Rect{
			x:      0
			y:      0
			width:  1024
			height: 48
		},
	]
	defer {
		unsafe { (&array(&viewports)).free() }
	}
	pols := [TileDamagePolicy.coalesce_strips, TileDamagePolicy.per_tile]
	defer {
		unsafe { (&array(&pols)).free() }
	}
	for vp in viewports {
		for pol in pols {
			verify_multiword_viewport_case(vp, pol)!
		}
	}
}

fn run_tile_multibackbuffer_oracle(num_buffers int, policy TileDamagePolicy, tile_size i32, seed u64) ! {
	vw := i32(150)
	vh := i32(118)
	vp := ui.Rect{
		x:      0
		y:      0
		width:  vw
		height: vh
	}
	clear_rgba := u32(0x182028ff)
	mut prng := TileDamagePrng{
		s: seed
	}
	mut tt := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  vp
		tile_size:                 tile_size
		history_depth:             num_buffers
		max_output_rects:          256
		full_redraw_area_permille: 850
		policy:                    policy
	})!
	defer {
		tt.destroy()
	}
	mut rast := new_software_rasterizer(RasterConfig{
		max_clip_depth:   8
		max_damage_rects: 256
		clear_rgba:       clear_rgba
	})!
	defer {
		rast.destroy()
	}
	mut backbufs := []Surface{cap: num_buffers}
	unsafe { backbufs.flags.set(.noslices) }
	mut last_drawn := []int{len: num_buffers, init: -1}
	unsafe { last_drawn.flags.set(.noslices) }
	defer {
		for i := 0; i < backbufs.len; i++ {
			backbufs[i].destroy()
		}
		unsafe {
			backbufs.free()
			last_drawn.free()
		}
	}
	for _ in 0 .. num_buffers {
		backbufs << new_surface(vw, vh)!
	}
	mut oracle := new_surface(vw, vh)!
	defer {
		oracle.destroy()
	}

	num_boxes := 10
	mut boxes := []TileSceneBox{len: num_boxes}
	unsafe { boxes.flags.set(.noslices) }
	defer {
		unsafe { boxes.free() }
	}
	for i := 0; i < num_boxes; i++ {
		boxes[i] = TileSceneBox{
			id:    u32(i + 1)
			rect:  ui.Rect{
				x:      i32(4 + (i % 4) * 34)
				y:      i32(4 + (i / 4) * 34)
				width:  20
				height: 18
			}
			style: ui.PaintStyle{
				fill_rgba:       (u32(50 + i * 19) << 24) | (u32(80 + i * 13) << 16) | (u32(210 - i * 11) << 8) | 0xff
				border_rgba:     0xffffffff
				border_width_px: i32(i % 2)
				radius_tl:       u16((i * 2) % 6)
				radius_tr:       u16((i * 3) % 6)
				radius_br:       u16((i * 2) % 6)
				radius_bl:       u16((i * 3) % 6)
				shadow_rgba:     if i % 4 == 0 { u32(0x00000077) } else { u32(0) }
				shadow_blur_px:  if i % 4 == 0 { i32(2) } else { i32(0) }
				shadow_off_x_px: 1
				shadow_off_y_px: 1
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
	tile_build_scene_bounds(boxes, mut next_bounds)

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
	mut dst := []ui.Rect{len: 256}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}
	mut partial_hits := 0

	for f := 0; f < max_frames; f++ {
		buf_idx := f % num_buffers
		age := if last_drawn[buf_idx] < 0 { 0 } else { f - last_drawn[buf_idx] }
		mut dcnt := 0
		if f > 0 {
			for i := 0; i < num_boxes; i++ {
				prev_bounds[i] = next_bounds[i]
			}
			if f == 13 {
				tt.invalidate()
				for k := 0; k < num_buffers; k++ {
					last_drawn[k] = -1
				}
			}
			idx := prng.int_n(num_boxes)
			if prng.int_n(2) == 0 {
				nr := u32(30 + prng.int_n(210))
				ng := u32(30 + prng.int_n(210))
				nb := u32(30 + prng.int_n(210))
				boxes[idx].style = ui.PaintStyle{
					fill_rgba:       (nr << 24) | (ng << 16) | (nb << 8) | 0xff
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
				boxes[idx].rect = ui.Rect{
					x:      i32(4 + prng.int_n(int(vw) - 28))
					y:      i32(4 + prng.int_n(int(vh) - 26))
					width:  boxes[idx].rect.width
					height: boxes[idx].rect.height
				}
			}
			tile_build_scene_bounds(boxes, mut next_bounds)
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

		eff_age := if last_drawn[buf_idx] < 0 { 0 } else { age }
		sum := if f == 0 {
			tt.plan_damage_into(DamageFrameContext{
				buffer_age:   0
				target_valid: true
				clear_opaque: true
				revision:     u64(f + 1)
			}, []PaintBounds{}, next_bounds, mut dst)!
		} else {
			tt.plan_damage_into(DamageFrameContext{
				buffer_age:   eff_age
				target_valid: true
				clear_opaque: true
				revision:     u64(f + 1)
			}, prev_bounds, next_bounds, mut dst)!
		}

		tile_rasterize_scene_into_rect(mut rast, mut oracle, boxes, vp, clear_rgba)!
		if sum.full_redraw {
			tile_rasterize_scene_into_rect(mut rast, mut backbufs[buf_idx], boxes, vp,
				clear_rgba)!
		} else if !sum.empty {
			partial_hits++
			mut area_sum := u64(0)
			for a := 0; a < sum.rect_count; a++ {
				assert vp.contains_rect(dst[a])
				area_sum += rect_area_u64(dst[a])
				for b := a + 1; b < sum.rect_count; b++ {
					assert !rects_overlap_half_open(dst[a], dst[b])
				}
			}
			assert area_sum == sum.dirty_area
			// Conservative superset coverage of every changed rect in window 0..eff_age-1.
			for j := 0; j < eff_age; j++ {
				fj := f - j
				for k := 0; k < frame_delta_counts[fj]; k++ {
					req := frame_delta_bounds[fj * 4 + k]
					assert tile_rect_covered_by_disjoint_set(req, dst, sum.rect_count)
				}
			}
			for k := 0; k < sum.rect_count; k++ {
				tile_rasterize_scene_into_rect(mut rast, mut backbufs[buf_idx], boxes,
					dst[k], clear_rgba)!
			}
		}
		tt.commit_presented()!
		last_drawn[buf_idx] = f
		tile_assert_pixels_identical(unsafe { &backbufs[buf_idx] }, &oracle)!
	}
	assert partial_hits > 0
}

fn test_tile_damage_oracle_bit_exact_policies_and_backbuffers() ! {
	run_tile_multibackbuffer_oracle(1, .coalesce_strips, 16, u64(0x1020304050607080))!
	run_tile_multibackbuffer_oracle(2, .coalesce_strips, 16, u64(0x2030405060708090))!
	run_tile_multibackbuffer_oracle(3, .coalesce_strips, 12, u64(0x30405060708090a0))!
	run_tile_multibackbuffer_oracle(2, .per_tile, 16, u64(0x405060708090a0b0))!
}

fn test_tile_damage_resize_atomic_and_scattered_500_rects() ! {
	vp := ui.Rect{
		x:      0
		y:      0
		width:  1920
		height: 1080
	}
	mut tt := new_tile_damage_tracker(TileDamageConfig{
		viewport:                  vp
		tile_size:                 32
		history_depth:             2
		max_output_rects:          1024
		full_redraw_area_permille: 850
		policy:                    .coalesce_strips
	})!
	defer {
		tt.destroy()
	}
	mut dst := []ui.Rect{len: 1024}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}
	_ = tt.plan_rects_into(DamageFrameContext{
		buffer_age:   0
		target_valid: true
		clear_opaque: true
		revision:     1
	}, []ui.Rect{}, mut dst)!
	tt.commit_presented()!

	// Invalid resize leaves tracker completely unchanged.
	if _ := tt.resize(ui.Rect{ x: 0, y: 0, width: 0, height: 100 }) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	assert tt.committed_count() == 1
	assert tt.config().viewport == vp

	// 500 scattered dirty rects stay partial, disjoint, and cover every dirty pixel.
	mut prng := TileDamagePrng{
		s: u64(0xabcdef0123456789)
	}
	mut scattered := []ui.Rect{len: 500}
	unsafe { scattered.flags.set(.noslices) }
	defer {
		unsafe { scattered.free() }
	}
	for i := 0; i < 500; i++ {
		scattered[i] = ui.Rect{
			x:      i32(prng.int_n(1890))
			y:      i32(prng.int_n(1050))
			width:  i32(4 + prng.int_n(20))
			height: i32(4 + prng.int_n(20))
		}
	}
	sum := tt.plan_rects_into(DamageFrameContext{
		buffer_age:   1
		target_valid: true
		clear_opaque: true
		revision:     2
	}, scattered, mut dst)!
	assert !sum.full_redraw
	assert !sum.empty
	assert sum.rect_count > 0 && sum.rect_count <= 1024
	for a := 0; a < sum.rect_count; a++ {
		assert vp.contains_rect(dst[a])
		for b := a + 1; b < sum.rect_count; b++ {
			assert !rects_overlap_half_open(dst[a], dst[b])
		}
	}
	for i := 0; i < 500; i++ {
		assert tile_rect_covered_by_disjoint_set(scattered[i], dst, sum.rect_count)
	}
	tt.commit_presented()!

	// Valid resize updates grid dimensions and invalidates history.
	tt.resize(ui.Rect{ x: 0, y: 0, width: 640, height: 360 })!
	assert tt.tile_cols() == 20
	assert tt.tile_rows() == 12
	assert tt.committed_count() == 0
}

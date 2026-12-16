module main

import app.raster
import app.ui
import base.context as bctx
import base.errors
import drift_v
import x.json2

fn surfaces_equal(a &raster.Surface, b &raster.Surface) bool {
	if a.width() != b.width() || a.height() != b.height() {
		return false
	}
	va := a.pixels_view()
	vb := b.pixels_view()
	if va.len() != vb.len() {
		return false
	}
	pa := unsafe { &u32(va.raw_ptr()) }
	pb := unsafe { &u32(vb.raw_ptr()) }
	for i := 0; i < va.len(); i++ {
		if unsafe { pa[i] != pb[i] } {
			return false
		}
	}
	return true
}

fn build_moving_box_view(spacer_h i32, fill u32) !ui.View {
	mut v := ui.new_view(ui.ViewConfig{
		max_nodes:         4
		render_mode:       .immediate
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    64
	})!
	v.add_node(ui.NodeSpec{
		id:        1
		direction: .column
		align:     .start
		padding:   2
		width:     ui.SizeConstraint{ mode: .fill }
		height:    ui.SizeConstraint{ mode: .fill }
		a11y:      ui.A11yProps{ role: .window, label: 'w' }
		style:     ui.PaintStyle{
			fill_rgba:  0x101010ff
			opacity_u8: 255
			has_style:  true
		}
	}) or {
		v.destroy()
		return err
	}
	v.add_node(ui.NodeSpec{
		id:        2
		parent_id: 1
		direction: .row
		align:     .start
		width:     ui.SizeConstraint{ mode: .fixed, value: 8 }
		height:    ui.SizeConstraint{ mode: .fixed, value: spacer_h }
		a11y:      ui.A11yProps{ role: .container }
	}) or {
		v.destroy()
		return err
	}
	v.add_node(ui.NodeSpec{
		id:        3
		parent_id: 1
		direction: .row
		align:     .start
		width:     ui.SizeConstraint{ mode: .fixed, value: 24 }
		height:    ui.SizeConstraint{ mode: .fixed, value: 12 }
		a11y:      ui.A11yProps{ role: .container }
		style:     ui.PaintStyle{
			fill_rgba:       fill
			border_rgba:     0xffffffff
			border_width_px: 1
			radius_tl:       2
			radius_tr:       2
			radius_br:       2
			radius_bl:       2
			opacity_u8:      255
			has_style:       true
		}
	}) or {
		v.destroy()
		return err
	}
	return v
}

fn fill_bounds_from_frame(frame &ui.RenderFrameView, mut out []raster.PaintBounds) !int {
	cnt := frame.len()
	mut n := 0
	for i := 0; i < cnt; i++ {
		cmd := frame.at(i)!
		if cmd.kind == .fill_rect {
			out[n] = raster.paint_bounds_from_cmd(cmd, ui.Rect{}, 1, u32(n))
			n++
		}
	}
	return n
}

fn run_app_raster_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut status := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	observed_writes := []string{}

	match op {
		'raster_zero_surface' {
			if mut s := raster.new_surface(0, 16) {
				s.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'raster_surface_undersized_copy' {
			mut s := raster.new_surface(2, 2)!
			defer {
				s.destroy()
			}
			s.clear(0x112233ff)!
			mut dst := []u8{len: 8, init: u8(0xaa)}
			unsafe { dst.flags.set(.noslices) }
			defer {
				unsafe { dst.free() }
			}
			if _ := s.copy_rgba8_into(mut dst) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut untouched := true
			for b in dst {
				if b != u8(0xaa) {
					untouched = false
					break
				}
			}
			bool_out = untouched
		}
		'raster_sdf_nine_slice_bit_exact' {
			mut s_fast := raster.new_surface(64, 64)!
			defer {
				s_fast.destroy()
			}
			mut s_naive := raster.new_surface(64, 64)!
			defer {
				s_naive.destroy()
			}
			s_fast.clear(0x101820ff)!
			s_naive.clear(0x101820ff)!
			mut rast := raster.new_software_rasterizer(raster.RasterConfig{
				max_clip_depth:   4
				max_damage_rects: 8
				clear_rgba:       0x101820ff
			})!
			defer {
				rast.destroy()
			}
			box := ui.Rect{
				x:      8
				y:      8
				width:  48
				height: 48
			}
			full := ui.Rect{
				x:      0
				y:      0
				width:  64
				height: 64
			}
			style := ui.PaintStyle{
				fill_rgba:       0x336699ff
				border_rgba:     0xffcc00ff
				border_width_px: 2
				radius_tl:       4
				radius_tr:       8
				radius_br:       12
				radius_bl:       6
				shadow_rgba:     0x00000080
				shadow_blur_px:  4
				shadow_off_x_px: 2
				shadow_off_y_px: 2
				opacity_u8:      255
				has_style:       true
			}
			rast.rasterize_box(mut s_fast, box, style, full, true)!
			rast.rasterize_box(mut s_naive, box, style, full, false)!
			bool_out = surfaces_equal(&s_fast, &s_naive)
			center_px := s_fast.pixel_at(32, 32)!
			outside_px := s_fast.pixel_at(0, 0)!
			bool_sec = center_px == 0x336699ff && outside_px == 0x101820ff
			int_out = i64(s_fast.pixel_count())
		}
		'raster_clip_overflow' {
			mut rast := raster.new_software_rasterizer(raster.RasterConfig{
				max_clip_depth:   1
				max_damage_rects: 4
				clear_rgba:       0x000000ff
			})!
			defer {
				rast.destroy()
			}
			rast.clip_push(ui.Rect{ x: 0, y: 0, width: 32, height: 32 })!
			if _ := rast.clip_push(ui.Rect{ x: 4, y: 4, width: 16, height: 16 }) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(rast.clip_depth())
		}
		'raster_clip_intersection' {
			mut s := raster.new_surface(32, 32)!
			defer {
				s.destroy()
			}
			s.clear(0x000000ff)!
			mut rast := raster.new_software_rasterizer(raster.RasterConfig{
				max_clip_depth:   4
				max_damage_rects: 4
				clear_rgba:       0x000000ff
			})!
			defer {
				rast.destroy()
			}
			rast.clip_push(ui.Rect{ x: 4, y: 4, width: 20, height: 20 })!
			rast.clip_push(ui.Rect{ x: 10, y: 10, width: 20, height: 20 })!
			c := rast.current_clip() or { ui.Rect{} }
			text_out = '${c.x},${c.y},${c.width},${c.height}'
			full := ui.Rect{
				x:      0
				y:      0
				width:  32
				height: 32
			}
			style := ui.PaintStyle{
				fill_rgba:  0x00ff00ff
				opacity_u8: 255
				has_style:  true
			}
			rast.rasterize_box(mut s, full, style, full, true)!
			in_px := s.pixel_at(12, 12)!
			out_px := s.pixel_at(6, 6)!
			bool_out = in_px == 0x00ff00ff && out_px == 0x000000ff
			rast.clip_pop()!
			rast.clip_pop()!
			if _ := rast.clip_pop() {
				int_out = 0
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
		}
		'raster_damaged_render_disjoint_and_fallback' {
			mut v := build_moving_box_view(8, 0x2255ccff)!
			defer {
				v.destroy()
			}
			mut ws := ui.new_layout_workspace(8)!
			defer {
				ws.destroy()
			}
			vp := ui.Rect{
				x:      0
				y:      0
				width:  64
				height: 64
			}
			frame := v.render_into(vp, mut ws)!
			mut rast := raster.new_software_rasterizer(raster.RasterConfig{
				max_clip_depth:   4
				max_damage_rects: 8
				clear_rgba:       0x080808ff
			})!
			defer {
				rast.destroy()
			}
			mut s_full := raster.new_surface(64, 64)!
			defer {
				s_full.destroy()
			}
			mut s_part := raster.new_surface(64, 64)!
			defer {
				s_part.destroy()
			}
			mut s_ov := raster.new_surface(64, 64)!
			defer {
				s_ov.destroy()
			}
			rast.render_frame(mut s_full, &frame)!

			mut disjoint := []ui.Rect{cap: 2}
			unsafe { disjoint.flags.set(.noslices) }
			defer {
				unsafe { disjoint.free() }
			}
			disjoint << ui.Rect{
				x:      0
				y:      0
				width:  32
				height: 64
			}
			disjoint << ui.Rect{
				x:      32
				y:      0
				width:  32
				height: 64
			}
			rep1 := rast.render_frame_damaged(mut s_part, &frame, disjoint, false)!
			bool_out = rep1.used_partial_damage && !rep1.full_redraw && rep1.rects_rendered == 2
				&& surfaces_equal(&s_full, &s_part)

			mut overlap := []ui.Rect{cap: 2}
			unsafe { overlap.flags.set(.noslices) }
			defer {
				unsafe { overlap.free() }
			}
			overlap << ui.Rect{
				x:      0
				y:      0
				width:  40
				height: 64
			}
			overlap << ui.Rect{
				x:      20
				y:      0
				width:  44
				height: 64
			}
			rep2 := rast.render_frame_damaged(mut s_ov, &frame, overlap, false)!
			bool_sec = !rep2.used_partial_damage && rep2.full_redraw
				&& surfaces_equal(&s_full, &s_ov)
			fb_tag := if rep2.full_redraw { 'full' } else { 'partial' }
			text_out = 'partial:${rep1.rects_rendered}|fallback:${fb_tag}'
		}
		'raster_adapter_zero_config' {
			if mut a := raster.new_software_window_adapter(raster.SoftwareAdapterConfig{}) {
				a.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'raster_software_adapter_window_bridge' {
			mut ad := raster.new_software_window_adapter(raster.SoftwareAdapterConfig{
				width:      32
				height:     32
				max_events: 4
				thread_id:  77
				raster:     raster.RasterConfig{
					max_clip_depth:   4
					max_damage_rects: 8
					clear_rgba:       0x050505ff
				}
			})!
			defer {
				ad.destroy()
			}
			aref := ad.adapter_ref()!
			mut w := ui.open_window(ui.WindowConfig{
				title:      'sw'
				viewport:   ui.Rect{ width: 32, height: 32 }
				max_events: 4
			}, aref)!
			defer {
				w.destroy()
			}
			bool_out = w.has_builtin_native_backend()
			ad.push_event(ui.UiEvent{
				kind:     .key_down
				key_code: 13
			})!
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			mut got := ui.UiEvent{}
			has_ev := w.poll_event_into(mut bctx_val, mut got)!

			mut v := ui.new_view(ui.ViewConfig{
				max_nodes:         4
				render_mode:       .immediate
				glyph_cell_width:  8
				glyph_cell_height: 16
				max_text_bytes:    64
			})!
			defer {
				v.destroy()
			}
			v.add_node(ui.NodeSpec{
				id:        1
				direction: .column
				align:     .stretch
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fill }
				a11y:      ui.A11yProps{ role: .window, label: 'w' }
				style:     ui.PaintStyle{
					fill_rgba:  0x22aa44ff
					opacity_u8: 255
					has_style:  true
				}
			})!
			mut ws := ui.new_layout_workspace(4)!
			defer {
				ws.destroy()
			}
			vp := ui.Rect{
				x:      0
				y:      0
				width:  32
				height: 32
			}
			frame := v.render_into(vp, mut ws)!
			w.present_damaged(&frame, []ui.Rect{}, true)!
			px := ad.surface().pixel_at(16, 16)!
			bool_sec = w.supports_damaged_present() && has_ev && got.key_code == 13
				&& px == 0x22aa44ff
			int_out = i64(ad.presented_frames())
			int_sec = i64(ad.damaged_frames())
			status = if px == 0x22aa44ff { 'rendered' } else { 'mismatch' }
		}
		'raster_damage_invalid_config' {
			if mut dt := raster.new_damage_tracker(raster.DamageConfig{
				viewport:                  ui.Rect{ width: 100, height: 100 }
				history_depth:             2
				max_raw_rects:             8
				max_split_rects:           16
				max_output_rects:          8
				full_redraw_area_permille: 0
			}) {
				dt.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'raster_damage_multi_backbuffer_bit_exact' {
			vp := ui.Rect{
				x:      0
				y:      0
				width:  64
				height: 64
			}
			mut dt := raster.new_damage_tracker(raster.DamageConfig{
				viewport:                  vp
				history_depth:             2
				max_raw_rects:             16
				max_split_rects:           32
				max_output_rects:          16
				full_redraw_area_permille: 850
			})!
			defer {
				dt.destroy()
			}
			mut rast := raster.new_software_rasterizer(raster.RasterConfig{
				max_clip_depth:   4
				max_damage_rects: 16
				clear_rgba:       0x000000ff
			})!
			defer {
				rast.destroy()
			}
			mut s0 := raster.new_surface(64, 64)!
			defer {
				s0.destroy()
			}
			mut s1 := raster.new_surface(64, 64)!
			defer {
				s1.destroy()
			}
			mut s_oracle := raster.new_surface(64, 64)!
			defer {
				s_oracle.destroy()
			}
			mut ws := ui.new_layout_workspace(8)!
			defer {
				ws.destroy()
			}
			mut prev_b := []raster.PaintBounds{len: 4}
			unsafe { prev_b.flags.set(.noslices) }
			defer {
				unsafe { prev_b.free() }
			}
			mut next_b := []raster.PaintBounds{len: 4}
			unsafe { next_b.flags.set(.noslices) }
			defer {
				unsafe { next_b.free() }
			}
			mut planned := []ui.Rect{len: 16}
			unsafe { planned.flags.set(.noslices) }
			defer {
				unsafe { planned.free() }
			}
			mut check_clamped := []ui.Rect{len: 16}
			unsafe { check_clamped.flags.set(.noslices) }
			defer {
				unsafe { check_clamped.free() }
			}
			mut prev_len := 0
			mut all_exact := true
			mut all_partial_disjoint := true
			pad_ys := [i32(2), 14, 28, 42]!
			fills := [u32(0xdd3333ff), 0x33dd33ff, 0x3366ddff, 0xdddd33ff]!

			for f := 0; f < 4; f++ {
				mut v := build_moving_box_view(pad_ys[f], fills[f])!
				frame := v.render_into(vp, mut ws)!
				next_len := fill_bounds_from_frame(&frame, mut next_b)!
				age := if f < 2 { 0 } else { 2 }
				sum := dt.plan_damage_into(raster.DamageFrameContext{
					buffer_age:   age
					target_valid: true
					clear_opaque: true
					revision:     u64(f + 1)
				}, prev_b[..prev_len], next_b[..next_len], mut planned)!

				if f >= 2 {
					if sum.full_redraw || sum.empty || sum.rect_count <= 0 {
						all_partial_disjoint = false
					} else {
						cl := raster.clamp_disjoint_rects(planned[..sum.rect_count], 64,
							64, 16, mut check_clamped)!
						if cl.status != .valid_disjoint || cl.count != sum.rect_count {
							all_partial_disjoint = false
						}
					}
				}
				rast.render_frame(mut s_oracle, &frame)!
				if f % 2 == 0 {
					_ = rast.render_frame_damaged(mut s0, &frame, planned[..sum.rect_count],
						sum.full_redraw)!
					if !surfaces_equal(&s0, &s_oracle) {
						all_exact = false
					}
				} else {
					_ = rast.render_frame_damaged(mut s1, &frame, planned[..sum.rect_count],
						sum.full_redraw)!
					if !surfaces_equal(&s1, &s_oracle) {
						all_exact = false
					}
				}
				dt.commit_presented()!
				for k := 0; k < next_len; k++ {
					prev_b[k] = next_b[k]
				}
				prev_len = next_len
				v.destroy()
			}
			bool_out = all_exact
			bool_sec = all_partial_disjoint
			int_out = i64(dt.committed_count())
		}
		'raster_damage_split_and_area_fallback' {
			vp := ui.Rect{
				x:      0
				y:      0
				width:  100
				height: 100
			}
			// Part A: max_split_rects anti-explosion ceiling triggers atomic full_redraw without mutating dst.
			mut dt_split := raster.new_damage_tracker(raster.DamageConfig{
				viewport:                  vp
				history_depth:             2
				max_raw_rects:             16
				max_split_rects:           3
				max_output_rects:          3
				full_redraw_area_permille: 900
			})!
			defer {
				dt_split.destroy()
			}
			sentinel := ui.Rect{
				x:      7
				y:      7
				width:  7
				height: 7
			}
			mut dst := []ui.Rect{len: 8, init: sentinel}
			unsafe { dst.flags.set(.noslices) }
			defer {
				unsafe { dst.free() }
			}
			// Commit baseline frame first.
			_ = dt_split.plan_damage_into(raster.DamageFrameContext{
				buffer_age:   0
				target_valid: true
				clear_opaque: true
				revision:     1
			}, []raster.PaintBounds{}, []raster.PaintBounds{}, mut dst)!
			dt_split.commit_presented()!

			mut staggered := []raster.PaintBounds{cap: 5}
			unsafe { staggered.flags.set(.noslices) }
			defer {
				unsafe { staggered.free() }
			}
			for i := 0; i < 5; i++ {
				staggered << raster.PaintBounds{
					rect:         ui.Rect{
						x:      i32(i * 6)
						y:      i32(i * 6)
						width:  14
						height: 14
					}
					style_digest: u64(i + 1)
					order_key:    u32(i)
				}
			}
			sum_split := dt_split.plan_damage_into(raster.DamageFrameContext{
				buffer_age:   1
				target_valid: true
				clear_opaque: true
				revision:     2
			}, []raster.PaintBounds{}, staggered, mut dst)!
			bool_out = sum_split.full_redraw && sum_split.rect_count == 0 && dst[0] == sentinel

			// Part B: full_redraw_area_permille ceiling triggers atomic full_redraw.
			mut dt_area := raster.new_damage_tracker(raster.DamageConfig{
				viewport:                  vp
				history_depth:             2
				max_raw_rects:             16
				max_split_rects:           16
				max_output_rects:          8
				full_redraw_area_permille: 200
			})!
			defer {
				dt_area.destroy()
			}
			_ = dt_area.plan_damage_into(raster.DamageFrameContext{
				buffer_age:   0
				target_valid: true
				clear_opaque: true
				revision:     1
			}, []raster.PaintBounds{}, []raster.PaintBounds{}, mut dst)!
			dt_area.commit_presented()!
			mut big := []raster.PaintBounds{cap: 1}
			unsafe { big.flags.set(.noslices) }
			defer {
				unsafe { big.free() }
			}
			big << raster.PaintBounds{
				rect:         ui.Rect{ x: 10, y: 10, width: 60, height: 60 }
				style_digest: 99
				order_key:    1
			}
			sum_area := dt_area.plan_damage_into(raster.DamageFrameContext{
				buffer_age:   1
				target_valid: true
				clear_opaque: true
				revision:     2
			}, []raster.PaintBounds{}, big, mut dst)!
			bool_sec = sum_area.full_redraw && sum_area.rect_count == 0 && dst[0] == sentinel
			status = 'split_and_area_fallback'
		}
		'raster_damage_invalidate_and_unplanned_commit' {
			vp := ui.Rect{
				x:      0
				y:      0
				width:  64
				height: 64
			}
			mut dt := raster.new_damage_tracker(raster.DamageConfig{
				viewport:                  vp
				history_depth:             2
				max_raw_rects:             8
				max_split_rects:           8
				max_output_rects:          4
				full_redraw_area_permille: 500
			})!
			defer {
				dt.destroy()
			}
			mut dst := []ui.Rect{len: 4}
			unsafe { dst.flags.set(.noslices) }
			defer {
				unsafe { dst.free() }
			}
			_ = dt.plan_damage_into(raster.DamageFrameContext{
				buffer_age:   0
				target_valid: true
				clear_opaque: true
				revision:     1
			}, []raster.PaintBounds{}, []raster.PaintBounds{}, mut dst)!
			dt.commit_presented()!
			dt.invalidate()
			int_out = i64(dt.committed_count())
			if _ := dt.commit_presented() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'raster_tile_damage_invalid_config' {
			if mut tt := raster.new_tile_damage_tracker(raster.TileDamageConfig{
				viewport:                  ui.Rect{ x: 0, y: 0, width: 64, height: 64 }
				tile_size:                 16
				history_depth:             2
				max_output_rects:          16
				full_redraw_area_permille: 600
				policy:                    .unset
			}) {
				tt.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'raster_tile_damage_multi_backbuffer_bit_exact' {
			vp := ui.Rect{
				x:      0
				y:      0
				width:  64
				height: 64
			}
			mut tt := raster.new_tile_damage_tracker(raster.TileDamageConfig{
				viewport:                  vp
				tile_size:                 8
				history_depth:             2
				max_output_rects:          64
				full_redraw_area_permille: 900
				policy:                    .coalesce_strips
			})!
			defer {
				tt.destroy()
			}
			mut rast := raster.new_software_rasterizer(raster.RasterConfig{
				max_clip_depth:   4
				max_damage_rects: 64
				clear_rgba:       0x000000ff
			})!
			defer {
				rast.destroy()
			}
			mut s0 := raster.new_surface(64, 64)!
			defer {
				s0.destroy()
			}
			mut s1 := raster.new_surface(64, 64)!
			defer {
				s1.destroy()
			}
			mut s_oracle := raster.new_surface(64, 64)!
			defer {
				s_oracle.destroy()
			}
			mut ws := ui.new_layout_workspace(8)!
			defer {
				ws.destroy()
			}
			mut prev_b := []raster.PaintBounds{len: 4}
			unsafe { prev_b.flags.set(.noslices) }
			defer {
				unsafe { prev_b.free() }
			}
			mut next_b := []raster.PaintBounds{len: 4}
			unsafe { next_b.flags.set(.noslices) }
			defer {
				unsafe { next_b.free() }
			}
			mut planned := []ui.Rect{len: 64}
			unsafe { planned.flags.set(.noslices) }
			defer {
				unsafe { planned.free() }
			}
			mut check_clamped := []ui.Rect{len: 64}
			unsafe { check_clamped.flags.set(.noslices) }
			defer {
				unsafe { check_clamped.free() }
			}
			mut prev_len := 0
			mut all_exact := true
			mut all_partial_disjoint := true
			pad_ys := [i32(2), 14, 28, 42]!
			fills := [u32(0xdd3333ff), 0x33dd33ff, 0x3366ddff, 0xdddd33ff]!

			for f := 0; f < 4; f++ {
				mut v := build_moving_box_view(pad_ys[f], fills[f])!
				frame := v.render_into(vp, mut ws) or {
					v.destroy()
					return err
				}
				next_len := fill_bounds_from_frame(&frame, mut next_b) or {
					v.destroy()
					return err
				}
				age := if f < 2 { 0 } else { 2 }
				sum := tt.plan_damage_into(raster.DamageFrameContext{
					buffer_age:   age
					target_valid: true
					clear_opaque: true
					revision:     u64(f + 1)
				}, prev_b[..prev_len], next_b[..next_len], mut planned) or {
					v.destroy()
					return err
				}

				if f >= 2 {
					if sum.full_redraw || sum.empty || sum.rect_count <= 0 {
						all_partial_disjoint = false
					} else {
						cl := raster.clamp_disjoint_rects(planned[..sum.rect_count], 64,
							64, 64, mut check_clamped) or {
							v.destroy()
							return err
						}
						if cl.status != .valid_disjoint || cl.count != sum.rect_count {
							all_partial_disjoint = false
						}
					}
				}
				rast.render_frame(mut s_oracle, &frame) or {
					v.destroy()
					return err
				}
				if f % 2 == 0 {
					_ = rast.render_frame_damaged(mut s0, &frame, planned[..sum.rect_count],
						sum.full_redraw) or {
						v.destroy()
						return err
					}
					if !surfaces_equal(&s0, &s_oracle) {
						all_exact = false
					}
				} else {
					_ = rast.render_frame_damaged(mut s1, &frame, planned[..sum.rect_count],
						sum.full_redraw) or {
						v.destroy()
						return err
					}
					if !surfaces_equal(&s1, &s_oracle) {
						all_exact = false
					}
				}
				tt.commit_presented() or {
					v.destroy()
					return err
				}
				for k := 0; k < next_len; k++ {
					prev_b[k] = next_b[k]
				}
				prev_len = next_len
				v.destroy()
			}
			bool_out = all_exact
			bool_sec = all_partial_disjoint
			int_out = i64(tt.committed_count())
		}
		'raster_tile_damage_fallback_atomic' {
			vp := ui.Rect{
				x:      0
				y:      0
				width:  100
				height: 100
			}
			sentinel := ui.Rect{
				x:      7
				y:      7
				width:  7
				height: 7
			}
			mut dst := []ui.Rect{len: 8, init: sentinel}
			unsafe { dst.flags.set(.noslices) }
			defer {
				unsafe { dst.free() }
			}
			// Part A: max_output_rects overflow falls back atomically without mutating dst.
			mut tt_cap := raster.new_tile_damage_tracker(raster.TileDamageConfig{
				viewport:                  vp
				tile_size:                 10
				history_depth:             2
				max_output_rects:          2
				full_redraw_area_permille: 900
				policy:                    .coalesce_strips
			})!
			defer {
				tt_cap.destroy()
			}
			_ = tt_cap.plan_rects_into(raster.DamageFrameContext{
				buffer_age:   0
				target_valid: true
				clear_opaque: true
				revision:     1
			}, []ui.Rect{}, mut dst)!
			tt_cap.commit_presented()!
			mut scattered := []ui.Rect{len: 4}
			unsafe { scattered.flags.set(.noslices) }
			defer {
				unsafe { scattered.free() }
			}
			scattered[0] = ui.Rect{ x: 2, y: 2, width: 4, height: 4 }
			scattered[1] = ui.Rect{ x: 42, y: 2, width: 4, height: 4 }
			scattered[2] = ui.Rect{ x: 82, y: 42, width: 4, height: 4 }
			scattered[3] = ui.Rect{ x: 22, y: 82, width: 4, height: 4 }
			sum_cap := tt_cap.plan_rects_into(raster.DamageFrameContext{
				buffer_age:   1
				target_valid: true
				clear_opaque: true
				revision:     2
			}, scattered, mut dst)!
			bool_out = sum_cap.full_redraw && sum_cap.rect_count == 0 && dst[0] == sentinel

			// Part B: area_permille ceiling triggers atomic full_redraw without mutating dst.
			mut tt_area := raster.new_tile_damage_tracker(raster.TileDamageConfig{
				viewport:                  vp
				tile_size:                 10
				history_depth:             2
				max_output_rects:          32
				full_redraw_area_permille: 200
				policy:                    .coalesce_strips
			})!
			defer {
				tt_area.destroy()
			}
			_ = tt_area.plan_rects_into(raster.DamageFrameContext{
				buffer_age:   0
				target_valid: true
				clear_opaque: true
				revision:     1
			}, []ui.Rect{}, mut dst)!
			tt_area.commit_presented()!
			mut big := []ui.Rect{len: 1}
			unsafe { big.flags.set(.noslices) }
			defer {
				unsafe { big.free() }
			}
			big[0] = ui.Rect{ x: 10, y: 10, width: 60, height: 60 }
			sum_area := tt_area.plan_rects_into(raster.DamageFrameContext{
				buffer_age:   1
				target_valid: true
				clear_opaque: true
				revision:     2
			}, big, mut dst)!
			bool_sec = sum_area.full_redraw && sum_area.rect_count == 0 && dst[0] == sentinel
			status = 'area_and_cap_fallback'
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['status'] = json2.Any(status)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if status != '' {
				status.free()
			}
			if text_out != '' {
				text_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_app_raster_contract() ! {
	cases := [
		'zero-surface-dimensions-fail-closed',
		'surface-copy-into-undersized-buffer-fails-atomically',
		'sdf-nine-slice-fast-path-is-bit-exact-with-naive-sdf',
		'clip-stack-overflow-fails-closed',
		'nested-clip-intersection-masks-pixels-and-rejects-underflow',
		'damaged-render-handles-disjoint-rects-and-overlapping-fallback',
		'software-window-adapter-zero-config-fails-closed',
		'software-window-adapter-bridges-ui-window-without-builtin-backend',
		'damage-config-zero-permille-fails-closed',
		'damage-tracker-multi-backbuffer-is-disjoint-and-bit-exact',
		'damage-tracker-split-ceiling-and-area-permille-fallback-atomically',
		'damage-tracker-invalidate-resets-and-unplanned-commit-fails-closed',
		'tile-damage-config-unset-policy-fails-closed',
		'tile-damage-multi-backbuffer-disjoint-superset-and-bit-exact',
		'tile-damage-area-and-cap-fallback-preserves-dst',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'app-raster'
		test:     'tools.drift.tests.app_raster_drift_test#test_app_raster_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_app_raster_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}

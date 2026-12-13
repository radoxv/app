module raster

import app
import app.ui
import base.context as bctx
import base.errors
import memory

fn assert_pixel_eq(s &Surface, x i32, y i32, expected u32) ! {
	got := s.pixel_at(x, y)!
	assert got == expected
}

fn assert_surfaces_bit_exact(a &Surface, b &Surface) ! {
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

fn assert_view_pixel_at(v memory.View[u32], idx int, expected u32) ! {
	got := v.at(idx)!
	assert got == expected
}

fn test_surface_checked_dims_and_rgba8_copy() ! {
	if _ := new_surface(0, 10) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_surface(max_i32, max_i32) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		errors.destroy_error(err)
	}

	mut s := new_surface(4, 3)!
	defer {
		s.destroy()
	}
	assert s.is_valid()
	assert s.width() == 4
	assert s.height() == 3
	assert s.pixel_count() == 12

	s.clear(0x112233ff)!
	s.set_pixel(2, 1, 0xaabbccdd)!
	assert_pixel_eq(&s, 2, 1, 0xaabbccdd)!
	assert_pixel_eq(&s, 0, 0, 0x112233ff)!

	pv := s.pixels_view()
	assert pv.is_valid()
	assert pv.len() == 12
	assert_view_pixel_at(pv, 1 * 4 + 2, 0xaabbccdd)!

	// Undersized copy destination fails atomically.
	mut tiny := []u8{len: 8}
	unsafe { tiny.flags.set(.noslices) }
	defer {
		unsafe { tiny.free() }
	}
	if _ := s.copy_rgba8_into(mut tiny) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	mut rgba_bytes := []u8{len: 12 * 4}
	unsafe { rgba_bytes.flags.set(.noslices) }
	defer {
		unsafe { rgba_bytes.free() }
	}
	written := s.copy_rgba8_into(mut rgba_bytes)!
	assert written == 48
	off := (1 * 4 + 2) * 4
	assert rgba_bytes[off] == 0xaa
	assert rgba_bytes[off + 1] == 0xbb
	assert rgba_bytes[off + 2] == 0xcc
	assert rgba_bytes[off + 3] == 0xdd

	s.destroy()
	s.destroy() // idempotent
}

fn test_sdf_golden_pixels_4_radii_border_and_shadow() ! {
	mut s := new_surface(120, 100)!
	defer {
		s.destroy()
	}
	s.clear(0xffffffff)!

	mut r := new_software_rasterizer(RasterConfig{
		max_clip_depth:   8
		max_damage_rects: 4
		clear_rgba:       0xffffffff
	})!
	defer {
		r.destroy()
	}

	box := ui.Rect{
		x:      20
		y:      20
		width:  60
		height: 50
	}
	style := ui.PaintStyle{
		fill_rgba:       0x2060c0ff
		border_rgba:     0xff0000ff
		border_width_px: 3
		radius_tl:       0
		radius_tr:       10
		radius_br:       6
		radius_bl:       16
		shadow_rgba:     0x000000aa
		shadow_blur_px:  6
		shadow_off_x_px: 4
		shadow_off_y_px: 5
		opacity_u8:      255
		has_style:       true
	}
	full := ui.Rect{
		x:      0
		y:      0
		width:  120
		height: 100
	}
	r.rasterize_box(mut s, box, style, full, true)!
	assert_golden_sdf_pixels(&s)!
}

fn assert_golden_sdf_pixels(s &Surface) ! {
	// Center is exact fill color.
	assert s.pixel_at(50, 45)! == 0x2060c0ff
	// Top-left has radius 0 -> pixel (21, 21) is inside border (red).
	tl_px := s.pixel_at(21, 21)!
	assert ((tl_px >> 24) & 0xff) > 200
	assert ((tl_px >> 8) & 0xff) < 40
	// Bottom-left has radius 16 -> corner pixel (20, 69) lies outside the rounded corner (shadow/bg, not fill).
	bl_px := s.pixel_at(20, 69)!
	assert bl_px != 0x2060c0ff
	// Drop shadow falls to bottom-right of box: (82, 50) must be darker than pure white background.
	sh_px := s.pixel_at(82, 50)!
	assert ((sh_px >> 24) & 0xff) < 250
	// Far outside shadow & box stays pure white background.
	assert s.pixel_at(2, 2)! == 0xffffffff
}

fn test_nine_slice_fast_path_matches_naive_pixel_exact() ! {
	mut s_fast := new_surface(160, 120)!
	defer {
		s_fast.destroy()
	}
	mut s_naive := new_surface(160, 120)!
	defer {
		s_naive.destroy()
	}
	s_fast.clear(0x102030ff)!
	s_naive.clear(0x102030ff)!

	mut r := new_software_rasterizer(RasterConfig{
		max_clip_depth:   8
		max_damage_rects: 4
		clear_rgba:       0x102030ff
	})!
	defer {
		r.destroy()
	}

	full := ui.Rect{
		x:      0
		y:      0
		width:  160
		height: 120
	}
	// Case 1: unclipped rounded box with asymmetric radii, border, and shadow.
	b1 := ui.Rect{
		x:      12
		y:      10
		width:  100
		height: 70
	}
	st1 := ui.PaintStyle{
		fill_rgba:       0x33aa77ff
		border_rgba:     0xeecc44ff
		border_width_px: 4
		radius_tl:       0
		radius_tr:       14
		radius_br:       8
		radius_bl:       20
		shadow_rgba:     0x00000090
		shadow_blur_px:  5
		shadow_off_x_px: 3
		shadow_off_y_px: 4
		opacity_u8:      255
		has_style:       true
	}
	r.rasterize_box(mut s_fast, b1, st1, full, true)!
	r.rasterize_box(mut s_naive, b1, st1, full, false)!

	// Case 2: clipped sharp opaque box overlapping the first box.
	clip := ui.Rect{
		x:      40
		y:      25
		width:  80
		height: 60
	}
	b2 := ui.Rect{
		x:      30
		y:      20
		width:  110
		height: 80
	}
	st2 := ui.PaintStyle{
		fill_rgba:  0x9944ccff
		opacity_u8: 255
		has_style:  true
	}
	r.clip_push(clip)!
	r.rasterize_box(mut s_fast, b2, st2, full, true)!
	r.rasterize_box(mut s_naive, b2, st2, full, false)!
	r.clip_pop()!

	assert_surfaces_bit_exact(&s_fast, &s_naive)!
}

fn test_clip_stack_and_clamp_disjoint_rects() ! {
	mut r := new_software_rasterizer(RasterConfig{
		max_clip_depth:   2
		max_damage_rects: 4
		clear_rgba:       0x000000ff
	})!
	defer {
		r.destroy()
	}

	if _ := r.clip_pop() {
		assert false
	} else {
		assert errors.code_of(err) == err_clip_stack_underflow
		errors.destroy_error(err)
	}
	r.clip_push(ui.Rect{ x: 10, y: 10, width: 100, height: 100 })!
	r.clip_push(ui.Rect{ x: 50, y: 20, width: 100, height: 40 })!
	eff := r.current_clip() or {
		assert false
		ui.Rect{}
	}
	assert eff == ui.Rect{
		x:      50
		y:      20
		width:  60
		height: 40
	}
	if _ := r.clip_push(ui.Rect{ x: 0, y: 0, width: 10, height: 10 }) {
		assert false
	} else {
		assert errors.code_of(err) == err_clip_stack_overflow
		errors.destroy_error(err)
	}
	r.clip_pop()!
	r.clip_pop()!
	assert r.clip_depth() == 0

	// clamp_disjoint_rects: valid disjoint + clamping, overlapping fallback, noop 0x0.
	mut out := []ui.Rect{len: 4}
	unsafe { out.flags.set(.noslices) }
	defer {
		unsafe { out.free() }
	}
	mut ok_rects := []ui.Rect{len: 2}
	unsafe { ok_rects.flags.set(.noslices) }
	defer {
		unsafe { ok_rects.free() }
	}
	ok_rects[0] = ui.Rect{
		x:      -5
		y:      0
		width:  20
		height: 30
	}
	ok_rects[1] = ui.Rect{
		x:      15
		y:      0
		width:  200
		height: 30
	}
	res_ok := clamp_disjoint_rects(ok_rects, 100, 100, 4, mut out)!
	assert res_ok.status == .valid_disjoint
	assert res_ok.count == 2
	assert out[0] == ui.Rect{
		x:      0
		y:      0
		width:  15
		height: 30
	}
	assert out[1] == ui.Rect{
		x:      15
		y:      0
		width:  85
		height: 30
	}

	// Overlapping pair -> invalid_fallback_full.
	ok_rects[1] = ui.Rect{
		x:      14
		y:      0
		width:  20
		height: 30
	}
	res_ov := clamp_disjoint_rects(ok_rects, 100, 100, 4, mut out)!
	assert res_ov.status == .invalid_fallback_full

	// Single 0x0 rect -> noop_empty.
	mut noop_rects := []ui.Rect{len: 1}
	unsafe { noop_rects.flags.set(.noslices) }
	defer {
		unsafe { noop_rects.free() }
	}
	noop_rects[0] = ui.Rect{
		x:      0
		y:      0
		width:  0
		height: 0
	}
	res_noop := clamp_disjoint_rects(noop_rects, 100, 100, 4, mut out)!
	assert res_noop.status == .noop_empty
}

fn poll_adapter_event_helper(mut win ui.Window, mut ctx bctx.Context) !ui.UiEvent {
	mut ev := ui.UiEvent{}
	got := win.poll_event_into(mut ctx, mut ev)!
	assert got
	return ev
}

fn test_software_window_adapter_integrates_with_ui_window() ! {
	vp := ui.Rect{
		x:      0
		y:      0
		width:  160
		height: 120
	}
	mut v := ui.new_view(ui.ViewConfig{
		max_nodes:         8
		render_mode:       .retained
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
		padding:   10
		gap:       8
		width:     ui.SizeConstraint{ mode: .fill }
		height:    ui.SizeConstraint{ mode: .fill }
		a11y:      ui.A11yProps{ role: .window, label: 'main' }
		style:     ui.PaintStyle{
			fill_rgba:  0x181820ff
			opacity_u8: 255
			has_style:  true
		}
	})!
	v.add_node(ui.NodeSpec{
		id:        2
		parent_id: 1
		direction: .row
		align:     .start
		width:     ui.SizeConstraint{ mode: .fill }
		height:    ui.SizeConstraint{ mode: .fixed, value: 40 }
		text:      'Button'
		a11y:      ui.A11yProps{ role: .button, label: 'ok', focusable: true }
		style:     ui.PaintStyle{
			fill_rgba:       0x3b82f6ff
			border_rgba:     0xffffffff
			border_width_px: 2
			radius_tl:       6
			radius_tr:       6
			radius_br:       6
			radius_bl:       6
			opacity_u8:      255
			has_style:       true
		}
	})!

	mut ws := ui.new_layout_workspace(8)!
	defer {
		ws.destroy()
	}
	frame := v.render_into(vp, mut ws)!
	mut rl := v.render(vp)!
	defer {
		rl.destroy()
	}

	mut ad1 := &SoftwareWindowAdapter{}
	ad1_val := new_software_window_adapter(SoftwareAdapterConfig{
		width:      160
		height:     120
		max_events: 8
		thread_id:  42
		raster:     RasterConfig{
			max_clip_depth:   8
			max_damage_rects: 4
			clear_rgba:       0x000000ff
		}
	})!
	unsafe {
		*ad1 = ad1_val
	}
	defer {
		ad1.destroy()
		ad1.destroy() // idempotent
		unsafe { free(ad1) }
	}

	mut win := ui.open_window(ui.WindowConfig{
		title:      'software-raster'
		viewport:   vp
		max_events: 8
	}, ad1.adapter_ref()!)!
	defer {
		win.destroy()
	}
	// app.ui remains strictly free of built-in backends.
	assert !win.has_builtin_native_backend()
	assert win.supports_damaged_present()
	assert win.health_status() == app.HealthStatus.healthy

	ad1.push_event(ui.UiEvent{
		kind:      .pointer_down
		pointer_x: 30
		pointer_y: 25
	})!
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	polled := poll_adapter_event_helper(mut win, mut ctx)!
	assert polled.kind == .pointer_down
	assert polled.pointer_x == 30

	// Full damaged present vs RenderList present must be bit-exact identical.
	mut dirty_two := []ui.Rect{len: 2}
	unsafe { dirty_two.flags.set(.noslices) }
	defer {
		unsafe { dirty_two.free() }
	}
	dirty_two[0] = ui.Rect{
		x:      0
		y:      0
		width:  80
		height: 120
	}
	dirty_two[1] = ui.Rect{
		x:      80
		y:      0
		width:  80
		height: 120
	}
	win.present_damaged(&frame, dirty_two, false)!
	assert ad1.presented_frames() == 1
	assert ad1.damaged_frames() == 1
	rep := ad1.last_report()
	assert rep.used_partial_damage
	assert rep.rects_rendered == 2
	assert !rep.full_redraw
	assert_pixel_eq(ad1.surface(), 40, 30, 0x3b82f6ff)!

	// Second surface rendered via present(&RenderList) matches bit-for-bit.
	mut ad2 := &SoftwareWindowAdapter{}
	ad2_val := new_software_window_adapter(SoftwareAdapterConfig{
		width:      160
		height:     120
		max_events: 4
		thread_id:  42
		raster:     RasterConfig{
			max_clip_depth:   8
			max_damage_rects: 4
			clear_rgba:       0x000000ff
		}
	})!
	unsafe {
		*ad2 = ad2_val
	}
	defer {
		ad2.destroy()
		unsafe { free(ad2) }
	}
	mut win2 := ui.open_window(ui.WindowConfig{
		title:      'software-list'
		viewport:   vp
		max_events: 4
	}, ad2.adapter_ref()!)!
	defer {
		win2.destroy()
	}
	win2.present(&rl)!

	assert_surfaces_bit_exact(ad1.surface(), ad2.surface())!

	// Cross-thread affinity violation still fails closed.
	ad1.set_thread_id(99)!
	if _ := win.present_damaged(&frame, dirty_two, false) {
		assert false
	} else {
		assert errors.code_of(err) == ui.err_thread_affinity
		errors.destroy_error(err)
	}
	ad1.set_thread_id(42)!
	win.close()!
	assert win.health_status() == app.HealthStatus.unhealthy
	win2.close()!
}

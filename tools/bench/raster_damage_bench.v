// Reproducible A/B benchmark comparing full-redraw (A) vs DamageTracker + present_damaged_fn (B)
// on a 1920x1080 (1080p) scene with 1,000 styled UI nodes and 10% dirty area per frame.
// Uses warmup, paired AB/BA blocks to cancel frequency drift, bit-exact pixel parity check,
// and reports p50, p99, mean (ms) and speedup.
module main

import app.raster
import app.ui
import base.errors
import time

const bench_width = i32(1920)
const bench_height = i32(1080)
const bench_rows = 25
const bench_cols = 40 // 25 * 40 = 1,000 styled leaf nodes
const bench_dirty_rows = 2 // 2 rows + half of 3rd row = 100 / 1000 nodes (10%)
const bench_dirty_extra = 20
const bench_warmup_frames = 6
const bench_paired_blocks = 20 // 20 AB + 20 BA = 40 measured frames per variant

fn build_grid_view(toggle bool) !ui.View {
	total_nodes := 1 + bench_rows + bench_rows * bench_cols
	mut v := ui.new_view(ui.ViewConfig{
		max_nodes:         total_nodes + 4
		render_mode:       .immediate
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    32
	})!
	v.add_node(ui.NodeSpec{
		id:        1
		direction: .column
		align:     .stretch
		padding:   0
		gap:       0
		width:     ui.SizeConstraint{ mode: .fill }
		height:    ui.SizeConstraint{ mode: .fill }
		a11y:      ui.A11yProps{ role: .window, label: 'bench-1080p' }
		style:     ui.PaintStyle{
			fill_rgba:  0x12161eff
			opacity_u8: 255
			has_style:  true
		}
	})!

	mut next_id := u32(2)
	mut leaf_idx := 0
	for row := 0; row < bench_rows; row++ {
		row_id := next_id
		next_id++
		row_h := if row == bench_rows - 1 { i32(48) } else { i32(43) }
		v.add_node(ui.NodeSpec{
			id:        row_id
			parent_id: 1
			direction: .row
			align:     .stretch
			padding:   2
			gap:       4
			width:     ui.SizeConstraint{ mode: .fill }
			height:    ui.SizeConstraint{ mode: .fixed, value: row_h }
			a11y:      ui.A11yProps{ role: .container }
		})!
		for col := 0; col < bench_cols; col++ {
			card_id := next_id
			next_id++
			is_dirty := row < bench_dirty_rows
				|| (row == bench_dirty_rows && col < bench_dirty_extra)
			base_r := u32(36 + (col * 4) % 140)
			base_g := u32(52 + (row * 6) % 140)
			base_b := u32(96 + ((row + col) * 3) % 120)
			fill := if is_dirty && toggle {
				(u32(220) << 24) | (base_g << 16) | (u32(60) << 8) | 0xff
			} else {
				(base_r << 24) | (base_g << 16) | (base_b << 8) | 0xff
			}
			v.add_node(ui.NodeSpec{
				id:        card_id
				parent_id: row_id
				direction: .row
				align:     .center
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fill }
				a11y:      ui.A11yProps{ role: .container }
				style:     ui.PaintStyle{
					fill_rgba:       fill
					border_rgba:     0x384252ff
					border_width_px: 1
					radius_tl:       4
					radius_tr:       4
					radius_br:       4
					radius_bl:       4
					opacity_u8:      255
					has_style:       true
				}
			})!
			leaf_idx++
		}
	}
	assert leaf_idx == 1000
	return v
}

fn extract_frame_bounds(frame &ui.RenderFrameView, mut out []raster.PaintBounds) !int {
	mut cnt := 0
	n := frame.len()
	for i := 0; i < n; i++ {
		cmd := frame.at(i)!
		if cmd.kind == .fill_rect && cmd.style.has_style {
			out[cnt] = raster.paint_bounds_from_cmd(cmd, ui.Rect{}, 1, u32(cnt))
			cnt++
		}
	}
	return cnt
}

fn sort_u64(mut xs []u64) {
	for i := 1; i < xs.len; i++ {
		key := xs[i]
		mut j := i - 1
		for j >= 0 && xs[j] > key {
			xs[j + 1] = xs[j]
			j--
		}
		xs[j + 1] = key
	}
}

fn ns_to_ms(ns u64) f64 {
	return f64(ns) / 1_000_000.0
}

fn mean_ms(xs []u64) f64 {
	mut sum := u64(0)
	for x in xs {
		sum += x
	}
	return f64(sum) / f64(xs.len) / 1_000_000.0
}

fn verify_bit_exact(a &raster.Surface, b &raster.Surface) ! {
	va := a.pixels_view()
	vb := b.pixels_view()
	if va.len() != vb.len() {
		return error('surface length mismatch')
	}
	for i := 0; i < va.len(); i++ {
		if va.at(i)! != vb.at(i)! {
			return error('pixel mismatch at index ${i}')
		}
	}
}

fn run_bench() ! {
	vp := ui.Rect{
		x:      0
		y:      0
		width:  bench_width
		height: bench_height
	}
	total_nodes := 1 + bench_rows + bench_rows * bench_cols

	mut view_0 := build_grid_view(false)!
	defer {
		view_0.destroy()
	}
	mut view_1 := build_grid_view(true)!
	defer {
		view_1.destroy()
	}
	mut ws := ui.new_layout_workspace(total_nodes + 4)!
	defer {
		ws.destroy()
	}

	mut ad_a := &raster.SoftwareWindowAdapter{}
	ad_a_val := raster.new_software_window_adapter(raster.SoftwareAdapterConfig{
		width:      bench_width
		height:     bench_height
		max_events: 4
		thread_id:  1
		raster:     raster.RasterConfig{
			max_clip_depth:   8
			max_damage_rects: 4
			clear_rgba:       0x000000ff
		}
	})!
	unsafe {
		*ad_a = ad_a_val
	}
	defer {
		ad_a.destroy()
		unsafe { free(ad_a) }
	}
	mut win_a := ui.open_window(ui.WindowConfig{
		title:      'bench-full'
		viewport:   vp
		max_events: 4
	}, ad_a.adapter_ref()!)!
	defer {
		win_a.destroy()
	}

	mut ad_b := &raster.SoftwareWindowAdapter{}
	ad_b_val := raster.new_software_window_adapter(raster.SoftwareAdapterConfig{
		width:      bench_width
		height:     bench_height
		max_events: 4
		thread_id:  1
		raster:     raster.RasterConfig{
			max_clip_depth:   8
			max_damage_rects: 4
			clear_rgba:       0x000000ff
		}
	})!
	unsafe {
		*ad_b = ad_b_val
	}
	defer {
		ad_b.destroy()
		unsafe { free(ad_b) }
	}
	mut win_b := ui.open_window(ui.WindowConfig{
		title:      'bench-damaged'
		viewport:   vp
		max_events: 4
	}, ad_b.adapter_ref()!)!
	defer {
		win_b.destroy()
	}

	mut tracker := raster.new_damage_tracker(raster.DamageConfig{
		viewport:                  vp
		history_depth:             2
		max_raw_rects:             256
		max_split_rects:           256
		max_output_rects:          4
		full_redraw_area_permille: 600
	})!
	defer {
		tracker.destroy()
	}

	mut bounds_0 := []raster.PaintBounds{len: 1001}
	unsafe { bounds_0.flags.set(.noslices) }
	defer {
		unsafe { bounds_0.free() }
	}
	mut bounds_1 := []raster.PaintBounds{len: 1001}
	unsafe { bounds_1.flags.set(.noslices) }
	defer {
		unsafe { bounds_1.free() }
	}
	f0 := view_0.render_into(vp, mut ws)!
	cnt0 := extract_frame_bounds(&f0, mut bounds_0)!
	f1 := view_1.render_into(vp, mut ws)!
	cnt1 := extract_frame_bounds(&f1, mut bounds_1)!
	assert cnt0 == 1001 && cnt1 == 1001

	mut dst := []ui.Rect{len: 4}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}
	empty_dirty := []ui.Rect{}
	empty_bounds := []raster.PaintBounds{}

	// Initial frame (age=0 -> full redraw on both A and B).
	f_init := view_0.render_into(vp, mut ws)!
	win_a.present_damaged(&f_init, empty_dirty, true)!
	sum_init := tracker.plan_damage_into(raster.DamageFrameContext{
		buffer_age:   0
		target_valid: true
		clear_opaque: true
		revision:     1
	}, empty_bounds, bounds_0, mut dst)!
	win_b.present_damaged(&f_init, empty_dirty, sum_init.full_redraw)!
	tracker.commit_presented()!
	verify_bit_exact(ad_a.surface(), ad_b.surface())!

	// Warmup frames (single-backbuffer age=1 alternating view_0 <-> view_1).
	mut rev := u64(2)
	mut cur_toggle := true
	for _ in 0 .. bench_warmup_frames {
		frame := if cur_toggle {
			view_1.render_into(vp, mut ws)!
		} else {
			view_0.render_into(vp, mut ws)!
		}
		win_a.present_damaged(&frame, empty_dirty, true)!
		sum := if cur_toggle {
			tracker.plan_damage_into(raster.DamageFrameContext{
				buffer_age:   1
				target_valid: true
				clear_opaque: true
				revision:     rev
			}, bounds_0, bounds_1, mut dst)!
		} else {
			tracker.plan_damage_into(raster.DamageFrameContext{
				buffer_age:   1
				target_valid: true
				clear_opaque: true
				revision:     rev
			}, bounds_1, bounds_0, mut dst)!
		}
		assert !sum.full_redraw && !sum.empty && sum.rect_count > 0
		dirty_view := unsafe { dst[..sum.rect_count] }
		win_b.present_damaged(&frame, dirty_view, false)!
		tracker.commit_presented()!
		verify_bit_exact(ad_a.surface(), ad_b.surface())!
		cur_toggle = !cur_toggle
		rev++
	}

	// Paired AB / BA measurement blocks.
	total_samples := bench_paired_blocks * 2
	mut times_a := []u64{cap: total_samples}
	unsafe { times_a.flags.set(.noslices) }
	defer {
		unsafe { times_a.free() }
	}
	mut times_b := []u64{cap: total_samples}
	unsafe { times_b.flags.set(.noslices) }
	defer {
		unsafe { times_b.free() }
	}
	mut last_dirty_rects := 0
	mut last_dirty_area := u64(0)

	for blk := 0; blk < bench_paired_blocks; blk++ {
		// Step 1: A then B (AB)
		{
			frame := if cur_toggle {
				view_1.render_into(vp, mut ws)!
			} else {
				view_0.render_into(vp, mut ws)!
			}

			t0 := time.sys_mono_now()
			win_a.present_damaged(&frame, empty_dirty, true)!
			t1 := time.sys_mono_now()
			times_a << (t1 - t0)

			t2 := time.sys_mono_now()
			sum := if cur_toggle {
				tracker.plan_damage_into(raster.DamageFrameContext{
					buffer_age:   1
					target_valid: true
					clear_opaque: true
					revision:     rev
				}, bounds_0, bounds_1, mut dst)!
			} else {
				tracker.plan_damage_into(raster.DamageFrameContext{
					buffer_age:   1
					target_valid: true
					clear_opaque: true
					revision:     rev
				}, bounds_1, bounds_0, mut dst)!
			}
			dirty_view := unsafe { dst[..sum.rect_count] }
			win_b.present_damaged(&frame, dirty_view, sum.full_redraw)!
			tracker.commit_presented()!
			t3 := time.sys_mono_now()
			times_b << (t3 - t2)
			last_dirty_rects = sum.rect_count
			last_dirty_area = sum.dirty_area

			cur_toggle = !cur_toggle
			rev++
		}
		// Step 2: B then A (BA)
		{
			frame := if cur_toggle {
				view_1.render_into(vp, mut ws)!
			} else {
				view_0.render_into(vp, mut ws)!
			}

			t0 := time.sys_mono_now()
			sum := if cur_toggle {
				tracker.plan_damage_into(raster.DamageFrameContext{
					buffer_age:   1
					target_valid: true
					clear_opaque: true
					revision:     rev
				}, bounds_0, bounds_1, mut dst)!
			} else {
				tracker.plan_damage_into(raster.DamageFrameContext{
					buffer_age:   1
					target_valid: true
					clear_opaque: true
					revision:     rev
				}, bounds_1, bounds_0, mut dst)!
			}
			dirty_view := unsafe { dst[..sum.rect_count] }
			win_b.present_damaged(&frame, dirty_view, sum.full_redraw)!
			tracker.commit_presented()!
			t1 := time.sys_mono_now()
			times_b << (t1 - t0)

			t2 := time.sys_mono_now()
			win_a.present_damaged(&frame, empty_dirty, true)!
			t3 := time.sys_mono_now()
			times_a << (t3 - t2)

			cur_toggle = !cur_toggle
			rev++
		}
	}

	verify_bit_exact(ad_a.surface(), ad_b.surface())!

	sort_u64(mut times_a)
	sort_u64(mut times_b)
	p50_idx := times_a.len / 2
	p99_idx := (times_a.len * 99) / 100
	a_p50 := ns_to_ms(times_a[p50_idx])
	a_p99 := ns_to_ms(times_a[p99_idx])
	a_mean := mean_ms(times_a)
	b_p50 := ns_to_ms(times_b[p50_idx])
	b_p99 := ns_to_ms(times_b[p99_idx])
	b_mean := mean_ms(times_b)
	vp_area := f64(bench_width) * f64(bench_height)
	dirty_pct := (f64(last_dirty_area) / vp_area) * 100.0

	println('=== app.raster A/B Damage Benchmark (1920x1080, 1000 styled nodes, 10% dirty) ===')
	println('blocks=${bench_paired_blocks} AB/BA (${total_samples} samples/variant) warmup=${bench_warmup_frames} bit_exact=PASS')
	println('damage: rects=${last_dirty_rects} dirty_area=${last_dirty_area} px (${dirty_pct:.2f}% of viewport)')
	println('A (full redraw)             : p50=${a_p50:.3f} ms  p99=${a_p99:.3f} ms  mean=${a_mean:.3f} ms')
	println('B (DamageTracker + damaged) : p50=${b_p50:.3f} ms  p99=${b_p99:.3f} ms  mean=${b_mean:.3f} ms')
	println('speedup (A/B)               : p50=${a_p50 / b_p50:.2f}x  p99=${a_p99 / b_p99:.2f}x  mean=${a_mean / b_mean:.2f}x')
}

fn main() {
	run_bench() or {
		errors.destroy_error(err)
		eprintln('benchmark failed: ${err.msg()}')
		exit(1)
	}
}

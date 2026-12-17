module ui

import app
import base.context as bctx
import base.errors
import math
import state

struct CounterModel {
	value int
	dirty bool
}

fn counter_update(cur &CounterModel, ev &state.Event[UiEvent], mut fx state.EffectCollector, user_data voidptr) !CounterModel {
	_ = user_data
	if ev.payload.kind == .key_down {
		fx.emit(state.EffectSpec{
			kind:            .command
			target:          'save_settings'
			idempotency_key: 'k1'
		})!
		return CounterModel{
			value: cur.value + int(ev.payload.key_code)
			dirty: true
		}
	}
	return *cur
}

fn counter_invariant(m &CounterModel, user_data voidptr) ! {
	_ = user_data
	if m.value < 0 || m.value > 100 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'counter out of range')
	}
}

fn test_zero_config_and_wcag_validation() ! {
	if _ := new_view(ViewConfig{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		assert errors.category_of(err) == .invalid_input
		errors.destroy_error(err)
	}

	mut v := new_view(ViewConfig{
		max_nodes:         16
		render_mode:       .immediate
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    256
	})!
	defer {
		v.destroy()
	}

	// Interactive button without accessible label rejected.
	if _ := v.add_node(NodeSpec{
		id:        1
		direction: .column
		align:     .stretch
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fill }
		a11y:      A11yProps{
			role:      .button
			focusable: true
		}
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_accessibility_invalid
		assert errors.category_of(err) == .invalid_input
		errors.destroy_error(err)
	}
	assert v.node_count() == 0
}

fn test_add_node_duplicate_and_limits_atomic() ! {
	mut v := new_view(ViewConfig{
		max_nodes:         2
		render_mode:       .immediate
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    8
	})!
	defer {
		v.destroy()
	}
	v.add_node(NodeSpec{
		id:        1
		direction: .column
		align:     .stretch
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fill }
		a11y:      A11yProps{ role: .window, label: 'main' }
	})!
	assert v.node_count() == 1

	// Duplicate ID rejected atomically.
	if _ := v.add_node(NodeSpec{
		id:        1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 20 }
		a11y:      A11yProps{ role: .container }
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_node
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}
	assert v.node_count() == 1

	// Text byte limit exceeded rejected atomically.
	if _ := v.add_node(NodeSpec{
		id:        2
		parent_id: 1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .content }
		height:    SizeConstraint{ mode: .content }
		text:      '123456789'
		a11y:      A11yProps{ role: .text }
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert v.node_count() == 1
}

fn test_column_layout_containment_and_grapheme_sizing() ! {
	mut v := new_view(ViewConfig{
		max_nodes:         8
		render_mode:       .immediate
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    128
	})!
	defer {
		v.destroy()
	}
	v.add_node(NodeSpec{
		id:        1
		direction: .column
		align:     .stretch
		padding:   10
		gap:       8
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fill }
		a11y:      A11yProps{ role: .window, label: 'win' }
	})!
	v.add_node(NodeSpec{
		id:        2
		parent_id: 1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 30 }
		a11y:      A11yProps{ role: .button, label: 'b1', focusable: true }
	})!
	v.add_node(NodeSpec{
		id:        3
		parent_id: 1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 30 }
		a11y:      A11yProps{ role: .button, label: 'b2', focusable: true }
	})!
	mut lr := v.compute_layout(Rect{ x: 0, y: 0, width: 200, height: 100 })!
	defer {
		lr.destroy()
	}
	assert lr.is_valid()
	assert lr.len() == 3
	p := lr.rect_of(1) or {
		assert false
		Rect{}
	}
	r2 := lr.rect_of(2) or {
		assert false
		Rect{}
	}
	r3 := lr.rect_of(3) or {
		assert false
		Rect{}
	}
	assert p.contains_rect(r2)
	assert p.contains_rect(r3)
	assert r2 == Rect{ x: 10, y: 10, width: 180, height: 30 }
	assert r3 == Rect{ x: 10, y: 48, width: 180, height: 30 }

	// Grapheme content sizing: 'é😊ab' = 4 graphemes -> 4*8 = 32, 16.
	mut vg := new_view(ViewConfig{
		max_nodes:         4
		render_mode:       .immediate
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    64
	})!
	defer {
		vg.destroy()
	}
	vg.add_node(NodeSpec{
		id:        1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .content }
		height:    SizeConstraint{ mode: .content }
		text:      'é😊ab'
		a11y:      A11yProps{ role: .text }
	})!
	mut lrg := vg.compute_layout(Rect{ x: 0, y: 0, width: 400, height: 200 })!
	defer {
		lrg.destroy()
	}
	rg := lrg.rect_of(1) or {
		assert false
		Rect{}
	}
	assert rg.width == 32
	assert rg.height == 16
}

fn test_retained_cache_and_focus_manager() ! {
	mut v := new_view(ViewConfig{
		max_nodes:         8
		render_mode:       .retained
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    128
	})!
	defer {
		v.destroy()
	}
	v.add_node(NodeSpec{
		id:        1
		direction: .column
		align:     .stretch
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fill }
		a11y:      A11yProps{ role: .window, label: 'root' }
	})!
	v.add_node(NodeSpec{
		id:        2
		parent_id: 1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 24 }
		text:      'OK'
		a11y:      A11yProps{ role: .button, label: 'ok', focusable: true, tab_index: 2 }
	})!
	v.add_node(NodeSpec{
		id:        3
		parent_id: 1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 24 }
		a11y:      A11yProps{ role: .button, label: 'first', focusable: true, tab_index: 1 }
	})!
	v.add_node(NodeSpec{
		id:        4
		parent_id: 1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 24 }
		a11y:      A11yProps{
			role:      .button
			label:     'disabled'
			focusable: true
			disabled:  true
			tab_index: 0
		}
	})!

	vp := Rect{ x: 0, y: 0, width: 200, height: 200 }
	mut rl1 := v.render(vp)!
	defer {
		rl1.destroy()
	}
	assert !rl1.from_retained
	assert v.retained_hits() == 0

	mut rl2 := v.render(vp)!
	defer {
		rl2.destroy()
	}
	assert rl2.from_retained
	assert v.retained_hits() == 1
	cmd0 := rl2.at(0)!
	assert cmd0.kind == .fill_rect

	mut fm := new_focus_manager(&v)!
	defer {
		fm.destroy()
	}
	assert fm.focusable_count() == 2
	assert (fm.focus_next() or { u32(0) }) == 3
	assert (fm.focus_next() or { u32(0) }) == 2
	assert (fm.focus_next() or { u32(0) }) == 3
	assert (fm.focus_prev() or { u32(0) }) == 2

	if _ := fm.set_focus(4) {
		assert false
	} else {
		assert errors.code_of(err) == err_not_found
		errors.destroy_error(err)
	}
}

fn test_pure_model_update_with_required_invariant() ! {
	cfg := state.TransitionConfig{
		schema_version:             1
		invariant_policy:           .required
		max_effects_per_transition: 4
		max_id_bytes:               64
		max_effect_payload_bytes:   256
	}
	ev := state.Event[UiEvent]{
		meta:    state.EventMeta{
			seq:            1
			schema_version: 1
			event_id:       'ev-1'
		}
		payload: UiEvent{
			kind:     .key_down
			key_code: 40
		}
	}
	mut tr := apply_model_update[CounterModel](CounterModel{ value: 2 }, state.new_revision(1),
		ev, cfg, counter_update, counter_invariant, unsafe { nil })!
	defer {
		tr.destroy()
	}
	assert tr.applied
	assert tr.state.value == 42
	assert tr.effect_count() == 1
	fx0 := tr.effect_at(0)!
	assert fx0.target == 'save_settings'

	// Invariant violation fails closed.
	ev_bad := state.Event[UiEvent]{
		meta:    state.EventMeta{
			seq:            2
			schema_version: 1
			event_id:       'ev-2'
		}
		payload: UiEvent{
			kind:     .key_down
			key_code: 200
		}
	}
	if _ := apply_model_update[CounterModel](CounterModel{ value: 2 }, state.new_revision(2),
		ev_bad, cfg, counter_update, counter_invariant, unsafe { nil }) {
		assert false
	} else {
		errors.destroy_error(err)
	}
}

struct FakeWinAdapter {
mut:
	tid       u64 = 100
	presented int
	closed    bool
}

fn fake_poll(self voidptr, mut ctx bctx.Context, mut out_event UiEvent) !bool {
	_ = self
	_ = ctx
	out_event = UiEvent{
		kind:     .key_down
		key_code: 13
	}
	return true
}

fn fake_present(self voidptr, frame &RenderList) ! {
	_ = frame
	mut a := unsafe { &FakeWinAdapter(self) }
	a.presented++
}

fn fake_tid(self voidptr) u64 {
	a := unsafe { &FakeWinAdapter(self) }
	return a.tid
}

fn fake_close(self voidptr) ! {
	mut a := unsafe { &FakeWinAdapter(self) }
	a.closed = true
}

fn test_window_thread_affinity_and_health() ! {
	if _ := open_window(WindowConfig{
		title:      'app'
		viewport:   Rect{ width: 100, height: 100 }
		max_events: 8
	}, WindowAdapterRef{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_adapter_unavailable
		errors.destroy_error(err)
	}

	mut adapter := FakeWinAdapter{
		tid: 777
	}
	mut win := open_window(WindowConfig{
		title:      'Main'
		viewport:   Rect{ width: 640, height: 480 }
		max_events: 16
	}, WindowAdapterRef{
		self:         &adapter
		name:         'fake'
		poll_fn:      fake_poll
		present_fn:   fake_present
		thread_id_fn: fake_tid
		close_fn:     fake_close
	})!
	defer {
		win.destroy()
	}
	assert !win.has_builtin_native_backend()
	assert win.ui_thread_id() == 777
	assert win.health_status() == app.HealthStatus.healthy

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	ev, has_ev := win.poll_event(mut ctx)!
	assert has_ev && ev.kind == .key_down

	// Simulate cross-thread call.
	adapter.tid = 888
	if _, _ := win.poll_event(mut ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_thread_affinity
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}
	adapter.tid = 777

	win.close()!
	assert win.health_status() == app.HealthStatus.unhealthy
	assert adapter.closed

	win.destroy()
	win.destroy() // idempotent
}

fn test_layout_overflow_fixed_children_rejected() ! {
	mut v := new_view(ViewConfig{
		max_nodes:         8
		render_mode:       .immediate
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    64
	})!
	defer {
		v.destroy()
	}
	v.add_node(NodeSpec{
		id:        1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fixed, value: 100 }
		height:    SizeConstraint{ mode: .fixed, value: 40 }
		a11y:      A11yProps{ role: .window, label: 'row' }
	})!
	v.add_node(NodeSpec{
		id:        2
		parent_id: 1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fixed, value: 80 }
		height:    SizeConstraint{ mode: .fixed, value: 20 }
		a11y:      A11yProps{ role: .container }
	})!
	v.add_node(NodeSpec{
		id:        3
		parent_id: 1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fixed, value: 80 }
		height:    SizeConstraint{ mode: .fixed, value: 20 }
		a11y:      A11yProps{ role: .container }
	})!
	if _ := v.compute_layout(Rect{ x: 0, y: 0, width: 100, height: 40 }) {
		assert false
	} else {
		assert errors.code_of(err) == err_layout_overflow
		assert errors.category_of(err) == .limit_exceeded
		errors.destroy_error(err)
	}
}

struct ReentrantCloseAdapter {
mut:
	win_ptr       &Window = unsafe { nil }
	tid           u64     = 900
	reentrant_err int
	closed        bool
}

fn reentrant_close_tid(self voidptr) u64 {
	a := unsafe { &ReentrantCloseAdapter(self) }
	return a.tid
}

fn reentrant_close_fn(self voidptr) ! {
	mut a := unsafe { &ReentrantCloseAdapter(self) }
	if _ := a.win_ptr.close() {
		assert false
	} else {
		a.reentrant_err = errors.code_of(err)
		errors.destroy_error(err)
	}
	a.closed = true
}

fn test_window_reentrant_close_returns_err_closed() ! {
	mut adapter := ReentrantCloseAdapter{}
	mut win := &Window{}
	w_val := open_window(WindowConfig{
		title:      'reentrant'
		viewport:   Rect{ width: 320, height: 240 }
		max_events: 8
	}, WindowAdapterRef{
		self:         &adapter
		name:         'reentrant'
		poll_fn:      fake_poll
		present_fn:   fake_present
		thread_id_fn: reentrant_close_tid
		close_fn:     reentrant_close_fn
	})!
	unsafe {
		*win = w_val
	}
	adapter.win_ptr = win
	defer {
		win.destroy()
		unsafe { free(win) }
	}
	win.close()!
	assert adapter.closed
	assert adapter.reentrant_err == err_closed
	assert win.health_status() == app.HealthStatus.unhealthy
}

fn test_window_poll_event_canceled_context_fails_closed() ! {
	mut adapter := FakeWinAdapter{
		tid: 77
	}
	mut win := open_window(WindowConfig{
		title:      'cancel-check'
		viewport:   Rect{
			width:  320
			height: 240
		}
		max_events: 8
	}, WindowAdapterRef{
		self:         &adapter
		name:         'fake'
		poll_fn:      fake_poll
		present_fn:   fake_present
		thread_id_fn: fake_tid
		close_fn:     fake_close
	})!
	defer {
		win.destroy()
	}

	mut root := bctx.background()
	defer {
		root.destroy()
	}
	mut cctx, mut cancel := bctx.with_cancel_bounded(mut root, 4, 4)!
	defer {
		cancel.close()
		cctx.destroy()
	}
	cancel.cancel()

	if _, _ := win.poll_event(mut cctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_canceled
		assert errors.category_of(err) == .canceled
		errors.destroy_error(err)
	}
	assert win.health_status() == app.HealthStatus.healthy
}

fn test_paint_style_and_render_into_zero_alloc_workspace() ! {
	bad_style := PaintStyle{
		border_width_px: -1
		has_style:       true
	}
	if _ := bad_style.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	// When has_style is false, default zero value passes validation (0 drift).
	PaintStyle{}.validate()!

	if _ := new_layout_workspace(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut v := new_view(ViewConfig{
		max_nodes:         128
		render_mode:       .retained
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    128
	})!
	defer {
		v.destroy()
	}

	mut ws := new_layout_workspace(128)!
	defer {
		ws.destroy()
	}

	// Empty view renders a valid empty RenderFrameView.
	empty_frame := v.render_into(Rect{ x: 0, y: 0, width: 100, height: 100 }, mut ws)!
	assert empty_frame.is_valid()
	assert empty_frame.len() == 0

	card_style := PaintStyle{
		fill_rgba:       0x112233ff
		border_rgba:     0x445566ff
		border_width_px: 2
		radius_tl:       4
		radius_tr:       6
		radius_br:       8
		radius_bl:       10
		shadow_rgba:     0x00000080
		shadow_blur_px:  6
		shadow_off_x_px: 1
		shadow_off_y_px: 3
		opacity_u8:      240
		has_style:       true
	}
	v.add_node(NodeSpec{
		id:        1
		direction: .column
		align:     .stretch
		padding:   4
		gap:       2
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fill }
		a11y:      A11yProps{ role: .window, label: 'root' }
	})!
	for i := 0; i < 64; i++ {
		v.add_node(NodeSpec{
			id:        u32(i + 2)
			parent_id: 1
			direction: .row
			align:     .start
			width:     SizeConstraint{ mode: .fill }
			height:    SizeConstraint{ mode: .fixed, value: 10 }
			text:      'item'
			a11y:      A11yProps{ role: .text }
			style:     if i == 0 { card_style } else { PaintStyle{} }
		})!
	}

	vp := Rect{ x: 0, y: 0, width: 400, height: 900 }
	mut owning := v.compute_layout(vp)!
	defer {
		owning.destroy()
	}

	// Reuse workspace across multiple frames (0 steady-state allocs).
	for pass := 0; pass < 4; pass++ {
		frame := v.render_into(vp, mut ws)!
		assert frame.is_valid()
		assert ws.node_count() == 65
		assert frame.len() == 2 + 64 * 3
		// Verify O(N) workspace layout matches compute_layout rect-for-rect.
		for idx := 0; idx < 65; idx++ {
			ws_r := ws.rect_at(idx)!
			own_r := owning.rect_of(u32(idx + 1)) or {
				assert false
				Rect{}
			}
			assert ws_r == own_r
		}
		// Verify PaintStyle and borrowed text on first child.
		c_fill := frame.at(2)!
		assert c_fill.kind == .fill_rect
		assert c_fill.node_id == 2
		assert c_fill.style == card_style
		c_text := frame.at(4)!
		assert c_text.kind == .draw_text
		assert c_text.text == 'item'
		// Second child keeps default has_style == false.
		c_next := frame.at(5)!
		assert !c_next.style.has_style
	}

	// Undersized workspace fails closed without mutating valid state.
	mut small_ws := new_layout_workspace(2)!
	defer {
		small_ws.destroy()
	}
	if _ := v.render_into(vp, mut small_ws) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	ws.destroy()
	ws.destroy() // idempotent
}

struct DamagedWinAdapter {
mut:
	tid            u64 = 303
	next_ev        UiEvent
	emit_ev        bool
	present_cnt    int
	damaged_cnt    int
	last_dirty_len int
	last_full      bool
	last_cmd_cnt   int
	closed         bool
}

fn dmg_poll(self voidptr, mut ctx bctx.Context, mut out_event UiEvent) !bool {
	_ = ctx
	a := unsafe { &DamagedWinAdapter(self) }
	if !a.emit_ev {
		return false
	}
	out_event = a.next_ev
	return true
}

fn dmg_present(self voidptr, frame &RenderList) ! {
	mut a := unsafe { &DamagedWinAdapter(self) }
	a.present_cnt++
	a.last_cmd_cnt = frame.len()
}

fn dmg_present_damaged(self voidptr, frame &RenderFrameView, dirty []Rect, full_redraw bool) ! {
	mut a := unsafe { &DamagedWinAdapter(self) }
	a.damaged_cnt++
	a.last_dirty_len = dirty.len
	a.last_full = full_redraw
	a.last_cmd_cnt = frame.len()
}

fn dmg_tid(self voidptr) u64 {
	return unsafe { &DamagedWinAdapter(self) }.tid
}

fn dmg_close(self voidptr) ! {
	mut a := unsafe { &DamagedWinAdapter(self) }
	a.closed = true
}

// Helper isolating narrow-scalar !bool unwraps away from stack-owned defers (vlang/v#33658).
fn run_poll_event_into_checks(mut win Window, mut ad DamagedWinAdapter, mut ctx bctx.Context) ! {
	mut ev := UiEvent{}
	got := win.poll_event_into(mut ctx, mut ev)!
	assert got
	assert ev.kind == .scroll_wheel
	assert ev.scroll_dx == -12
	assert ev.scroll_dy == 24
	assert ev.modifiers == 0x0003

	// When adapter returns invalid (.unset) event, out_ev remains unchanged (error-atomic).
	ad.next_ev = UiEvent{}
	if _ := win.poll_event_into(mut ctx, mut ev) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	assert ev.kind == .scroll_wheel

	// When adapter returns false, out_ev remains unchanged.
	ad.emit_ev = false
	got_none := win.poll_event_into(mut ctx, mut ev)!
	assert !got_none
	assert ev.kind == .scroll_wheel
}

fn test_window_poll_event_into_and_present_damaged() ! {
	mut v := new_view(ViewConfig{
		max_nodes:         8
		render_mode:       .immediate
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    64
	})!
	defer {
		v.destroy()
	}
	v.add_node(NodeSpec{
		id:        1
		direction: .column
		align:     .stretch
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fill }
		text:      'hello'
		a11y:      A11yProps{ role: .window, label: 'main' }
	})!
	mut ws := new_layout_workspace(8)!
	defer {
		ws.destroy()
	}
	vp := Rect{ x: 0, y: 0, width: 200, height: 120 }
	frame := v.render_into(vp, mut ws)!

	// 1. Adapter WITH present_damaged_fn.
	mut ad := DamagedWinAdapter{
		tid:     404
		emit_ev: true
		next_ev: UiEvent{
			kind:      .scroll_wheel
			scroll_dx: -12
			scroll_dy: 24
			modifiers: 0x0003
		}
	}
	mut win := open_window(WindowConfig{
		title:      'dmg'
		viewport:   vp
		max_events: 8
	}, WindowAdapterRef{
		self:               &ad
		name:               'dmg'
		poll_fn:            dmg_poll
		present_fn:         dmg_present
		present_damaged_fn: dmg_present_damaged
		thread_id_fn:       dmg_tid
		close_fn:           dmg_close
	})!
	defer {
		win.destroy()
	}
	assert win.supports_damaged_present()

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	run_poll_event_into_checks(mut win, mut ad, mut ctx)!

	mut dirty := []Rect{len: 1}
	unsafe { dirty.flags.set(.noslices) }
	defer {
		unsafe { dirty.free() }
	}
	dirty[0] = Rect{
		x:      0
		y:      0
		width:  50
		height: 50
	}
	win.present_damaged(&frame, dirty, false)!
	assert ad.damaged_cnt == 1
	assert ad.present_cnt == 0
	assert ad.last_dirty_len == 1
	assert !ad.last_full
	assert ad.last_cmd_cnt == 3

	// Invalid dirty rect fails closed before invoking adapter.
	mut bad_dirty := []Rect{len: 1}
	unsafe { bad_dirty.flags.set(.noslices) }
	defer {
		unsafe { bad_dirty.free() }
	}
	bad_dirty[0] = Rect{
		x:      0
		y:      0
		width:  -1
		height: 10
	}
	if _ := win.present_damaged(&frame, bad_dirty, false) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	assert ad.damaged_cnt == 1

	// 2. Adapter WITHOUT present_damaged_fn -> transparent fallback to present_fn.
	mut ad_fb := DamagedWinAdapter{
		tid: 505
	}
	mut win_fb := open_window(WindowConfig{
		title:      'fallback'
		viewport:   vp
		max_events: 8
	}, WindowAdapterRef{
		self:         &ad_fb
		name:         'fallback'
		poll_fn:      dmg_poll
		present_fn:   dmg_present
		thread_id_fn: dmg_tid
		close_fn:     dmg_close
	})!
	defer {
		win_fb.destroy()
	}
	assert !win_fb.supports_damaged_present()
	win_fb.present_damaged(&frame, dirty, true)!
	assert ad_fb.present_cnt == 1
	assert ad_fb.damaged_cnt == 0
	assert ad_fb.last_cmd_cnt == 3
}

fn test_hierarchical_focus_manager_and_nested_modal_traps() ! {
	mut v := new_view(ViewConfig{
		max_nodes:         16
		render_mode:       .immediate
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    64
	})!
	defer {
		v.destroy()
	}
	// Tree:
	// 1 (window)
	//   2 (button, tab 1)
	//   3 (button, tab 2)
	//   10 (dialog outer)
	//     11 (container)
	//       12 (button, tab 2)
	//       13 (button, tab 1)
	//     20 (dialog inner)
	//       21 (button, tab 1)
	//   30 (dialog empty, no focusable children)
	v.add_node(NodeSpec{
		id:        1
		direction: .column
		align:     .stretch
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fill }
		a11y:      A11yProps{ role: .window, label: 'app' }
	})!
	v.add_node(NodeSpec{
		id:        2
		parent_id: 1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 20 }
		a11y:      A11yProps{ role: .button, label: 'm1', focusable: true, tab_index: 1 }
	})!
	v.add_node(NodeSpec{
		id:        3
		parent_id: 1
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 20 }
		a11y:      A11yProps{ role: .button, label: 'm2', focusable: true, tab_index: 2 }
	})!
	v.add_node(NodeSpec{
		id:        10
		parent_id: 1
		direction: .column
		align:     .stretch
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 80 }
		a11y:      A11yProps{ role: .dialog, label: 'outer' }
	})!
	v.add_node(NodeSpec{
		id:        11
		parent_id: 10
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 30 }
		a11y:      A11yProps{ role: .container }
	})!
	v.add_node(NodeSpec{
		id:        12
		parent_id: 11
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fixed, value: 40 }
		height:    SizeConstraint{ mode: .fixed, value: 20 }
		a11y:      A11yProps{ role: .button, label: 'd1b', focusable: true, tab_index: 2 }
	})!
	v.add_node(NodeSpec{
		id:        13
		parent_id: 11
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fixed, value: 40 }
		height:    SizeConstraint{ mode: .fixed, value: 20 }
		a11y:      A11yProps{ role: .button, label: 'd1a', focusable: true, tab_index: 1 }
	})!
	v.add_node(NodeSpec{
		id:        20
		parent_id: 10
		direction: .column
		align:     .stretch
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 30 }
		a11y:      A11yProps{ role: .dialog, label: 'inner' }
	})!
	v.add_node(NodeSpec{
		id:        21
		parent_id: 20
		direction: .row
		align:     .start
		width:     SizeConstraint{ mode: .fixed, value: 40 }
		height:    SizeConstraint{ mode: .fixed, value: 20 }
		a11y:      A11yProps{ role: .button, label: 'd2x', focusable: true, tab_index: 1 }
	})!
	v.add_node(NodeSpec{
		id:        30
		parent_id: 1
		direction: .column
		align:     .stretch
		width:     SizeConstraint{ mode: .fill }
		height:    SizeConstraint{ mode: .fixed, value: 20 }
		a11y:      A11yProps{ role: .dialog, label: 'empty' }
	})!

	mut fm := new_focus_manager(&v)!
	defer {
		fm.destroy()
	}

	// Non-dialog node rejected for modal trap.
	if _ := fm.push_modal_trap(11) {
		assert false
	} else {
		assert errors.code_of(err) == err_accessibility_invalid
		errors.destroy_error(err)
	}
	// Missing node rejected.
	if _ := fm.push_modal_trap(999) {
		assert false
	} else {
		assert errors.code_of(err) == err_not_found
		errors.destroy_error(err)
	}
	// Pop on empty trap stack fails closed.
	if _ := fm.pop_modal_trap() {
		assert false
	} else {
		assert errors.code_of(err) == err_not_found
		errors.destroy_error(err)
	}

	fm.set_focus(3)!
	assert (fm.focused_id() or { u32(0) }) == 3

	// Push outer dialog (10): traps focus to {13, 21, 12} by tab_index (1, 1, 2).
	fm.push_modal_trap(10)!
	assert fm.modal_trap_depth() == 1
	assert fm.focusable_count() == 3
	assert (fm.focused_id() or { u32(0) }) == 13
	// Outside button cannot be focused while trapped.
	if _ := fm.set_focus(2) {
		assert false
	} else {
		assert errors.code_of(err) == err_not_found
		errors.destroy_error(err)
	}
	// Duplicate active trap rejected.
	if _ := fm.push_modal_trap(10) {
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_node
		errors.destroy_error(err)
	}
	fm.set_focus(12)!
	assert (fm.focused_id() or { u32(0) }) == 12

	// Push nested inner dialog (20): traps strictly to {21}.
	fm.push_modal_trap(20)!
	assert fm.modal_trap_depth() == 2
	assert fm.focusable_count() == 1
	assert (fm.focused_id() or { u32(0) }) == 21
	assert (fm.focus_next() or { u32(0) }) == 21
	assert (fm.focus_prev() or { u32(0) }) == 21

	// Pop inner dialog -> restores focus to 12 inside outer dialog.
	fm.pop_modal_trap()!
	assert fm.modal_trap_depth() == 1
	assert (fm.focused_id() or { u32(0) }) == 12

	// Pop outer dialog -> restores focus to 3 in main view.
	fm.pop_modal_trap()!
	assert fm.modal_trap_depth() == 0
	assert (fm.focused_id() or { u32(0) }) == 3

	// Empty dialog clears focus while trapped, then restores 3 on pop.
	fm.push_modal_trap(30)!
	assert fm.focusable_count() == 0
	assert fm.focused_id() == none
	assert fm.focus_next() == none
	fm.pop_modal_trap()!
	assert (fm.focused_id() or { u32(0) }) == 3
}

fn test_ime_preedit_lifecycle_and_validation() ! {
	if _ := new_ime_preedit(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut ime := new_ime_preedit(32)!
	defer {
		ime.destroy()
	}
	assert ime.is_valid()
	assert ime.state() == .inactive
	assert ime.capacity() == 32

	// Update before begin fails closed.
	if _ := ime.update('abc', 3, 0, 3) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	ime.begin()!
	assert ime.state() == .composing
	// Double begin fails closed.
	if _ := ime.begin() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// Valid multibyte UTF-8 preedit: '日本語' (9 bytes, 3 bytes each).
	ime.update('日本語', 3, 0, 6)!
	assert ime.len() == 9
	pv := ime.view()!
	assert pv.state == .composing
	assert pv.bytes.len() == 9
	assert pv.cursor == 3
	assert pv.sel_start == 0
	assert pv.sel_end == 6

	// Splitting a UTF-8 codepoint at cursor=1 fails atomically (keeps previous preedit).
	if _ := ime.update('日本語', 1, 0, 3) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	assert ime.len() == 9

	// Invalid UTF-8 bytes fail closed atomically.
	mut bad_bytes := []u8{len: 2}
	unsafe { bad_bytes.flags.set(.noslices) }
	defer {
		unsafe { bad_bytes.free() }
	}
	bad_bytes[0] = 0xff
	bad_bytes[1] = 0xfe
	bad_str := unsafe { tos(bad_bytes.data, bad_bytes.len) }
	if _ := ime.update(bad_str, 0, 0, 0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	assert ime.len() == 9

	// Destination too small fails atomically and preserves .composing state.
	mut small_dst := []u8{len: 4}
	unsafe { small_dst.flags.set(.noslices) }
	defer {
		unsafe { small_dst.free() }
	}
	if _ := ime.commit_into(mut small_dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert ime.state() == .composing

	// Sufficient destination commits and returns to .inactive.
	mut dst := []u8{len: 16}
	unsafe { dst.flags.set(.noslices) }
	defer {
		unsafe { dst.free() }
	}
	written := ime.commit_into(mut dst)!
	assert written == 9
	assert ime.state() == .inactive
	assert ime.len() == 0
	assert dst[0] == 0xe6 && dst[1] == 0x97 && dst[2] == 0xa5

	// Cancel resets composing session cleanly.
	ime.begin()!
	ime.update('ok', 2, 0, 2)!
	ime.cancel()!
	assert ime.state() == .inactive
	assert ime.len() == 0

	ime.destroy()
	ime.destroy() // idempotent
}

struct ConcurrentWinAdapter {
	dummy int
}

fn current_tid() u64 {
	$if windows {
		return u64(C.GetCurrentThreadId())
	} $else {
		return u64(C.pthread_self())
	}
}

fn conc_poll(self voidptr, mut ctx bctx.Context, mut out_event UiEvent) !bool {
	_ = self
	_ = ctx
	_ = out_event
	return false
}

fn conc_present(self voidptr, frame &RenderList) ! {
	_ = self
	_ = frame
}

fn conc_tid(self voidptr) u64 {
	_ = self
	return current_tid()
}

fn conc_close(self voidptr) ! {
	_ = self
}

struct ConcurrentProbeResult {
mut:
	cross_err int
}

struct ConcurrentProbeArgs {
mut:
	win_ptr &Window                = unsafe { nil }
	res_ptr &ConcurrentProbeResult = unsafe { nil }
}

fn concurrent_window_probe(args ConcurrentProbeArgs) {
	mut win := args.win_ptr
	mut res := args.res_ptr
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	for i := 0; i < 32; i++ {
		_ = win.is_valid()
		_ = win.health_status()
		mut ev := UiEvent{}
		if _ := win.poll_event_into(mut ctx, mut ev) {
			res.cross_err = -1
		} else {
			res.cross_err = errors.code_of(err)
			errors.destroy_error(err)
		}
	}
}

fn poll_main_thread_loop(mut win Window, mut ctx bctx.Context) ! {
	mut ev := UiEvent{}
	for i := 0; i < 32; i++ {
		_ = win.poll_event_into(mut ctx, mut ev)!
		assert win.health_status() == app.HealthStatus.healthy
	}
}

fn test_window_concurrent_health_and_affinity_tsan() ! {
	mut ad := &ConcurrentWinAdapter{}
	defer {
		unsafe { free(ad) }
	}
	mut win := &Window{}
	w_val := open_window(WindowConfig{
		title:      'tsan-win'
		viewport:   Rect{ width: 320, height: 240 }
		max_events: 8
	}, WindowAdapterRef{
		self:         ad
		name:         'conc'
		poll_fn:      conc_poll
		present_fn:   conc_present
		thread_id_fn: conc_tid
		close_fn:     conc_close
	})!
	unsafe {
		*win = w_val
	}
	defer {
		win.destroy()
		unsafe { free(win) }
	}

	mut res := &ConcurrentProbeResult{}
	defer {
		unsafe { free(res) }
	}
	t := spawn concurrent_window_probe(ConcurrentProbeArgs{
		win_ptr: win
		res_ptr: res
	})
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	poll_main_thread_loop(mut win, mut ctx)!
	t.wait()
	assert res.cross_err == err_thread_affinity
	win.close()!
}

fn test_motion_spring_large_overdamped_zeta_and_oklch_hue_range() ! {
	// Large overdamped zeta must not suffer catastrophic cancellation (frozen at 1.0).
	// True slow root r1 = -1 / (2e9) = -5e-10 -> x(1e10) = exp(-5) ~= 0.006737947.
	s_cancel := eval_spring_closed_form(1.0, 0.0, 1.0, 1.0e9, 1.0e10)!
	assert is_finite_f64(s_cancel.position) && is_finite_f64(s_cancel.velocity)
	assert s_cancel.position > 0.0067 && s_cancel.position < 0.0068

	// Very large overdamped zeta where zeta*zeta overflows f64 must not produce NaN.
	s_huge := eval_spring_closed_form(1.0, 0.0, 1.0, 1.0e160, 1.0)!
	assert is_finite_f64(s_huge.position) && is_finite_f64(s_huge.velocity)
	assert s_huge.position > 0.999 && s_huge.position <= 1.0

	// High-precision extreme overdamped regressions covering nonzero v0, slow/fast mode scaling,
	// cancellation-free tiny-omega0, and non-underflowing small-dt dynamics.
	s_adv1 := eval_spring_closed_form(0.0, 1.0, 1.0e-308, 1.0e308, 1.0)!
	assert s_adv1.position > 0.4323 && s_adv1.position < 0.4324
	assert s_adv1.velocity > 0.1353 && s_adv1.velocity < 0.1354

	s_adv2 := eval_spring_closed_form(1.0, 0.0, 1.0, 1.0e308, 1.0e308)!
	assert s_adv2.position > 0.6065 && s_adv2.position < 0.6066
	assert s_adv2.velocity < -2.9e-309 && s_adv2.velocity > -3.2e-309

	s_adv3 := eval_spring_closed_form(0.0, 1.0, 1.0e308, 2.0, 1.0e-309)!
	assert s_adv3.position > 8.2e-310 && s_adv3.position < 8.3e-310
	assert s_adv3.velocity > 0.6664 && s_adv3.velocity < 0.6666

	s_adv4 := eval_spring_closed_form(1.0, 0.0, 1.0e308, 1.0e308, 1.0)!
	assert s_adv4.position > 0.6065 && s_adv4.position < 0.6066
	assert s_adv4.velocity < -0.3032 && s_adv4.velocity > -0.3033

	s_tiny_w := eval_spring_closed_form(0.0, 1.0, 1.0e-308, 2.0, 1.0)!
	assert s_tiny_w.position > 0.999999 && s_tiny_w.position <= 1.0
	assert s_tiny_w.velocity > 0.999999 && s_tiny_w.velocity <= 1.0

	s_tiny_w2 := eval_spring_closed_form(1.0, 1.0, 1.0e-308, 1.0e160, 1.0)!
	assert s_tiny_w2.position > 1.999999 && s_tiny_w2.position <= 2.000001
	assert s_tiny_w2.velocity > 0.999999 && s_tiny_w2.velocity <= 1.0

	s_small_dt := eval_spring_closed_form(1.0, 0.0, 1.0e153, 1.0e154, 1.0e-310)!
	assert s_small_dt.position > 0.999999 && s_small_dt.position <= 1.0
	assert s_small_dt.velocity < -9.98e-5 && s_small_dt.velocity > -1.0e-4

	// Critically damped large x0 past arg > 700 must scale cleanly rather than returning 0.
	s_crit_big := eval_spring_closed_form(1.0e308, 0.0, 1.0, 1.0, 701.0)!
	assert s_crit_big.position > 2_546_200.0 && s_crit_big.position < 2_546_350.0
	assert s_crit_big.velocity < -2_542_600.0 && s_crit_big.velocity > -2_542_700.0

	// ADV2-01: Critical damping expanded velocity must not cancel to 0 at tiny a = omega0*t.
	s_crit_vel := eval_spring_closed_form(1.0, 0.0, 1.0e154, 1.0, 1.0e-308)!
	assert s_crit_vel.position > 0.999999 && s_crit_vel.position <= 1.0
	assert s_crit_vel.velocity < -0.999999 && s_crit_vel.velocity > -1.000001

	// ADV2-02: Underdamped sinc formulation preserves finite results across tiny phase & large inputs.
	s_und1 := eval_spring_closed_form(0.0, 1.0e308, 1.0e-308, 0.0, 1.0e-308)!
	assert s_und1.position > 0.999999 && s_und1.position < 1.000001
	assert s_und1.velocity > 0.999999e308 && s_und1.velocity <= 1.000001e308

	s_und2 := eval_spring_closed_form(1.5e308, 0.0, 1.0, 0.75, 1.0)!
	assert s_und2.position > 1.0526e308 && s_und2.position < 1.0527e308
	assert s_und2.velocity < -6.5800e307 && s_und2.velocity > -6.5801e307

	s_und3 := eval_spring_closed_form(10.0, 0.0, 1.6e308, 0.8, 1.0e-307)!
	assert s_und3.position < -3.360e-5 && s_und3.position > -3.361e-5
	assert s_und3.velocity > 1.2833e303 && s_und3.velocity < 1.2835e303

	// ADV2-03: Overdamped exact slow-mode cancellation preserves fast mode, and opposite-sign large sums avoid premature overflow.
	s_fast_only := eval_spring_closed_form(1.0e100, -2.0e100, 1.0, 1.25, 100.0)!
	assert s_fast_only.position > 1.3838e13 && s_fast_only.position < 1.3840e13
	assert s_fast_only.velocity < -2.7677e13 && s_fast_only.velocity > -2.7679e13

	s_opp_big := eval_spring_closed_form(-1.5e308, 1.5e308, 0.01, 2.0, 2.0)!
	assert s_opp_big.position > 1.3832e308 && s_opp_big.position < 1.3833e308
	assert s_opp_big.velocity > 1.3846e308 && s_opp_big.velocity < 1.3847e308

	// ADV2-06: Continuity across zeta == 1 at large t (zero discontinuity around 1 +- 1e-6).
	s_below := eval_spring_closed_form(1.0e308, 0.0, 1.0, 0.9999990000000001, 700.0)!
	assert s_below.position > 5_837_900.0 && s_below.position < 5_838_000.0
	s_above := eval_spring_closed_form(1.0e308, 0.0, 1.0, 1.000001, 700.0)!
	assert s_above.position > 8_095_000.0 && s_above.position < 8_095_100.0

	// ADV2-04: Large undamped phase losing reduction accuracy must fail closed (never conceal overflow).
	if _ := eval_spring_closed_form(2.3e292, 0.0, 9007199254741002.0, 0.0, 3.0) {
		assert false, 'unreliable large underdamped phase must fail closed'
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// ADV3-01: Scaled overdamped fast-mode exact slow-mode cancellation (roots -1 and -4).
	s_fast_scaled := eval_spring_closed_form(1.0e100, -4.0e100, 2.0, 1.25, 50.0)!
	assert s_fast_scaled.position > 1.3838e13 && s_fast_scaled.position < 1.3840e13
	assert s_fast_scaled.velocity < -5.5355e13 && s_fast_scaled.velocity > -5.5357e13

	// ADV3-02: Direct underdamped phase multiplication preserves exact product near pi so overflow fails closed.
	if _ := eval_spring_closed_form(5.0e304, 0.0, 1152921504606846976.0, 0.0, 2.72489726406925e-18) {
		assert false, 'underdamped derivative overflow near pi must fail closed'
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// ADV3-03: Direct critical arg = omega0 * dt_s preserves 1 - arg near 1 + 2^-49.
	s_crit_near1 := eval_spring_closed_form(0.0, 1152921504606846976.0, 1152921504606846976.0,
		1.0, 8.67361737988405e-19)!
	assert s_crit_near1.velocity < -753.41 && s_crit_near1.velocity > -753.43

	// Rev-R3 LOW: Direct underdamped phase avoids log-exp drift at phi = 1e9.
	s_phase_1e9 := eval_spring_closed_form(1.0, 0.0, 1.0e300, 0.0, 1.0e-291)!
	assert s_phase_1e9.position > 0.837887 && s_phase_1e9.position < 0.837888

	// ADV4-01: Dimensionless zeta*(1+sigma) evaluated before omega0 avoids k2=0.6000000000000001 drift.
	p2_300 := math.ldexp(1.0, 300)
	s_adv4_1 := eval_spring_closed_form(p2_300, -0.6 * p2_300, 0.3, 1.25, 333.0)!
	assert s_adv4_1.position > 3443.1 && s_adv4_1.position < 3443.3
	assert s_adv4_1.velocity < -2065.8 && s_adv4_1.velocity > -2066.0

	// ADV4-02: FMA-compensated phase residual detects derivative overflow near pi.
	if _ := eval_spring_closed_form(1.0e306, 0.0, 1152921504606847232.0, 0.0, 2.7248972640692428e-18) {
		assert false, 'compensated phase residual must reveal derivative overflow'
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// ADV4-03: FMA-computed (1 - omega0*dt_s) preserves exact velocity when omega0*dt_s rounds to 1.
	w_adv4_3 := 1.0 + math.ldexp(1.0, -27)
	t_adv4_3 := 1.0 - math.ldexp(1.0, -27)
	s_adv4_3 := eval_spring_closed_form(0.0, math.ldexp(1.0, 60), w_adv4_3, 1.0, t_adv4_3)!
	assert s_adv4_3.velocity > 23.544 && s_adv4_3.velocity < 23.545

	// ADV5-01: 106-bit compensated roots preserve fast mode even under non-exact-binary zeta/omega0.
	p2_78 := math.ldexp(1.0, 78)
	v0_adv5_1 := -(6.0 - 48.0 * math.ldexp(1.0, -52)) * p2_78
	z_adv5_1 := 1.25 - 6.0 * math.ldexp(1.0, -52)
	s_adv5_1 := eval_spring_closed_form(p2_78, v0_adv5_1, 3.0, z_adv5_1, 9.0)!
	assert s_adv5_1.position > 1.067 && s_adv5_1.position < 1.068
	assert s_adv5_1.velocity < -6.405 && s_adv5_1.velocity > -6.407

	// ADV5-02: Log-domain safety margin fails closed when true derivative exceeds max_f64 by ~5e-14.
	if _ := eval_spring_closed_form(8.174841830257653e304, 0.0, 1152921504606847232.0,
		0.0, 2.7248972640692447e-18)
	{
		assert false, 'overflow within log-domain rounding margin of max_f64 must fail closed'
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// ADV6-01: Exponent-normalized 106-bit modal numerator preserves slow mode when omega0*g_lo underflows binary64.
	s_adv6_1 := eval_spring_closed_form(math.ldexp(1.0, 122), -math.ldexp(1.0, -837),
		math.ldexp(1.0, -1020), math.ldexp(1.0, 60), math.ldexp(1.0, 966))!
	assert s_adv6_1.position < -0.999999999 && s_adv6_1.position > -1.000000001
	// Time-rescaled equivalent (omega0*2^500, v0*2^500, dt*2^-500 -> same x(t) = -1.0).
	s_adv6_1_s := eval_spring_closed_form(math.ldexp(1.0, 122), -math.ldexp(1.0, -337),
		math.ldexp(1.0, -520), math.ldexp(1.0, 60), math.ldexp(1.0, 466))!
	assert s_adv6_1_s.position < -0.999999999 && s_adv6_1_s.position > -1.000000001

	// ADV7-01: Deep >200-bit slow-mode cancellation recovered via exact Vieta polynomial Q = v0^2 + 2*w*z*x0*v0 + w^2*x0^2.
	u52 := math.ldexp(1.0, -52)
	s_adv7_1 := eval_spring_closed_form(math.ldexp(1.0, 208), -(1.0 + 2.0 * u52) * math.ldexp(1.0,
		260), 1.0 + u52, math.ldexp(1.0, 51) * (1.0 + u52), math.ldexp(1.0, -44))!
	assert s_adv7_1.position < -0.999999999 && s_adv7_1.position > -1.000000001
	assert s_adv7_1.velocity > 2.2204e-16 && s_adv7_1.velocity < 2.2205e-16

	// Rev-R6 subnormal modal numerator precision: normalized arithmetic avoids subnormal quantization.
	s_subnorm := eval_spring_closed_form(1.2345e-20, 1.1e-320, 1.0e-300, z_adv5_1, 1.0e300)!
	assert s_subnorm.position > 1.2880e-20 && s_subnorm.position < 1.2882e-20

	// Extreme finite inputs whose true derivative overflows f64 must fail closed (never return Inf/NaN).
	if _ := eval_spring_closed_form(1.0e308, 0.0, 1.0e10, 1.0, 1.0e-10) {
		assert false, 'spring overflow to non-finite sample must fail closed'
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}

fn test_oklab_to_oklch_tiny_negative_b_hue_in_half_open_range() {
	// oklab_to_oklch must keep h_rad strictly in [0, 2*pi) even for tiny negative b or NaN inputs.
	lch := oklab_to_oklch(Oklab{
		l: 0.5
		a: 1.0
		b: -1.0e-17
	})
	assert lch.h_rad >= 0.0 && lch.h_rad < 2.0 * math.pi
	lch_nan := oklab_to_oklch(Oklab{
		l: 0.5
		a: math.nan()
		b: 1.0
	})
	assert lch_nan.h_rad >= 0.0 && lch_nan.h_rad < 2.0 * math.pi
}

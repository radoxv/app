module ui

import app
import base.context as bctx
import base.errors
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

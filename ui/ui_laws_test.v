module ui

import base.context as bctx
import base.errors
import state

struct UiLawPrng {
mut:
	s u64
}

fn (mut r UiLawPrng) next() u64 {
	mut x := r.s
	x ^= x >> 12
	x ^= x << 25
	x ^= x >> 27
	r.s = x
	return x * u64(0x2545F4914F6CDD1D)
}

fn (mut r UiLawPrng) int_n(n int) int {
	return int(r.next() % u64(n))
}

struct PureState {
	sum int
}

fn pure_add(cur &PureState, ev &state.Event[UiEvent], mut fx state.EffectCollector, user_data voidptr) !PureState {
	_ = user_data
	fx.emit(state.EffectSpec{
		kind:            .command
		target:          'tick'
		idempotency_key: 'tick-1'
	})!
	return PureState{
		sum: cur.sum + int(ev.payload.key_code)
	}
}

fn pure_inv(s &PureState, user_data voidptr) ! {
	_ = user_data
	if s.sum < 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'negative sum')
	}
}

fn test_law_pure_reducer_determinism() ! {
	mut prng := UiLawPrng{
		s: u64(0xA5A5A5A512345678)
	}
	cfg := state.TransitionConfig{
		schema_version:             1
		invariant_policy:           .required
		max_effects_per_transition: 4
		max_id_bytes:               64
		max_effect_payload_bytes:   128
	}
	mut s1 := PureState{}
	mut s2 := PureState{}
	mut rev1 := state.new_revision(1)
	mut rev2 := state.new_revision(1)
	for step := 1; step <= 25; step++ {
		code := u32(1 + prng.int_n(50))
		ev := state.Event[UiEvent]{
			meta:    state.EventMeta{
				seq:            u64(step)
				schema_version: 1
				event_id:       'ev'
			}
			payload: UiEvent{
				kind:     .key_down
				key_code: code
			}
		}
		mut t1 := apply_model_update[PureState](s1, rev1, ev, cfg, pure_add, pure_inv,
			unsafe { nil })!
		mut t2 := apply_model_update[PureState](s2, rev2, ev, cfg, pure_add, pure_inv,
			unsafe { nil })!
		assert t1.state.sum == t2.state.sum
		assert t1.next_revision.value() == t2.next_revision.value()
		assert t1.effect_count() == t2.effect_count()
		s1 = t1.state
		s2 = t2.state
		rev1 = t1.next_revision
		rev2 = t2.next_revision
		t1.destroy()
		t2.destroy()
	}
}

fn test_law_layout_containment_and_determinism() ! {
	mut prng := UiLawPrng{
		s: u64(0xCAFEBABE00001234)
	}
	for trial := 0; trial < 25; trial++ {
		dir := if (trial % 2) == 0 { LayoutDirection.column } else { LayoutDirection.row }
		pad := i32(prng.int_n(8))
		gap := i32(prng.int_n(6))
		mut v := new_view(ViewConfig{
			max_nodes:         16
			render_mode:       .immediate
			glyph_cell_width:  8
			glyph_cell_height: 16
			max_text_bytes:    64
		})!
		v.add_node(NodeSpec{
			id:        1
			direction: dir
			align:     .stretch
			padding:   pad
			gap:       gap
			width:     SizeConstraint{ mode: .fill }
			height:    SizeConstraint{ mode: .fill }
			a11y:      A11yProps{ role: .container }
		})!
		k := 1 + prng.int_n(5)
		for i := 0; i < k; i++ {
			v.add_node(NodeSpec{
				id:        u32(i + 2)
				parent_id: 1
				direction: .row
				align:     .start
				width:     SizeConstraint{ mode: .fill }
				height:    SizeConstraint{ mode: .fill }
				a11y:      A11yProps{ role: .text }
			})!
		}
		vp := Rect{ x: 0, y: 0, width: 320, height: 240 }
		mut lr1 := v.compute_layout(vp)!
		mut lr2 := v.compute_layout(vp)!
		assert lr1.len() == lr2.len()
		p := lr1.rect_of(1) or {
			assert false
			Rect{}
		}
		for i := 0; i < k; i++ {
			c1 := lr1.rect_of(u32(i + 2)) or {
				assert false
				Rect{}
			}
			c2 := lr2.rect_of(u32(i + 2)) or {
				assert false
				Rect{}
			}
			assert c1 == c2
			assert p.contains_rect(c1)
		}
		lr1.destroy()
		lr2.destroy()
		v.destroy()
	}
}

fn test_law_focus_traversal_bijection() ! {
	mut prng := UiLawPrng{
		s: u64(0xFEEDFACE99887766)
	}
	for trial := 0; trial < 20; trial++ {
		mut v := new_view(ViewConfig{
			max_nodes:         20
			render_mode:       .immediate
			glyph_cell_width:  8
			glyph_cell_height: 16
			max_text_bytes:    64
		})!
		v.add_node(NodeSpec{
			id:        1
			direction: .column
			align:     .stretch
			width:     SizeConstraint{ mode: .fill }
			height:    SizeConstraint{ mode: .fill }
			a11y:      A11yProps{ role: .window, label: 'w' }
		})!
		n := 2 + prng.int_n(10)
		mut expected := []u32{cap: n}
		unsafe { expected.flags.set(.noslices) }
		mut tabs := []i32{cap: n}
		unsafe { tabs.flags.set(.noslices) }
		defer {
			v.destroy()
			unsafe {
				expected.free()
				tabs.free()
			}
		}
		for i := 0; i < n; i++ {
			id := u32(i + 2)
			disabled := (prng.int_n(4) == 0)
			focusable := (prng.int_n(5) != 0)
			tab := i32(prng.int_n(5))
			v.add_node(NodeSpec{
				id:        id
				parent_id: 1
				direction: .row
				align:     .start
				width:     SizeConstraint{ mode: .fill }
				height:    SizeConstraint{ mode: .fixed, value: 10 }
				a11y:      A11yProps{
					role:      .button
					label:     'btn'
					focusable: focusable
					disabled:  disabled
					tab_index: tab
				}
			})!
			if focusable && !disabled {
				expected << id
				tabs << tab
			}
		}
		// Independent oracle sort by (tab_index, insertion_order).
		for i := 1; i < expected.len; i++ {
			kid := expected[i]
			ktab := tabs[i]
			mut j := i - 1
			for j >= 0 && tabs[j] > ktab {
				expected[j + 1] = expected[j]
				tabs[j + 1] = tabs[j]
				j--
			}
			expected[j + 1] = kid
			tabs[j + 1] = ktab
		}
		mut fm := new_focus_manager(&v)!
		assert fm.focusable_count() == expected.len
		if expected.len > 0 {
			for i := 0; i < expected.len; i++ {
				got := fm.focus_next() or { u32(0) }
				assert got == expected[i]
			}
			assert (fm.focus_next() or { u32(0) }) == expected[0]
			for i := expected.len - 1; i >= 0; i-- {
				got := fm.focus_prev() or { u32(0) }
				assert got == expected[i]
			}
		} else {
			assert fm.focus_next() == none
		}
		fm.destroy()
	}
}

struct LawAdapter {
mut:
	tid u64
}

fn law_poll(self voidptr, mut ctx bctx.Context, mut out_event UiEvent) !bool {
	_ = self
	_ = ctx
	_ = out_event
	return false
}

fn law_present(self voidptr, frame &RenderList) ! {
	_ = self
	_ = frame
}

fn law_tid(self voidptr) u64 {
	return unsafe { &LawAdapter(self) }.tid
}

fn law_close(self voidptr) ! {
	_ = self
}

fn test_law_thread_affinity_soundness() ! {
	mut ad := LawAdapter{
		tid: 42
	}
	mut w := open_window(WindowConfig{
		title:      'law'
		viewport:   Rect{ width: 100, height: 100 }
		max_events: 4
	}, WindowAdapterRef{
		self:         &ad
		name:         'law'
		poll_fn:      law_poll
		present_fn:   law_present
		thread_id_fn: law_tid
		close_fn:     law_close
	})!
	defer {
		w.destroy()
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	for tid := u64(1); tid <= 10; tid++ {
		ad.tid = tid
		if tid == 42 {
			_, _ = w.poll_event(mut ctx)!
		} else {
			if _, _ := w.poll_event(mut ctx) {
				assert false
			} else {
				assert errors.code_of(err) == err_thread_affinity
				errors.destroy_error(err)
			}
		}
	}
	ad.tid = 42
	w.close()!
}

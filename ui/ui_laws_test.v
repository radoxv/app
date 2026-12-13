module ui

import base.context as bctx
import base.errors
import math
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

fn oracle_cubic_bezier_bisect60(u f64, x1 f64, y1 f64, x2 f64, y2 f64) f64 {
	if u <= 0.0 {
		return 0.0
	}
	if u >= 1.0 {
		return 1.0
	}
	cx := 3.0 * x1
	bx := 3.0 * (x2 - x1) - cx
	ax := 1.0 - cx - bx
	cy := 3.0 * y1
	by := 3.0 * (y2 - y1) - cy
	ay := 1.0 - cy - by
	mut lo := 0.0
	mut hi := 1.0
	for _ in 0 .. 60 {
		mid := 0.5 * (lo + hi)
		x := ((ax * mid + bx) * mid + cx) * mid
		if x == u {
			lo = mid
			hi = mid
			break
		}
		if x < u {
			lo = mid
		} else {
			hi = mid
		}
	}
	t := 0.5 * (lo + hi)
	return ((ay * t + by) * t + cy) * t
}

fn test_law_spring_closed_form_semigroup_and_validation() ! {
	// Zero value fails closed.
	if _ := SpringParams{}.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := (SpringParams{ response_ms: math.nan(), bounce: 0.0 }).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Explicit presets validate and respect allow_overshoot policy.
	preset_spring_snappy.validate()!
	preset_spring_bouncy.validate()!
	preset_spring_smooth.validate()!
	preset_spring_gentle.validate()!
	d_bouncy_spatial := preset_spring_bouncy.dynamics(true)!
	assert d_bouncy_spatial.zeta < 1.0
	d_bouncy_clamped := preset_spring_bouncy.dynamics(false)!
	assert d_bouncy_clamped.zeta == 1.0

	// Semigroup zero-drift law across critically damped, underdamped, and overdamped regimes.
	zetas := [f64(1.0), 0.45, 2.2]
	defer {
		unsafe { zetas.free() }
	}
	for zeta in zetas {
		omega0 := 24.0
		x0 := 100.0
		v0 := -15.0
		t1 := 0.07
		t2 := 0.11
		s_direct := eval_spring_closed_form(x0, v0, omega0, zeta, t1 + t2)!
		s1 := eval_spring_closed_form(x0, v0, omega0, zeta, t1)!
		s_step := eval_spring_closed_form(s1.position, s1.velocity, omega0, zeta, t2)!
		assert math.abs(s_direct.position - s_step.position) < 1e-10
		assert math.abs(s_direct.velocity - s_step.velocity) < 1e-9
		// Asymptotic convergence to 0 at large dt without NaN/Inf.
		s_far := eval_spring_closed_form(x0, v0, omega0, zeta, 1000.0)!
		assert s_far.position == 0.0 && s_far.velocity == 0.0
	}

	// Critically damped & overdamped from (1, 0) never overshoot below 0; underdamped does.
	for step := 1; step <= 40; step++ {
		dt := f64(step) * 0.01
		sc := eval_spring_closed_form(1.0, 0.0, 20.0, 1.0, dt)!
		so := eval_spring_closed_form(1.0, 0.0, 20.0, 1.8, dt)!
		assert sc.position >= -1e-12
		assert so.position >= -1e-12
	}
	mut saw_overshoot := false
	for step := 1; step <= 40; step++ {
		su := eval_spring_closed_form(1.0, 0.0, 20.0, 0.3, f64(step) * 0.01)!
		if su.position < -0.01 {
			saw_overshoot = true
			break
		}
	}
	assert saw_overshoot

	// Reject non-finite / invalid parameters.
	if _ := eval_spring_closed_form(math.nan(), 0.0, 10.0, 1.0, 0.1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	if _ := eval_spring_closed_form(1.0, 0.0, 0.0, 1.0, 0.1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	if _ := eval_spring_closed_form(1.0, 0.0, 10.0, 1.0, -0.01) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}

fn test_law_cubic_bezier_matches_60iter_bisection_oracle() ! {
	// Include standard CSS curves AND pathological dx/dt -> 0 inflection curves.
	x1s := [f64(0.25), 0.42, 0.0, 1.0, 0.0, 0.999, 0.22]
	y1s := [f64(0.10), 0.00, 0.0, 0.0, 1.0, 0.000, -0.5]
	x2s := [f64(0.25), 0.58, 1.0, 0.0, 1.0, 0.001, 0.36]
	y2s := [f64(1.00), 1.00, 1.0, 1.0, 0.0, 1.000, 1.4]
	defer {
		unsafe {
			x1s.free()
			y1s.free()
			x2s.free()
			y2s.free()
		}
	}
	for c := 0; c < x1s.len; c++ {
		for s := 0; s <= 100; s++ {
			u := f64(s) / 100.0
			got := eval_cubic_bezier(u, x1s[c], y1s[c], x2s[c], y2s[c])!
			exp := oracle_cubic_bezier_bisect60(u, x1s[c], y1s[c], x2s[c], y2s[c])
			assert math.abs(got - exp) < 1e-7
		}
	}
	if _ := eval_cubic_bezier(0.5, -0.1, 0.0, 0.5, 1.0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	if _ := eval_cubic_bezier(math.inf(1), 0.2, 0.2, 0.8, 0.8) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}

fn test_law_rubber_band_odd_monotonic_bounded() ! {
	dim := 500.0
	coeff := 0.55
	max_ratio := 0.35
	assert rubber_band_offset(0.0, dim, coeff, max_ratio)! == 0.0
	mut prev := 0.0
	for step := 1; step <= 40; step++ {
		d := f64(step) * 50.0
		pos := rubber_band_offset(d, dim, coeff, max_ratio)!
		neg := rubber_band_offset(-d, dim, coeff, max_ratio)!
		assert math.abs(pos + neg) < 1e-12
		assert pos >= prev
		assert pos <= dim * max_ratio + 1e-12
		prev = pos
	}
	if _ := rubber_band_offset(10.0, 0.0, 0.55, 0.35) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	if _ := rubber_band_offset(10.0, 100.0, 0.55, 1.5) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}

fn test_law_srgb_oklab_oklch_and_zero_dark_fringe() ! {
	// 1. Exact 256/256 sRGB decode LUT -> piecewise encode round-trip.
	for v := 0; v < 256; v++ {
		lin := srgb_u8_to_linear(u8(v))
		assert lin >= 0.0 && lin <= 1.0
		if v > 0 {
			assert lin > srgb_u8_to_linear(u8(v - 1))
		}
		assert linear_to_srgb_u8(lin) == u8(v)
	}
	// Verify linear_to_srgb_u8 resolves dark linear values finer than 1/255 (no 8-bit linear LUT!).
	assert linear_to_srgb_u8(0.0003035) == 1
	assert linear_to_srgb_u8(0.0006071) == 2
	assert linear_to_srgb_u8(0.0012141) == 4
	assert linear_to_srgb_u8(0.0031308) == 10

	// 2. OKLab and OKLCH round-trip laws over PRNG linear sRGB samples.
	mut prng := UiLawPrng{
		s: u64(0x13579BDF2468ACE0)
	}
	for _ in 0 .. 100 {
		rgb := LinearRgb{
			r: f64(prng.int_n(1001)) / 1000.0
			g: f64(prng.int_n(1001)) / 1000.0
			b: f64(prng.int_n(1001)) / 1000.0
		}
		lab := linear_srgb_to_oklab(rgb)
		back := oklab_to_linear_srgb(lab)
		assert math.abs(back.r - rgb.r) < 1e-6
		assert math.abs(back.g - rgb.g) < 1e-6
		assert math.abs(back.b - rgb.b) < 1e-6

		lch := oklab_to_oklch(lab)
		assert lch.c >= 0.0
		assert lch.h_rad >= 0.0 && lch.h_rad < 2.0 * math.pi + 1e-12
		lab_rt := oklch_to_oklab(lch)
		assert math.abs(lab_rt.l - lab.l) < 1e-12
		assert math.abs(lab_rt.a - lab.a) < 1e-12
		assert math.abs(lab_rt.b - lab.b) < 1e-12
	}

	// 3. CSS Color 4 premultiplied OKLab interpolation: zero dark fringe from transparent black -> white.
	mid_w := lerp_rgba_premul_oklab(0x00000000, 0xffffffff, 0.5)!
	assert (mid_w >> 24) == 0xff
	assert ((mid_w >> 16) & 0xff) == 0xff
	assert ((mid_w >> 8) & 0xff) == 0xff
	assert (mid_w & 0xff) == 128

	mid_g := lerp_rgba_premul_oklab(0x00ff00ff, 0x00000000, 0.5)!
	assert (mid_g & 0xffffff00) == 0x00ff0000
	assert (mid_g & 0xff) == 128

	assert lerp_rgba_premul_oklab(0x112233ff, 0x445566ff, 0.0)! == 0x112233ff
	assert lerp_rgba_premul_oklab(0x112233ff, 0x445566ff, 1.0)! == 0x445566ff
	if _ := lerp_rgba_premul_oklab(0x112233ff, 0x445566ff, math.nan()) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// 4. premul_over_rgba8 Porter-Duff laws.
	assert premul_over_rgba8(0x123456ff, 0xabcdef80) == 0x123456ff
	assert premul_over_rgba8(0x12345600, 0xabcdef80) == 0xabcdef80
	assert premul_over_rgba8(0xff000080, 0x00000000) == 0xff000080
	blend := premul_over_rgba8(0xff000080, 0x0000ffff)
	assert (blend & 0xff) == 0xff
	assert ((blend >> 24) & 0xff) == 128
	assert ((blend >> 8) & 0xff) == 127
}

fn test_law_wcag_contrast_ratio_and_opaque_gate() ! {
	bw := wcag_contrast_ratio(0x000000ff, 0xffffffff)!
	wb := wcag_contrast_ratio(0xffffffff, 0x000000ff)!
	assert math.abs(bw - 21.0) < 1e-12
	assert math.abs(bw - wb) < 1e-12

	same := wcag_contrast_ratio(0x336699ff, 0x336699ff)!
	assert math.abs(same - 1.0) < 1e-12

	assert meets_wcag_contrast(0x000000ff, 0xffffffff, wcag_aaa_normal)!
	assert meets_wcag_contrast(0x000000ff, 0xffffffff, wcag_aa_normal)!
	assert meets_wcag_contrast(0x000000ff, 0xffffffff, wcag_aa_large)!
	assert !meets_wcag_contrast(0x777777ff, 0x888888ff, wcag_aa_large)!

	// Non-opaque alpha < 255 fails closed with err_accessibility_invalid.
	if _ := wcag_contrast_ratio(0x000000fe, 0xffffffff) {
		assert false
	} else {
		assert errors.code_of(err) == err_accessibility_invalid
		errors.destroy_error(err)
	}
	if _ := wcag_contrast_ratio(0x000000ff, 0xffffff80) {
		assert false
	} else {
		assert errors.code_of(err) == err_accessibility_invalid
		errors.destroy_error(err)
	}
	if _ := meets_wcag_contrast(0x000000ff, 0xffffffff, 0.5) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}

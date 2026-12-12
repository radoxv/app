module documents

import base.errors
import codec.text
import math.unsigned

fn law_next_u64(rng u64) u64 {
	mut x := rng
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	return x
}

fn law_sym(idx int) string {
	return match idx {
		0 { 'a' }
		1 { 'b' }
		2 { 'é' }
		3 { 'β' }
		4 { '😊' }
		5 { '日' }
		6 { ' ' }
		7 { 'x' }
		else { 'δ' }
	}
}

fn law_utf8_sample(seed_in u64, count int) (string, u64) {
	mut buf := []u8{cap: count * 4}
	unsafe {
		buf.flags.set(.noslices)
	}
	defer {
		if buf.cap > 0 {
			unsafe { buf.free() }
		}
	}
	mut rng := seed_in
	for i := 0; i < count; i++ {
		rng = law_next_u64(rng)
		sym := law_sym(int(rng % 9))
		for j := 0; j < sym.len; j++ {
			buf << sym[j]
		}
	}
	return alloc_owned_string(buf.data, buf.len) or { '' }, rng
}

fn run_chunker_law_trial(s string, win int, ov int) ! {
	mut c := new_chunker(ChunkerConfig{
		mode:            .grapheme_window
		window_size:     win
		overlap:         ov
		max_chunks:      128
		max_input_bytes: 4096
	})!
	defer {
		c.destroy()
	}
	mut cl := c.split(s)!
	defer {
		cl.destroy()
	}
	assert cl.len() > 0
	tv := text.view(s)!
	mut total_g := 0
	for _ in tv.graphemes() {
		total_g++
	}
	first := cl.at(0)!
	last := cl.at(cl.len() - 1)!
	assert first.unit_start == 0
	assert last.unit_end == total_g

	for k := 0; k < cl.len(); k++ {
		ck := cl.at(k)!
		assert tv.is_char_boundary(ck.byte_start)
		assert tv.is_char_boundary(ck.byte_end)
		assert ck.byte_start < ck.byte_end
		if k > 0 {
			prev := cl.at(k - 1)!
			assert ck.unit_start == prev.unit_end - ov
			assert ck.unit_end > prev.unit_end
		}
	}
}

fn test_law_chunker_coverage_progress_and_overlap() {
	mut seed := u64(0x9e3779b97f4a7c15)
	for trial := 0; trial < 25; trial++ {
		seed = law_next_u64(seed)
		n_syms := 1 + int(seed % 30)
		s, next_seed := law_utf8_sample(seed, n_syms)
		seed = next_seed
		seed = law_next_u64(seed)
		win := 1 + int(seed % 6)
		seed = law_next_u64(seed)
		ov := if win > 1 { int(seed % u64(win)) } else { 0 }
		run_chunker_law_trial(s, win, ov)!
		if s.len > 0 {
			unsafe { s.free() }
		}
	}
	_ = unsigned.uint128_zero
}

fn test_law_span_box_rounding_safe_bounds() {
	space := CoordSpace{
		origin:      .top_left_pt
		unit:        .points
		page_width:  100.0
		page_height: 100.0
	}
	mut seed := u64(0x123456789abcdef1)
	for iter := 0; iter < 50; iter++ {
		_ = iter
		seed = law_next_u64(seed)
		x := f64(seed % 100)
		seed = law_next_u64(seed)
		y := f64(seed % 100)
		seed = law_next_u64(seed)
		w := f64(1 + seed % 120)
		seed = law_next_u64(seed)
		h := f64(1 + seed % 120)
		box := SpanBox{ x: x, y: y, width: w, height: h }
		in_bounds := (x + w <= 100.0) && (y + h <= 100.0)
		if in_bounds {
			box.validate(space)!
		} else {
			if _ := box.validate(space) {
				assert false, 'out of bounds box must fail'
			} else {
				assert errors.code_of(err) == err_out_of_bounds
				errors.destroy_error(err)
			}
		}
	}
}

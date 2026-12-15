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

// Independent Wagner-Fischer O(NM) LCS edit-distance oracle (del=1, ins=1, sub=2).
fn law_dp_edit_distance(a []string, b []string) int {
	n := a.len
	m := b.len
	cols := m + 1
	mut prev := []int{len: cols, cap: cols}
	mut curr := []int{len: cols, cap: cols}
	defer {
		unsafe {
			prev.free()
			curr.free()
		}
	}
	for j := 0; j <= m; j++ {
		prev[j] = j
	}
	for i := 1; i <= n; i++ {
		curr[0] = i
		ai := a[i - 1]
		for j := 1; j <= m; j++ {
			if ai == b[j - 1] {
				curr[j] = prev[j - 1]
			} else {
				del_c := prev[j] + 1
				ins_c := curr[j - 1] + 1
				curr[j] = if del_c <= ins_c { del_c } else { ins_c }
			}
		}
		for j := 0; j <= m; j++ {
			prev[j] = curr[j]
		}
	}
	return prev[m]
}

fn law_token_sym(idx int) string {
	return match idx {
		0 { '' }
		1 { 'a' }
		2 { 'b' }
		3 { 'c' }
		4 { 'é' }
		else { '日' }
	}
}

fn law_make_token_seq(seed_in u64, n int, alphabet int) ([]string, u64) {
	mut out := []string{cap: n}
	unsafe {
		out.flags.set(.noslices)
	}
	mut rng := seed_in
	for i := 0; i < n; i++ {
		rng = law_next_u64(rng)
		out << law_token_sym(int(rng % u64(alphabet)))
	}
	return out, rng
}

fn test_law_myers_diff_matches_dp_oracle_and_roundtrips() {
	cfg := DiffConfig{
		max_items:       128
		max_d:           128
		max_trace_bytes: 256 * 1024
	}
	mut seed := u64(0xa5a55a5a01234567)
	// Test sequences of lengths 0..64 with small alphabet (heavy repeats + empty tokens).
	for trial := 0; trial < 80; trial++ {
		seed = law_next_u64(seed)
		n := if trial == 0 {
			0
		} else if trial == 1 {
			64
		} else {
			int(seed % 65)
		}
		seed = law_next_u64(seed)
		m := if trial == 0 {
			0
		} else if trial == 2 {
			0
		} else if trial == 3 {
			64
		} else {
			int(seed % 65)
		}
		alpha := 2 + (trial % 5)
		a, s1 := law_make_token_seq(seed, n, alpha)
		b, s2 := law_make_token_seq(s1, m, alpha)
		seed = s2

		expected_d := law_dp_edit_distance(a, b)
		mut sc1 := diff_sequences(a, b, cfg)!
		mut sc2 := diff_sequences(a, b, cfg)!

		assert sc1.distance() == expected_d
		assert sc1.op_count() == sc2.op_count()
		// Verify strict interval monotonicity, coalescing, and determinism.
		mut cur_old := 0
		mut cur_new := 0
		mut sum_d := 0
		for k := 0; k < sc1.op_count(); k++ {
			o1 := sc1.op_at(k)!
			o2 := sc2.op_at(k)!
			assert o1 == o2
			assert o1.old_start == cur_old
			assert o1.new_start == cur_new
			if k > 0 {
				prev := sc1.op_at(k - 1)!
				assert o1.kind != prev.kind
			}
			if o1.kind == .delete {
				sum_d += o1.old_end - o1.old_start
			} else if o1.kind == .insert {
				sum_d += o1.new_end - o1.new_start
			} else {
				assert o1.kind == .equal
				assert o1.old_end - o1.old_start == o1.new_end - o1.new_start
			}
			cur_old = o1.old_end
			cur_new = o1.new_end
		}
		assert cur_old == n && cur_new == m && sum_d == expected_d

		// Verify exact apply roundtrip.
		mut rebuilt := apply_diff_sequences(a, &sc1)!
		assert rebuilt.len() == b.len
		for j := 0; j < b.len; j++ {
			assert rebuilt.at(j)! == b[j]
		}
		rebuilt.destroy()
		sc1.destroy()
		sc2.destroy()
		if a.cap > 0 {
			unsafe { (&array(&a)).free() }
		}
		if b.cap > 0 {
			unsafe { (&array(&b)).free() }
		}
	}
}

fn law_make_lines_text(seed_in u64, n_lines int) (string, u64) {
	mut buf := []u8{cap: n_lines * 8 + 4}
	unsafe {
		buf.flags.set(.noslices)
	}
	defer {
		if buf.cap > 0 {
			unsafe { buf.free() }
		}
	}
	mut rng := seed_in
	for i := 0; i < n_lines; i++ {
		rng = law_next_u64(rng)
		tok := law_token_sym(int(rng % 6))
		for j := 0; j < tok.len; j++ {
			buf << tok[j]
		}
		rng = law_next_u64(rng)
		ending := int(rng % 3)
		if i + 1 < n_lines || ending != 0 {
			if ending == 2 {
				buf << `\r`
			}
			buf << `\n`
		}
	}
	return alloc_owned_string(buf.data, buf.len) or { '' }, rng
}

// Independent test-only line splitter (retains LF/CRLF) for DP oracle verification.
fn law_independent_split_lines(s string) []string {
	mut out := []string{cap: 32}
	unsafe {
		out.flags.set(.noslices)
	}
	mut start := 0
	for i := 0; i < s.len; i++ {
		if s[i] == `\n` {
			end := i + 1
			out << unsafe { tos(&u8(s.str) + start, end - start) }
			start = end
		}
	}
	if start < s.len {
		out << unsafe { tos(&u8(s.str) + start, s.len - start) }
	}
	return out
}

fn test_law_myers_diff_lines_crlf_eof_roundtrip() {
	cfg := DiffConfig{
		max_items:       128
		max_d:           128
		max_trace_bytes: 256 * 1024
	}
	mut seed := u64(0xfeedfacecafebeef)
	for trial := 0; trial < 40; trial++ {
		seed = law_next_u64(seed)
		n := int(seed % 25)
		seed = law_next_u64(seed)
		m := int(seed % 25)
		old_t, s1 := law_make_lines_text(seed, n)
		new_t, s2 := law_make_lines_text(s1, m)
		seed = s2

		old_lines := law_independent_split_lines(old_t)
		new_lines := law_independent_split_lines(new_t)
		expected_d := law_dp_edit_distance(old_lines, new_lines)
		if old_lines.cap > 0 {
			unsafe { (&array(&old_lines)).free() }
		}
		if new_lines.cap > 0 {
			unsafe { (&array(&new_lines)).free() }
		}

		mut sc := diff_lines(old_t, new_t, cfg)!
		assert sc.distance() == expected_d
		rebuilt := apply_diff_lines(old_t, &sc)!
		assert rebuilt == new_t
		if rebuilt != '' {
			unsafe { rebuilt.free() }
		}
		sc.destroy()
		if old_t != '' {
			unsafe { old_t.free() }
		}
		if new_t != '' {
			unsafe { new_t.free() }
		}
	}
}

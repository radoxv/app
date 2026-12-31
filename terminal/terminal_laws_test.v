module terminal

import base.clock as bclock
import base.context as bctx
import codec.text
import observe

fn term_law_next_u64(rng u64) u64 {
	mut x := rng
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	return x
}

fn term_law_handler(mut ctx bctx.Context, parsed &ParsedArgs, mut streams CliStreams, user_data voidptr) !int {
	_ = ctx
	_ = parsed
	_ = streams
	_ = user_data
	return exit_ok
}

fn test_law_cli_stdout_stderr_disjointness() {
	mut cli := new_cli(CliConfig{
		app_name:         'law-cli'
		app_version:      '0.1.0'
		max_commands:     4
		max_args:         8
		max_output_bytes: 512
		caps:             TerminalCaps{
			tty:    .non_tty
			color:  .disabled
			output: .human_text
			width:  80
			height: 24
		}
	})!
	defer {
		cli.destroy()
	}
	flags := [FlagSpec{
		name: 'mode'
		kind: .flag_string
	}]
	defer {
		unsafe { (&array(&flags)).free() }
	}
	cli.add_command(CommandSpec{
		name:    'ping'
		flags:   flags
		handler: term_law_handler
	})!
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}

	bad1 := ['unknown-cmd']
	bad2 := ['ping', '--badflag']
	bad3 := ['ping', '--mode']
	defer {
		unsafe {
			(&array(&bad1)).free()
			(&array(&bad2)).free()
			(&array(&bad3)).free()
		}
	}
	for b in [bad1, bad2, bad3] {
		mut out := cli.run(mut ctx, b)!
		assert out.exit_code == exit_usage
		assert out.stdout.len == 0
		assert out.stderr.len > 0
		out.destroy()
	}
}

fn test_law_display_width_additivity_and_table_bound() {
	assert display_width('abcdef')! == 6
	assert display_width('日本語')! == 6
	assert display_width('a\u0301b\u0301')! == 2

	mut tbl := new_table(TableConfig{
		max_columns: 3
		max_rows:    10
		truncate:    .ellipsis
		output:      .human_text
	})!
	defer {
		tbl.destroy()
	}
	hdrs := ['col_a', 'col_b', 'col_c']
	r1 := ['abcdefghij', '日本テスト', '1234567890']
	r2 := ['x', 'y', 'z']
	defer {
		unsafe {
			(&array(&hdrs)).free()
			(&array(&r1)).free()
			(&array(&r2)).free()
		}
	}
	tbl.set_headers(hdrs)!
	tbl.add_row(r1)!
	tbl.add_row(r2)!

	mut dst := []u8{len: 512}
	defer {
		unsafe { dst.free() }
	}
	mut seed := u64(0x5555aaaa12345678)
	for iter := 0; iter < 15; iter++ {
		_ = iter
		seed = term_law_next_u64(seed)
		w := 12 + int(seed % 30)
		n := tbl.render_into(mut dst, w)!
		mut start := 0
		for i := 0; i < n; i++ {
			if dst[i] == `\n` {
				line := unsafe { tos(&u8(dst.data) + start, i - start) }
				assert display_width(line)! <= w
				start = i + 1
			}
		}
	}
}

fn test_law_screen_diff_idempotence_and_progress_silence() {
	mut scr := new_screen(ScreenConfig{
		width:           12
		height:          4
		caps:            TerminalCaps{
			tty:          .interactive_tty
			color:        .truecolor
			output:       .human_text
			width:        12
			height:       4
			no_color_env: true
		}
		max_frame_bytes: 1024
	})!
	defer {
		scr.destroy()
	}
	scr.write_text(1, 1, 'ok', 10, 20, attr_bold)!
	mut dst := []u8{len: 512}
	defer {
		unsafe { dst.free() }
	}
	r1 := scr.draw_diff_into(mut dst)!
	assert r1.bytes_written > 0
	assert !r1.color_emitted
	s1 := unsafe { tos(dst.data, r1.bytes_written) }
	assert !s1.contains('\x1b[')

	r2 := scr.draw_diff_into(mut dst)!
	assert r2.changed_cells == 0
	assert r2.bytes_written == 0

	wall := bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	mut mc := bclock.new_manual_clock(wall, 1000)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut p := new_progress(ProgressConfig{
		total:           50
		min_interval_ns: 1000
		caps:            TerminalCaps{
			tty:    .non_tty
			color:  .disabled
			output: .human_text
			width:  80
			height: 24
		}
		clock:           clk
	})!
	defer {
		p.destroy()
	}
	for v := u64(0); v <= 50; v += 10 {
		po := p.update_into(v, mut dst)!
		assert !po.emitted
		assert po.bytes_written == 0
	}
}

struct LawAnsiCell {
mut:
	cluster string
	width   u8
	fg      u8
	bg      u8
}

struct LawAnsiEmulator {
	width  int
	height int
mut:
	cells        []LawAnsiCell
	cur_x        int
	cur_y        int
	pending_wrap bool
	cur_fg       u8
	cur_bg       u8
	sgr_active   bool
}

fn new_law_ansi_emulator(width int, height int) LawAnsiEmulator {
	n := width * height
	mut cells := []LawAnsiCell{len: n, cap: n}
	mut em := LawAnsiEmulator{
		width:  width
		height: height
		cells:  cells
	}
	sp := ' '
	for i := 0; i < n; i++ {
		em.put_cluster(i, sp.str, 1, 1, 0, 0)
	}
	return em
}

fn (mut em LawAnsiEmulator) destroy() {
	for i := 0; i < em.cells.len; i++ {
		if em.cells[i].cluster != '' {
			unsafe { em.cells[i].cluster.free() }
		}
	}
	if em.cells.cap > 0 {
		unsafe { em.cells.free() }
	}
}

fn (mut em LawAnsiEmulator) put_cluster(idx int, ptr &u8, byte_len int, w u8, fg u8, bg u8) {
	if em.cells[idx].cluster != '' {
		unsafe { em.cells[idx].cluster.free() }
	}
	mut owned := ''
	if byte_len > 0 {
		mut raw := unsafe { malloc_noscan(byte_len + 1) }
		unsafe {
			vmemcpy(raw, ptr, byte_len)
			raw[byte_len] = 0
			owned = tos(raw, byte_len)
		}
	}
	em.cells[idx] = LawAnsiCell{
		cluster: owned
		width:   w
		fg:      fg
		bg:      bg
	}
}

fn (mut em LawAnsiEmulator) clear_partner(x int, y int) {
	idx := y * em.width + x
	if em.cells[idx].width == 0 && em.cells[idx].cluster == '' && x > 0 {
		if em.cells[idx - 1].width == 2 {
			sp := ' '
			em.put_cluster(idx - 1, sp.str, 1, 1, 0, 0)
		}
	} else if em.cells[idx].width == 2 && x + 1 < em.width {
		if em.cells[idx + 1].width == 0 && em.cells[idx + 1].cluster == '' {
			sp := ' '
			em.put_cluster(idx + 1, sp.str, 1, 1, 0, 0)
		}
	}
}

fn law_oracle_grapheme_width(cluster string) int {
	if cluster == '日' || cluster == '本' || cluster == '\U0001f3fb' || cluster == '😊' {
		return 2
	}
	if cluster == '\u200d' || cluster == '\u0301' {
		return 0
	}
	return 1
}

fn law_encode_utf8_ref(mut out []u8, cp u32) {
	if cp < 0x80 {
		out << u8(cp)
	} else if cp < 0x800 {
		out << u8(0xc0 | (cp >> 6))
		out << u8(0x80 | (cp & 0x3f))
	} else if cp < 0x10000 {
		out << u8(0xe0 | (cp >> 12))
		out << u8(0x80 | ((cp >> 6) & 0x3f))
		out << u8(0x80 | (cp & 0x3f))
	} else {
		out << u8(0xf0 | (cp >> 18))
		out << u8(0x80 | ((cp >> 12) & 0x3f))
		out << u8(0x80 | ((cp >> 6) & 0x3f))
		out << u8(0x80 | (cp & 0x3f))
	}
}

fn (mut em LawAnsiEmulator) apply_stream(stream []u8) ! {
	mut i := 0
	for i < stream.len {
		if stream[i] == 0x1b {
			if i + 1 >= stream.len || stream[i + 1] != `[` {
				return error('malformed ESC')
			}
			i += 2
			mut params := []int{cap: 8}
			unsafe {
				params.flags.set(.noslices)
			}
			mut cur := 0
			mut has_num := false
			for i < stream.len && ((stream[i] >= `0` && stream[i] <= `9`) || stream[i] == `;`) {
				if stream[i] == `;` {
					params << cur
					cur = 0
					has_num = false
				} else {
					cur = cur * 10 + int(stream[i] - `0`)
					has_num = true
				}
				i++
			}
			if has_num || params.len > 0 {
				params << cur
			}
			if i >= stream.len {
				if params.cap > 0 {
					unsafe { params.free() }
				}
				return error('truncated CSI')
			}
			cmd := stream[i]
			i++
			if cmd == `H` {
				em.cur_y = if params.len >= 1 && params[0] > 0 { params[0] - 1 } else { 0 }
				em.cur_x = if params.len >= 2 && params[1] > 0 { params[1] - 1 } else { 0 }
				em.pending_wrap = false
			} else if cmd == `m` {
				if params.len == 0 {
					em.cur_fg = 0
					em.cur_bg = 0
					em.sgr_active = false
				} else {
					mut p := 0
					for p < params.len {
						code := params[p]
						if code == 0 {
							em.cur_fg = 0
							em.cur_bg = 0
							em.sgr_active = false
							p++
						} else if code == 38 && params.len - p > 2 && params[p + 1] == 5 {
							em.cur_fg = u8(params[p + 2])
							em.sgr_active = true
							p += 3
						} else if code == 48 && params.len - p > 2 && params[p + 1] == 5 {
							em.cur_bg = u8(params[p + 2])
							em.sgr_active = true
							p += 3
						} else {
							if params.cap > 0 {
								unsafe { params.free() }
							}
							return error('unexpected SGR param')
						}
					}
				}
			} else {
				if params.cap > 0 {
					unsafe { params.free() }
				}
				return error('unexpected CSI cmd')
			}
			if params.cap > 0 {
				unsafe { params.free() }
			}
			continue
		}
		seg_start := i
		for i < stream.len && stream[i] != 0x1b {
			i++
		}
		seg := unsafe { tos(&u8(stream.data) + seg_start, i - seg_start) }
		tv := text.view(seg)!
		for g in tv.graphemes() {
			g_str := unsafe { tos(&u8(stream.data) + seg_start + g.start, g.end - g.start) }
			gw := law_oracle_grapheme_width(g_str)
			if gw == 0 {
				continue
			}
			if em.pending_wrap {
				em.cur_x = 0
				if em.cur_y + 1 < em.height {
					em.cur_y++
				}
				em.pending_wrap = false
			}
			if em.cur_y < 0 || em.cur_y >= em.height || em.cur_x < 0 || em.cur_x >= em.width {
				continue
			}
			em.clear_partner(em.cur_x, em.cur_y)
			if gw == 2 && em.cur_x + 1 < em.width {
				em.clear_partner(em.cur_x + 1, em.cur_y)
			}
			idx := em.cur_y * em.width + em.cur_x
			em.put_cluster(idx, unsafe { &u8(stream.data) + seg_start + g.start },
				g.end - g.start, u8(gw), em.cur_fg, em.cur_bg)
			if gw == 2 && em.cur_x + 1 < em.width {
				em.put_cluster(idx + 1, unsafe { nil }, 0, 0, em.cur_fg, em.cur_bg)
			}
			if em.cur_x + gw >= em.width {
				em.pending_wrap = true
			} else {
				em.cur_x += gw
			}
		}
	}
}

fn append_u64_buf(mut out []u8, value u64) {
	mut digits := value.str()
	append_str_buf(mut out, digits)
	unsafe { digits.free() }
}

// Reference uncompressed HEAD ANSI emitter (per-cell CUP + full SGR + reset) for differential oracle.
fn emit_uncompressed_ansi_diff(scr &Screen) []u8 {
	mut out := []u8{cap: 512}
	unsafe {
		out.flags.set(.noslices)
	}
	for y := 0; y < scr.cfg.height; y++ {
		for x := 0; x < scr.cfg.width; x++ {
			idx := y * scr.cfg.width + x
			if scr.front[idx] == scr.back[idx] && scr.front_clusters[idx] == scr.back_clusters[idx] {
				continue
			}
			c := scr.back[idx]
			if c.width == 0 && c.rune_val == 0 {
				continue
			}
			append_str_buf(mut out, '\x1b[')
			append_u64_buf(mut out, u64(y + 1))
			out << `;`
			append_u64_buf(mut out, u64(x + 1))
			append_str_buf(mut out, 'H\x1b[38;5;')
			append_u64_buf(mut out, u64(c.fg))
			append_str_buf(mut out, ';48;5;')
			append_u64_buf(mut out, u64(c.bg))
			out << `m`
			if scr.back_clusters[idx].len > 0 {
				append_str_buf(mut out, scr.back_clusters[idx])
			} else {
				law_encode_utf8_ref(mut out, c.rune_val)
			}
			append_str_buf(mut out, '\x1b[0m')
		}
	}
	return out
}

fn test_law_screen_color_rle_ansi_emulator_parity() {
	w := 16
	h := 6
	caps := TerminalCaps{
		tty:          .interactive_tty
		color:        .ansi_256
		output:       .human_text
		width:        w
		height:       h
		no_color_env: false
	}
	mut scr := new_screen(ScreenConfig{
		width:           w
		height:          h
		caps:            caps
		max_frame_bytes: 16384
	})!
	defer {
		scr.destroy()
	}
	mut em_rle := new_law_ansi_emulator(w, h)
	mut em_ref := new_law_ansi_emulator(w, h)
	defer {
		em_rle.destroy()
		em_ref.destroy()
	}
	mut dst := []u8{len: 16384}
	defer {
		unsafe { dst.free() }
	}
	mut seed := u64(0x13579bdf2468ace0)
	for frame := 0; frame < 20; frame++ {
		if frame % 7 == 6 {
			scr.clear_back()
		}
		for op := 0; op < 12; op++ {
			seed = term_law_next_u64(seed)
			x := int(seed % u64(w))
			seed = term_law_next_u64(seed)
			y := int(seed % u64(h))
			seed = term_law_next_u64(seed)
			fg := u8(seed % 6)
			seed = term_law_next_u64(seed)
			bg := u8(seed % 4)
			seed = term_law_next_u64(seed)
			kind := int(seed % 5)
			sample := match kind {
				0 { 'abc' }
				1 { '日' }
				2 { 'e\u0301' }
				3 { 'Z' }
				else { 'xy' }
			}
			scr.write_text(x, y, sample, fg, bg, 0)!
		}
		// Compute uncompressed reference stream BEFORE draw_diff_into mutates s.front!
		mut ref_stream := emit_uncompressed_ansi_diff(&scr)
		rep := scr.draw_diff_into(mut dst)!
		assert rep.bytes_written <= ref_stream.len

		em_rle.apply_stream(dst[..rep.bytes_written])!
		em_ref.apply_stream(ref_stream)!
		if ref_stream.cap > 0 {
			unsafe { ref_stream.free() }
		}
		assert !em_rle.sgr_active
		assert !em_ref.sgr_active
		for i := 0; i < w * h; i++ {
			assert em_rle.cells[i].cluster == em_ref.cells[i].cluster
			assert em_rle.cells[i].width == em_ref.cells[i].width
			assert em_rle.cells[i].fg == em_ref.cells[i].fg
			assert em_rle.cells[i].bg == em_ref.cells[i].bg
		}
	}
}

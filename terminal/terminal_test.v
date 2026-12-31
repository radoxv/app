module terminal

import app
import base.clock as bclock
import base.context as bctx
import base.errors
import codec.json
import codec.text
import observe

fn default_test_caps() TerminalCaps {
	return TerminalCaps{
		tty:          .interactive_tty
		color:        .ansi_256
		output:       .human_text
		width:        80
		height:       24
		no_color_env: false
	}
}

fn cli_ok_handler(mut ctx bctx.Context, parsed &ParsedArgs, mut streams CliStreams, user_data voidptr) !int {
	_ = ctx
	_ = user_data
	n := parsed.get_int('count') or { 0 }
	out_s := 'count=${n}'
	defer {
		unsafe { out_s.free() }
	}
	streams.write_stdout(unsafe { out_s.str.vbytes(out_s.len) })!
	return exit_ok
}

fn cli_fail_handler(mut ctx bctx.Context, parsed &ParsedArgs, mut streams CliStreams, user_data voidptr) !int {
	_ = ctx
	_ = parsed
	_ = streams
	_ = user_data
	return errors.new_literal(err_handler_failed, .unavailable, 'boom')
}

fn test_zero_configs_and_effective_color() {
	if _ := (TerminalCaps{}).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := (CliConfig{}).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := (TableConfig{}).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := (ScreenConfig{}).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := (ProgressConfig{}).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c_ok := default_test_caps()
	assert c_ok.effective_color() == .ansi_256

	c_no_color := TerminalCaps{
		...c_ok
		no_color_env: true
	}
	assert c_no_color.effective_color() == .disabled

	c_non_tty := TerminalCaps{
		...c_ok
		tty: .non_tty
	}
	assert c_non_tty.effective_color() == .disabled

	c_json := TerminalCaps{
		...c_ok
		output: .json_machine
	}
	assert c_json.effective_color() == .disabled
}

fn test_display_width_and_invalid_utf8() {
	assert display_width('')! == 0
	assert display_width('abc')! == 3
	assert display_width('ab日本')! == 6
	assert display_width('e\u0301')! == 1

	bad := [u8(0xff), 0x80]
	defer {
		unsafe { bad.free() }
	}
	bad_str := unsafe { tos(bad.data, bad.len) }
	if _ := display_width(bad_str) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_utf8
		errors.destroy_error(err)
	}
}

fn test_cli_parse_run_and_stderr_separation() {
	mut cli := new_cli(CliConfig{
		app_name:         'app-cli'
		app_version:      '0.1.0'
		max_commands:     8
		max_args:         16
		max_output_bytes: 1024
		caps:             default_test_caps()
	})!
	defer {
		cli.destroy()
	}

	flags := [
		FlagSpec{
			name:     'count'
			short:    `c`
			kind:     .flag_int
			required: true
		},
		FlagSpec{
			name:  'verbose'
			short: `v`
			kind:  .flag_bool
		},
	]
	defer {
		unsafe { (&array(&flags)).free() }
	}
	cli.add_command(CommandSpec{
		name:    'run'
		summary: 'run job'
		flags:   flags
		handler: cli_ok_handler
	})!
	cli.add_command(CommandSpec{
		name:    'fail'
		summary: 'fail job'
		handler: cli_fail_handler
	})!

	// Duplicate command rejected atomically.
	if _ := cli.add_command(CommandSpec{
		name:    'run'
		handler: cli_ok_handler
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_spec
		errors.destroy_error(err)
	}

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}

	ok_args := ['run', '-c', '7', '-v', 'pos0']
	defer {
		unsafe { (&array(&ok_args)).free() }
	}
	mut out := cli.run(mut ctx, ok_args)!
	defer {
		out.destroy()
	}
	assert out.is_valid()
	assert out.exit_code == exit_ok
	assert out.stderr.len == 0
	assert out.stdout.len == 7

	bad_flag_args := ['run', '--unknown']
	defer {
		unsafe { (&array(&bad_flag_args)).free() }
	}
	mut bad_out := cli.run(mut ctx, bad_flag_args)!
	defer {
		bad_out.destroy()
	}
	assert bad_out.exit_code == exit_usage
	assert bad_out.stdout.len == 0
	assert bad_out.stderr.len > 0

	unknown_cmd_args := ['nope']
	defer {
		unsafe { (&array(&unknown_cmd_args)).free() }
	}
	if _ := cli.parse(unknown_cmd_args) {
		assert false
	} else {
		assert errors.code_of(err) == err_unknown_command
		errors.destroy_error(err)
	}

	fail_args := ['fail']
	defer {
		unsafe { (&array(&fail_args)).free() }
	}
	if _ := cli.run(mut ctx, fail_args) {
		assert false
	} else {
		assert errors.code_of(err) == err_handler_failed
		errors.destroy_error(err)
	}
}

fn test_table_human_and_json_atomic() {
	aligns := [ColumnAlign.left, ColumnAlign.right]
	defer {
		unsafe { (&array(&aligns)).free() }
	}
	mut tbl := new_table(TableConfig{
		max_columns: 4
		max_rows:    8
		align:       aligns
		truncate:    .ellipsis
		output:      .human_text
	})!
	defer {
		tbl.destroy()
	}
	hdrs := ['name', 'val']
	r1 := ['alpha-long-item', '42']
	defer {
		unsafe {
			(&array(&hdrs)).free()
			(&array(&r1)).free()
		}
	}
	tbl.set_headers(hdrs)!
	tbl.add_row(r1)!

	mut small := []u8{len: 4}
	defer {
		unsafe { small.free() }
	}
	if _ := tbl.render_into(mut small, 16) {
		assert false
	} else {
		assert errors.code_of(err) == err_buffer_too_small
		errors.destroy_error(err)
	}

	mut dst := []u8{len: 256}
	defer {
		unsafe { dst.free() }
	}
	n := tbl.render_into(mut dst, 16)!
	assert n > 0
	mut h_ok := true
	mut lstart := 0
	for i := 0; i < n; i++ {
		if dst[i] == `\n` {
			line := unsafe { tos(&u8(dst.data) + lstart, i - lstart) }
			if display_width(line)! > 16 {
				h_ok = false
			}
			lstart = i + 1
		}
	}
	if lstart < n {
		line := unsafe { tos(&u8(dst.data) + lstart, n - lstart) }
		if display_width(line)! > 16 {
			h_ok = false
		}
	}
	assert h_ok
	rendered := unsafe { tos(dst.data, n) }
	assert rendered.contains('name')
	assert rendered.contains('val')
	assert rendered.contains('42')
	assert rendered.contains('...')

	mut jtbl := new_table(TableConfig{
		max_columns: 4
		max_rows:    8
		truncate:    .clip
		output:      .json_machine
	})!
	defer {
		jtbl.destroy()
	}
	jtbl.set_headers(hdrs)!
	jtbl.add_row(r1)!
	jn := jtbl.render_into(mut dst, 80)!
	mut jdoc := json.parse(dst[..jn], json.JsonLimits{
		max_bytes:        1024
		max_depth:        8
		max_tokens:       128
		max_string_bytes: 256
		max_members:      32
	}, .reject)!
	defer {
		jdoc.destroy()
	}
	jroot := jdoc.root()!
	assert jroot.kind() == .array_val
	assert jroot.len() == 1
	row0 := jroot.at(0) or {
		assert false, 'missing row 0'
		return
	}
	assert row0.kind() == .object_val
	name_view := row0.get('name') or {
		assert false, 'missing name key'
		return
	}
	val_view := row0.get('val') or {
		assert false, 'missing val key'
		return
	}
	name_val := name_view.as_string()!
	val_val := val_view.as_string()!
	defer {
		unsafe {
			name_val.free()
			val_val.free()
		}
	}
	assert name_val == 'alpha-long-item'
	assert val_val == '42'
}

fn test_screen_diff_and_no_color() {
	caps := TerminalCaps{
		tty:          .interactive_tty
		color:        .ansi_256
		output:       .human_text
		width:        10
		height:       3
		no_color_env: true
	}
	mut scr := new_screen(ScreenConfig{
		width:           10
		height:          3
		caps:            caps
		max_frame_bytes: 1024
	})!
	defer {
		scr.destroy()
	}
	scr.write_text(0, 0, 'hi', 1, 0, 0)!
	mut dst := []u8{len: 512}
	defer {
		unsafe { dst.free() }
	}
	d1 := scr.draw_diff_into(mut dst)!
	assert d1.changed_cells == 2
	assert d1.bytes_written > 0
	assert !d1.color_emitted

	d2 := scr.draw_diff_into(mut dst)!
	assert d2.changed_cells == 0
	assert d2.bytes_written == 0
}

fn test_progress_silent_and_rate_limited() {
	wall := bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	mut mc := bclock.new_manual_clock(wall, 1000)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!

	mut p_json := new_progress(ProgressConfig{
		total:           100
		min_interval_ns: 100
		caps:            TerminalCaps{
			tty:    .interactive_tty
			color:  .disabled
			output: .json_machine
			width:  80
			height: 24
		}
		clock:           clk
		label:           'sync'
	})!
	defer {
		p_json.destroy()
	}
	mut dst := []u8{len: 128}
	defer {
		unsafe { dst.free() }
	}
	o0 := p_json.update_into(50, mut dst)!
	assert !o0.emitted
	assert o0.bytes_written == 0
	assert o0.percent == 50

	mut p_tty := new_progress(ProgressConfig{
		total:           100
		min_interval_ns: 100
		caps:            default_test_caps()
		clock:           clk
		label:           'sync'
	})!
	defer {
		p_tty.destroy()
	}
	o1 := p_tty.update_into(10, mut dst)!
	assert o1.emitted
	mc.advance(50)!
	o2 := p_tty.update_into(20, mut dst)!
	assert !o2.emitted
	mc.advance(60)!
	o3 := p_tty.update_into(50, mut dst)!
	assert o3.emitted
	o4 := p_tty.update_into(100, mut dst)!
	assert o4.emitted
	assert o4.percent == 100

	zero_hr := app.HealthReport{}
	if _ := format_health_report_into(&zero_hr, mut dst, .human_text) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
}

fn append_utf8_cp(mut buf []u8, cp u32) {
	mut scratch := [4]u8{}
	mut writer := OutputWriter{
		dst: unsafe { &scratch[0] }
	}
	writer.utf8(cp)
	append_bytes_buf(mut buf, &scratch[0], writer.len)
}

fn test_table_truncation_preserves_left_to_right_ties() {
	mut tbl := new_table(TableConfig{
		max_columns: 3
		max_rows:    1
		truncate:    .ellipsis
		output:      .human_text
	})!
	defer { tbl.destroy() }
	headers := ['a', 'b', 'c']
	row := ['abcde', 'fghij', 'klmno']
	defer {
		unsafe {
			(&array(&headers)).free()
			(&array(&row)).free()
		}
	}
	tbl.set_headers(headers)!
	tbl.add_row(row)!
	mut dst := []u8{len: 36, init: `!`}
	defer { unsafe { dst.free() } }
	n := tbl.render_into(mut dst, 17)!
	assert unsafe { tos(dst.data, n) } == 'a     b     c    \na...  f...  klmno\n'
}

fn test_screen_grapheme_preservation_and_zwj_width() {
	assert display_width('\u200d')! == 0
	assert display_width('a\u200db')! == 2

	caps := TerminalCaps{
		tty:          .interactive_tty
		color:        .ansi_256
		output:       .human_text
		width:        10
		height:       2
		no_color_env: true
	}
	mut scr := new_screen(ScreenConfig{
		width:           10
		height:          2
		caps:            caps
		max_frame_bytes: 1024
	})!
	defer {
		scr.destroy()
	}
	scr.write_text(0, 0, 'e\u0301', 1, 0, 0)!
	mut dst := []u8{len: 512}
	defer {
		unsafe { dst.free() }
	}
	d1 := scr.draw_diff_into(mut dst)!
	assert d1.changed_cells == 1
	out1 := unsafe { tos(dst.data, d1.bytes_written) }
	assert out1.contains('e\u0301')
	scr.write_text(0, 0, 'a\u0300', 1, 0, 0)!
	scr.write_text(0, 0, 'i\u0301', 1, 0, 0)!
	replaced := scr.draw_diff_into(mut dst)!
	assert replaced.changed_cells == 1
	assert unsafe { tos(dst.data, replaced.bytes_written) }.contains('i\u0301')
	assert scr.draw_diff_into(mut dst)!.bytes_written == 0

	// Wide cell followed by overwriting its continuation half clears the orphaned wide left cell.
	scr.write_text(2, 0, '日', 1, 0, 0)!
	d2 := scr.draw_diff_into(mut dst)!
	assert d2.changed_cells == 1

	scr.write_text(3, 0, 'x', 1, 0, 0)!
	d3 := scr.draw_diff_into(mut dst)!
	assert d3.changed_cells == 2
	out3 := unsafe { tos(dst.data, d3.bytes_written) }
	assert out3.contains('0,2: \n')
	assert out3.contains('0,3:x\n')
}

fn test_progress_large_u64_percent_no_overflow() {
	wall := bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	mut mc := bclock.new_manual_clock(wall, 1000)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!

	mut p := new_progress(ProgressConfig{
		total:           u64(1) << 63
		min_interval_ns: 100
		caps:            default_test_caps()
		clock:           clk
		label:           'big'
	})!
	defer {
		p.destroy()
	}
	mut dst := []u8{len: 128}
	defer {
		unsafe { dst.free() }
	}
	out := p.update_into(u64(1) << 62, mut dst)!
	assert out.emitted
	assert out.percent == 50
}

struct AnsiVirtCell {
mut:
	cluster string
	width   u8
	fg      u8
	bg      u8
}

struct AnsiEmulator {
	width  int
	height int
mut:
	cells        []AnsiVirtCell
	cur_x        int
	cur_y        int
	pending_wrap bool
	cur_fg       u8
	cur_bg       u8
	sgr_active   bool
}

fn new_ansi_emulator(width int, height int) AnsiEmulator {
	n := width * height
	mut cells := []AnsiVirtCell{len: n, cap: n}
	mut em := AnsiEmulator{
		width:  width
		height: height
		cells:  cells
	}
	sp := ' '
	for i := 0; i < n; i++ {
		em.set_cell_cluster(i, sp.str, 1, 1, 0, 0)
	}
	return em
}

fn (mut em AnsiEmulator) destroy() {
	for i := 0; i < em.cells.len; i++ {
		if em.cells[i].cluster != '' {
			unsafe { em.cells[i].cluster.free() }
		}
	}
	if em.cells.cap > 0 {
		unsafe { em.cells.free() }
	}
}

fn (mut em AnsiEmulator) set_cell_cluster(idx int, ptr &u8, byte_len int, w u8, fg u8, bg u8) {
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
	em.cells[idx] = AnsiVirtCell{
		cluster: owned
		width:   w
		fg:      fg
		bg:      bg
	}
}

fn (mut em AnsiEmulator) clear_partner(x int, y int) {
	idx := y * em.width + x
	if em.cells[idx].width == 0 && em.cells[idx].cluster == '' && x > 0 {
		if em.cells[idx - 1].width == 2 {
			sp := ' '
			em.set_cell_cluster(idx - 1, sp.str, 1, 1, 0, 0)
		}
	} else if em.cells[idx].width == 2 && x + 1 < em.width {
		if em.cells[idx + 1].width == 0 && em.cells[idx + 1].cluster == '' {
			sp := ' '
			em.set_cell_cluster(idx + 1, sp.str, 1, 1, 0, 0)
		}
	}
}

// Independent test-only display width oracle (no call to production grapheme_display_width).
fn oracle_test_grapheme_width(cluster string) int {
	if cluster == '日' || cluster == '本' || cluster == '\U0001f3fb' || cluster == '😊' {
		return 2
	}
	if cluster == '\u200d' || cluster == '\u0301' {
		return 0
	}
	return 1
}

// Independent reference VT/ANSI parser supporting CUP, SGR (0/38;5;n/48;5;n),
// UTF-8 grapheme clusters (combining marks), wide cells (width=2), and xenl autowrap.
fn (mut em AnsiEmulator) apply_stream(stream []u8) ! {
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
				row := if params.len >= 1 && params[0] > 0 { params[0] - 1 } else { 0 }
				col := if params.len >= 2 && params[1] > 0 { params[1] - 1 } else { 0 }
				em.cur_y = row
				em.cur_x = col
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
				return error('unexpected CSI command')
			}
			if params.cap > 0 {
				unsafe { params.free() }
			}
			continue
		}
		// Collect a text segment up to the next ESC and decode by grapheme cluster.
		seg_start := i
		for i < stream.len && stream[i] != 0x1b {
			i++
		}
		seg := unsafe { tos(&u8(stream.data) + seg_start, i - seg_start) }
		tv := text.view(seg)!
		for g in tv.graphemes() {
			g_str := unsafe { tos(&u8(stream.data) + seg_start + g.start, g.end - g.start) }
			gw := oracle_test_grapheme_width(g_str)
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
			em.set_cell_cluster(idx, unsafe { &u8(stream.data) + seg_start + g.start },
				g.end - g.start, u8(gw), em.cur_fg, em.cur_bg)
			if gw == 2 && em.cur_x + 1 < em.width {
				em.set_cell_cluster(idx + 1, unsafe { nil }, 0, 0, em.cur_fg, em.cur_bg)
			}
			if em.cur_x + gw >= em.width {
				em.pending_wrap = true
			} else {
				em.cur_x += gw
			}
		}
	}
}

fn count_csi_sequences(buf []u8, n int) int {
	mut c := 0
	for i := 0; i + 1 < n; i++ {
		if buf[i] == 0x1b && buf[i + 1] == `[` {
			c++
		}
	}
	return c
}

fn verify_emulator_matches_screen(em &AnsiEmulator, scr &Screen) {
	for y := 0; y < scr.cfg.height; y++ {
		for x := 0; x < scr.cfg.width; x++ {
			idx := y * scr.cfg.width + x
			c := scr.back[idx]
			vc := em.cells[idx]
			if c.width == 0 && c.rune_val == 0 {
				assert vc.width == 0 && vc.cluster == ''
				continue
			}
			assert vc.width == c.width
			assert vc.fg == c.fg
			assert vc.bg == c.bg
			if scr.back_clusters[idx].len > 0 {
				assert vc.cluster == scr.back_clusters[idx]
			} else {
				mut exp := []u8{cap: 4}
				unsafe { exp.flags.set(.noslices) }
				append_utf8_cp(mut exp, c.rune_val)
				exp_s := unsafe { tos(exp.data, exp.len) }
				assert vc.cluster == exp_s
				unsafe { exp.free() }
			}
		}
	}
}

fn test_screen_color_rle_coalescing_zero_color_and_clean_reset() {
	caps := TerminalCaps{
		tty:          .interactive_tty
		color:        .ansi_256
		output:       .human_text
		width:        12
		height:       3
		no_color_env: false
	}
	mut scr := new_screen(ScreenConfig{
		width:           12
		height:          3
		caps:            caps
		max_frame_bytes: 2048
	})!
	defer {
		scr.destroy()
	}
	mut em := new_ansi_emulator(12, 3)
	defer {
		em.destroy()
	}
	mut dst := []u8{len: 2048}
	defer {
		unsafe { dst.free() }
	}

	// First cell explicitly uses (fg=0, bg=0) to ensure style_active forces initial SGR emission.
	scr.write_text(0, 0, 'ab', 0, 0, 0)!
	// Same fg=0, bg changes to 240 -> only bg SGR needed.
	scr.write_text(2, 0, 'cd', 0, 240, 0)!
	// Same bg=240, fg changes to 196 -> only fg SGR needed.
	scr.write_text(4, 0, 'ef', 196, 240, 0)!
	// Row 1 continues with exact same (196, 240) -> no SGR re-emission needed!
	scr.write_text(1, 1, 'ghij', 196, 240, 0)!

	rep := scr.draw_diff_into(mut dst)!
	assert rep.color_emitted
	assert rep.changed_cells == 10
	out := unsafe { tos(dst.data, rep.bytes_written) }
	// Uncompressed would emit 3 * 10 = 30 CSI sequences; RLE emits only:
	// CUP(1,1) + SGR(0;0,0) + SGR(bg 240) + SGR(fg 196) + CUP(2,2) + SGR(0) = 6 CSI sequences!
	assert count_csi_sequences(dst, rep.bytes_written) == 6
	assert out == '\x1b[1;1H\x1b[0;38;5;0;48;5;0mab\x1b[48;5;240mcd\x1b[38;5;196mef\x1b[2;2Hghij\x1b[0m'

	em.apply_stream(dst[..rep.bytes_written])!
	assert !em.sgr_active
	verify_emulator_matches_screen(&em, &scr)

	// Regression (UAX #29 GB9 extender boundary): writing 'A' at col 0 and separately writing
	// U+1F3FB (skin-tone modifier, Extend) at col 1 with identical style MUST emit explicit CUP
	// before U+1F3FB so terminals/decoders never merge them into a single grapheme cluster!
	mut scr_ext := new_screen(ScreenConfig{
		width:           6
		height:          1
		caps:            caps
		max_frame_bytes: 512
	})!
	defer {
		scr_ext.destroy()
	}
	mut em_ext := new_ansi_emulator(6, 1)
	defer {
		em_ext.destroy()
	}
	scr_ext.write_text(0, 0, 'A', 15, 0, 0)!
	scr_ext.write_text(1, 0, '\U0001f3fb', 15, 0, 0)!
	r_ext := scr_ext.draw_diff_into(mut dst)!
	out_ext := unsafe { tos(dst.data, r_ext.bytes_written) }
	assert out_ext.contains('A\x1b[1;2H\U0001f3fb')
	em_ext.apply_stream(dst[..r_ext.bytes_written])!
	assert !em_ext.sgr_active
	assert em_ext.cells[0].cluster == 'A'
	assert em_ext.cells[1].cluster == '\U0001f3fb'
	assert em_ext.cells[1].width == 2

	// Regression (ScreenConfig.width > caps.width): cursor elision must stop at caps.width margin.
	narrow_caps := TerminalCaps{
		...caps
		width: 4
	}
	mut scr_wide := new_screen(ScreenConfig{
		width:           6
		height:          1
		caps:            narrow_caps
		max_frame_bytes: 512
	})!
	defer {
		scr_wide.destroy()
	}
	scr_wide.write_text(0, 0, 'abcdef', 7, 0, 0)!
	r_wide := scr_wide.draw_diff_into(mut dst)!
	out_wide := unsafe { tos(dst.data, r_wide.bytes_written) }
	// After col 3 (physical caps.width=4 margin), col 4 MUST get an explicit CUP \x1b[1;5H.
	assert out_wide.contains('abcd\x1b[1;5He')

	// Regression: exact 4-byte trailing reset \x1b[0m boundary on max_frame_bytes.
	// Single cell at (0,0) with (1,2): "\x1b[1;1H\x1b[0;38;5;1;48;5;2mX\x1b[0m" = 6 + 18 + 1 + 4 = 29 bytes.
	mut exact_ok := new_screen(ScreenConfig{
		width:           4
		height:          1
		caps:            caps
		max_frame_bytes: 29
	})!
	defer {
		exact_ok.destroy()
	}
	exact_ok.write_text(0, 0, 'X', 1, 2, 0)!
	r_exact := exact_ok.draw_diff_into(mut dst)!
	assert r_exact.bytes_written == 29

	mut short_reset := new_screen(ScreenConfig{
		width:           4
		height:          1
		caps:            caps
		max_frame_bytes: 28
	})!
	defer {
		short_reset.destroy()
	}
	short_reset.write_text(0, 0, 'X', 1, 2, 0)!
	if _ := short_reset.draw_diff_into(mut dst) {
		assert false, '28 bytes must fail when trailing 4-byte reset brings frame to 29 bytes'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
}

fn test_screen_color_rle_wide_combining_last_col_and_atomicity() {
	caps := TerminalCaps{
		tty:          .interactive_tty
		color:        .ansi_256
		output:       .human_text
		width:        8
		height:       3
		no_color_env: false
	}
	mut scr := new_screen(ScreenConfig{
		width:           8
		height:          3
		caps:            caps
		max_frame_bytes: 512
	})!
	defer {
		scr.destroy()
	}
	mut em := new_ansi_emulator(8, 3)
	defer {
		em.destroy()
	}
	mut dst := []u8{len: 512}
	defer {
		unsafe { dst.free() }
	}

	// Frame 1: combining cluster, wide CJK, ASCII at last column (x=7), plus next row (y=1, x=0).
	scr.write_text(0, 0, 'e\u0301', 11, 22, 0)!
	scr.write_text(1, 0, '日', 11, 22, 0)!
	scr.write_text(3, 0, 'ABCDE', 11, 22, 0)! // reaches x=7 (last column!)
	scr.write_text(0, 1, 'Z', 33, 44, 0)!
	r1 := scr.draw_diff_into(mut dst)!
	em.apply_stream(dst[..r1.bytes_written])!
	assert !em.sgr_active
	verify_emulator_matches_screen(&em, &scr)

	// Frame 2: wide -> narrow overwrite on right half (x=2) clears orphaned left half (x=1).
	scr.write_text(2, 0, 'q', 55, 66, 0)!
	r2 := scr.draw_diff_into(mut dst)!
	assert r2.changed_cells == 2
	em.apply_stream(dst[..r2.bytes_written])!
	assert !em.sgr_active
	verify_emulator_matches_screen(&em, &scr)

	// Frame 3: narrow -> wide overwrite across (x=4, x=5) followed by dirty ASCII at x=6.
	scr.write_text(4, 0, '本', 77, 88, 0)!
	scr.write_text(6, 0, 'k', 77, 88, 0)!
	r3 := scr.draw_diff_into(mut dst)!
	em.apply_stream(dst[..r3.bytes_written])!
	assert !em.sgr_active
	verify_emulator_matches_screen(&em, &scr)

	// Atomicity check: undersized dst leaves dst sentinel and s.front completely untouched.
	scr.write_text(0, 2, 'atomic', 9, 10, 0)!
	mut tiny := [u8(0xaa), 0xbb, 0xcc, 0xdd]
	defer {
		unsafe { tiny.free() }
	}
	if _ := scr.draw_diff_into(mut tiny) {
		assert false, 'undersized dst must fail'
	} else {
		assert errors.code_of(err) == err_buffer_too_small
		errors.destroy_error(err)
	}
	assert tiny[0] == 0xaa && tiny[1] == 0xbb && tiny[2] == 0xcc && tiny[3] == 0xdd
	// Retry with full dst still sees all 6 changed cells because s.front was not mutated!
	r4 := scr.draw_diff_into(mut dst)!
	assert r4.changed_cells == 6
	em.apply_stream(dst[..r4.bytes_written])!
	assert !em.sgr_active
	verify_emulator_matches_screen(&em, &scr)

	// Atomicity check: max_frame_bytes cap leaves s.front and dst untouched.
	mut tight := new_screen(ScreenConfig{
		width:           8
		height:          2
		caps:            caps
		max_frame_bytes: 10
	})!
	defer {
		tight.destroy()
	}
	tight.write_text(0, 0, 'overflow', 1, 2, 0)!
	dst[0] = 0x5a
	if _ := tight.draw_diff_into(mut dst) {
		assert false, 'max_frame_bytes must fail closed'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert dst[0] == 0x5a
	// A second attempt still fails with the same error because s.front was not synced!
	if _ := tight.draw_diff_into(mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	// NO_COLOR branch remains byte-for-byte identical: y,x:c\n
	mut nc := new_screen(ScreenConfig{
		width:           8
		height:          2
		caps:            TerminalCaps{
			...caps
			no_color_env: true
		}
		max_frame_bytes: 256
	})!
	defer {
		nc.destroy()
	}
	nc.write_text(0, 0, 'hi', 42, 17, 0)!
	r_nc := nc.draw_diff_into(mut dst)!
	assert !r_nc.color_emitted
	assert unsafe { tos(dst.data, r_nc.bytes_written) } == '0,0:h\n0,1:i\n'
}

fn test_cli_invalid_int_flag_zero_leaks_and_usage_error() ! {
	mut cli := new_cli(CliConfig{
		app_name:         'demo'
		app_version:      '0.4.0'
		max_commands:     4
		max_args:         16
		max_output_bytes: 1024
		caps:             default_test_caps()
	})!
	defer {
		cli.destroy()
	}
	flags := [
		FlagSpec{
			name:  'count'
			short: `c`
			kind:  .flag_int
		},
	]
	defer {
		unsafe { (&array(&flags)).free() }
	}
	cli.add_command(CommandSpec{
		name:    'run'
		summary: 'run'
		flags:   flags
		handler: cli_ok_handler
	})!

	a1 := ['run', '--count=notanint']
	a2 := ['run', '--count', 'notanint']
	a3 := ['run', '-c', 'notanint']
	bad_cases := [a1, a2, a3]
	defer {
		unsafe {
			(&array(&bad_cases)).free()
			(&array(&a1)).free()
			(&array(&a2)).free()
			(&array(&a3)).free()
		}
	}
	for bad in bad_cases {
		if mut p := cli.parse(bad) {
			p.destroy()
			assert false, 'invalid int flag must fail'
		} else {
			assert errors.code_of(err) == err_invalid_input
			errors.destroy_error(err)
		}
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	mut out := cli.run(mut ctx, a1)!
	defer {
		out.destroy()
	}
	assert out.exit_code == exit_usage
	assert out.stdout.len == 0
	assert out.stderr.len > 0
}

fn test_screen_set_cell_surrogate_emits_valid_utf8() ! {
	// Verify exact replacement cardinality on surrogate endpoints and out-of-range values in NO_COLOR mode.
	mut nc := new_screen(ScreenConfig{
		width:           4
		height:          1
		caps:            TerminalCaps{
			...default_test_caps()
			no_color_env: true
		}
		max_frame_bytes: 256
	})!
	defer {
		nc.destroy()
	}
	nc.set_cell(0, 0, Cell{ rune_val: u32(0xd800), width: 1 })!
	nc.set_cell(1, 0, Cell{ rune_val: u32(0xdfff), width: 1 })!
	nc.set_cell(2, 0, Cell{ rune_val: u32(0x110000), width: 1 })!
	nc.set_cell(3, 0, Cell{ rune_val: max_u32, width: 1 })!
	mut dst := []u8{len: 256}
	defer {
		unsafe { dst.free() }
	}
	rep := nc.draw_diff_into(mut dst)!
	assert rep.changed_cells == 4
	_ = text.view_bytes(dst[..rep.bytes_written])!
	assert unsafe { tos(dst.data, rep.bytes_written) } == '0,0:?\n0,1:?\n0,2:?\n0,3:?\n'

	// Verify boundary valid scalar values encode as valid UTF-8 in append_utf8_cp.
	mut valid_buf := []u8{cap: 64}
	unsafe { valid_buf.flags.set(.noslices) }
	defer {
		unsafe { valid_buf.free() }
	}
	boundary_cps := [u32(0x007f), 0x0080, 0x07ff, 0x0800, 0xd7ff, 0xe000, 0xffff, 0x10000, 0x10ffff]
	defer {
		unsafe { boundary_cps.free() }
	}
	for cp in boundary_cps {
		append_utf8_cp(mut valid_buf, cp)
	}
	_ = text.view_bytes(valid_buf)!
	assert valid_buf.len == 1 + 2 + 2 + 3 + 3 + 3 + 3 + 4 + 4
}

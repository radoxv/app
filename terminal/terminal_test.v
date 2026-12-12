module terminal

import app
import base.clock as bclock
import base.context as bctx
import base.errors
import codec.json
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

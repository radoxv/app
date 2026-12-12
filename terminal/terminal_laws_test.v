module terminal

import base.clock as bclock
import base.context as bctx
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

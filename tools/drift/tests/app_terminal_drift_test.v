module main

import app.terminal
import base.clock as bclock
import base.context as bctx
import base.errors
import codec.json
import drift_v
import observe
import x.json2

fn drift_term_ok_handler(mut ctx bctx.Context, parsed &terminal.ParsedArgs, mut streams terminal.CliStreams, user_data voidptr) !int {
	_ = ctx
	_ = user_data
	n := parsed.get_int('count') or { 0 }
	s := 'count=${n}'
	defer {
		unsafe { s.free() }
	}
	streams.write_stdout(unsafe { s.str.vbytes(s.len) })!
	return terminal.exit_ok
}

fn term_default_caps() terminal.TerminalCaps {
	return terminal.TerminalCaps{
		tty:          .interactive_tty
		color:        .ansi_256
		output:       .human_text
		width:        80
		height:       24
		no_color_env: false
	}
}

fn run_terminal_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut status := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	observed_writes := []string{}

	match op {
		'term_zero_caps' {
			if _ := (terminal.TerminalCaps{}).validate() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'term_effective_color_policy' {
			c_no_color := terminal.TerminalCaps{
				...term_default_caps()
				no_color_env: true
			}
			c_non_tty := terminal.TerminalCaps{
				...term_default_caps()
				tty: .non_tty
			}
			bool_out = c_no_color.effective_color() == .disabled
			bool_sec = c_non_tty.effective_color() == .disabled
		}
		'term_cli_valid_run' {
			mut cli := terminal.new_cli(terminal.CliConfig{
				app_name:         'tapp'
				app_version:      '0.1.0'
				max_commands:     4
				max_args:         8
				max_output_bytes: 512
				caps:             term_default_caps()
			})!
			defer {
				cli.destroy()
			}
			flags := [
				terminal.FlagSpec{
					name:     'count'
					short:    `c`
					kind:     .flag_int
					required: true
				},
			]
			defer {
				unsafe { (&array(&flags)).free() }
			}
			cli.add_command(terminal.CommandSpec{
				name:    'emit'
				flags:   flags
				handler: drift_term_ok_handler
			})!
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			args := ['emit', '-c', '7']
			defer {
				unsafe { (&array(&args)).free() }
			}
			mut res := cli.run(mut bctx_val, args)!
			defer {
				res.destroy()
			}
			int_out = i64(res.exit_code)
			int_sec = i64(res.stderr.len)
			if res.stdout.len > 0 {
				mut raw := unsafe { malloc_noscan(res.stdout.len + 1) }
				unsafe {
					vmemcpy(raw, res.stdout.data, res.stdout.len)
					raw[res.stdout.len] = 0
					text_out = tos(raw, res.stdout.len)
				}
			}
		}
		'term_cli_unknown_flag_run' {
			mut cli := terminal.new_cli(terminal.CliConfig{
				app_name:         'tapp'
				app_version:      '0.1.0'
				max_commands:     4
				max_args:         8
				max_output_bytes: 512
				caps:             term_default_caps()
			})!
			defer {
				cli.destroy()
			}
			cli.add_command(terminal.CommandSpec{
				name:    'emit'
				handler: drift_term_ok_handler
			})!
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			args := ['emit', '--bogus']
			defer {
				unsafe { (&array(&args)).free() }
			}
			mut res := cli.run(mut bctx_val, args)!
			defer {
				res.destroy()
			}
			int_out = i64(res.exit_code)
			int_sec = i64(res.stdout.len)
			bool_out = res.stderr.len > 0
		}
		'term_cli_unknown_command_parse' {
			mut cli := terminal.new_cli(terminal.CliConfig{
				app_name:         'tapp'
				app_version:      '0.1.0'
				max_commands:     4
				max_args:         8
				max_output_bytes: 512
				caps:             term_default_caps()
			})!
			defer {
				cli.destroy()
			}
			args := ['missing']
			defer {
				unsafe { (&array(&args)).free() }
			}
			if _ := cli.parse(args) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'term_display_width_unicode' {
			w1 := terminal.display_width('ab日本')!
			w2 := terminal.display_width('e\u0301')!
			int_out = i64(w1)
			int_sec = i64(w2)
		}
		'term_display_width_invalid_utf8' {
			bad := [u8(0xff), 0xfe]
			defer {
				unsafe { bad.free() }
			}
			bad_s := unsafe { tos(bad.data, bad.len) }
			if _ := terminal.display_width(bad_s) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'term_table_human_and_json' {
			mut htbl := terminal.new_table(terminal.TableConfig{
				max_columns: 2
				max_rows:    4
				truncate:    .ellipsis
				output:      .human_text
			})!
			defer {
				htbl.destroy()
			}
			hdrs := ['k', 'v']
			r1 := ['abcdefghijklmno', '123']
			defer {
				unsafe {
					(&array(&hdrs)).free()
					(&array(&r1)).free()
				}
			}
			htbl.set_headers(hdrs)!
			htbl.add_row(r1)!
			mut dst := []u8{len: 256}
			defer {
				unsafe { dst.free() }
			}
			hn := htbl.render_into(mut dst, 14)!
			mut h_ok := hn > 0
			mut lstart := 0
			for i := 0; i < hn; i++ {
				if dst[i] == `\n` {
					line := unsafe { tos(&u8(dst.data) + lstart, i - lstart) }
					if terminal.display_width(line)! > 14 {
						h_ok = false
					}
					lstart = i + 1
				}
			}
			if lstart < hn {
				line := unsafe { tos(&u8(dst.data) + lstart, hn - lstart) }
				if terminal.display_width(line)! > 14 {
					h_ok = false
				}
			}
			h_str := unsafe { tos(dst.data, hn) }
			if !h_str.contains('k') || !h_str.contains('v') || !h_str.contains('123')
				|| !h_str.contains('...') {
				h_ok = false
			}
			bool_out = h_ok

			mut jtbl := terminal.new_table(terminal.TableConfig{
				max_columns: 2
				max_rows:    4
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
			mut j_ok := jroot.kind() == .array_val && jroot.len() == 1
			if j_ok {
				row0 := jroot.at(0) or { return error('missing json table row 0') }
				k_view := row0.get('k') or { return error('missing json table k') }
				v_view := row0.get('v') or { return error('missing json table v') }
				k_val := k_view.as_string()!
				v_val := v_view.as_string()!
				j_ok = row0.kind() == .object_val && k_val == 'abcdefghijklmno' && v_val == '123'
				unsafe {
					k_val.free()
					v_val.free()
				}
			}
			bool_sec = j_ok
		}
		'term_screen_diff_idempotent' {
			mut scr := terminal.new_screen(terminal.ScreenConfig{
				width:           8
				height:          2
				caps:            terminal.TerminalCaps{
					...term_default_caps()
					no_color_env: true
				}
				max_frame_bytes: 512
			})!
			defer {
				scr.destroy()
			}
			scr.write_text(0, 0, 'hi', 2, 0, 0)!
			mut dst := []u8{len: 256}
			defer {
				unsafe { dst.free() }
			}
			r1 := scr.draw_diff_into(mut dst)!
			r2 := scr.draw_diff_into(mut dst)!
			int_out = i64(r1.changed_cells)
			int_sec = i64(r2.bytes_written)
			s1 := unsafe { tos(dst.data, r1.bytes_written) }
			bool_out = r1.color_emitted
			bool_sec = !s1.contains('\x1b[')
		}
		'term_progress_silent_machine' {
			wall := bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
			mut mc := bclock.new_manual_clock(wall, 1000)!
			defer {
				mc.destroy()
			}
			clk := observe.manual_clock_ref(mc)!
			mut p := terminal.new_progress(terminal.ProgressConfig{
				total:           100
				min_interval_ns: 100
				caps:            terminal.TerminalCaps{
					tty:    .interactive_tty
					color:  .disabled
					output: .json_machine
					width:  80
					height: 24
				}
				clock:           clk
			})!
			defer {
				p.destroy()
			}
			mut dst := []u8{len: 128}
			defer {
				unsafe { dst.free() }
			}
			po := p.update_into(100, mut dst)!
			bool_out = po.emitted
			int_out = i64(po.bytes_written)
		}
		'term_progress_rate_limit' {
			wall := bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
			mut mc := bclock.new_manual_clock(wall, 1000)!
			defer {
				mc.destroy()
			}
			clk := observe.manual_clock_ref(mc)!
			mut p := terminal.new_progress(terminal.ProgressConfig{
				total:           100
				min_interval_ns: 100
				caps:            term_default_caps()
				clock:           clk
				label:           'job'
			})!
			defer {
				p.destroy()
			}
			mut dst := []u8{len: 128}
			defer {
				unsafe { dst.free() }
			}
			o1 := p.update_into(10, mut dst)!
			mc.advance(50)!
			o2 := p.update_into(20, mut dst)!
			mc.advance(60)!
			o3 := p.update_into(50, mut dst)!
			o4 := p.update_into(100, mut dst)!
			c1 := if o1.emitted { '1' } else { '0' }
			c2 := if o2.emitted { '1' } else { '0' }
			c3 := if o3.emitted { '1' } else { '0' }
			c4 := if o4.emitted { '1' } else { '0' }
			text_out = '${c1},${c2},${c3},${c4}'
		}
		'term_screen_diff_color_rle' {
			mut scr := terminal.new_screen(terminal.ScreenConfig{
				width:           10
				height:          2
				caps:            term_default_caps()
				max_frame_bytes: 512
			})!
			defer {
				scr.destroy()
			}
			scr.write_text(0, 0, 'abc', 42, 17, 0)!
			scr.write_text(3, 0, 'def', 99, 17, 0)!
			mut dst := []u8{len: 512}
			defer {
				unsafe { dst.free() }
			}
			rep := scr.draw_diff_into(mut dst)!
			int_out = i64(rep.changed_cells)
			out_s := unsafe { tos(dst.data, rep.bytes_written) }
			mut csi_count := 0
			for i := 0; i + 1 < rep.bytes_written; i++ {
				if dst[i] == 0x1b && dst[i + 1] == `[` {
					csi_count++
				}
			}
			// 6 cells with 2 runs sharing bg=17 -> CUP(1,1), SGR(0;42,17), SGR(fg 99), SGR(0) = 4 CSI seqs
			bool_out = rep.color_emitted && csi_count == 4
				&& out_s == '\x1b[1;1H\x1b[0;38;5;42;48;5;17mabc\x1b[38;5;99mdef\x1b[0m'

			// Verify NO_COLOR remains exact y,x:c\n format
			mut nc := terminal.new_screen(terminal.ScreenConfig{
				width:           8
				height:          2
				caps:            terminal.TerminalCaps{
					...term_default_caps()
					no_color_env: true
				}
				max_frame_bytes: 256
			})!
			defer {
				nc.destroy()
			}
			nc.write_text(0, 0, 'hi', 42, 17, 0)!
			r_nc := nc.draw_diff_into(mut dst)!
			nc_s := unsafe { tos(dst.data, r_nc.bytes_written) }
			bool_sec = !r_nc.color_emitted && nc_s == '0,0:h\n0,1:i\n'
		}
		else {
			return error('unknown operation: ${op}')
		}
	}

	defer {
		if text_out.len > 0 {
			unsafe { text_out.free() }
		}
		if err_code.len > 0 {
			unsafe { err_code.free() }
		}
	}
	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['status'] = json2.Any(status)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe { obs.free() }
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_app_terminal_contract() ! {
	cases := [
		'zero-terminal-caps-fails-closed',
		'no-color-and-non-tty-force-disabled-color',
		'cli-valid-command-writes-data-to-stdout-only',
		'cli-unknown-flag-writes-only-to-stderr-with-exit-usage',
		'cli-parse-unknown-command-fails-with-stable-code',
		'unicode-display-width-cjk-wide-and-combining-marks',
		'invalid-utf8-display-width-fails-closed',
		'table-human-respects-width-and-json-mode-emits-valid-json',
		'screen-diff-renders-changes-then-zero-bytes-unchanged-and-no-ansi-under-no-color',
		'progress-silent-in-json-machine-and-non-tty-modes',
		'progress-rate-limits-interactive-redraws-on-manual-clock',
		'screen-diff-color-rle-coalesces-sgr-and-resets-cleanly',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'app-terminal'
		test:     'tools.drift.tests.app_terminal_drift_test#test_app_terminal_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_terminal_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}

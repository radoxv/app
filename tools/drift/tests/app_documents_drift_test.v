module main

import app.documents
import base.errors
import drift_v
import os
import search.analyzer
import x.json2

struct DriftAdapterState {
mut:
	called bool
}

fn drift_custom_parse(self voidptr, data []u8, cfg documents.OpenConfig, mut builder documents.DocumentBuilder) ! {
	_ = data
	_ = cfg
	mut st := unsafe { &DriftAdapterState(self) }
	st.called = true
	p := builder.add_page(documents.CoordSpace{
		origin:      .top_left_pt
		unit:        .points
		page_width:  612.0
		page_height: 792.0
	})!
	builder.add_span(p, 'adapted-span', documents.SpanBox{ x: 0, y: 0, width: 50, height: 12 })!
}

fn doc_default_coords() documents.CoordSpace {
	return documents.CoordSpace{
		origin:      .line_column
		unit:        .char_cells
		page_width:  80.0
		page_height: 40.0
	}
}

fn doc_default_cfg(fmt documents.DocumentFormat) documents.OpenConfig {
	return documents.OpenConfig{
		format:             fmt
		max_input_bytes:    4096
		max_pages:          16
		max_spans_per_page: 64
		default_coords:     doc_default_coords()
	}
}

fn run_documents_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
		'doc_zero_config' {
			if _ := (documents.OpenConfig{}).validate() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'doc_input_exceeds_bound' {
			mut cfg := doc_default_cfg(.plain_text)
			cfg = documents.OpenConfig{
				...cfg
				max_input_bytes: 4
			}
			raw := '12345'.bytes()
			defer {
				unsafe { raw.free() }
			}
			if _ := documents.parse_bytes(raw, cfg) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'doc_plain_text_pages' {
			raw := 'Page one\fPage two'.bytes()
			defer {
				unsafe { raw.free() }
			}
			mut doc := documents.parse_bytes(raw, doc_default_cfg(.plain_text))!
			defer {
				doc.destroy()
			}
			int_out = i64(doc.page_count())
			bool_out = doc.has_builtin_pdf_parser()
			p1 := doc.page(1)!
			txt := p1.text_view()
			text_out = if txt == '' { '' } else { txt.clone() }
		}
		'doc_page_oob' {
			raw := 'Only one page'.bytes()
			defer {
				unsafe { raw.free() }
			}
			mut doc := documents.parse_bytes(raw, doc_default_cfg(.plain_text))!
			defer {
				doc.destroy()
			}
			if _ := doc.page(1) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'doc_json_pages_coords' {
			js := '{"pages":[{"width":612,"height":792,"spans":[{"text":"Title","x":10,"y":20,"w":100,"h":12},{"text":"Body","x":10,"y":40,"w":200,"h":12}]}]}'
			raw := js.bytes()
			defer {
				unsafe { raw.free() }
			}
			mut doc := documents.parse_bytes(raw, doc_default_cfg(.json_pages))!
			defer {
				doc.destroy()
			}
			p0 := doc.page(0)!
			int_out = i64(p0.span_count())
			sp0 := p0.span_at(0)!
			text_out = if sp0.text == '' { '' } else { sp0.text.clone() }
			cs := p0.coord_space()
			bool_out = cs.page_width == 612.0 && cs.page_height == 792.0 && sp0.bounds.x == 10.0
		}
		'doc_json_span_oob' {
			js := '{"pages":[{"width":100,"height":100,"spans":[{"text":"Oob","x":90,"y":0,"w":20,"h":10}]}]}'
			raw := js.bytes()
			defer {
				unsafe { raw.free() }
			}
			if _ := documents.parse_bytes(raw, doc_default_cfg(.json_pages)) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'doc_custom_adapter' {
			mut st := DriftAdapterState{}
			adapter := documents.FormatAdapterRef{
				self:     &st
				name:     'drift-adapter'
				parse_fn: drift_custom_parse
			}
			raw := 'abc'.bytes()
			defer {
				unsafe { raw.free() }
			}
			mut doc := documents.parse_bytes_with_adapter(raw, doc_default_cfg(.custom_adapter), adapter)!
			defer {
				doc.destroy()
			}
			int_out = i64(doc.page_count())
			sp0 := doc.page(0)!.span_at(0)!
			text_out = if sp0.text == '' { '' } else { sp0.text.clone() }
		}
		'doc_chunker_invalid_overlap' {
			if _ := documents.new_chunker(documents.ChunkerConfig{
				mode:            .grapheme_window
				window_size:     3
				overlap:         3
				max_chunks:      16
				max_input_bytes: 1024
			}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'doc_chunker_grapheme' {
			mut c := documents.new_chunker(documents.ChunkerConfig{
				mode:            .grapheme_window
				window_size:     3
				overlap:         1
				max_chunks:      16
				max_input_bytes: 1024
			})!
			defer {
				c.destroy()
			}
			src := 'é😊aβcδ'
			mut cl := c.split(src)!
			defer {
				cl.destroy()
			}
			int_out = i64(cl.len())
			s0 := cl.slice_text(src, 0)!
			s1 := cl.slice_text(src, 1)!
			s2 := cl.slice_text(src, 2)!
			defer {
				unsafe {
					s0.free()
					s1.free()
					s2.free()
				}
			}
			text_out = '${s0}|${s1}|${s2}'
			c0 := cl.at(0)!
			c1 := cl.at(1)!
			c2 := cl.at(2)!
			bool_out = c0.unit_start == 0 && c1.unit_start == 2 && c2.unit_start == 4 && c2.unit_end == 6
		}
		'doc_chunker_token' {
			mut c := documents.new_chunker(documents.ChunkerConfig{
				mode:            .token_window
				window_size:     2
				overlap:         1
				max_chunks:      16
				max_input_bytes: 1024
				analyzer_cfg:    analyzer.AnalyzerConfig{
					version:            .v1
					tokenizer:          .unicode_word
					normalize:          .nfc
					case_fold:          .ascii_lower
					min_token_bytes:    1
					max_token_bytes:    64
					max_tokens_per_doc: 128
					max_input_bytes:    4096
					max_output_bytes:   8192
					max_combining_run:  8
					max_stopwords:      0
				}
			})!
			defer {
				c.destroy()
			}
			mut cl := c.split('one two three four')!
			defer {
				cl.destroy()
			}
			int_out = i64(cl.len())
			c0 := cl.at(0)!
			c1 := cl.at(1)!
			c2 := cl.at(2)!
			bool_out = c0.byte_start < c0.byte_end && c1.unit_start == 1 && c2.unit_end == 4
		}
		'doc_bounded_file_open' {
			tmp_path := os.join_path(os.temp_dir(), 'radoxv_drift_doc_${os.getpid()}.txt')
			os.write_file(tmp_path, 'hello file')!
			defer {
				os.rm(tmp_path) or {}
			}
			mut doc := documents.open(tmp_path, documents.OpenConfig{
				format:             .plain_text
				max_input_bytes:    10
				max_pages:          4
				max_spans_per_page: 16
				default_coords:     doc_default_coords()
			})!
			defer {
				doc.destroy()
			}
			int_out = i64(doc.total_bytes())
			txt := doc.page(0)!.text_view()
			text_out = if txt == '' { '' } else { txt.clone() }
			mut over_ok := false
			if _ := documents.open(tmp_path, documents.OpenConfig{
				format:             .plain_text
				max_input_bytes:    9
				max_pages:          4
				max_spans_per_page: 16
				default_coords:     doc_default_coords()
			}) {
				over_ok = false
			} else {
				over_ok = errors.code_of(err) == documents.err_limit_exceeded
				errors.destroy_error(err)
			}
			status = if over_ok { 'valid_ok|oversize_160506' } else { 'bad' }
		}
		'doc_diff_lines_roundtrip' {
			old_t := 'a\r\nb\r\nc'
			new_t := 'a\r\nx\r\nc\n'
			mut sc := documents.diff_lines(old_t, new_t, documents.DiffConfig{
				max_items:       64
				max_d:           16
				max_trace_bytes: 65536
			})!
			defer {
				sc.destroy()
			}
			int_out = i64(sc.distance())
			rebuilt := documents.apply_diff_lines(old_t, &sc)!
			defer {
				if rebuilt != '' {
					unsafe { rebuilt.free() }
				}
			}
			mut mono_ok := rebuilt == new_t && sc.op_count() > 0
			mut cur_old := 0
			mut cur_new := 0
			for i := 0; i < sc.op_count(); i++ {
				dop := sc.op_at(i)!
				if dop.old_start != cur_old || dop.new_start != cur_new {
					mono_ok = false
				}
				cur_old = dop.old_end
				cur_new = dop.new_end
			}
			bool_out = mono_ok && cur_old == sc.old_len() && cur_new == sc.new_len()
			mut sc2 := documents.diff_lines(old_t, new_t, documents.DiffConfig{
				max_items:       64
				max_d:           16
				max_trace_bytes: 65536
			})!
			defer {
				sc2.destroy()
			}
			mut det_ok := sc.op_count() == sc2.op_count()
			for i := 0; i < sc.op_count() && det_ok; i++ {
				if sc.op_at(i)! != sc2.op_at(i)! {
					det_ok = false
				}
			}
			bool_sec = det_ok
		}
		'doc_diff_tokens_roundtrip' {
			ana_cfg := analyzer.AnalyzerConfig{
				version:            .v1
				tokenizer:          .unicode_word
				normalize:          .nfc
				case_fold:          .ascii_lower
				min_token_bytes:    1
				max_token_bytes:    64
				max_tokens_per_doc: 128
				max_input_bytes:    4096
				max_output_bytes:   8192
				max_combining_run:  8
				max_stopwords:      0
			}
			mut sc := documents.diff_tokens('Alpha Beta Gamma', 'alpha delta gamma',
				ana_cfg, documents.DiffConfig{
					max_items:       64
					max_d:           16
					max_trace_bytes: 65536
				})!
			defer {
				sc.destroy()
			}
			int_out = i64(sc.distance())
			old_toks := ['alpha', 'beta', 'gamma']
			defer {
				unsafe { (&array(&old_toks)).free() }
			}
			mut seq := documents.apply_diff_sequences(old_toks, &sc)!
			defer {
				seq.destroy()
			}
			bool_out = seq.len() == 3 && seq.at(0)! == 'alpha' && seq.at(1)! == 'delta'
				&& seq.at(2)! == 'gamma'
		}
		'doc_diff_max_d_exceeded' {
			a := ['a', 'b']
			b := ['x', 'y']
			defer {
				unsafe {
					(&array(&a)).free()
					(&array(&b)).free()
				}
			}
			if _ := documents.diff_sequences(a, b, documents.DiffConfig{
				max_items:       16
				max_d:           3
				max_trace_bytes: 4096
			})
			{
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'doc_diff_zero_cfg_and_trace_cap' {
			if _ := (documents.DiffConfig{}).validate() {
				int_out = 0
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			a := ['a', 'b']
			b := ['x', 'y']
			defer {
				unsafe {
					(&array(&a)).free()
					(&array(&b)).free()
				}
			}
			if _ := documents.diff_sequences(a, b, documents.DiffConfig{
				max_items:       16
				max_d:           10
				max_trace_bytes: 32
			})
			{
				int_sec = 0
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			mut ov_rejected := false
			if _ := (documents.DiffConfig{
				max_items:       16
				max_d:           max_i32
				max_trace_bytes: 4096
			}).validate()
			{
				ov_rejected = false
			} else {
				ov_rejected = errors.code_of(err) == documents.err_invalid_config
				errors.destroy_error(err)
			}
			bool_out = ov_rejected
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

fn test_app_documents_contract() ! {
	cases := [
		'zero-open-config-fails-closed',
		'input-exceeding-max-input-bytes-rejected',
		'plain-text-form-feed-splits-pages-and-validates-bounds',
		'out-of-bounds-page-index-fails-closed',
		'json-pages-extracts-explicit-coord-space-and-span-boxes',
		'json-pages-rejects-span-box-outside-page-bounds',
		'custom-format-adapter-builds-validated-document',
		'chunker-rejects-overlap-ge-window-size',
		'grapheme-chunker-preserves-utf8-boundaries-and-exact-overlap',
		'token-chunker-uses-search-analyzer-windows-with-offsets',
		'bounded-file-open-reads-exact-bytes-and-rejects-oversized-file',
		'myers-diff-lines-minimal-distance-and-lossless-roundtrip',
		'myers-diff-tokens-uses-search-analyzer-and-roundtrips',
		'myers-diff-exceeding-max-d-fails-closed',
		'myers-diff-zero-config-and-trace-budget-fail-closed',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'app-documents'
		test:     'tools.drift.tests.app_documents_drift_test#test_app_documents_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_documents_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}

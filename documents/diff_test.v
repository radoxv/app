module documents

import base.errors
import search.analyzer

fn diff_default_cfg() DiffConfig {
	return DiffConfig{
		max_items:       1024
		max_d:           256
		max_trace_bytes: 1024 * 1024
	}
}

fn diff_test_analyzer_cfg() analyzer.AnalyzerConfig {
	return analyzer.AnalyzerConfig{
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
}

fn diff_test_open_cfg(fmt DocumentFormat) OpenConfig {
	return OpenConfig{
		format:             fmt
		max_input_bytes:    4096
		max_pages:          16
		max_spans_per_page: 64
		default_coords:     CoordSpace{
			origin:      .line_column
			unit:        .char_cells
			page_width:  80.0
			page_height: 40.0
		}
	}
}

fn verify_script_invariants(script &DiffScript) {
	assert script.is_valid()
	mut cur_old := 0
	mut cur_new := 0
	mut calc_dist := 0
	mut ins_total := 0
	for i := 0; i < script.op_count(); i++ {
		op := script.op_at(i) or { panic(err) }
		assert op.kind != .unset
		assert op.old_start == cur_old
		assert op.new_start == cur_new
		if i > 0 {
			prev := script.op_at(i - 1) or { panic(err) }
			assert op.kind != prev.kind
		}
		match op.kind {
			.equal {
				assert op.old_end > op.old_start
				assert op.old_end - op.old_start == op.new_end - op.new_start
			}
			.delete {
				assert op.old_end > op.old_start
				assert op.new_end == op.new_start
				calc_dist += op.old_end - op.old_start
			}
			.insert {
				assert op.old_end == op.old_start
				assert op.new_end > op.new_start
				assert op.insert_offset == ins_total
				n_ins := op.new_end - op.new_start
				calc_dist += n_ins
				ins_total += n_ins
			}
			.unset {
				assert false
			}
		}
		cur_old = op.old_end
		cur_new = op.new_end
	}
	assert cur_old == script.old_len()
	assert cur_new == script.new_len()
	assert calc_dist == script.distance()
	assert ins_total == script.inserted_count()
}

fn test_diff_zero_config_overflow_and_uninitialized() {
	if _ := (DiffConfig{}).validate() {
		assert false, 'zero DiffConfig must fail'
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := (DiffConfig{
		max_items:       16
		max_d:           max_i32
		max_trace_bytes: 1024
	}).validate()
	{
		assert false, 'overflowing 2*max_d+1 must fail'
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := (DiffConfig{
		max_items:       max_i32
		max_d:           8
		max_trace_bytes: 1024
	}).validate()
	{
		assert false, 'overflowing max_items must fail'
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut zero_s := DiffScript{}
	assert !zero_s.is_valid()
	assert zero_s.distance() == 0
	assert zero_s.old_len() == 0
	assert zero_s.new_len() == 0
	assert zero_s.op_count() == 0
	assert zero_s.inserted_count() == 0
	assert zero_s.trace_bytes() == 0
	if _ := zero_s.op_at(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zero_s.inserted_view(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	empty := []string{}
	if _ := apply_diff_sequences(empty, &zero_s) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := apply_diff_lines('', &zero_s) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zero_s.destroy()
	zero_s.destroy()

	mut zero_seq := DiffSequence{}
	assert !zero_seq.is_valid()
	assert zero_seq.len() == 0
	if _ := zero_seq.at(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zero_seq.destroy()
	zero_seq.destroy()
}

fn check_line_roundtrip(old_text string, new_text string, expected_d int) ! {
	cfg := diff_default_cfg()
	mut script := diff_lines(old_text, new_text, cfg)!
	defer {
		script.destroy()
		script.destroy()
	}
	verify_script_invariants(&script)
	assert script.distance() == expected_d
	rebuilt := apply_diff_lines(old_text, &script)!
	defer {
		if rebuilt != '' {
			unsafe { rebuilt.free() }
		}
	}
	assert rebuilt == new_text
}

fn test_diff_lines_crlf_trailing_newline_and_errors() {
	check_line_roundtrip('', '', 0)!
	check_line_roundtrip('', 'alpha', 1)!
	check_line_roundtrip('alpha', '', 1)!
	check_line_roundtrip('a\n', 'a', 2)!
	check_line_roundtrip('a', 'a\n', 2)!
	check_line_roundtrip('a\r\n', 'a\n', 2)!
	check_line_roundtrip('a\r\nb\r\nc', 'a\r\nx\r\nc\n', 4)!
	check_line_roundtrip('\n\n', '\n', 1)!
	check_line_roundtrip('one\ntwo\nthree\n', 'one\ntwo\nthree\n', 0)!
	check_line_roundtrip('é\n😊\n日', 'é\nβ\n日\n', 4)!

	// Invalid UTF-8 rejected fail-closed.
	bad := [u8(0xff), 0xfe]
	defer {
		unsafe { bad.free() }
	}
	bad_s := unsafe { tos(bad.data, bad.len) }
	if _ := diff_lines(bad_s, 'ok', diff_default_cfg()) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_utf8
		errors.destroy_error(err)
	}
	if _ := diff_lines('ok', bad_s, diff_default_cfg()) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_utf8
		errors.destroy_error(err)
	}

	// Mismatched old_text length rejected on apply.
	mut sc := diff_lines('a\nb\n', 'a\nc\n', diff_default_cfg())!
	defer {
		sc.destroy()
	}
	if _ := apply_diff_lines('only_one', &sc) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	if _ := apply_diff_lines('a\nb\nc\n', &sc) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	// Wrong base content with identical line count must also fail closed via content digest.
	if _ := apply_diff_lines('x\ny\n', &sc) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}

fn test_diff_sequences_empty_tokens_repetitions_and_tiebreak() {
	cfg := diff_default_cfg()

	// Canonical Myers tie-break: delete before insert for 1-for-1 replacement.
	x1 := ['X']
	y1 := ['Y']
	defer {
		unsafe {
			(&array(&x1)).free()
			(&array(&y1)).free()
		}
	}
	mut s1 := diff_sequences(x1, y1, cfg)!
	defer {
		s1.destroy()
	}
	verify_script_invariants(&s1)
	assert s1.distance() == 2
	assert s1.op_count() == 2
	op0 := s1.op_at(0)!
	op1 := s1.op_at(1)!
	assert op0.kind == .delete && op0.old_start == 0 && op0.old_end == 1
	assert op1.kind == .insert && op1.new_start == 0 && op1.new_end == 1
	assert s1.inserted_view(0)! == 'Y'

	// Empty strings and repeated elements roundtrip cleanly under -gc none.
	old_seq := ['', 'a', '', 'a', '']
	new_seq := ['', '', 'a', 'b', '']
	defer {
		unsafe {
			(&array(&old_seq)).free()
			(&array(&new_seq)).free()
		}
	}
	mut s2 := diff_sequences(old_seq, new_seq, cfg)!
	defer {
		s2.destroy()
	}
	verify_script_invariants(&s2)
	assert s2.distance() == 2
	mut applied := apply_diff_sequences(old_seq, &s2)!
	defer {
		applied.destroy()
		applied.destroy()
	}
	assert applied.is_valid()
	assert applied.len() == new_seq.len
	for i := 0; i < new_seq.len; i++ {
		assert applied.at(i)! == new_seq[i]
	}

	// Out-of-bounds accessors and mismatched apply fail closed.
	if _ := s2.op_at(s2.op_count()) {
		assert false
	} else {
		assert errors.code_of(err) == err_out_of_bounds
		errors.destroy_error(err)
	}
	if _ := s2.inserted_view(s2.inserted_count()) {
		assert false
	} else {
		assert errors.code_of(err) == err_out_of_bounds
		errors.destroy_error(err)
	}
	if _ := applied.at(applied.len()) {
		assert false
	} else {
		assert errors.code_of(err) == err_out_of_bounds
		errors.destroy_error(err)
	}
	if _ := apply_diff_sequences(x1, &s2) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	// Wrong base content with identical element count fails closed via 64-bit digest.
	wrong_base := ['z', 'z', 'z', 'z', 'z']
	defer {
		unsafe { (&array(&wrong_base)).free() }
	}
	if _ := apply_diff_sequences(wrong_base, &s2) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}

fn test_diff_max_d_max_items_and_trace_budget_fail_closed() {
	// Distance = 4 (delete a,b; insert x,y), cap max_d = 3 fails closed, max_d = 4 succeeds.
	a := ['a', 'b']
	b := ['x', 'y']
	defer {
		unsafe {
			(&array(&a)).free()
			(&array(&b)).free()
		}
	}
	if _ := diff_sequences(a, b, DiffConfig{
		max_items:       16
		max_d:           3
		max_trace_bytes: 4096
	})
	{
		assert false, 'D > max_d must fail closed'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	mut ok_s := diff_sequences(a, b, DiffConfig{
		max_items:       16
		max_d:           4
		max_trace_bytes: 4096
	})!
	assert ok_s.distance() == 4
	ok_s.destroy()

	// Exact trace budget boundary: D = 4 requires (4+1)*(4+2)/2 = 15 i32 slots = 60 bytes.
	if _ := diff_sequences(a, b, DiffConfig{
		max_items:       16
		max_d:           10
		max_trace_bytes: 59
	})
	{
		assert false, '59 bytes must fail closed for D=4 (needs 60 bytes)'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	mut ok_exact60 := diff_sequences(a, b, DiffConfig{
		max_items:       16
		max_d:           10
		max_trace_bytes: 60
	})!
	assert ok_exact60.distance() == 4
	assert ok_exact60.trace_bytes() <= 60
	ok_exact60.destroy()

	// Exact trace budget boundary crossing initial 64-slot size: disjoint 5 vs 6 -> D = 11,
	// requiring (11+1)*(11+2)/2 = 78 i32 slots = 312 bytes (311 fails, 312 succeeds with 0 overgrowth).
	a5 := ['a1', 'a2', 'a3', 'a4', 'a5']
	b6 := ['b1', 'b2', 'b3', 'b4', 'b5', 'b6']
	defer {
		unsafe {
			(&array(&a5)).free()
			(&array(&b6)).free()
		}
	}
	if _ := diff_sequences(a5, b6, DiffConfig{
		max_items:       16
		max_d:           16
		max_trace_bytes: 311
	})
	{
		assert false, '311 bytes must fail closed for D=11 (needs 312 bytes)'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	mut ok_exact312 := diff_sequences(a5, b6, DiffConfig{
		max_items:       16
		max_d:           16
		max_trace_bytes: 312
	})!
	assert ok_exact312.distance() == 11
	assert ok_exact312.trace_bytes() <= 312
	ok_exact312.destroy()

	// max_items exceeded fails closed.
	if _ := diff_sequences(a, b, DiffConfig{
		max_items:       1
		max_d:           10
		max_trace_bytes: 4096
	})
	{
		assert false, 'len > max_items must fail closed'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Pure insertion exceeding max_d fails closed.
	empty := []string{}
	if _ := diff_sequences(empty, b, DiffConfig{
		max_items:       16
		max_d:           1
		max_trace_bytes: 4096
	})
	{
		assert false, 'pure insert > max_d must fail closed'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
}

fn test_diff_tokens_and_document_lines() {
	ana_cfg := diff_test_analyzer_cfg()
	cfg := diff_default_cfg()
	mut ts := diff_tokens('Hello World Alpha', 'hello beta alpha', ana_cfg, cfg)!
	defer {
		ts.destroy()
	}
	verify_script_invariants(&ts)
	assert ts.distance() == 2
	old_toks := ['hello', 'world', 'alpha']
	defer {
		unsafe { (&array(&old_toks)).free() }
	}
	mut rebuilt_toks := apply_diff_sequences(old_toks, &ts)!
	defer {
		rebuilt_toks.destroy()
	}
	assert rebuilt_toks.len() == 3
	assert rebuilt_toks.at(0)! == 'hello'
	assert rebuilt_toks.at(1)! == 'beta'
	assert rebuilt_toks.at(2)! == 'alpha'

	// Invalid analyzer config fails closed.
	if _ := diff_tokens('a', 'b', analyzer.AnalyzerConfig{}, cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Long tokens (>64, 128, 257 bytes) exercise repeated scratch growth under LSan, plus empty stream.
	long_ana_cfg := analyzer.AnalyzerConfig{
		...ana_cfg
		max_token_bytes: 512
	}
	tok65 := 'a'.repeat(65)
	tok128 := 'b'.repeat(128)
	tok257 := 'c'.repeat(257)
	old_long := '${tok65} ${tok128}'
	new_long := '${tok65} ${tok257}'
	defer {
		unsafe {
			tok65.free()
			tok128.free()
			tok257.free()
			old_long.free()
			new_long.free()
		}
	}
	mut long_sc := diff_tokens(old_long, new_long, long_ana_cfg, cfg)!
	defer {
		long_sc.destroy()
	}
	verify_script_invariants(&long_sc)
	assert long_sc.distance() == 2
	assert long_sc.inserted_view(0)! == tok257

	mut empty_tok_sc := diff_tokens('   ', '   ', ana_cfg, cfg)!
	defer {
		empty_tok_sc.destroy()
	}
	assert empty_tok_sc.distance() == 0
	assert empty_tok_sc.op_count() == 0

	// Multi-page Document diff (&Document -> owning DiffScript under LSan) flattens per-page lines.
	r1 := 'line1\nline2\fline3'.bytes()
	r2 := 'line1\nlineX\fline3\nline4'.bytes()
	defer {
		unsafe {
			r1.free()
			r2.free()
		}
	}
	mut doc1 := parse_bytes(r1, diff_test_open_cfg(.plain_text))!
	mut doc2 := parse_bytes(r2, diff_test_open_cfg(.plain_text))!
	defer {
		doc1.destroy()
		doc2.destroy()
	}
	mut dsc := diff_document_lines(&doc1, &doc2, cfg)!
	defer {
		dsc.destroy()
	}
	verify_script_invariants(&dsc)
	assert dsc.old_len() == 3
	assert dsc.new_len() == 4
	assert dsc.distance() == 5
	flat_old := ['line1\n', 'line2', 'line3']
	defer {
		unsafe { (&array(&flat_old)).free() }
	}
	mut flat_rebuilt := apply_diff_sequences(flat_old, &dsc)!
	defer {
		flat_rebuilt.destroy()
	}
	assert flat_rebuilt.len() == 4
	assert flat_rebuilt.at(0)! == 'line1\n'
	assert flat_rebuilt.at(1)! == 'lineX'
	assert flat_rebuilt.at(2)! == 'line3\n'
	assert flat_rebuilt.at(3)! == 'line4'

	zero_doc := Document{}
	if _ := diff_document_lines(&zero_doc, &doc2, cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
}

fn diff_worker(worker_id int, mut ok_flags []int) {
	cfg := DiffConfig{
		max_items:       256
		max_d:           64
		max_trace_bytes: 65536
	}
	old_t := 'hdr\nalpha\nbeta\ngamma\ntail'
	new_t := if (worker_id & 1) == 0 {
		'hdr\nalpha\ndelta\ngamma\nepsilon\ntail'
	} else {
		'hdr\nbeta\ngamma\ntail\n'
	}
	mut sc := diff_lines(old_t, new_t, cfg) or {
		errors.destroy_error(err)
		return
	}
	defer {
		sc.destroy()
	}
	rebuilt := apply_diff_lines(old_t, &sc) or {
		errors.destroy_error(err)
		return
	}
	defer {
		if rebuilt != '' {
			unsafe { rebuilt.free() }
		}
	}
	if rebuilt == new_t {
		ok_flags[worker_id] = 1
	}
}

fn test_diff_concurrent_pure_calls() {
	mut flags := []int{len: 4, cap: 4, init: 0}
	defer {
		unsafe { flags.free() }
	}
	mut threads := []thread{cap: 4}
	unsafe {
		threads.flags.set(.noslices)
	}
	defer {
		if threads.cap > 0 {
			unsafe { threads.free() }
		}
	}
	for i := 0; i < 4; i++ {
		threads << spawn diff_worker(i, mut flags)
	}
	for i := 0; i < threads.len; i++ {
		threads[i].wait()
	}
	for i := 0; i < 4; i++ {
		assert flags[i] == 1
	}
}

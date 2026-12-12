module documents

import base.errors
import os
import search.analyzer

fn default_test_coords() CoordSpace {
	return CoordSpace{
		origin:      .line_column
		unit:        .char_cells
		page_width:  80.0
		page_height: 40.0
	}
}

fn default_test_open_cfg(fmt DocumentFormat) OpenConfig {
	return OpenConfig{
		format:             fmt
		max_input_bytes:    4096
		max_pages:          16
		max_spans_per_page: 64
		default_coords:     default_test_coords()
	}
}

fn default_test_analyzer_cfg() analyzer.AnalyzerConfig {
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

struct AdapterTestState {
mut:
	called      bool
	should_fail bool
}

fn custom_parse_fn(self voidptr, data []u8, cfg OpenConfig, mut builder DocumentBuilder) ! {
	_ = cfg
	mut st := unsafe { &AdapterTestState(self) }
	st.called = true
	if st.should_fail {
		p := builder.add_page(default_test_coords())!
		builder.add_span(p, 'partial', SpanBox{ x: 0, y: 0, width: 7, height: 1 })!
		return errors.new_literal(err_corrupt_document, .invalid_input, 'adapter failed')
	}
	p := builder.add_page(CoordSpace{
		origin:      .top_left_pt
		unit:        .points
		page_width:  612.0
		page_height: 792.0
	})!
	if data.len > 0 {
		builder.add_span(p, 'adapted-span', SpanBox{ x: 10, y: 20, width: 100, height: 12 })!
	}
}

fn test_zero_configs_fail_closed() {
	if _ := (OpenConfig{}).validate() {
		assert false, 'zero OpenConfig must fail'
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := (CoordSpace{}).validate() {
		assert false, 'zero CoordSpace must fail'
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := (ChunkerConfig{}).validate() {
		assert false, 'zero ChunkerConfig must fail'
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := (FormatAdapterRef{}).validate() {
		assert false, 'zero FormatAdapterRef must fail'
	} else {
		assert errors.code_of(err) == err_unsupported_format
		errors.destroy_error(err)
	}

	mut d := Document{}
	assert !d.is_valid()
	assert !d.has_builtin_pdf_parser()
	if _ := d.page(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	d.destroy()
	d.destroy()

	mut c := Chunker{}
	assert !c.is_valid()
	if _ := c.split('abc') {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	c.destroy()
	c.destroy()

	mut cl := ChunkList{}
	assert !cl.is_valid()
	if _ := cl.at(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	cl.destroy()
}

fn test_plain_text_pages_and_bounds() {
	cfg := default_test_open_cfg(.plain_text)
	raw := 'Page one\fPage two'.bytes()
	defer {
		unsafe { raw.free() }
	}
	mut doc := parse_bytes(raw, cfg) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		doc.destroy()
	}
	assert doc.is_valid()
	assert !doc.has_builtin_pdf_parser()
	assert doc.format() == .plain_text
	assert doc.page_count() == 2
	assert doc.total_bytes() == u64(raw.len)

	p0 := doc.page(0)!
	assert p0.is_valid()
	assert p0.page_number() == 0
	assert p0.text_view() == 'Page one'
	assert p0.span_count() == 1
	sp0 := p0.span_at(0)!
	assert sp0.text == 'Page one'
	assert sp0.byte_start == 0
	assert sp0.byte_end == 8

	p1 := doc.page(1)!
	assert p1.page_number() == 1
	assert p1.text_view() == 'Page two'

	if _ := doc.page(2) {
		assert false, 'page(2) should fail'
	} else {
		assert errors.code_of(err) == err_out_of_bounds
		errors.destroy_error(err)
	}
	if _ := p0.span_at(1) {
		assert false, 'span_at(1) should fail'
	} else {
		assert errors.code_of(err) == err_out_of_bounds
		errors.destroy_error(err)
	}
}

fn test_plain_text_negative_limits_and_utf8() {
	mut cfg := default_test_open_cfg(.plain_text)
	cfg = OpenConfig{
		...cfg
		max_input_bytes: 5
	}
	big := '123456'.bytes()
	defer {
		unsafe { big.free() }
	}
	if _ := parse_bytes(big, cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	bad_utf8 := [u8(0xff), 0xfe, 0x41]
	defer {
		unsafe { bad_utf8.free() }
	}
	if _ := parse_bytes(bad_utf8, default_test_open_cfg(.plain_text)) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_utf8
		errors.destroy_error(err)
	}
}

fn test_markdown_structured_pages_and_fences() {
	md := '# Heading\n\nBody line\n---\n```\n---\n```\nSecond page'
	raw := md.bytes()
	defer {
		unsafe { raw.free() }
	}
	mut doc := parse_bytes(raw, default_test_open_cfg(.markdown_structured))!
	defer {
		doc.destroy()
	}
	assert doc.page_count() == 2
	p0 := doc.page(0)!
	assert p0.span_count() == 2
	p1 := doc.page(1)!
	assert p1.span_count() == 4
}

fn test_json_pages_coords_and_oob() {
	valid_json := '{"pages":[{"width":612,"height":792,"spans":[{"text":"Title","x":10,"y":20,"w":100,"h":14},{"text":"Sub","x":10,"y":40,"w":80,"h":12}]}]}'
	raw := valid_json.bytes()
	defer {
		unsafe { raw.free() }
	}
	mut doc := parse_bytes(raw, default_test_open_cfg(.json_pages))!
	defer {
		doc.destroy()
	}
	assert doc.page_count() == 1
	p0 := doc.page(0)!
	assert p0.span_count() == 2
	sp0 := p0.span_at(0)!
	assert sp0.text == 'Title'
	assert sp0.bounds.x == 10.0

	oob_json := '{"pages":[{"width":100,"height":100,"spans":[{"text":"Bad","x":90,"y":0,"w":20,"h":10}]}]}'
	oob_raw := oob_json.bytes()
	defer {
		unsafe { oob_raw.free() }
	}
	if _ := parse_bytes(oob_raw, default_test_open_cfg(.json_pages)) {
		assert false, 'out of bounds span must fail'
	} else {
		assert errors.code_of(err) == err_out_of_bounds
		errors.destroy_error(err)
	}

	dup_json := '{"pages":[],"pages":[]}'
	dup_raw := dup_json.bytes()
	defer {
		unsafe { dup_raw.free() }
	}
	if _ := parse_bytes(dup_raw, default_test_open_cfg(.json_pages)) {
		assert false, 'duplicate key must fail'
	} else {
		assert errors.code_of(err) == err_corrupt_document
		errors.destroy_error(err)
	}
}

fn test_custom_adapter_and_rollback() {
	mut st := AdapterTestState{}
	adapter := FormatAdapterRef{
		self:     &st
		name:     'mock-pdf'
		parse_fn: custom_parse_fn
	}
	raw := 'pdfbytes'.bytes()
	defer {
		unsafe { raw.free() }
	}
	mut doc := parse_bytes_with_adapter(raw, default_test_open_cfg(.custom_adapter), adapter)!
	defer {
		doc.destroy()
	}
	assert st.called
	assert doc.page_count() == 1
	p0 := doc.page(0)!
	sp0 := p0.span_at(0)!
	assert sp0.text == 'adapted-span'

	st.should_fail = true
	if _ := parse_bytes_with_adapter(raw, default_test_open_cfg(.custom_adapter), adapter) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_document
		errors.destroy_error(err)
	}
}

fn test_bounded_file_open() {
	td := os.temp_dir()
	pid_s := '${os.getpid()}'
	fname := 'radoxv_app_doc_test_' + pid_s + '.txt'
	sep_fname := '/' + fname
	tmp_path := td + sep_fname
	os.write_file(tmp_path, 'hello file')!
	defer {
		os.rm(tmp_path) or { errors.destroy_error(err) }
		unsafe {
			tmp_path.free()
			sep_fname.free()
			fname.free()
			pid_s.free()
			td.free()
		}
	}
	mut doc := open(tmp_path, OpenConfig{
		format:             .plain_text
		max_input_bytes:    10
		max_pages:          4
		max_spans_per_page: 16
		default_coords:     default_test_coords()
	})!
	defer {
		doc.destroy()
	}
	assert doc.total_bytes() == 10
	assert doc.page(0)!.text_view() == 'hello file'

	if _ := open(tmp_path, OpenConfig{
		format:             .plain_text
		max_input_bytes:    9
		max_pages:          4
		max_spans_per_page: 16
		default_coords:     default_test_coords()
	}) {
		assert false, 'oversized file must fail'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	if _ := open('/nonexistent_radoxv_doc_path_12345.txt', default_test_open_cfg(.plain_text)) {
		assert false
	} else {
		assert errors.code_of(err) == err_not_found
		errors.destroy_error(err)
	}
}

fn test_chunker_grapheme_and_token_windows() {
	if _ := new_chunker(ChunkerConfig{
		mode:            .grapheme_window
		window_size:     3
		overlap:         3
		max_chunks:      16
		max_input_bytes: 1024
	}) {
		assert false, 'overlap >= window_size must fail'
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut gc := new_chunker(ChunkerConfig{
		mode:            .grapheme_window
		window_size:     3
		overlap:         1
		max_chunks:      16
		max_input_bytes: 1024
	})!
	defer {
		gc.destroy()
	}
	src := 'é😊aβcδ'
	mut cl := gc.split(src)!
	defer {
		cl.destroy()
	}
	assert cl.len() == 3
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
	assert s0 == 'é😊a'
	assert s1 == 'aβc'
	assert s2 == 'cδ'

	mut tc := new_chunker(ChunkerConfig{
		mode:            .token_window
		window_size:     2
		overlap:         1
		max_chunks:      16
		max_input_bytes: 1024
		analyzer_cfg:    default_test_analyzer_cfg()
	})!
	defer {
		tc.destroy()
	}
	raw := 'alpha beta gamma\fdelta epsilon'.bytes()
	defer {
		unsafe { raw.free() }
	}
	mut doc := parse_bytes(raw, default_test_open_cfg(.plain_text))!
	defer {
		doc.destroy()
	}
	mut dcl := tc.split_document(&doc)!
	defer {
		dcl.destroy()
	}
	assert dcl.len() == 3
	c0 := dcl.at(0)!
	c1 := dcl.at(1)!
	c2 := dcl.at(2)!
	assert c0.page_index == 0
	assert c1.page_index == 0
	assert c2.page_index == 1
	r0 := c0.byte_range()!
	assert r0.start() == 0
}

fn test_json_pages_large_span_count() {
	mut sb := []u8{cap: 16384}
	unsafe {
		sb.flags.set(.noslices)
	}
	defer {
		if sb.cap > 0 {
			unsafe { sb.free() }
		}
	}
	prefix := '{"pages":[{"width":1000,"height":1000,"spans":['
	for i := 0; i < prefix.len; i++ {
		sb << prefix[i]
	}
	for i := 0; i < 300; i++ {
		if i > 0 {
			sb << `,`
		}
		item := '{"text":"s","x":1,"y":1,"w":5,"h":5}'
		for j := 0; j < item.len; j++ {
			sb << item[j]
		}
	}
	suffix := ']}]}'
	for i := 0; i < suffix.len; i++ {
		sb << suffix[i]
	}
	cfg := OpenConfig{
		format:             .json_pages
		max_input_bytes:    u64(sb.len) + 64
		max_pages:          4
		max_spans_per_page: 300
		default_coords:     default_test_coords()
	}
	mut doc := parse_bytes(sb, cfg)!
	defer {
		doc.destroy()
	}
	assert doc.page_count() == 1
	p0 := doc.page(0)!
	assert p0.span_count() == 300
}

fn test_plain_text_leading_blank_lines_and_large_page() {
	raw_lead := '\nA'.bytes()
	defer {
		unsafe { raw_lead.free() }
	}
	mut doc_lead := parse_bytes(raw_lead, default_test_open_cfg(.plain_text))!
	defer {
		doc_lead.destroy()
	}
	assert doc_lead.page_count() == 1
	p_lead := doc_lead.page(0)!
	assert p_lead.text_view() == '\nA'
	assert p_lead.span_count() == 2
	sp0 := p_lead.span_at(0)!
	sp1 := p_lead.span_at(1)!
	assert sp0.text == ''
	assert sp0.byte_start == 0
	assert sp0.byte_end == 0
	assert sp1.text == 'A'
	assert sp1.byte_start == 1
	assert sp1.byte_end == 2

	mut buf := []u8{cap: 16384}
	unsafe {
		buf.flags.set(.noslices)
	}
	defer {
		if buf.cap > 0 {
			unsafe { buf.free() }
		}
	}
	for i := 0; i < 2000; i++ {
		if i > 0 {
			buf << `\n`
		}
		buf << `x`
	}
	mut doc_big := parse_bytes(buf, OpenConfig{
		format:             .plain_text
		max_input_bytes:    u64(buf.len) + 16
		max_pages:          4
		max_spans_per_page: 2048
		default_coords:     default_test_coords()
	})!
	defer {
		doc_big.destroy()
	}
	assert doc_big.page_count() == 1
	p_big := doc_big.page(0)!
	assert p_big.span_count() == 2000
	assert p_big.text_view().len == buf.len
}

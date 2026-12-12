// Module documents provides bounded document ingestion (zero os.stat), explicit
// page coordinate spaces and layout-aware TextSpans, pluggable FormatAdapterRef
// boundaries for binary document parsers, and deterministic UTF-8-safe overlapping
// grapheme (codec.text) and token (search.analyzer) chunking.
module documents

import base.errors
import base.types
import codec.json
import codec.text
import math
import memory
import os
import search.analyzer

// Local stable error codes for module app.documents (160500..160599).
pub const err_invalid_config = 160501
pub const err_uninitialized = 160502
pub const err_invalid_input = 160503
pub const err_invalid_utf8 = 160504
pub const err_out_of_bounds = 160505
pub const err_limit_exceeded = 160506
pub const err_unsupported_format = 160507
pub const err_corrupt_document = 160508
pub const err_io_failed = 160509
pub const err_not_found = 160510

// DocumentFormat selects the document parser or custom adapter. Zero value .unset fails closed.
pub enum DocumentFormat {
	unset
	plain_text
	markdown_structured
	json_pages
	custom_adapter
}

// CoordOrigin declares the coordinate origin of a Page's TextSpan boxes. Zero value .unset fails closed.
pub enum CoordOrigin {
	unset
	top_left_pt
	bottom_left_pt
	line_column
}

// CoordUnit declares the spatial unit of a Page's CoordSpace. Zero value .unset fails closed.
pub enum CoordUnit {
	unset
	points
	pixels
	char_cells
}

// ChunkMode selects UAX #29 grapheme windows or search.analyzer token windows. Zero value .unset fails closed.
pub enum ChunkMode {
	unset
	grapheme_window
	token_window
}

// CoordSpace declares the explicit coordinate origin, unit, and page dimensions for TextSpan boxes.
// Zero value fails closed on validate().
pub struct CoordSpace {
pub:
	origin      CoordOrigin
	unit        CoordUnit
	page_width  f64
	page_height f64
}

// validate rejects .unset origin/unit or non-finite/non-positive page dimensions.
pub fn (c CoordSpace) validate() ! {
	if c.origin == .unset || c.unit == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset coordinate origin or unit')
	}
	if math.is_nan(c.page_width) || math.is_inf(c.page_width, 0) || c.page_width <= 0.0
		|| math.is_nan(c.page_height) || math.is_inf(c.page_height, 0) || c.page_height <= 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'coord space dimensions must be finite and positive')
	}
}

// SpanBox defines a layout bounding box within a Page's CoordSpace.
pub struct SpanBox {
pub:
	x      f64
	y      f64
	width  f64
	height f64
}

// validate verifies finite non-negative coordinates fitting strictly within space bounds
// using rounding-safe subtraction so positive extents past the page edge never round back in.
pub fn (b SpanBox) validate(space CoordSpace) ! {
	space.validate()!
	if math.is_nan(b.x) || math.is_inf(b.x, 0) || math.is_nan(b.y) || math.is_inf(b.y, 0)
		|| math.is_nan(b.width) || math.is_inf(b.width, 0) || math.is_nan(b.height)
		|| math.is_inf(b.height, 0) {
		return errors.new_literal(err_corrupt_document, .invalid_input, 'non-finite span box coordinates')
	}
	if b.x < 0.0 || b.y < 0.0 || b.width < 0.0 || b.height < 0.0 {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'negative span box coordinate')
	}
	big_x := if b.x >= b.width { b.x } else { b.width }
	small_x := if b.x >= b.width { b.width } else { b.x }
	if big_x > space.page_width || small_x > space.page_width - big_x {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'span box x+width outside page coordinate space')
	}
	big_y := if b.y >= b.height { b.y } else { b.height }
	small_y := if b.y >= b.height { b.height } else { b.y }
	if big_y > space.page_height || small_y > space.page_height - big_y {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'span box y+height outside page coordinate space')
	}
}

// TextSpanView is a 0-heap borrowed view of one layout-aware text span inside a Document.
// Valid until the owning Document.destroy() is called.
pub struct TextSpanView {
pub:
	text          string
	byte_start    int
	byte_end      int
	bounds        SpanBox
	reading_order u32
}

struct StoredSpan {
	text          string
	byte_start    int
	byte_end      int
	bounds        SpanBox
	reading_order u32
}

struct StoredPage {
	number int
	coords CoordSpace
mut:
	text     string
	text_buf []u8
	spans    []StoredSpan
}

// PageView is a 0-heap borrowed view of one Page inside a Document.
// Valid until the owning Document.destroy() is called.
pub struct PageView {
	page_ptr &StoredPage = unsafe { nil }
	valid    bool
}

// is_valid reports whether pv points to a live page.
pub fn (pv PageView) is_valid() bool {
	return pv.valid && pv.page_ptr != unsafe { nil }
}

// page_number returns the 0-based page index.
pub fn (pv PageView) page_number() int {
	if !pv.is_valid() {
		return -1
	}
	return pv.page_ptr.number
}

// coord_space returns the explicit CoordSpace declared for this page.
pub fn (pv PageView) coord_space() CoordSpace {
	if !pv.is_valid() {
		return CoordSpace{}
	}
	return pv.page_ptr.coords
}

// text_view returns a borrowed view of the concatenated page UTF-8 text.
pub fn (pv PageView) text_view() string {
	if !pv.is_valid() {
		return ''
	}
	return pv.page_ptr.text
}

// span_count returns the number of layout TextSpans on this page.
pub fn (pv PageView) span_count() int {
	if !pv.is_valid() {
		return 0
	}
	return pv.page_ptr.spans.len
}

// span_at returns a borrowed TextSpanView at index or err_out_of_bounds.
pub fn (pv PageView) span_at(index int) !TextSpanView {
	if !pv.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized page view')
	}
	if index < 0 || index >= pv.page_ptr.spans.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'span index out of bounds')
	}
	sp := pv.page_ptr.spans[index]
	return TextSpanView{
		text:          sp.text
		byte_start:    sp.byte_start
		byte_end:      sp.byte_end
		bounds:        sp.bounds
		reading_order: sp.reading_order
	}
}

// OpenConfig bounds input bytes, page count, span count, and default coordinate space.
// Zero value fails closed on validate().
pub struct OpenConfig {
pub:
	format             DocumentFormat
	max_input_bytes    u64
	max_pages          int
	max_spans_per_page int
	default_coords     CoordSpace
}

// validate enforces non-unset DocumentFormat, positive limits, and valid default_coords.
pub fn (c OpenConfig) validate() ! {
	if c.format == .unset || c.max_input_bytes == 0 || c.max_pages <= 0 || c.max_spans_per_page <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid document open config')
	}
	c.default_coords.validate()!
}

// DocumentBuilder collects validated pages and spans during parsing or FormatAdapterRef execution.
// Owned and finalized internally by parse_bytes_with_adapter; call destroy() only on standalone cleanup.
pub struct DocumentBuilder {
mut:
	cfg         OpenConfig
	pages       []StoredPage
	total       u64
	initialized bool
}

fn new_document_builder(cfg OpenConfig) DocumentBuilder {
	init_cap := if cfg.max_pages < 16 { cfg.max_pages } else { 16 }
	mut pages := []StoredPage{cap: init_cap}
	unsafe {
		pages.flags.set(.noslices)
	}
	return DocumentBuilder{
		cfg:         cfg
		pages:       pages
		initialized: true
	}
}

fn alloc_owned_string(ptr &u8, byte_len int) !string {
	if byte_len <= 0 || ptr == unsafe { nil } {
		return ''
	}
	sz := memory.checked_add_u64(u64(byte_len), 1) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'string allocation size overflow')
	}
	if sz > u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'string allocation exceeds max_i32')
	}
	mut raw := unsafe { malloc_noscan(int(sz)) }
	if raw == unsafe { nil } {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'out of memory')
	}
	unsafe {
		vmemcpy(raw, ptr, byte_len)
		raw[byte_len] = 0
		return tos(raw, byte_len)
	}
}

// add_page starts a new bounded page with explicit CoordSpace.
pub fn (mut b DocumentBuilder) add_page(coords CoordSpace) !int {
	if !b.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized document builder')
	}
	if b.pages.len >= b.cfg.max_pages {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'page count exceeds max_pages')
	}
	coords.validate()!
	mut spans := []StoredSpan{cap: 8}
	mut text_buf := []u8{cap: 64}
	unsafe {
		spans.flags.set(.noslices)
		text_buf.flags.set(.noslices)
	}
	b.pages << StoredPage{
		number:   b.pages.len
		coords:   coords
		text:     ''
		text_buf: text_buf
		spans:    spans
	}
	return b.pages.len - 1
}

fn (mut b DocumentBuilder) add_span_raw(page_idx int, ptr &u8, byte_len int, bounds SpanBox) ! {
	if !b.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized document builder')
	}
	if page_idx < 0 || page_idx >= b.pages.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'page index out of bounds')
	}
	if b.pages[page_idx].spans.len >= b.cfg.max_spans_per_page {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'span count exceeds max_spans_per_page')
	}
	bounds.validate(b.pages[page_idx].coords)!
	has_prev := b.pages[page_idx].spans.len > 0
	byte_start_u64 := if has_prev {
		memory.checked_add_u64(u64(b.pages[page_idx].text_buf.len), 1) or {
			errors.destroy_error(err)
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'page text size overflow')
		}
	} else {
		u64(0)
	}
	byte_end_u64 := memory.checked_add_u64(byte_start_u64, u64(byte_len)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'page text size overflow')
	}
	if byte_end_u64 >= u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'page text exceeds max_i32')
	}
	owned_span := alloc_owned_string(ptr, byte_len)!
	mut ok := false
	defer {
		if !ok && owned_span.len > 0 {
			unsafe { owned_span.free() }
		}
	}
	if has_prev {
		b.pages[page_idx].text_buf << `\n`
	}
	for i := 0; i < byte_len; i++ {
		b.pages[page_idx].text_buf << unsafe { ptr[i] }
	}
	byte_start := int(byte_start_u64)
	byte_end := int(byte_end_u64)
	order := u32(b.pages[page_idx].spans.len)
	b.pages[page_idx].spans << StoredSpan{
		text:          owned_span
		byte_start:    byte_start
		byte_end:      byte_end
		bounds:        bounds
		reading_order: order
	}
	ok = true
}

// add_span appends a validated UTF-8 text span to page_idx with explicit SpanBox coordinates.
pub fn (mut b DocumentBuilder) add_span(page_idx int, span_text string, bounds SpanBox) ! {
	if !b.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized document builder')
	}
	_ = text.view(span_text) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in span text')
	}
	b.add_span_raw(page_idx, span_text.str, span_text.len, bounds)!
}

// destroy frees any uncommitted builder storage idempotently under -gc none.
pub fn (mut b DocumentBuilder) destroy() {
	if !b.initialized {
		return
	}
	b.initialized = false
	free_stored_pages(mut b.pages)
	b = DocumentBuilder{}
}

fn (mut b DocumentBuilder) finalize_pages() ! {
	for i := 0; i < b.pages.len; i++ {
		if b.pages[i].text_buf.len > 0 {
			b.pages[i].text = alloc_owned_string(b.pages[i].text_buf.data, b.pages[i].text_buf.len)!
		}
		if b.pages[i].text_buf.cap > 0 {
			unsafe { b.pages[i].text_buf.free() }
			b.pages[i].text_buf = []u8{}
		}
	}
}

fn free_stored_pages(mut pages []StoredPage) {
	for i := 0; i < pages.len; i++ {
		if pages[i].text.len > 0 {
			unsafe { pages[i].text.free() }
		}
		if pages[i].text_buf.cap > 0 {
			unsafe { pages[i].text_buf.free() }
		}
		for j := 0; j < pages[i].spans.len; j++ {
			if pages[i].spans[j].text.len > 0 {
				unsafe { pages[i].spans[j].text.free() }
			}
		}
		if pages[i].spans.cap > 0 {
			unsafe { pages[i].spans.free() }
		}
	}
	if pages.cap > 0 {
		unsafe { pages.free() }
	}
}

// FormatParseFn parses raw bytes into a DocumentBuilder inside a pluggable external format adapter.
pub type FormatParseFn = fn (self voidptr, data []u8, cfg OpenConfig, mut builder DocumentBuilder) !

// FormatAdapterRef is a borrowed vtable bridging app.documents to external binary format parsers (e.g. PDF/DOCX).
pub struct FormatAdapterRef {
pub:
	self     voidptr
	name     string
	parse_fn FormatParseFn = unsafe { nil }
}

// validate rejects empty name or nil parse_fn with err_unsupported_format.
pub fn (a FormatAdapterRef) validate() ! {
	if a.name.len == 0 || a.parse_fn == unsafe { nil } {
		return errors.new_literal(err_unsupported_format, .unsupported, 'missing or incomplete format adapter')
	}
}

// Document owns parsed pages and layout-aware TextSpans.
// Single owner; call destroy() idempotently under -gc none.
pub struct Document {
	fmt   DocumentFormat
	total u64
mut:
	pages       []StoredPage
	initialized bool
}

fn compute_line_box(line_idx int, line_len int, coords CoordSpace) SpanBox {
	mut y := f64(line_idx)
	mut h := 1.0
	if y >= coords.page_height {
		y = coords.page_height
		h = 0.0
	} else if y + 1.0 > coords.page_height {
		h = coords.page_height - y
	}
	w := if f64(line_len) <= coords.page_width { f64(line_len) } else { coords.page_width }
	return SpanBox{
		x:      0.0
		y:      y
		width:  w
		height: h
	}
}

fn parse_plain_text_into(mut b DocumentBuilder, data []u8, cfg OpenConfig) ! {
	_ = text.view_bytes(data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in plain_text document')
	}
	mut p_start := 0
	for p_start <= data.len {
		mut p_end := p_start
		for p_end < data.len && data[p_end] != 0x0c {
			p_end++
		}
		page_idx := b.add_page(cfg.default_coords)!
		if p_end > p_start {
			mut l_start := p_start
			mut line_idx := 0
			for l_start <= p_end {
				mut l_end := l_start
				for l_end < p_end && data[l_end] != `\n` {
					l_end++
				}
				mut trimmed_end := l_end
				if trimmed_end > l_start && data[trimmed_end - 1] == `\r` {
					trimmed_end--
				}
				line_len := trimmed_end - l_start
				box := compute_line_box(line_idx, line_len, cfg.default_coords)
				ptr := if line_len > 0 {
					unsafe { &u8(data.data) + l_start }
				} else {
					unsafe { nil }
				}
				b.add_span_raw(page_idx, ptr, line_len, box)!
				line_idx++
				if l_end >= p_end {
					break
				}
				l_start = l_end + 1
			}
		}
		if p_end >= data.len {
			break
		}
		p_start = p_end + 1
	}
}

fn is_md_hr(data []u8, start int, end int) bool {
	if end - start != 3 {
		return false
	}
	return data[start] == `-` && data[start + 1] == `-` && data[start + 2] == `-`
}

fn is_md_fence(data []u8, start int, end int) bool {
	if end - start < 3 {
		return false
	}
	return data[start] == 0x60 && data[start + 1] == 0x60 && data[start + 2] == 0x60
}

fn parse_markdown_into(mut b DocumentBuilder, data []u8, cfg OpenConfig) ! {
	_ = text.view_bytes(data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in markdown document')
	}
	mut page_idx := b.add_page(cfg.default_coords)!
	mut span_line_idx := 0
	mut pos := 0
	mut in_code := false
	for pos < data.len {
		mut l_end := pos
		for l_end < data.len && data[l_end] != `\n` {
			l_end++
		}
		mut t_end := l_end
		if t_end > pos && data[t_end - 1] == `\r` {
			t_end--
		}
		if !in_code && is_md_hr(data, pos, t_end) {
			page_idx = b.add_page(cfg.default_coords)!
			span_line_idx = 0
		} else if t_end > pos {
			if is_md_fence(data, pos, t_end) {
				in_code = !in_code
			}
			line_len := t_end - pos
			box := compute_line_box(span_line_idx, line_len, cfg.default_coords)
			b.add_span_raw(page_idx, unsafe { &u8(data.data) + pos }, line_len, box)!
			span_line_idx++
		}
		pos = if l_end < data.len { l_end + 1 } else { data.len }
	}
}

fn json_field_f64(obj json.JsonView, primary string, fallback string) !f64 {
	v := obj.get(primary) or {
		if fallback != '' {
			fb := obj.get(fallback) or {
				return errors.new_literal(err_corrupt_document, .invalid_input, 'missing numeric field in json_pages')
			}
			return fb.as_f64() or {
				errors.destroy_error(err)
				return errors.new_literal(err_corrupt_document, .invalid_input, 'invalid numeric field in json_pages')
			}
		}
		return errors.new_literal(err_corrupt_document, .invalid_input, 'missing numeric field in json_pages')
	}
	return v.as_f64() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_document, .invalid_input, 'invalid numeric field in json_pages')
	}
}

fn parse_json_pages_into(mut b DocumentBuilder, data []u8, cfg OpenConfig) ! {
	max_dim := if cfg.max_pages > cfg.max_spans_per_page {
		cfg.max_pages
	} else {
		cfg.max_spans_per_page
	}
	max_members := if max_dim > 256 { max_dim } else { 256 }
	mut max_tokens := 10_000_000
	if per_span := memory.checked_mul_u64(u64(cfg.max_spans_per_page), 16) {
		if per_page := memory.checked_add_u64(per_span, 16) {
			if all_pages := memory.checked_mul_u64(u64(cfg.max_pages), per_page) {
				if total_tokens := memory.checked_add_u64(all_pages, 64) {
					if total_tokens < u64(10_000_000) {
						max_tokens = if total_tokens > u64(4096) { int(total_tokens) } else { 4096 }
					}
				} else {
					errors.destroy_error(err)
				}
			} else {
				errors.destroy_error(err)
			}
		} else {
			errors.destroy_error(err)
		}
	} else {
		errors.destroy_error(err)
	}
	limits := json.JsonLimits{
		max_bytes:        cfg.max_input_bytes
		max_depth:        16
		max_tokens:       max_tokens
		max_string_bytes: cfg.max_input_bytes
		max_members:      max_members
	}
	mut jdoc := json.parse(data, limits, .reject) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == json.err_limit_exceeded || code == json.err_depth_exceeded {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'json_pages exceeds parser limits')
		}
		return errors.new_literal(err_corrupt_document, .invalid_input, 'malformed json_pages document')
	}
	defer {
		jdoc.destroy()
	}
	root := jdoc.root() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_document, .invalid_input, 'missing json_pages root')
	}
	if root.kind() != .object_val {
		return errors.new_literal(err_corrupt_document, .invalid_input, 'json_pages root must be an object')
	}
	pages_v := root.get('pages') or {
		return errors.new_literal(err_corrupt_document, .invalid_input, 'json_pages missing pages array')
	}
	if pages_v.kind() != .array_val {
		return errors.new_literal(err_corrupt_document, .invalid_input, 'json_pages pages must be an array')
	}
	n_pages := pages_v.len()
	for i := 0; i < n_pages; i++ {
		pv := pages_v.at(i) or {
			return errors.new_literal(err_corrupt_document, .invalid_input, 'invalid page entry')
		}
		if pv.kind() != .object_val {
			return errors.new_literal(err_corrupt_document, .invalid_input, 'page entry must be an object')
		}
		pw := json_field_f64(pv, 'width', '')!
		ph := json_field_f64(pv, 'height', '')!
		coords := CoordSpace{
			origin:      cfg.default_coords.origin
			unit:        cfg.default_coords.unit
			page_width:  pw
			page_height: ph
		}
		page_idx := b.add_page(coords)!
		if spans_v := pv.get('spans') {
			if spans_v.kind() != .array_val {
				return errors.new_literal(err_corrupt_document, .invalid_input, 'page spans must be an array')
			}
			n_spans := spans_v.len()
			for j := 0; j < n_spans; j++ {
				sv := spans_v.at(j) or {
					return errors.new_literal(err_corrupt_document, .invalid_input, 'invalid span entry')
				}
				if sv.kind() != .object_val {
					return errors.new_literal(err_corrupt_document, .invalid_input, 'span entry must be an object')
				}
				tv := sv.get('text') or {
					return errors.new_literal(err_corrupt_document, .invalid_input, 'span missing text')
				}
				span_text := tv.as_string() or {
					errors.destroy_error(err)
					return errors.new_literal(err_corrupt_document, .invalid_input, 'span text must be a string')
				}
				defer {
					if span_text.len > 0 {
						unsafe { span_text.free() }
					}
				}
				x := json_field_f64(sv, 'x', '')!
				y := json_field_f64(sv, 'y', '')!
				w := json_field_f64(sv, 'w', 'width')!
				h := json_field_f64(sv, 'h', 'height')!
				b.add_span(page_idx, span_text, SpanBox{
					x:      x
					y:      y
					width:  w
					height: h
				})!
			}
		}
	}
}

// parse_bytes parses a bounded byte slice according to cfg.format (.plain_text, .markdown_structured, .json_pages).
pub fn parse_bytes(data []u8, cfg OpenConfig) !Document {
	cfg.validate()!
	if u64(data.len) > cfg.max_input_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'input bytes exceed max_input_bytes')
	}
	if cfg.format == .custom_adapter {
		return errors.new_literal(err_unsupported_format, .unsupported, 'custom_adapter requires parse_bytes_with_adapter')
	}
	mut builder := new_document_builder(cfg)
	match cfg.format {
		.plain_text {
			parse_plain_text_into(mut builder, data, cfg) or {
				builder.destroy()
				return err
			}
		}
		.markdown_structured {
			parse_markdown_into(mut builder, data, cfg) or {
				builder.destroy()
				return err
			}
		}
		.json_pages {
			parse_json_pages_into(mut builder, data, cfg) or {
				builder.destroy()
				return err
			}
		}
		else {
			builder.destroy()
			return errors.new_literal(err_unsupported_format, .unsupported, 'unsupported document format')
		}
	}
	builder.finalize_pages() or {
		builder.destroy()
		return err
	}
	pages := builder.pages
	builder.initialized = false
	builder.pages = []StoredPage{}
	return Document{
		fmt:         cfg.format
		total:       u64(data.len)
		pages:       pages
		initialized: true
	}
}

// parse_bytes_with_adapter parses bounded bytes using an explicit FormatAdapterRef when cfg.format == .custom_adapter.
pub fn parse_bytes_with_adapter(data []u8, cfg OpenConfig, adapter FormatAdapterRef) !Document {
	cfg.validate()!
	adapter.validate()!
	if cfg.format != .custom_adapter {
		return errors.new_literal(err_unsupported_format, .unsupported, 'parse_bytes_with_adapter requires custom_adapter format')
	}
	if u64(data.len) > cfg.max_input_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'input bytes exceed max_input_bytes')
	}
	mut builder := &DocumentBuilder{
		cfg:         cfg
		pages:       []StoredPage{cap: if cfg.max_pages < 16 { cfg.max_pages } else { 16 }}
		initialized: true
	}
	unsafe {
		builder.pages.flags.set(.noslices)
	}
	defer {
		builder.destroy()
		unsafe { free(builder) }
	}
	adapter.parse_fn(adapter.self, data, cfg, mut builder)!
	builder.finalize_pages()!
	pages := builder.pages
	builder.initialized = false
	builder.pages = []StoredPage{}
	return Document{
		fmt:         cfg.format
		total:       u64(data.len)
		pages:       pages
		initialized: true
	}
}

// open reads up to cfg.max_input_bytes from path via streaming os.open/read (zero os.stat) and parses the Document.
pub fn open(path string, cfg OpenConfig) !Document {
	cfg.validate()!
	if path == '' {
		return errors.new_literal(err_invalid_input, .invalid_input, 'empty document path')
	}
	if path.len > os.max_path_len {
		return errors.new_literal(err_invalid_input, .invalid_input, 'document path exceeds max_path_len')
	}
	mut f := os.open(path) or {
		is_missing := err.code() == 2
		msg := err.msg()
		unsafe { msg.free() }
		errors.destroy_error(err)
		if is_missing {
			return errors.new_literal(err_not_found, .not_found, 'document file not found')
		}
		return errors.new_literal(err_io_failed, .unavailable, 'failed to open document file')
	}
	defer {
		f.close()
	}
	init_cap := if cfg.max_input_bytes < u64(65536) { int(cfg.max_input_bytes) + 1 } else { 65536 }
	mut buf := []u8{cap: init_cap}
	mut scratch := []u8{len: 4096}
	unsafe {
		buf.flags.set(.noslices)
	}
	defer {
		if buf.cap > 0 {
			unsafe { buf.free() }
		}
		if scratch.cap > 0 {
			unsafe { scratch.free() }
		}
	}
	mut total_read := u64(0)
	for {
		remaining := cfg.max_input_bytes - total_read
		to_read := if remaining >= u64(4095) { 4096 } else { int(remaining) + 1 }
		mut slice := unsafe { scratch[..to_read] }
		n := f.read(mut slice) or {
			if err is os.Eof {
				errors.destroy_error(err)
				break
			}
			errors.destroy_error(err)
			return errors.new_literal(err_io_failed, .unavailable, 'failed to read document file')
		}
		if n <= 0 {
			break
		}
		total_read = memory.checked_add_u64(total_read, u64(n)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'document file size overflow')
		}
		if total_read > cfg.max_input_bytes {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'document file exceeds max_input_bytes')
		}
		for i := 0; i < n; i++ {
			buf << scratch[i]
		}
	}
	return parse_bytes(buf, cfg)
}

// is_valid reports whether d is initialized.
pub fn (d &Document) is_valid() bool {
	return d.initialized
}

// has_builtin_pdf_parser reports whether app.documents includes a native PDF/DOCX parser (always false).
pub fn (d &Document) has_builtin_pdf_parser() bool {
	_ = d
	return false
}

// format returns the DocumentFormat used to ingest d.
pub fn (d &Document) format() DocumentFormat {
	return d.fmt
}

// page_count returns the number of pages in d.
pub fn (d &Document) page_count() int {
	return d.pages.len
}

// total_bytes returns the ingested byte count.
pub fn (d &Document) total_bytes() u64 {
	return d.total
}

// page returns a borrowed PageView for 0-based index, failing closed on out-of-bounds.
pub fn (d &Document) page(index int) !PageView {
	if !d.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized document')
	}
	if index < 0 || index >= d.pages.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'page index out of bounds')
	}
	return PageView{
		page_ptr: &d.pages[index]
		valid:    true
	}
}

// destroy frees all owned pages and spans idempotently under -gc none.
pub fn (mut d Document) destroy() {
	if !d.initialized {
		return
	}
	d.initialized = false
	free_stored_pages(mut d.pages)
	d = Document{}
}

// ChunkerConfig configures overlapping grapheme or search.analyzer token window splitting.
// Zero value fails closed on validate(). Enforces 0 <= overlap < window_size.
pub struct ChunkerConfig {
pub:
	mode            ChunkMode
	window_size     int
	overlap         int
	max_chunks      int
	max_input_bytes int
	analyzer_cfg    analyzer.AnalyzerConfig
}

// validate enforces non-unset mode, positive window_size, 0 <= overlap < window_size, and valid analyzer_cfg for .token_window.
pub fn (c ChunkerConfig) validate() ! {
	if c.mode == .unset || c.window_size <= 0 || c.overlap < 0 || c.overlap >= c.window_size
		|| c.max_chunks <= 0 || c.max_input_bytes <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid chunker config')
	}
	if c.mode == .token_window {
		c.analyzer_cfg.validate() or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid analyzer config for token_window chunker')
		}
	}
}

// Chunk is a 0-heap value describing one chunk's exact byte span, unit window, overlap, and page index.
pub struct Chunk {
pub:
	index         int
	byte_start    int
	byte_end      int
	unit_start    int
	unit_end      int
	overlap_units int
	page_index    int
}

// byte_range returns a validated half-open base.types.Range[int] covering [byte_start, byte_end).
pub fn (c Chunk) byte_range() !types.Range[int] {
	return types.range[int](c.byte_start, c.byte_end)
}

// ChunkList owns the computed sequence of Chunks.
// Single owner; call destroy() idempotently under -gc none.
pub struct ChunkList {
mut:
	items       []Chunk
	initialized bool
}

// is_valid reports whether cl is initialized.
pub fn (cl &ChunkList) is_valid() bool {
	return cl.initialized
}

// len returns the number of chunks in cl.
pub fn (cl &ChunkList) len() int {
	return cl.items.len
}

// at returns the Chunk at index or err_out_of_bounds.
pub fn (cl &ChunkList) at(index int) !Chunk {
	if !cl.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized chunk list')
	}
	if index < 0 || index >= cl.items.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'chunk index out of bounds')
	}
	return cl.items[index]
}

// slice_text returns a newly owned UTF-8-boundary-checked substring of src for chunk index.
pub fn (cl &ChunkList) slice_text(src string, index int) !string {
	c := cl.at(index)!
	tv := text.view(src) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 source text')
	}
	sub := tv.slice_bytes(c.byte_start, c.byte_end) or {
		errors.destroy_error(err)
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'chunk offsets out of bounds or not char boundary')
	}
	return sub.as_str().clone()
}

// destroy frees the owned chunk slice idempotently under -gc none.
pub fn (mut cl ChunkList) destroy() {
	if !cl.initialized {
		return
	}
	cl.initialized = false
	if cl.items.cap > 0 {
		unsafe { cl.items.free() }
	}
	cl = ChunkList{}
}

// Chunker splits UTF-8 text or Documents into deterministic overlapping windows.
// Single owner; call destroy() idempotently under -gc none.
pub struct Chunker {
mut:
	cfg         ChunkerConfig
	ana         analyzer.Analyzer
	has_ana     bool
	initialized bool
}

// new_chunker constructs a validated Chunker (initializing search.analyzer.Analyzer for .token_window).
pub fn new_chunker(cfg ChunkerConfig) !Chunker {
	cfg.validate()!
	if cfg.mode == .token_window {
		ana := analyzer.new_analyzer(cfg.analyzer_cfg) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_config, .invalid_input, 'failed to construct search analyzer')
		}
		return Chunker{
			cfg:         cfg
			ana:         ana
			has_ana:     true
			initialized: true
		}
	}
	return Chunker{
		cfg:         cfg
		has_ana:     false
		initialized: true
	}
}

// is_valid reports whether c is initialized.
pub fn (c &Chunker) is_valid() bool {
	return c.initialized
}

fn collect_grapheme_spans(tv text.TextView) []text.Grapheme {
	mut spans := []text.Grapheme{cap: 32}
	unsafe {
		spans.flags.set(.noslices)
	}
	for g in tv.graphemes() {
		spans << g
	}
	return spans
}

fn (c &Chunker) append_chunks_for_page(input string, tv text.TextView, page_idx int, mut items []Chunk) ! {
	stride := c.cfg.window_size - c.cfg.overlap
	if c.cfg.mode == .grapheme_window {
		mut spans := collect_grapheme_spans(tv)
		total := spans.len
		if total == 0 {
			if spans.cap > 0 {
				unsafe { spans.free() }
			}
			return
		}
		mut u := 0
		mut local_idx := 0
		for u < total {
			if items.len >= c.cfg.max_chunks {
				if spans.cap > 0 {
					unsafe { spans.free() }
				}
				return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'chunk count exceeds max_chunks')
			}
			u_end := if u + c.cfg.window_size < total { u + c.cfg.window_size } else { total }
			b_start := spans[u].start
			b_end := spans[u_end - 1].end
			win_len := u_end - u
			ov := if local_idx == 0 {
				0
			} else if c.cfg.overlap < win_len {
				c.cfg.overlap
			} else {
				win_len
			}
			items << Chunk{
				index:         items.len
				byte_start:    b_start
				byte_end:      b_end
				unit_start:    u
				unit_end:      u_end
				overlap_units: ov
				page_index:    page_idx
			}
			if u_end == total {
				break
			}
			u += stride
			local_idx++
		}
		if spans.cap > 0 {
			unsafe { spans.free() }
		}
		return
	}
	mut ts := c.ana.analyze(input) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == analyzer.err_limit_exceeded {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'analyzer token limit exceeded')
		}
		if code == analyzer.err_invalid_utf8 {
			return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in analyzer input')
		}
		return errors.new_literal(err_invalid_input, .invalid_input, 'analyzer failed on input')
	}
	defer {
		ts.destroy()
	}
	total := ts.len()
	if total == 0 {
		return
	}
	mut u := 0
	mut local_idx := 0
	for u < total {
		if items.len >= c.cfg.max_chunks {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'chunk count exceeds max_chunks')
		}
		u_end := if u + c.cfg.window_size < total { u + c.cfg.window_size } else { total }
		m_start := ts.meta(u) or {
			errors.destroy_error(err)
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'token meta start out of bounds')
		}
		m_end := ts.meta(u_end - 1) or {
			errors.destroy_error(err)
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'token meta end out of bounds')
		}
		b_start := m_start.offset_start
		b_end := m_end.offset_end
		win_len := u_end - u
		ov := if local_idx == 0 {
			0
		} else if c.cfg.overlap < win_len {
			c.cfg.overlap
		} else {
			win_len
		}
		items << Chunk{
			index:         items.len
			byte_start:    b_start
			byte_end:      b_end
			unit_start:    u
			unit_end:      u_end
			overlap_units: ov
			page_index:    page_idx
		}
		if u_end == total {
			break
		}
		u += stride
		local_idx++
	}
}

// split partitions valid UTF-8 input into overlapping grapheme or token Chunks (page_index = 0).
pub fn (c &Chunker) split(input string) !ChunkList {
	if !c.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized chunker')
	}
	if input.len > c.cfg.max_input_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'chunker input exceeds max_input_bytes')
	}
	tv := text.view(input) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in chunker input')
	}
	if input == '' {
		return ChunkList{
			items:       []Chunk{}
			initialized: true
		}
	}
	mut items := []Chunk{cap: 16}
	unsafe {
		items.flags.set(.noslices)
	}
	mut ok := false
	defer {
		if !ok && items.cap > 0 {
			unsafe { items.free() }
		}
	}
	c.append_chunks_for_page(input, tv, 0, mut items)!
	ok = true
	return ChunkList{
		items:       items
		initialized: true
	}
}

// split_document partitions every page of doc into Chunks tagged with their exact 0-based page_index.
pub fn (c &Chunker) split_document(doc &Document) !ChunkList {
	if !c.initialized || doc == unsafe { nil } || !doc.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized chunker or document')
	}
	mut items := []Chunk{cap: 16}
	unsafe {
		items.flags.set(.noslices)
	}
	mut ok := false
	defer {
		if !ok && items.cap > 0 {
			unsafe { items.free() }
		}
	}
	n_pages := doc.page_count()
	for p := 0; p < n_pages; p++ {
		pv := doc.page(p)!
		page_txt := pv.text_view()
		if page_txt == '' {
			continue
		}
		if page_txt.len > c.cfg.max_input_bytes {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'document page exceeds max_input_bytes')
		}
		tv := text.view(page_txt) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in document page')
		}
		c.append_chunks_for_page(page_txt, tv, p, mut items)!
	}
	ok = true
	return ChunkList{
		items:       items
		initialized: true
	}
}

// destroy releases the optional search.analyzer.Analyzer idempotently under -gc none.
pub fn (mut c Chunker) destroy() {
	if !c.initialized {
		return
	}
	c.initialized = false
	if c.has_ana {
		c.ana.destroy()
		c.has_ana = false
	}
	c = Chunker{}
}

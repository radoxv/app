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
	text   string
mut:
	spans []StoredSpan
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

// add_page starts a new bounded page with explicit CoordSpace.
pub fn (mut b DocumentBuilder) add_page(coords CoordSpace) !int {
	_ = b
	coords.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'documents.DocumentBuilder.add_page not implemented in phase 3 interface')
}

// add_span appends a validated UTF-8 text span to page_idx with explicit SpanBox coordinates.
pub fn (mut b DocumentBuilder) add_span(page_idx int, span_text string, bounds SpanBox) ! {
	_ = b
	_ = page_idx
	_ = span_text
	_ = bounds
	return errors.new_literal(err_uninitialized, .unavailable, 'documents.DocumentBuilder.add_span not implemented in phase 3 interface')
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

fn free_stored_pages(mut pages []StoredPage) {
	for i := 0; i < pages.len; i++ {
		if pages[i].text.len > 0 {
			unsafe { pages[i].text.free() }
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

// parse_bytes parses a bounded byte slice according to cfg.format (.plain_text, .markdown_structured, .json_pages).
pub fn parse_bytes(data []u8, cfg OpenConfig) !Document {
	cfg.validate()!
	_ = data
	_ = json.DuplicateKeyPolicy.reject
	_ = text.TextLimits{}
	_ = memory.err_overflow
	return errors.new_literal(err_uninitialized, .unavailable, 'documents.parse_bytes not implemented in phase 3 interface')
}

// parse_bytes_with_adapter parses bounded bytes using an explicit FormatAdapterRef when cfg.format == .custom_adapter.
pub fn parse_bytes_with_adapter(data []u8, cfg OpenConfig, adapter FormatAdapterRef) !Document {
	cfg.validate()!
	adapter.validate()!
	_ = data
	return errors.new_literal(err_uninitialized, .unavailable, 'documents.parse_bytes_with_adapter not implemented in phase 3 interface')
}

// open reads up to cfg.max_input_bytes from path via streaming os.open/read (zero os.stat) and parses the Document.
pub fn open(path string, cfg OpenConfig) !Document {
	cfg.validate()!
	if path == '' {
		return errors.new_literal(err_invalid_input, .invalid_input, 'empty document path')
	}
	_ = os.max_path_len
	return errors.new_literal(err_uninitialized, .unavailable, 'documents.open not implemented in phase 3 interface')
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
	return errors.new_literal(err_uninitialized, .unavailable, 'documents.new_chunker not implemented in phase 3 interface')
}

// is_valid reports whether c is initialized.
pub fn (c &Chunker) is_valid() bool {
	return c.initialized
}

// split partitions valid UTF-8 input into overlapping grapheme or token Chunks (page_index = 0).
pub fn (c &Chunker) split(input string) !ChunkList {
	_ = c
	_ = input
	return errors.new_literal(err_uninitialized, .unavailable, 'documents.Chunker.split not implemented in phase 3 interface')
}

// split_document partitions every page of doc into Chunks tagged with their exact 0-based page_index.
pub fn (c &Chunker) split_document(doc &Document) !ChunkList {
	_ = c
	_ = doc
	return errors.new_literal(err_uninitialized, .unavailable, 'documents.Chunker.split_document not implemented in phase 3 interface')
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

# Module `app.documents` — Bounded Document Ingestion, Layout Spans & Chunking

- **V6 Surface:** `documents` (P2)
- **Error Code Range:** `160500..160599`
- **DRIFT Contract:** [`.drift/contracts/app-documents.toml`](../../.drift/contracts/app-documents.toml)
- **Runtime Imports:** `base.errors`, `base.types`, `codec.json`, `codec.text`, `math`, `memory`, `os`, `search.analyzer`

## Purpose

Ingests bounded documents from byte buffers or files (streaming via `os.open` +
`read` without `os.stat`), normalizes pages into explicit `CoordSpace` boxes
and layout-aware `TextSpan`s, supports pluggable external `FormatAdapterRef`
parsers for binary document formats (PDF/DOCX/HTML), and splits text or whole
documents into deterministic, UTF-8-boundary-safe overlapping windows using
either UAX #29 graphemes (`codec.text`) or versioned tokens
(`search.analyzer`) for `search` and local AI pipelines.

## Error Codes

| Constant | Code | Category | Meaning |
| --- | --- | --- | --- |
| `err_invalid_config` | `160501` | `invalid_input` | Invalid `OpenConfig`, `CoordSpace`, or `ChunkerConfig` (`overlap >= window_size`) |
| `err_uninitialized` | `160502` | `invalid_input` | Zero-value or destroyed `Document`, `PageView`, `Chunker`, or `ChunkList` |
| `err_invalid_input` | `160503` | `invalid_input` | Empty path or invalid input argument |
| `err_invalid_utf8` | `160504` | `invalid_input` | Input contains invalid UTF-8 byte sequences |
| `err_out_of_bounds` | `160505` | `invalid_input` | Page/span/chunk index or `SpanBox` outside page bounds |
| `err_limit_exceeded` | `160506` | `limit_exceeded` | Input bytes, pages, spans, or chunks exceed configured cap |
| `err_unsupported_format` | `160507` | `unsupported` | Missing `FormatAdapterRef` or unsupported `DocumentFormat` |
| `err_corrupt_document` | `160508` | `invalid_input` | Malformed JSON/structured document or non-finite box coordinate |
| `err_io_failed` | `160509` | `unavailable` | File read failure during bounded `open()` |
| `err_not_found` | `160510` | `not_found` | Target document file not found |

## Public API Summary

- Enums (`.unset` first): `DocumentFormat`, `CoordOrigin`, `CoordUnit`, `ChunkMode`, `DiffOpKind`
- Coordinates & spans: `CoordSpace` (`validate() !`), `SpanBox` (`validate(space) !`), `TextSpanView`, `PageView` (`page_number`, `coord_space`, `span_count`, `span_at(i) !TextSpanView`, `text_view() string`)
- Document & ingestion:
  - `OpenConfig` (`format`, `max_input_bytes`, `max_pages`, `max_spans_per_page`, `default_coords`, `validate() !`)
  - `DocumentBuilder` (used by `FormatAdapterRef` implementations)
  - `FormatParseFn`, `FormatAdapterRef` (`validate() !`)
  - `parse_bytes(data []u8, cfg OpenConfig) !Document`
  - `parse_bytes_with_adapter(data []u8, cfg OpenConfig, adapter FormatAdapterRef) !Document`
  - `open(path string, cfg OpenConfig) !Document`
  - `Document`: `is_valid`, `has_builtin_pdf_parser() bool` (always `false`), `format`, `page_count`, `page(index int) !PageView`, `total_bytes`, `destroy`
- Overlapping Chunker:
  - `ChunkerConfig` (`mode`, `window_size`, `overlap`, `max_chunks`, `max_input_bytes`, `analyzer_cfg`, `validate() !`)
  - `Chunk` (value type: `index`, `byte_start`, `byte_end`, `unit_start`, `unit_end`, `overlap_units`, `page_index`, `byte_range() !types.Range[int]`)
  - `ChunkList` (`len`, `at(i) !Chunk`, `slice_text(src string, i int) !string`, `destroy`)
  - `Chunker` (`new_chunker`, `split(text string) !ChunkList`, `split_document(doc &Document) !ChunkList`, `destroy`)
- Myers $O(ND)$ Sequence, Line, Token & Document Diff (`documents/diff.v`):
  - `DiffConfig` (`max_items`, `max_d`, `max_trace_bytes`, `validate() !` with checked $2D+1$ / coordinate overflow guards)
  - `DiffOp` (value type: `kind`, `old_start`, `old_end`, `new_start`, `new_end`, `insert_offset`)
  - `DiffScript` (`is_valid`, `distance`, `old_len`, `new_len`, `op_count`, `op_at(i) !DiffOp`, `inserted_count`, `inserted_view(i) !string`, `trace_bytes`, `destroy`)
  - `DiffSequence` (`is_valid`, `len`, `at(i) !string`, `destroy`)
  - `diff_sequences(old_items []string, new_items []string, cfg DiffConfig) !DiffScript`
  - `apply_diff_sequences(old_items []string, script &DiffScript) !DiffSequence`
  - `diff_lines(old_text string, new_text string, cfg DiffConfig) !DiffScript`
  - `apply_diff_lines(old_text string, script &DiffScript) !string`
  - `diff_tokens(old_text string, new_text string, ana_cfg analyzer.AnalyzerConfig, cfg DiffConfig) !DiffScript`
  - `diff_document_lines(old_doc &Document, new_doc &Document, cfg DiffConfig) !DiffScript`

## Ownership, Concurrency & Honest Boundaries

- `PageView` and `TextSpanView` borrow from their owning `Document` with 0 heap
  allocation and must not outlive `doc.destroy()`.
- `DiffScript` and `DiffSequence` are single-owner types with idempotent
  `destroy()` under `-gc none`; `DiffScript.inserted_view(i)` and
  `DiffSequence.at(i)` return borrowed views valid until `destroy()`.
- `diff_*` uses a parity-compressed triangular fixed-block trace arena
  ($\frac{(D+1)(D+2)}{2}$ `i32` slots, effective triangular ceiling
  $D \le 65{,}534$) freed before return; allocated `i32` backing storage never
  exceeds `max_trace_bytes` (zero geometric doubling overgrowth), and calls
  fail closed with `err_limit_exceeded` whenever minimum distance exceeds
  `max_d` or trace requirements exceed `max_trace_bytes`.
- `apply_diff_sequences` and `apply_diff_lines` verify both element count and
  a length-delimited 64-bit FNV-1a content digest of the old sequence
  (`err_invalid_input` on mismatch). `diff_lines` preserves LF, CRLF, and
  absent trailing newlines for exact byte-for-byte `apply_diff_lines`
  round-trips; `diff_tokens` operates on `search.analyzer`-normalized terms
  (round-trippable via `apply_diff_sequences` over the normalized token stream,
  not raw source text); `diff_document_lines` flattens per-page lines across
  all pages (page-break-insensitive; applicable via `apply_diff_sequences` over
  the same flattened per-page line sequence).
- Built-in parsers cover `.plain_text`, `.markdown_structured`, and
  `.json_pages` (`codec.json.parse(..., .reject)`). External binary formats
  (PDF/DOCX/OCR) cross `FormatAdapterRef`; `has_builtin_pdf_parser()` returns
  `false`.
- `ChunkerConfig.validate()` enforces `0 <= overlap < window_size`, guaranteeing
  strict monotonic progress and finite chunk counts on every valid input.

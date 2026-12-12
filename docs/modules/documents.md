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

- Enums (`.unset` first): `DocumentFormat`, `CoordOrigin`, `CoordUnit`, `ChunkMode`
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

## Ownership, Concurrency & Honest Boundaries

- `PageView` and `TextSpanView` borrow from their owning `Document` with 0 heap
  allocation and must not outlive `doc.destroy()`.
- Built-in parsers cover `.plain_text`, `.markdown_structured`, and
  `.json_pages` (`codec.json.parse(..., .reject)`). External binary formats
  (PDF/DOCX/OCR) cross `FormatAdapterRef`; `has_builtin_pdf_parser()` returns
  `false`.
- `ChunkerConfig.validate()` enforces `0 <= overlap < window_size`, guaranteeing
  strict monotonic progress and finite chunk counts on every valid input.

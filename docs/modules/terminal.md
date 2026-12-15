# Module `app.terminal` — CLI, Unicode-Width Tables, Diff Screen & Progress

- **V6 Surface:** `terminal` (P2)
- **Error Code Range:** `160200..160299`
- **DRIFT Contract:** [`.drift/contracts/app-terminal.toml`](../../.drift/contracts/app-terminal.toml)
- **Runtime Imports:** `app`, `base.context as bctx`, `base.errors`, `codec.json`, `codec.text`, `memory`, `observe`, `strconv`, `sync`

## Purpose

Provides deterministic CLI argument parsing with strict stdout-data /
stderr-diagnostics separation and stable POSIX exit codes, explicit
`TerminalCaps` honoring `NO_COLOR` and non-TTY modes, Unicode East Asian and
grapheme display-width measurement, width-bounded text and RFC 8259 JSON
`Table` rendering, double-buffered diff-rendering `Screen`, and monotonic
rate-limited `Progress` that never pollutes machine-readable output.

## Error Codes & Exit Codes

- Exit codes: `exit_ok = 0`, `exit_error = 1`, `exit_usage = 2`, `exit_canceled = 130`.

| Constant | Code | Category | Meaning |
| --- | --- | --- | --- |
| `err_invalid_config` | `160201` | `invalid_input` | `.unset` policy/mode or non-positive config bounds |
| `err_uninitialized` | `160202` | `invalid_input` | Zero-value or destroyed `Cli`/`Table`/`Screen`/`Progress` |
| `err_invalid_input` | `160203` | `invalid_input` | Invalid argument, flag value, or table width |
| `err_unknown_command` | `160204` | `invalid_input` | Unregistered CLI subcommand |
| `err_unknown_flag` | `160205` | `invalid_input` | Unregistered CLI flag |
| `err_missing_flag_value` | `160206` | `invalid_input` | Flag requires a value or required flag omitted |
| `err_duplicate_spec` | `160207` | `conflict` | Duplicate command or flag name/short |
| `err_limit_exceeded` | `160208` | `limit_exceeded` | Commands, args, rows, cells, or output bytes exceeded ceiling |
| `err_buffer_too_small` | `160209` | `limit_exceeded` | Destination `dst` smaller than required output (error-atomic) |
| `err_out_of_bounds` | `160210` | `invalid_input` | Screen cell coordinates out of bounds |
| `err_invalid_utf8` | `160211` | `invalid_input` | Invalid UTF-8 text input |
| `err_handler_failed` | `160212` | `unavailable` | Command handler execution failed |

## Public API Summary

- Capabilities & policy: `ColorPolicy`, `OutputFormat`, `TtyMode`, `TerminalCaps` (`validate() !`, `effective_color() ColorPolicy`)
- Unicode width & health formatting: `display_width(s string) !int`, `format_health_report_into(report &app.HealthReport, mut dst []u8, format OutputFormat) !int`
- CLI: `FlagKind`, `FlagSpec`, `CommandHandlerFn`, `CommandSpec`, `CliConfig` (`validate() !`), `ParsedArgs` (`command_name`, `is_help_requested`, `get_bool`, `get_string`, `get_int`, `positional_count`, `positional_at`, `destroy`), `CliStreams` (`write_stdout`, `write_stderr`, `destroy`), `RunOutcome` (`exit_code`, `stdout`, `stderr`, `destroy`), `Cli` (`new_cli`, `add_command`, `parse`, `run`, `destroy`)
- Table: `ColumnAlign`, `TruncatePolicy`, `TableConfig` (`validate() !`), `Table` (`new_table`, `set_headers`, `add_row`, `render_into(mut dst []u8, width int) !int`, `destroy`)
- Screen: `Cell` (value type: `rune_val u32`, `width u8`, `fg u8`, `bg u8`, `attrs u8`), `ScreenConfig` (`validate() !`), `DiffReport`, `Screen` (`new_screen`, `set_cell`, `write_text`, `clear_back`, `draw_diff_into(mut dst []u8) !DiffReport`, `destroy`)
- Progress: `ProgressConfig` (`validate() !`), `ProgressOutcome`, `Progress` (`new_progress`, `update_into(current u64, mut dst []u8) !ProgressOutcome`, `destroy`)

## Ownership, Concurrency & Honest Boundaries

- `terminal` never implicitly reads `os.getenv('NO_COLOR')` or invokes raw
  termios ioctls inside library logic; callers construct `TerminalCaps`
  explicitly at the process boundary so every behavior is deterministic and
  100% testable.
- `Table.render_into`, `Screen.draw_diff_into`, and `Progress.update_into`
  check `dst.len` upfront and leave `dst` untouched on `err_buffer_too_small`.
- When `caps.effective_color() != .disabled`, `Screen.draw_diff_into` applies
  run-length encoding of SGR `fg`/`bg` style changes (beginning with
  `\x1b[0;38;5;...` to clear any externally inherited SGR attributes) and safe
  same-row cursor elision only when both adjacent cells are unambiguous width-1
  printable ASCII (`0x20..0x7e`, no stored cluster) strictly before
  `min(cfg.width, caps.width)`, with a single trailing `\x1b[0m` reset at frame
  end; when color is disabled (`NO_COLOR`, `.non_tty`, `.disabled`, or
  `.json_machine`), output remains byte-for-byte `y,x:c\n`.
- Directory name `terminal/` avoids shadowing `vlib/term`.

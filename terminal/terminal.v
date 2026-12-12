// Module terminal provides deterministic CLI argument parsing with strict
// stdout/stderr separation and stable POSIX exit codes, explicit TerminalCaps
// honoring NO_COLOR and non-TTY modes, Unicode East Asian / grapheme display
// width, width-bounded text & RFC 8259 JSON Table rendering, double-buffered
// diff-rendering Screen, and monotonic rate-limited Progress.
module terminal

import app
import base.context as bctx
import base.errors
import codec.json
import codec.text
import memory
import observe
import sync

// Stable POSIX-aligned exit codes.
pub const exit_ok = 0
pub const exit_error = 1
pub const exit_usage = 2
pub const exit_canceled = 130

// Local stable error codes for module app.terminal (160200..160299).
pub const err_invalid_config = 160201
pub const err_uninitialized = 160202
pub const err_invalid_input = 160203
pub const err_unknown_command = 160204
pub const err_unknown_flag = 160205
pub const err_missing_flag_value = 160206
pub const err_duplicate_spec = 160207
pub const err_limit_exceeded = 160208
pub const err_buffer_too_small = 160209
pub const err_out_of_bounds = 160210
pub const err_invalid_utf8 = 160211
pub const err_handler_failed = 160212

// Cell attribute bit flags.
pub const attr_bold = u8(1) << 0
pub const attr_underline = u8(1) << 1
pub const attr_reverse = u8(1) << 2

// ColorPolicy selects explicit ANSI color capability. Zero value .unset fails closed.
pub enum ColorPolicy {
	unset
	disabled
	ansi_16
	ansi_256
	truecolor
}

// OutputFormat selects human-readable text vs machine-readable JSON output. Zero value .unset fails closed.
pub enum OutputFormat {
	unset
	human_text
	json_machine
}

// TtyMode declares whether stdout is connected to an interactive terminal. Zero value .unset fails closed.
pub enum TtyMode {
	unset
	interactive_tty
	non_tty
}

// FlagKind selects the typed value expected by a CLI flag. Zero value .unset fails closed.
pub enum FlagKind {
	unset
	flag_bool
	flag_string
	flag_int
}

// ColumnAlign selects horizontal text alignment in a Table column. Zero value .unset fails closed.
pub enum ColumnAlign {
	unset
	left
	right
}

// TruncatePolicy selects behavior when a table cell exceeds column width. Zero value .unset fails closed.
pub enum TruncatePolicy {
	unset
	clip
	ellipsis
	error_on_overflow
}

// TerminalCaps declares explicit terminal environment policies (zero hidden env sniffing).
// Zero value fails closed on validate().
pub struct TerminalCaps {
pub:
	tty          TtyMode
	color        ColorPolicy
	output       OutputFormat
	width        int
	height       int
	no_color_env bool
}

// validate enforces non-unset policies and positive dimensions.
pub fn (c TerminalCaps) validate() ! {
	if c.tty == .unset || c.color == .unset || c.output == .unset || c.width <= 0
		|| c.height <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid terminal capabilities')
	}
}

// effective_color returns c.color only for explicit .human_text on an interactive TTY without NO_COLOR;
// returns .disabled for .unset, .non_tty, .json_machine, or no_color_env.
pub fn (c TerminalCaps) effective_color() ColorPolicy {
	if c.no_color_env || c.tty != .interactive_tty || c.output != .human_text
		|| c.color == .disabled || c.color == .unset {
		return .disabled
	}
	return c.color
}

// display_width returns the terminal column width of a valid UTF-8 string.
// Rejects invalid UTF-8 fail-closed with err_invalid_utf8.
pub fn display_width(s string) !int {
	_ = text.view(s) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in display_width')
	}
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.display_width not implemented in phase 3 interface')
}

// format_health_report_into serializes an app.HealthReport as human text or RFC 8259 JSON into dst (error-atomic).
pub fn format_health_report_into(report &app.HealthReport, mut dst []u8, format OutputFormat) !int {
	_ = report
	_ = dst
	_ = format
	_ = json.EscapePolicy.minimal
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.format_health_report_into not implemented in phase 3 interface')
}

// FlagSpec defines one named CLI flag (optional single ASCII short flag).
pub struct FlagSpec {
pub:
	name     string
	short    u8
	kind     FlagKind
	required bool
	help     string
}

// validate checks safe ASCII flag name, optional alphanumeric short flag, and non-unset FlagKind.
pub fn (f FlagSpec) validate() ! {
	if f.name.len == 0 || f.kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid flag spec')
	}
	for i := 0; i < f.name.len; i++ {
		b := f.name[i]
		is_ok := (b >= `a` && b <= `z`) || (b >= `0` && b <= `9`) || b == `-` || b == `_`
		if !is_ok {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid character in flag name')
		}
	}
	if f.short != 0 {
		is_s := (f.short >= `a` && f.short <= `z`) || (f.short >= `A` && f.short <= `Z`)
			|| (f.short >= `0` && f.short <= `9`)
		if !is_s {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid short flag character')
		}
	}
}

struct ParsedFlag {
	name     string
	kind     FlagKind
	bool_val bool
	int_val  i64
	str_val  string
}

// ParsedArgs holds validated command name, typed flag values, and positional arguments.
// Single owner; call destroy() idempotently under -gc none.
pub struct ParsedArgs {
mut:
	cmd_name    string
	flags       []ParsedFlag
	positionals []string
	help_req    bool
	initialized bool
}

// is_valid reports whether p is initialized.
pub fn (p &ParsedArgs) is_valid() bool {
	return p.initialized
}

// command_name returns a borrowed view of the matched command name.
pub fn (p &ParsedArgs) command_name() string {
	return p.cmd_name
}

// is_help_requested reports whether --help / -h was passed.
pub fn (p &ParsedArgs) is_help_requested() bool {
	return p.help_req
}

// get_bool returns the parsed boolean flag value, or none if not set.
pub fn (p &ParsedArgs) get_bool(name string) ?bool {
	for f in p.flags {
		if f.name == name && f.kind == .flag_bool {
			return f.bool_val
		}
	}
	return none
}

// get_string returns a borrowed view of the parsed string flag value, or none if not set.
pub fn (p &ParsedArgs) get_string(name string) ?string {
	for f in p.flags {
		if f.name == name && f.kind == .flag_string {
			return f.str_val
		}
	}
	return none
}

// get_int returns the parsed integer flag value, or none if not set.
pub fn (p &ParsedArgs) get_int(name string) ?i64 {
	for f in p.flags {
		if f.name == name && f.kind == .flag_int {
			return f.int_val
		}
	}
	return none
}

// positional_count returns the number of positional arguments.
pub fn (p &ParsedArgs) positional_count() int {
	return p.positionals.len
}

// positional_at returns a borrowed view of positional argument i, or none if out of bounds.
pub fn (p &ParsedArgs) positional_at(index int) ?string {
	if index < 0 || index >= p.positionals.len {
		return none
	}
	return p.positionals[index]
}

// destroy frees all owned strings and slices idempotently under -gc none.
pub fn (mut p ParsedArgs) destroy() {
	if !p.initialized {
		return
	}
	p.initialized = false
	if p.cmd_name.len > 0 {
		unsafe { p.cmd_name.free() }
	}
	for i := 0; i < p.flags.len; i++ {
		if p.flags[i].name.len > 0 {
			unsafe { p.flags[i].name.free() }
		}
		if p.flags[i].str_val.len > 0 {
			unsafe { p.flags[i].str_val.free() }
		}
	}
	if p.flags.cap > 0 {
		unsafe { p.flags.free() }
	}
	if p.positionals.cap > 0 {
		unsafe { p.positionals.free() }
	}
	p = ParsedArgs{}
}

// CliStreams separates bounded stdout data from stderr diagnostics.
// Single owner; call destroy() idempotently under -gc none.
pub struct CliStreams {
	max_bytes int
mut:
	out_buf     []u8
	err_buf     []u8
	initialized bool
}

// write_stdout appends data bytes to the stdout buffer (error-atomic on limit overflow).
pub fn (mut s CliStreams) write_stdout(data []u8) ! {
	_ = s
	_ = data
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.write_stdout not implemented in phase 3 interface')
}

// write_stderr appends diagnostic bytes to the stderr buffer (error-atomic on limit overflow).
pub fn (mut s CliStreams) write_stderr(data []u8) ! {
	_ = s
	_ = data
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.write_stderr not implemented in phase 3 interface')
}

// destroy frees stdout and stderr buffers idempotently under -gc none.
pub fn (mut s CliStreams) destroy() {
	if !s.initialized {
		return
	}
	s.initialized = false
	if s.out_buf.cap > 0 {
		unsafe { s.out_buf.free() }
	}
	if s.err_buf.cap > 0 {
		unsafe { s.err_buf.free() }
	}
	s = CliStreams{}
}

// CommandHandlerFn executes one parsed CLI command and returns a POSIX exit code.
pub type CommandHandlerFn = fn (mut ctx bctx.Context, parsed &ParsedArgs, mut streams CliStreams, user_data voidptr) !int

// CommandSpec registers one CLI subcommand, its typed flags, and handler callback.
pub struct CommandSpec {
pub:
	name      string
	summary   string
	flags     []FlagSpec
	handler   CommandHandlerFn = unsafe { nil }
	user_data voidptr
}

// validate checks safe command name, valid flags without duplicates, and non-nil handler.
pub fn (c CommandSpec) validate() ! {
	if c.name.len == 0 || c.handler == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid command spec')
	}
	for i := 0; i < c.name.len; i++ {
		b := c.name[i]
		is_ok := (b >= `a` && b <= `z`) || (b >= `0` && b <= `9`) || b == `-` || b == `_`
		if !is_ok {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid character in command name')
		}
	}
	for i := 0; i < c.flags.len; i++ {
		c.flags[i].validate()!
		for j := i + 1; j < c.flags.len; j++ {
			if c.flags[i].name == c.flags[j].name
				|| (c.flags[i].short != 0 && c.flags[i].short == c.flags[j].short) {
				return errors.new_literal(err_duplicate_spec, .conflict, 'duplicate flag in command spec')
			}
		}
	}
}

// CliConfig configures a bounded CLI dispatcher. Zero value fails closed on validate().
pub struct CliConfig {
pub:
	app_name         string
	app_version      string
	max_commands     int
	max_args         int
	max_output_bytes int
	caps             TerminalCaps
}

// validate enforces non-empty metadata, positive bounds, and valid TerminalCaps.
pub fn (c CliConfig) validate() ! {
	if c.app_name.len == 0 || c.app_version.len == 0 || c.max_commands <= 0 || c.max_args <= 0
		|| c.max_output_bytes <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid cli config')
	}
	c.caps.validate()!
}

// RunOutcome owns the exit code and strictly separated stdout/stderr outputs from Cli.run.
// Single owner; call destroy() idempotently under -gc none.
pub struct RunOutcome {
pub:
	exit_code int
	stdout    []u8
	stderr    []u8
mut:
	initialized bool
}

// is_valid reports whether r is initialized.
pub fn (r &RunOutcome) is_valid() bool {
	return r.initialized
}

// destroy frees stdout and stderr buffers idempotently under -gc none.
pub fn (mut r RunOutcome) destroy() {
	if !r.initialized {
		return
	}
	r.initialized = false
	if r.stdout.cap > 0 {
		unsafe { r.stdout.free() }
	}
	if r.stderr.cap > 0 {
		unsafe { r.stderr.free() }
	}
	r = RunOutcome{}
}

struct StoredFlag {
	name     string
	short    u8
	kind     FlagKind
	required bool
	help     string
}

struct StoredCommand {
	name      string
	summary   string
	flags     []StoredFlag
	handler   CommandHandlerFn = unsafe { nil }
	user_data voidptr
}

// Cli parses command-line arguments and dispatches commands with strict stdout/stderr separation.
// Single owner; call destroy() idempotently under -gc none.
pub struct Cli {
mut:
	mtx         &sync.Mutex = unsafe { nil }
	cfg         CliConfig
	app_name    string
	app_version string
	commands    []StoredCommand
	initialized bool
}

// new_cli constructs a bounded Cli from validated CliConfig.
pub fn new_cli(cfg CliConfig) !Cli {
	cfg.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.new_cli not implemented in phase 3 interface')
}

// is_valid reports whether c is initialized.
pub fn (c &Cli) is_valid() bool {
	return c.initialized && c.mtx != unsafe { nil }
}

// add_command registers a validated CommandSpec (error-atomic on duplicate or capacity overflow).
pub fn (mut c Cli) add_command(spec CommandSpec) ! {
	_ = c
	spec.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.add_command not implemented in phase 3 interface')
}

// parse validates and parses args into a typed ParsedArgs value.
pub fn (c &Cli) parse(args []string) !ParsedArgs {
	_ = c
	_ = args
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.parse not implemented in phase 3 interface')
}

// run parses args and dispatches the command; usage errors write exclusively to stderr and return exit_usage (2).
pub fn (mut c Cli) run(mut ctx bctx.Context, args []string) !RunOutcome {
	_ = c
	_ = ctx
	_ = args
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.run not implemented in phase 3 interface')
}

// destroy frees all stored commands and internal mutex idempotently under -gc none.
pub fn (mut c Cli) destroy() {
	if !c.initialized {
		return
	}
	c.initialized = false
	if c.app_name.len > 0 {
		unsafe { c.app_name.free() }
	}
	if c.app_version.len > 0 {
		unsafe { c.app_version.free() }
	}
	for i := 0; i < c.commands.len; i++ {
		if c.commands[i].name.len > 0 {
			unsafe { c.commands[i].name.free() }
		}
		if c.commands[i].summary.len > 0 {
			unsafe { c.commands[i].summary.free() }
		}
		for j := 0; j < c.commands[i].flags.len; j++ {
			if c.commands[i].flags[j].name.len > 0 {
				unsafe { c.commands[i].flags[j].name.free() }
			}
			if c.commands[i].flags[j].help.len > 0 {
				unsafe { c.commands[i].flags[j].help.free() }
			}
		}
		if c.commands[i].flags.cap > 0 {
			unsafe { c.commands[i].flags.free() }
		}
	}
	if c.commands.cap > 0 {
		unsafe { c.commands.free() }
	}
	if c.mtx != unsafe { nil } {
		c.mtx.destroy()
		unsafe { free(c.mtx) }
		c.mtx = unsafe { nil }
	}
	c = Cli{}
}

// TableConfig configures a bounded Unicode-width or JSON Table renderer.
// Zero value fails closed on validate().
pub struct TableConfig {
pub:
	max_columns int
	max_rows    int
	align       []ColumnAlign
	truncate    TruncatePolicy
	output      OutputFormat
}

// validate enforces positive bounds, non-unset policies, and valid column alignments.
pub fn (c TableConfig) validate() ! {
	if c.max_columns <= 0 || c.max_rows <= 0 || c.truncate == .unset || c.output == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid table config')
	}
	if c.align.len > c.max_columns {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'align slice exceeds max_columns')
	}
	for a in c.align {
		if a == .unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'unset column align in table config')
		}
	}
}

// Table formats tabular data by Unicode display width or RFC 8259 JSON.
// Single owner; call destroy() idempotently under -gc none.
pub struct Table {
mut:
	cfg         TableConfig
	aligns      []ColumnAlign
	headers     []string
	rows        [][]string
	initialized bool
}

// new_table creates an empty bounded Table from validated TableConfig.
pub fn new_table(cfg TableConfig) !Table {
	cfg.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.new_table not implemented in phase 3 interface')
}

// is_valid reports whether t is initialized.
pub fn (t &Table) is_valid() bool {
	return t.initialized
}

// set_headers sets UTF-8 column headers (error-atomic).
pub fn (mut t Table) set_headers(headers []string) ! {
	_ = t
	_ = headers
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.set_headers not implemented in phase 3 interface')
}

// add_row appends one UTF-8 row matching header column count (error-atomic).
pub fn (mut t Table) add_row(cells []string) ! {
	_ = t
	_ = cells
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.add_row not implemented in phase 3 interface')
}

// render_into writes the formatted table bounded to width columns into dst (error-atomic).
pub fn (t &Table) render_into(mut dst []u8, width int) !int {
	_ = t
	_ = dst
	_ = width
	_ = memory.err_overflow
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.render_into not implemented in phase 3 interface')
}

// destroy frees all owned headers and rows idempotently under -gc none.
pub fn (mut t Table) destroy() {
	if !t.initialized {
		return
	}
	t.initialized = false
	if t.aligns.cap > 0 {
		unsafe { t.aligns.free() }
	}
	if t.headers.cap > 0 {
		unsafe { t.headers.free() }
	}
	for r := 0; r < t.rows.len; r++ {
		if t.rows[r].cap > 0 {
			unsafe { t.rows[r].free() }
		}
	}
	if t.rows.cap > 0 {
		unsafe { t.rows.free() }
	}
	t = Table{}
}

// Cell is a 0-heap terminal screen cell storing a Unicode scalar value, width, color indices, and attrs.
pub struct Cell {
pub:
	rune_val u32
	width    u8
	fg       u8
	bg       u8
	attrs    u8
}

// ScreenConfig configures a double-buffered diff-rendering Screen.
// Zero value fails closed on validate().
pub struct ScreenConfig {
pub:
	width           int
	height          int
	caps            TerminalCaps
	max_frame_bytes int
}

// validate checks positive grid dimensions, valid caps, and checked cell count.
pub fn (c ScreenConfig) validate() ! {
	if c.width <= 0 || c.height <= 0 || c.max_frame_bytes <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid screen config')
	}
	c.caps.validate()!
	cells := memory.checked_mul_u64(u64(c.width), u64(c.height)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'screen dimensions overflow')
	}
	if cells > u64(1_000_000) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'screen cell count exceeds ceiling')
	}
}

// DiffReport summarizes one Screen.draw_diff_into render pass.
pub struct DiffReport {
pub:
	changed_cells int
	bytes_written int
	color_emitted bool
}

// Screen maintains front and back cell buffers to emit minimal diff updates respecting TerminalCaps.
// Single owner; call destroy() idempotently under -gc none.
pub struct Screen {
mut:
	cfg         ScreenConfig
	front       []Cell
	back        []Cell
	initialized bool
}

// new_screen constructs a cleared double-buffered Screen from validated ScreenConfig.
pub fn new_screen(cfg ScreenConfig) !Screen {
	cfg.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.new_screen not implemented in phase 3 interface')
}

// is_valid reports whether s is initialized.
pub fn (s &Screen) is_valid() bool {
	return s.initialized
}

// set_cell writes cell into the back buffer at (x, y) (error-atomic on out-of-bounds).
pub fn (mut s Screen) set_cell(x int, y int, cell Cell) ! {
	_ = s
	_ = x
	_ = y
	_ = cell
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.set_cell not implemented in phase 3 interface')
}

// write_text writes a valid UTF-8 string across back-buffer cells starting at (x, y), respecting display width.
pub fn (mut s Screen) write_text(x int, y int, content string, fg u8, bg u8, attrs u8) ! {
	_ = s
	_ = x
	_ = y
	_ = content
	_ = fg
	_ = bg
	_ = attrs
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.write_text not implemented in phase 3 interface')
}

// clear_back resets every cell in the back buffer to space with default attributes.
pub fn (mut s Screen) clear_back() {
	_ = s
}

// draw_diff_into emits only cells differing between front and back into dst, then synchronizes front = back.
// Error-atomic: leaves dst and front unchanged if dst is too small.
pub fn (mut s Screen) draw_diff_into(mut dst []u8) !DiffReport {
	_ = s
	_ = dst
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.draw_diff_into not implemented in phase 3 interface')
}

// destroy frees front and back buffers idempotently under -gc none.
pub fn (mut s Screen) destroy() {
	if !s.initialized {
		return
	}
	s.initialized = false
	if s.front.cap > 0 {
		unsafe { s.front.free() }
	}
	if s.back.cap > 0 {
		unsafe { s.back.free() }
	}
	s = Screen{}
}

// ProgressConfig configures a monotonic rate-limited terminal progress indicator.
// Zero value fails closed on validate().
pub struct ProgressConfig {
pub:
	total           u64
	min_interval_ns u64
	caps            TerminalCaps
	clock           observe.ClockRef
	label           string
}

// validate checks positive total, positive min_interval_ns, valid caps/clock, and valid UTF-8 label.
pub fn (c ProgressConfig) validate() ! {
	if c.total == 0 || c.min_interval_ns == 0 || !c.clock.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid progress config')
	}
	c.caps.validate()!
	if c.label.len > 0 {
		_ = text.view(c.label) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 progress label')
		}
	}
}

// ProgressOutcome reports whether Progress.update_into emitted bytes and the computed completion percentage.
pub struct ProgressOutcome {
pub:
	emitted       bool
	bytes_written int
	percent       u8
}

// Progress rate-limits redraws on a monotonic clock and stays silent in non-TTY or JSON modes.
// Single owner; call destroy() idempotently under -gc none.
pub struct Progress {
mut:
	cfg          ProgressConfig
	label        string
	last_draw_ns u64
	has_drawn    bool
	initialized  bool
}

// new_progress constructs a rate-limited Progress indicator from validated ProgressConfig.
pub fn new_progress(cfg ProgressConfig) !Progress {
	cfg.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.new_progress not implemented in phase 3 interface')
}

// is_valid reports whether p is initialized.
pub fn (p &Progress) is_valid() bool {
	return p.initialized
}

// update_into writes a progress update into dst if allowed by TerminalCaps and min_interval_ns.
// Always silent (emitted == false, bytes_written == 0) in .json_machine or .non_tty modes.
pub fn (mut p Progress) update_into(current u64, mut dst []u8) !ProgressOutcome {
	_ = p
	_ = current
	_ = dst
	return errors.new_literal(err_uninitialized, .unavailable, 'terminal.update_into not implemented in phase 3 interface')
}

// destroy frees the owned label idempotently under -gc none.
pub fn (mut p Progress) destroy() {
	if !p.initialized {
		return
	}
	p.initialized = false
	if p.label.len > 0 {
		unsafe { p.label.free() }
	}
	p = Progress{}
}

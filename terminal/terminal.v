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
import strconv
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

fn is_zero_width_cp(cp u32) bool {
	if cp < 0x20 || cp == 0x7f || (cp >= 0x80 && cp <= 0x9f) {
		return true
	}
	if (cp >= 0x0300 && cp <= 0x036f) || (cp >= 0x1ab0 && cp <= 0x1aff)
		|| (cp >= 0x1dc0 && cp <= 0x1dff) || (cp >= 0x20d0 && cp <= 0x20ff)
		|| (cp >= 0xfe20 && cp <= 0xfe2f) || (cp >= 0x200b && cp <= 0x200f)
		|| (cp >= 0xfe00 && cp <= 0xfe0f) || (cp >= 0xe0100 && cp <= 0xe01ef) {
		return true
	}
	return false
}

fn is_emoji_wide_cp(cp u32) bool {
	return (cp >= 0x1f1e6 && cp <= 0x1f1ff)
		|| (cp >= 0x1f300 && cp <= 0x1faf8) || (cp >= 0x2600 && cp <= 0x27bf)
		|| (cp >= 0x231a && cp <= 0x23ff) || (cp >= 0x2b00 && cp <= 0x2bff)
}

fn is_east_asian_wide_cp(cp u32) bool {
	if (cp >= 0x1100 && cp <= 0x115f) || cp == 0x2329 || cp == 0x232a
		|| (cp >= 0x2e80 && cp <= 0x303e) || (cp >= 0x3041 && cp <= 0x33ff)
		|| (cp >= 0x3400 && cp <= 0x4dbf) || (cp >= 0x4e00 && cp <= 0x9fff)
		|| (cp >= 0xa960 && cp <= 0xa97c) || (cp >= 0xac00 && cp <= 0xd7a3)
		|| (cp >= 0xf900 && cp <= 0xfaff) || (cp >= 0xfe10 && cp <= 0xfe19)
		|| (cp >= 0xfe30 && cp <= 0xfe6f) || (cp >= 0xff01 && cp <= 0xff60)
		|| (cp >= 0xffe0 && cp <= 0xffe6) || (cp >= 0x20000 && cp <= 0x3fffd) {
		return true
	}
	return is_emoji_wide_cp(cp)
}

fn grapheme_display_width(tv text.TextView, g text.Grapheme) int {
	sub := tv.slice_bytes(g.start, g.end) or {
		errors.destroy_error(err)
		return 1
	}
	mut has_non_zero := false
	mut primary_cp := u32(0)
	for cps in sub.codepoints() {
		if is_emoji_wide_cp(cps.cp) {
			return 2
		}
		if !has_non_zero && !is_zero_width_cp(cps.cp) {
			has_non_zero = true
			primary_cp = cps.cp
		}
	}
	if !has_non_zero {
		return 0
	}
	if is_east_asian_wide_cp(primary_cp) {
		return 2
	}
	return 1
}

// display_width returns the terminal column width of a valid UTF-8 string.
// Rejects invalid UTF-8 fail-closed with err_invalid_utf8.
pub fn display_width(s string) !int {
	tv := text.view(s) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in display_width')
	}
	mut total := 0
	for g in tv.graphemes() {
		total += grapheme_display_width(tv, g)
	}
	return total
}

fn probe_kind_name(k app.ProbeKind) string {
	return match k {
		.liveness { 'liveness' }
		.readiness { 'readiness' }
		else { 'unset' }
	}
}

fn health_status_name(s app.HealthStatus) string {
	return match s {
		.healthy { 'healthy' }
		.degraded { 'degraded' }
		.unhealthy { 'unhealthy' }
		else { 'unset' }
	}
}

fn append_bytes_buf(mut buf []u8, ptr &u8, len int) {
	if len <= 0 || ptr == unsafe { nil } {
		return
	}
	for i := 0; i < len; i++ {
		buf << unsafe { ptr[i] }
	}
}

fn append_str_buf(mut buf []u8, s string) {
	append_bytes_buf(mut buf, s.str, s.len)
}

// A nil destination counts bytes without writing. Writers are used only after a size check.
struct OutputWriter {
	dst &u8 = unsafe { nil }
mut:
	len int
}

fn (mut w OutputWriter) byte(b u8) {
	if w.dst != unsafe { nil } {
		unsafe { w.dst[w.len] = b }
	}
	w.len++
}

fn (mut w OutputWriter) bytes(src &u8, len int) {
	if w.dst != unsafe { nil } && len > 0 {
		unsafe { vmemcpy(w.dst + w.len, src, len) }
	}
	w.len += len
}

fn (mut w OutputWriter) text(s string) {
	w.bytes(s.str, s.len)
}

fn (mut w OutputWriter) decimal(v u64) {
	mut tmp := [20]u8{}
	mut n := tmp.len
	mut cur := v
	for {
		n--
		tmp[n] = u8(`0` + (cur % 10))
		cur /= 10
		if cur == 0 {
			break
		}
	}
	w.bytes(&tmp[n], tmp.len - n)
}

fn (mut w OutputWriter) signed_decimal(v i64) {
	if v < 0 {
		w.byte(`-`)
		w.decimal(u64(-(v + 1)) + 1)
	} else {
		w.decimal(u64(v))
	}
}

fn write_health_text(report &app.HealthReport, mut out OutputWriter) {
	out.text('kind=')
	out.text(probe_kind_name(report.kind))
	out.text(' overall=')
	out.text(health_status_name(report.overall))
	out.text(' healthy=')
	out.signed_decimal(i64(report.healthy_count))
	out.text(' degraded=')
	out.signed_decimal(i64(report.degraded_count))
	out.text(' unhealthy=')
	out.signed_decimal(i64(report.unhealthy_count))
	out.byte(`\n`)
	for sv in report.services {
		out.text('  ')
		out.text(sv.name)
		out.text(': ')
		out.text(health_status_name(sv.status))
		out.text(' (code=')
		out.signed_decimal(i64(sv.error_code))
		out.text(')\n')
	}
}

// format_health_report_into serializes an app.HealthReport as human text or RFC 8259 JSON into dst (error-atomic).
pub fn format_health_report_into(report &app.HealthReport, mut dst []u8, format OutputFormat) !int {
	if report == unsafe { nil } || !report.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized health report')
	}
	if format == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset output format')
	}
	if format == .json_machine {
		limits := json.JsonLimits{
			max_bytes:        1024 * 1024
			max_depth:        16
			max_tokens:       65536
			max_string_bytes: 65536
			max_members:      4096
		}
		mut oenc := json.new_encoder(256, limits, .minimal) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_input, .invalid_input, 'failed to initialize json encoder')
		}
		defer {
			oenc.destroy()
		}
		oenc.begin_object()!
		oenc.write_key('kind')!
		oenc.write_string(probe_kind_name(report.kind))!
		oenc.write_key('overall')!
		oenc.write_string(health_status_name(report.overall))!
		oenc.write_key('checked_at_mono_ns')!
		oenc.write_u64(report.checked_at_mono_ns)!
		oenc.write_key('healthy_count')!
		oenc.write_i64(i64(report.healthy_count))!
		oenc.write_key('degraded_count')!
		oenc.write_i64(i64(report.degraded_count))!
		oenc.write_key('unhealthy_count')!
		oenc.write_i64(i64(report.unhealthy_count))!
		oenc.write_key('services')!
		oenc.begin_array()!
		for i := 0; i < report.services.len; i++ {
			sv := report.services[i]
			oenc.begin_object()!
			oenc.write_key('name')!
			oenc.write_string(sv.name)!
			oenc.write_key('kind')!
			oenc.write_string(probe_kind_name(sv.kind))!
			oenc.write_key('status')!
			oenc.write_string(health_status_name(sv.status))!
			oenc.write_key('error_code')!
			oenc.write_i64(i64(sv.error_code))!
			oenc.end_object()!
		}
		oenc.end_array()!
		oenc.end_object()!
		oenc.finish()!
		n := oenc.written_len()
		if dst.len < n {
			return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for health report')
		}
		view := oenc.bytes_view()
		if n > 0 {
			unsafe { vmemcpy(dst.data, view.data, n) }
		}
		return n
	}
	mut count := OutputWriter{}
	write_health_text(report, mut count)
	if dst.len < count.len {
		return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for health report')
	}
	mut out := OutputWriter{
		dst: dst.data
	}
	write_health_text(report, mut out)
	return out.len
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
	if !s.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized cli streams')
	}
	if data.len > s.max_bytes - s.out_buf.len {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'stdout exceeds max_output_bytes')
	}
	for b in data {
		s.out_buf << b
	}
}

// write_stderr appends diagnostic bytes to the stderr buffer (error-atomic on limit overflow).
pub fn (mut s CliStreams) write_stderr(data []u8) ! {
	if !s.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized cli streams')
	}
	if data.len > s.max_bytes - s.err_buf.len {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'stderr exceeds max_output_bytes')
	}
	for b in data {
		s.err_buf << b
	}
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
	mut mtx := &sync.Mutex{}
	mtx.init()
	init_cap := if cfg.max_commands < 16 { cfg.max_commands } else { 16 }
	mut commands := []StoredCommand{cap: init_cap}
	unsafe {
		commands.flags.set(.noslices)
	}
	return Cli{
		mtx:         mtx
		cfg:         cfg
		app_name:    cfg.app_name.clone()
		app_version: cfg.app_version.clone()
		commands:    commands
		initialized: true
	}
}

// is_valid reports whether c is initialized.
pub fn (c &Cli) is_valid() bool {
	return c.initialized && c.mtx != unsafe { nil }
}

// add_command registers a validated CommandSpec (error-atomic on duplicate or capacity overflow).
pub fn (mut c Cli) add_command(spec CommandSpec) ! {
	if !c.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized cli')
	}
	spec.validate()!
	c.mtx.lock()
	defer {
		c.mtx.unlock()
	}
	if c.commands.len >= c.cfg.max_commands {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'command count exceeds max_commands')
	}
	for i := 0; i < c.commands.len; i++ {
		if c.commands[i].name == spec.name {
			return errors.new_literal(err_duplicate_spec, .conflict, 'duplicate command name')
		}
	}
	mut sflags := []StoredFlag{cap: spec.flags.len}
	unsafe {
		sflags.flags.set(.noslices)
	}
	for i := 0; i < spec.flags.len; i++ {
		f := spec.flags[i]
		sflags << StoredFlag{
			name:     if f.name == '' { '' } else { f.name.clone() }
			short:    f.short
			kind:     f.kind
			required: f.required
			help:     if f.help == '' { '' } else { f.help.clone() }
		}
	}
	c.commands << StoredCommand{
		name:      spec.name.clone()
		summary:   if spec.summary == '' { '' } else { spec.summary.clone() }
		flags:     sflags
		handler:   spec.handler
		user_data: spec.user_data
	}
}

fn find_stored_flag_by_name(flags []StoredFlag, name string) int {
	for i := 0; i < flags.len; i++ {
		if flags[i].name == name {
			return i
		}
	}
	return -1
}

fn find_stored_flag_by_short(flags []StoredFlag, short u8) int {
	for i := 0; i < flags.len; i++ {
		if flags[i].short != 0 && flags[i].short == short {
			return i
		}
	}
	return -1
}

fn set_parsed_flag_bool(mut parsed ParsedArgs, name string, val bool) {
	for i := 0; i < parsed.flags.len; i++ {
		if parsed.flags[i].name == name {
			parsed.flags[i] = ParsedFlag{
				name:     parsed.flags[i].name
				kind:     .flag_bool
				bool_val: val
			}
			return
		}
	}
	parsed.flags << ParsedFlag{
		name:     name.clone()
		kind:     .flag_bool
		bool_val: val
	}
}

fn set_parsed_flag_string(mut parsed ParsedArgs, name string, val string) {
	for i := 0; i < parsed.flags.len; i++ {
		if parsed.flags[i].name == name {
			if parsed.flags[i].str_val.len > 0 {
				unsafe { parsed.flags[i].str_val.free() }
			}
			parsed.flags[i] = ParsedFlag{
				name:    parsed.flags[i].name
				kind:    .flag_string
				str_val: if val == '' { '' } else { val.clone() }
			}
			return
		}
	}
	parsed.flags << ParsedFlag{
		name:    name.clone()
		kind:    .flag_string
		str_val: if val == '' { '' } else { val.clone() }
	}
}

fn set_parsed_flag_int(mut parsed ParsedArgs, name string, val i64) {
	for i := 0; i < parsed.flags.len; i++ {
		if parsed.flags[i].name == name {
			parsed.flags[i] = ParsedFlag{
				name:    parsed.flags[i].name
				kind:    .flag_int
				int_val: val
			}
			return
		}
	}
	parsed.flags << ParsedFlag{
		name:    name.clone()
		kind:    .flag_int
		int_val: val
	}
}

fn (c &Cli) parse_locked(args []string) !(ParsedArgs, int) {
	if args.len > c.cfg.max_args {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'argument count exceeds max_args')
	}
	for i := 0; i < args.len; i++ {
		_ = text.view(args[i]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in cli arguments')
		}
	}
	mut pflags := []ParsedFlag{cap: 8}
	mut pos := []string{cap: 8}
	unsafe {
		pflags.flags.set(.noslices)
		pos.flags.set(.noslices)
	}
	if args.len == 0 || args[0] == '--help' || args[0] == '-h' {
		return ParsedArgs{
			cmd_name:    ''
			flags:       pflags
			positionals: pos
			help_req:    true
			initialized: true
		}, -1
	}
	mut cmd_idx := -1
	for i := 0; i < c.commands.len; i++ {
		if c.commands[i].name == args[0] {
			cmd_idx = i
			break
		}
	}
	if cmd_idx < 0 {
		unsafe {
			pflags.free()
			pos.free()
		}
		return errors.new_literal(err_unknown_command, .invalid_input, 'unknown command')
	}
	cmd := c.commands[cmd_idx]
	mut parsed := ParsedArgs{
		cmd_name:    cmd.name.clone()
		flags:       pflags
		positionals: pos
		help_req:    false
		initialized: true
	}
	mut ok := false
	defer {
		if !ok {
			parsed.destroy()
		}
	}
	mut end_of_flags := false
	mut i := 1
	for i < args.len {
		arg := args[i]
		if !end_of_flags && arg == '--' {
			end_of_flags = true
			i++
			continue
		}
		if !end_of_flags && (arg == '--help' || arg == '-h') {
			parsed.help_req = true
			i++
			continue
		}
		if !end_of_flags && arg.len > 2 && arg[0] == `-` && arg[1] == `-` {
			rest := arg[2..]
			eq_idx := rest.index_u8(`=`)
			if eq_idx >= 0 {
				fname := rest[..eq_idx]
				fval := rest[eq_idx + 1..]
				unsafe { rest.free() }
				fidx := find_stored_flag_by_name(cmd.flags, fname)
				unsafe { fname.free() }
				if fidx < 0 {
					unsafe { fval.free() }
					return errors.new_literal(err_unknown_flag, .invalid_input, 'unknown flag')
				}
				fspec := cmd.flags[fidx]
				match fspec.kind {
					.flag_bool {
						if fval == 'true' {
							set_parsed_flag_bool(mut parsed, fspec.name, true)
						} else if fval == 'false' {
							set_parsed_flag_bool(mut parsed, fspec.name, false)
						} else {
							unsafe { fval.free() }
							return errors.new_literal(err_invalid_input, .invalid_input, 'invalid bool flag value')
						}
					}
					.flag_string {
						set_parsed_flag_string(mut parsed, fspec.name, fval)
					}
					.flag_int {
						iv := strconv.parse_int(fval, 10, 64) or {
							emsg := err.msg()
							errors.destroy_error(err)
							if emsg.len > 0 {
								unsafe { emsg.free() }
							}
							unsafe { fval.free() }
							return errors.new_literal(err_invalid_input, .invalid_input, 'invalid integer flag value')
						}
						set_parsed_flag_int(mut parsed, fspec.name, iv)
					}
					else {}
				}
				unsafe { fval.free() }
				i++
				continue
			}
			fidx := find_stored_flag_by_name(cmd.flags, rest)
			unsafe { rest.free() }
			if fidx < 0 {
				return errors.new_literal(err_unknown_flag, .invalid_input, 'unknown flag')
			}
			fspec := cmd.flags[fidx]
			if fspec.kind == .flag_bool {
				set_parsed_flag_bool(mut parsed, fspec.name, true)
				i++
				continue
			}
			if i + 1 >= args.len {
				return errors.new_literal(err_missing_flag_value, .invalid_input, 'missing flag value')
			}
			val := args[i + 1]
			if fspec.kind == .flag_string {
				set_parsed_flag_string(mut parsed, fspec.name, val)
			} else if fspec.kind == .flag_int {
				iv := strconv.parse_int(val, 10, 64) or {
					emsg := err.msg()
					errors.destroy_error(err)
					if emsg.len > 0 {
						unsafe { emsg.free() }
					}
					return errors.new_literal(err_invalid_input, .invalid_input, 'invalid integer flag value')
				}
				set_parsed_flag_int(mut parsed, fspec.name, iv)
			}
			i += 2
			continue
		}
		if !end_of_flags && arg.len >= 2 && arg[0] == `-` {
			if arg.len != 2 {
				return errors.new_literal(err_unknown_flag, .invalid_input, 'unknown short flag')
			}
			fidx := find_stored_flag_by_short(cmd.flags, arg[1])
			if fidx < 0 {
				return errors.new_literal(err_unknown_flag, .invalid_input, 'unknown short flag')
			}
			fspec := cmd.flags[fidx]
			if fspec.kind == .flag_bool {
				set_parsed_flag_bool(mut parsed, fspec.name, true)
				i++
				continue
			}
			if i + 1 >= args.len {
				return errors.new_literal(err_missing_flag_value, .invalid_input, 'missing short flag value')
			}
			val := args[i + 1]
			if fspec.kind == .flag_string {
				set_parsed_flag_string(mut parsed, fspec.name, val)
			} else if fspec.kind == .flag_int {
				iv := strconv.parse_int(val, 10, 64) or {
					emsg := err.msg()
					errors.destroy_error(err)
					if emsg.len > 0 {
						unsafe { emsg.free() }
					}
					return errors.new_literal(err_invalid_input, .invalid_input, 'invalid integer flag value')
				}
				set_parsed_flag_int(mut parsed, fspec.name, iv)
			}
			i += 2
			continue
		}
		parsed.positionals << if arg == '' { '' } else { arg.clone() }
		i++
	}
	if !parsed.help_req {
		for f in cmd.flags {
			if f.required {
				mut found := false
				for pf in parsed.flags {
					if pf.name == f.name {
						found = true
						break
					}
				}
				if !found {
					return errors.new_literal(err_missing_flag_value, .invalid_input, 'missing required flag')
				}
			}
		}
	}
	ok = true
	return parsed, cmd_idx
}

// parse validates and parses args into a typed ParsedArgs value.
pub fn (c &Cli) parse(args []string) !ParsedArgs {
	if !c.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized cli')
	}
	mut m := c.mtx
	m.lock()
	defer {
		m.unlock()
	}
	parsed, _ := c.parse_locked(args)!
	return parsed
}

fn is_cli_usage_error(code int) bool {
	return code == err_unknown_command || code == err_unknown_flag
		|| code == err_missing_flag_value || code == err_invalid_input
}

fn build_bounded_bytes(msg string, max_bytes int) []u8 {
	n := if msg.len <= max_bytes { msg.len } else { max_bytes }
	mut out := []u8{cap: n}
	unsafe {
		out.flags.set(.noslices)
	}
	for i := 0; i < n; i++ {
		out << msg[i]
	}
	return out
}

// run parses args and dispatches the command; usage errors write exclusively to stderr and return exit_usage (2).
pub fn (mut c Cli) run(mut ctx bctx.Context, args []string) !RunOutcome {
	if !c.is_valid() || ctx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized cli or context')
	}
	c.mtx.lock()
	mut parsed, cmd_idx := c.parse_locked(args) or {
		c.mtx.unlock()
		code := errors.code_of(err)
		if is_cli_usage_error(code) {
			msg := err.msg()
			err_bytes := build_bounded_bytes(msg, c.cfg.max_output_bytes)
			errors.destroy_error(err)
			return RunOutcome{
				exit_code:   exit_usage
				stdout:      []u8{}
				stderr:      err_bytes
				initialized: true
			}
		}
		return err
	}
	mut handler := CommandHandlerFn(unsafe { nil })
	mut user_data := unsafe { nil }
	mut help_buf := []u8{}
	if !parsed.help_req && cmd_idx >= 0 {
		handler = c.commands[cmd_idx].handler
		user_data = c.commands[cmd_idx].user_data
	} else {
		mut htmp := []u8{cap: 128}
		unsafe {
			htmp.flags.set(.noslices)
		}
		append_str_buf(mut htmp, c.app_name)
		append_str_buf(mut htmp, ' ')
		append_str_buf(mut htmp, c.app_version)
		append_str_buf(mut htmp, '\n')
		n := if htmp.len <= c.cfg.max_output_bytes { htmp.len } else { c.cfg.max_output_bytes }
		help_buf = []u8{cap: n}
		unsafe {
			help_buf.flags.set(.noslices)
		}
		for idx := 0; idx < n; idx++ {
			help_buf << htmp[idx]
		}
		unsafe { htmp.free() }
	}
	c.mtx.unlock()
	mut parsed_ptr := &ParsedArgs{
		cmd_name:    parsed.cmd_name
		flags:       parsed.flags
		positionals: parsed.positionals
		help_req:    parsed.help_req
		initialized: parsed.initialized
	}
	defer {
		parsed_ptr.destroy()
		unsafe { free(parsed_ptr) }
	}
	if parsed_ptr.help_req {
		return RunOutcome{
			exit_code:   exit_ok
			stdout:      help_buf
			stderr:      []u8{}
			initialized: true
		}
	}
	mut streams_ptr := &CliStreams{
		max_bytes:   c.cfg.max_output_bytes
		out_buf:     []u8{cap: 64}
		err_buf:     []u8{cap: 64}
		initialized: true
	}
	unsafe {
		streams_ptr.out_buf.flags.set(.noslices)
		streams_ptr.err_buf.flags.set(.noslices)
	}
	defer {
		streams_ptr.destroy()
		unsafe { free(streams_ptr) }
	}
	exit_code := handler(mut ctx, parsed_ptr, mut streams_ptr, user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_handler_failed, .unavailable, 'command handler failed')
	}
	out_b := streams_ptr.out_buf
	err_b := streams_ptr.err_buf
	streams_ptr.out_buf = []u8{}
	streams_ptr.err_buf = []u8{}
	return RunOutcome{
		exit_code:   exit_code
		stdout:      out_b
		stderr:      err_b
		initialized: true
	}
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
	cfg           TableConfig
	aligns        []ColumnAlign
	headers       []string
	rows          [][]string
	column_widths []int
	initialized   bool
}

// new_table creates an empty bounded Table from validated TableConfig.
pub fn new_table(cfg TableConfig) !Table {
	cfg.validate()!
	mut aligns := []ColumnAlign{cap: cfg.max_columns}
	unsafe {
		aligns.flags.set(.noslices)
	}
	for i := 0; i < cfg.max_columns; i++ {
		a := if i < cfg.align.len { cfg.align[i] } else { ColumnAlign.left }
		aligns << a
	}
	mut headers := []string{cap: cfg.max_columns}
	mut rows_arr := [][]string{cap: 8}
	unsafe {
		headers.flags.set(.noslices)
		rows_arr.flags.set(.noslices)
	}
	return Table{
		cfg:         cfg
		aligns:      aligns
		headers:     headers
		rows:        rows_arr
		initialized: true
	}
}

// is_valid reports whether t is initialized.
pub fn (t &Table) is_valid() bool {
	return t.initialized
}

// set_headers sets UTF-8 column headers (error-atomic).
pub fn (mut t Table) set_headers(headers []string) ! {
	if !t.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized table')
	}
	if headers.len == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'headers cannot be empty')
	}
	if headers.len > t.cfg.max_columns {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'headers exceed max_columns')
	}
	if t.rows.len > 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'cannot change headers after adding rows')
	}
	mut widths := []int{len: headers.len}
	mut adopted := false
	defer {
		if !adopted {
			unsafe { widths.free() }
		}
	}
	for i := 0; i < headers.len; i++ {
		w := display_width(headers[i]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in table header')
		}
		widths[i] = if w > 0 { w } else { 1 }
	}
	mut new_h := []string{cap: headers.len}
	unsafe {
		new_h.flags.set(.noslices)
	}
	for i := 0; i < headers.len; i++ {
		new_h << if headers[i] == '' { '' } else { headers[i].clone() }
	}
	if t.headers.cap > 0 {
		unsafe { t.headers.free() }
		unsafe { t.column_widths.free() }
	}
	t.headers = new_h
	t.column_widths = widths
	adopted = true
}

// add_row appends one UTF-8 row matching header column count (error-atomic).
pub fn (mut t Table) add_row(cells []string) ! {
	if !t.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized table')
	}
	if t.headers.len == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'table headers must be set before adding rows')
	}
	if cells.len != t.headers.len {
		return errors.new_literal(err_invalid_input, .invalid_input, 'row column count does not match headers')
	}
	if t.rows.len >= t.cfg.max_rows {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'row count exceeds max_rows')
	}
	for i := 0; i < cells.len; i++ {
		_ = text.view(cells[i]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in table cell')
		}
	}
	mut row := []string{cap: cells.len}
	unsafe {
		row.flags.set(.noslices)
	}
	for i := 0; i < cells.len; i++ {
		w := display_width(cells[i]) or { panic('validated table cell must have a display width') }
		if w > t.column_widths[i] {
			t.column_widths[i] = w
		}
		row << if cells[i] == '' { '' } else { cells[i].clone() }
	}
	t.rows << row
}

fn (mut out OutputWriter) spaces(n int) {
	for i := 0; i < n; i++ {
		out.byte(` `)
	}
}

fn append_truncated_cell(mut out OutputWriter, cell string, max_cols int, policy TruncatePolicy) ! {
	tv := text.view(cell) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in table cell')
	}
	use_ellipsis := policy == .ellipsis && max_cols >= 3
	budget := if use_ellipsis { max_cols - 3 } else { max_cols }
	mut used := 0
	mut byte_end := 0
	for g in tv.graphemes() {
		gw := grapheme_display_width(tv, g)
		if used + gw > budget {
			break
		}
		used += gw
		byte_end = g.end
	}
	if byte_end > 0 {
		out.bytes(cell.str, byte_end)
	}
	if use_ellipsis {
		out.text('...')
		used += 3
	}
	if used < max_cols {
		out.spaces(max_cols - used)
	}
}

fn append_table_row_human(mut out OutputWriter, row []string, col_w []int, aligns []ColumnAlign, policy TruncatePolicy, limit int, drop_count int) ! {
	mut drop := drop_count
	for c := 0; c < row.len; c++ {
		if c > 0 {
			out.text('  ')
		}
		cell := row[c]
		cw := display_width(cell)!
		mut w := col_w[c]
		if w > limit {
			w = limit
			if drop > 0 {
				drop--
			} else {
				w++
			}
		}
		if cw <= w {
			pad := w - cw
			if aligns[c] == .right {
				out.spaces(pad)
				out.text(cell)
			} else {
				out.text(cell)
				out.spaces(pad)
			}
		} else {
			append_truncated_cell(mut out, cell, w, policy)!
		}
	}
	out.byte(`\n`)
}

fn capped_table_width(widths []int, limit int, budget int) ?int {
	mut total := 0
	for w in widths {
		n := if w < limit { w } else { limit }
		if n > budget - total {
			return none
		}
		total += n
	}
	return total
}

fn (t &Table) write_human_table(mut out OutputWriter, limit int, extra int) ! {
	append_table_row_human(mut out, t.headers, t.column_widths, t.aligns, t.cfg.truncate,
		limit, extra)!
	for row in t.rows {
		append_table_row_human(mut out, row, t.column_widths, t.aligns, t.cfg.truncate,
			limit, extra)!
	}
}

// render_into writes the formatted table bounded to width columns into dst (error-atomic).
pub fn (t &Table) render_into(mut dst []u8, width int) !int {
	if !t.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized table')
	}
	if width <= 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'table width must be positive')
	}
	if t.headers.len == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'table has no headers')
	}
	if t.cfg.output == .json_machine {
		limits := json.JsonLimits{
			max_bytes:        1024 * 1024
			max_depth:        16
			max_tokens:       65536
			max_string_bytes: 65536
			max_members:      4096
		}
		mut oenc := json.new_encoder(256, limits, .minimal) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_input, .invalid_input, 'failed to initialize json encoder')
		}
		defer {
			oenc.destroy()
		}
		oenc.begin_array()!
		for r := 0; r < t.rows.len; r++ {
			oenc.begin_object()!
			for c := 0; c < t.headers.len; c++ {
				oenc.write_key(t.headers[c])!
				oenc.write_string(t.rows[r][c])!
			}
			oenc.end_object()!
		}
		oenc.end_array()!
		oenc.finish()!
		n := oenc.written_len()
		if dst.len < n {
			return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for json table')
		}
		view := oenc.bytes_view()
		if n > 0 {
			unsafe { vmemcpy(dst.data, view.data, n) }
		}
		return n
	}
	cols := t.headers.len
	if cols - 1 > (width - 1) / 3 {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'table width too narrow for columns')
	}
	budget := width - 2 * (cols - 1)
	mut limit := max_int
	mut drop := 0
	if _ := capped_table_width(t.column_widths, limit, budget) {
	} else {
		if t.cfg.truncate == .error_on_overflow {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'table exceeds width under error_on_overflow')
		}
		// Level the widest columns first; at the last level ties shrink left to right.
		mut lo := 1
		mut hi := budget
		mut total := cols
		for lo < hi {
			mid := hi - (hi - lo) / 2
			if candidate := capped_table_width(t.column_widths, mid, budget) {
				lo = mid
				total = candidate
			} else {
				hi = mid - 1
			}
		}
		limit = lo
		for w in t.column_widths {
			if w > limit {
				drop++
			}
		}
		drop -= budget - total
	}
	mut count := OutputWriter{}
	t.write_human_table(mut count, limit, drop)!
	if dst.len < count.len {
		return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for table')
	}
	mut out := OutputWriter{
		dst: dst.data
	}
	t.write_human_table(mut out, limit, drop)!
	return out.len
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
		unsafe { t.column_widths.free() }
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
	cfg            ScreenConfig
	front          []Cell
	back           []Cell
	front_clusters []string
	back_clusters  []string
	initialized    bool
}

// new_screen constructs a cleared double-buffered Screen from validated ScreenConfig.
pub fn new_screen(cfg ScreenConfig) !Screen {
	cfg.validate()!
	n_cells := cfg.width * cfg.height
	blank := Cell{
		rune_val: u32(` `)
		width:    1
	}
	mut front := []Cell{len: n_cells, cap: n_cells, init: blank}
	mut back := []Cell{len: n_cells, cap: n_cells, init: blank}
	mut front_clusters := []string{len: n_cells, cap: n_cells, init: ''}
	mut back_clusters := []string{len: n_cells, cap: n_cells, init: ''}
	return Screen{
		cfg:            cfg
		front:          front
		back:           back
		front_clusters: front_clusters
		back_clusters:  back_clusters
		initialized:    true
	}
}

// is_valid reports whether s is initialized.
pub fn (s &Screen) is_valid() bool {
	return s.initialized
}

fn (mut s Screen) set_back_cluster(idx int, cluster string) {
	// Once drawn, the front buffer owns the shared cluster until the next diff.
	if s.back_clusters[idx].len > 0 && s.back_clusters[idx].str != s.front_clusters[idx].str {
		unsafe { s.back_clusters[idx].free() }
	}
	s.back_clusters[idx] = if cluster == '' { '' } else { cluster.clone() }
}

fn (mut s Screen) clear_orphaned_partner(x int, y int) {
	idx := y * s.cfg.width + x
	cur := s.back[idx]
	blank := Cell{
		rune_val: u32(` `)
		width:    1
	}
	if cur.width == 0 && cur.rune_val == 0 && x > 0 {
		left_idx := idx - 1
		if s.back[left_idx].width == 2 {
			s.back[left_idx] = blank
			s.set_back_cluster(left_idx, '')
		}
	} else if cur.width == 2 && x + 1 < s.cfg.width {
		right_idx := idx + 1
		if s.back[right_idx].width == 0 && s.back[right_idx].rune_val == 0 {
			s.back[right_idx] = blank
			s.set_back_cluster(right_idx, '')
		}
	}
}

// set_cell writes cell into the back buffer at (x, y) (error-atomic on out-of-bounds).
pub fn (mut s Screen) set_cell(x int, y int, cell Cell) ! {
	if !s.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized screen')
	}
	if x < 0 || x >= s.cfg.width || y < 0 || y >= s.cfg.height {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'screen cell coordinates out of bounds')
	}
	s.clear_orphaned_partner(x, y)
	idx := y * s.cfg.width + x
	s.back[idx] = cell
	s.set_back_cluster(idx, '')
}

// write_text writes a valid UTF-8 string across back-buffer cells starting at (x, y), respecting display width.
pub fn (mut s Screen) write_text(x int, y int, content string, fg u8, bg u8, attrs u8) ! {
	if !s.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized screen')
	}
	if x < 0 || x >= s.cfg.width || y < 0 || y >= s.cfg.height {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'screen write_text coordinates out of bounds')
	}
	tv := text.view(content) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in screen write_text')
	}
	mut cur_x := x
	for g in tv.graphemes() {
		gw := grapheme_display_width(tv, g)
		if gw == 0 {
			continue
		}
		if cur_x + gw > s.cfg.width {
			break
		}
		sub := tv.slice_bytes(g.start, g.end) or {
			errors.destroy_error(err)
			break
		}
		mut cp := u32(` `)
		mut has_primary := false
		mut cp_count := 0
		for cps in sub.codepoints() {
			cp_count++
			if !has_primary && !is_zero_width_cp(cps.cp) {
				cp = cps.cp
				has_primary = true
			}
		}
		s.clear_orphaned_partner(cur_x, y)
		if gw == 2 && cur_x + 1 < s.cfg.width {
			s.clear_orphaned_partner(cur_x + 1, y)
		}
		idx := y * s.cfg.width + cur_x
		s.back[idx] = Cell{
			rune_val: cp
			width:    u8(gw)
			fg:       fg
			bg:       bg
			attrs:    attrs
		}
		if cp_count > 1 {
			s.set_back_cluster(idx, sub.as_str())
		} else {
			s.set_back_cluster(idx, '')
		}
		if gw == 2 && cur_x + 1 < s.cfg.width {
			s.back[idx + 1] = Cell{
				rune_val: 0
				width:    0
				fg:       fg
				bg:       bg
				attrs:    attrs
			}
			s.set_back_cluster(idx + 1, '')
		}
		cur_x += gw
	}
}

// clear_back resets every cell in the back buffer to space with default attributes.
pub fn (mut s Screen) clear_back() {
	if !s.initialized {
		return
	}
	blank := Cell{
		rune_val: u32(` `)
		width:    1
	}
	for i := 0; i < s.back.len; i++ {
		s.back[i] = blank
		s.set_back_cluster(i, '')
	}
}

fn (mut out OutputWriter) utf8(cp u32) {
	if (cp >= 0xd800 && cp <= 0xdfff) || cp > 0x10ffff {
		out.byte(`?`)
		return
	}
	if cp <= 0x7f {
		out.byte(u8(cp))
	} else if cp <= 0x7ff {
		out.byte(u8(0xc0 | (cp >> 6)))
		out.byte(u8(0x80 | (cp & 0x3f)))
	} else if cp <= 0xffff {
		out.byte(u8(0xe0 | (cp >> 12)))
		out.byte(u8(0x80 | ((cp >> 6) & 0x3f)))
		out.byte(u8(0x80 | (cp & 0x3f)))
	} else {
		out.byte(u8(0xf0 | (cp >> 18)))
		out.byte(u8(0x80 | ((cp >> 12) & 0x3f)))
		out.byte(u8(0x80 | ((cp >> 6) & 0x3f)))
		out.byte(u8(0x80 | (cp & 0x3f)))
	}
}

// draw_diff_into emits only cells differing between front and back into dst, then synchronizes front = back.
// Error-atomic: leaves dst and front unchanged if dst is too small.
pub fn (mut s Screen) draw_diff_into(mut dst []u8) !DiffReport {
	if !s.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized screen')
	}
	mut changed := 0
	for i := 0; i < s.back.len; i++ {
		if s.front[i] != s.back[i] || s.front_clusters[i] != s.back_clusters[i] {
			if s.back[i].width > 0 || s.back[i].rune_val != 0 {
				changed++
			}
		}
	}
	if changed == 0 {
		return DiffReport{
			changed_cells: 0
			bytes_written: 0
			color_emitted: false
		}
	}
	use_color := s.cfg.caps.effective_color() != .disabled
	mut count := OutputWriter{}
	s.write_diff(mut count, use_color)!
	if dst.len < count.len {
		return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for screen diff')
	}
	mut out := OutputWriter{
		dst: dst.data
	}
	s.write_diff(mut out, use_color)!
	for i := 0; i < s.back.len; i++ {
		s.front[i] = s.back[i]
		if s.front_clusters[i].str != s.back_clusters[i].str {
			if s.front_clusters[i].len > 0 {
				unsafe { s.front_clusters[i].free() }
			}
			s.front_clusters[i] = s.back_clusters[i]
		}
	}
	return DiffReport{
		changed_cells: changed
		bytes_written: out.len
		color_emitted: use_color
	}
}

fn (s &Screen) write_diff(mut out OutputWriter, use_color bool) ! {
	// Restrict cursor elision to the physical terminal margin (min of logical screen and caps width).
	safe_width := if s.cfg.caps.width < s.cfg.width { s.cfg.caps.width } else { s.cfg.width }
	mut style_active := false
	mut cur_fg := u8(0)
	mut cur_bg := u8(0)
	for y := 0; y < s.cfg.height; y++ {
		mut cursor_valid := false
		mut cur_x := 0
		for x := 0; x < s.cfg.width; x++ {
			idx := y * s.cfg.width + x
			if s.front[idx] == s.back[idx] && s.front_clusters[idx] == s.back_clusters[idx] {
				continue
			}
			c := s.back[idx]
			if c.width == 0 && c.rune_val == 0 {
				continue
			}
			if use_color {
				// Only omit CUP when BOTH the preceding cell and the current cell are
				// unambiguous width-1 printable ASCII (0x20..0x7e) with no stored cluster,
				// preventing UAX #29 GB9 extender concatenation or width desync.
				cur_ascii_safe := s.back_clusters[idx].len == 0 && c.width == 1
					&& c.rune_val >= 0x20 && c.rune_val <= 0x7e
				if !cursor_valid || !cur_ascii_safe || cur_x != x {
					out.text('\x1b[')
					out.decimal(u64(y + 1))
					out.byte(`;`)
					out.decimal(u64(x + 1))
					out.byte(`H`)
				}
				if !style_active {
					// Leading 0 clears any externally inherited SGR attributes at frame entry.
					out.text('\x1b[0;38;5;')
					out.decimal(u64(c.fg))
					out.text(';48;5;')
					out.decimal(u64(c.bg))
					out.byte(`m`)
					cur_fg = c.fg
					cur_bg = c.bg
					style_active = true
				} else if c.fg != cur_fg && c.bg != cur_bg {
					out.text('\x1b[38;5;')
					out.decimal(u64(c.fg))
					out.text(';48;5;')
					out.decimal(u64(c.bg))
					out.byte(`m`)
					cur_fg = c.fg
					cur_bg = c.bg
				} else if c.fg != cur_fg {
					out.text('\x1b[38;5;')
					out.decimal(u64(c.fg))
					out.byte(`m`)
					cur_fg = c.fg
				} else if c.bg != cur_bg {
					out.text('\x1b[48;5;')
					out.decimal(u64(c.bg))
					out.byte(`m`)
					cur_bg = c.bg
				}
				if out.len > s.cfg.max_frame_bytes {
					return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'screen diff exceeds max_frame_bytes')
				}
				if s.back_clusters[idx].len > 0 {
					if s.back_clusters[idx].len > s.cfg.max_frame_bytes - out.len {
						return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'screen diff exceeds max_frame_bytes')
					}
					out.text(s.back_clusters[idx])
					cursor_valid = false
				} else {
					out.utf8(c.rune_val)
					if cur_ascii_safe && x + 1 < safe_width {
						cur_x = x + 1
						cursor_valid = true
					} else {
						cursor_valid = false
					}
				}
			} else {
				out.decimal(u64(y))
				out.byte(`,`)
				out.decimal(u64(x))
				out.byte(`:`)
				if out.len > s.cfg.max_frame_bytes {
					return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'screen diff exceeds max_frame_bytes')
				}
				if s.back_clusters[idx].len > 0 {
					if s.back_clusters[idx].len > s.cfg.max_frame_bytes - out.len {
						return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'screen diff exceeds max_frame_bytes')
					}
					out.text(s.back_clusters[idx])
				} else {
					out.utf8(c.rune_val)
				}
				out.byte(`\n`)
			}
			if out.len > s.cfg.max_frame_bytes {
				return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'screen diff exceeds max_frame_bytes')
			}
		}
	}
	if use_color && style_active {
		if 4 > s.cfg.max_frame_bytes - out.len {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'screen diff exceeds max_frame_bytes')
		}
		out.text('\x1b[0m')
	}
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
	if s.front_clusters.cap > 0 {
		for i := 0; i < s.front_clusters.len; i++ {
			if s.front_clusters[i].str == s.back_clusters[i].str {
				s.back_clusters[i] = ''
			}
		}
		unsafe { s.front_clusters.free() }
	}
	if s.back_clusters.cap > 0 {
		unsafe { s.back_clusters.free() }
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
	return Progress{
		cfg:         cfg
		label:       if cfg.label == '' { '' } else { cfg.label.clone() }
		initialized: true
	}
}

// is_valid reports whether p is initialized.
pub fn (p &Progress) is_valid() bool {
	return p.initialized
}

// update_into writes a progress update into dst if allowed by TerminalCaps and min_interval_ns.
// Always silent (emitted == false, bytes_written == 0) in .json_machine or .non_tty modes.
pub fn (mut p Progress) update_into(current u64, mut dst []u8) !ProgressOutcome {
	if !p.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized progress')
	}
	mut percent := u8(100)
	if current < p.cfg.total {
		if current <= max_u64 / u64(100) {
			percent = u8((current * u64(100)) / p.cfg.total)
		} else {
			c_scaled := current >> 8
			t_scaled := p.cfg.total >> 8
			pct := (c_scaled * u64(100)) / t_scaled
			percent = if pct >= u64(100) { u8(99) } else { u8(pct) }
		}
	}
	if p.cfg.caps.output == .json_machine || p.cfg.caps.tty != .interactive_tty {
		return ProgressOutcome{
			emitted:       false
			bytes_written: 0
			percent:       percent
		}
	}
	now := p.cfg.clock.now_mono_ns() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .unavailable, 'progress clock failed')
	}
	should_emit := !p.has_drawn || current >= p.cfg.total
		|| (now >= p.last_draw_ns && now - p.last_draw_ns >= p.cfg.min_interval_ns)
	if !should_emit {
		return ProgressOutcome{
			emitted:       false
			bytes_written: 0
			percent:       percent
		}
	}
	final_draw := current >= p.cfg.total
	mut count := OutputWriter{}
	write_progress(mut count, p.label, percent, final_draw)
	if dst.len < count.len {
		return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for progress')
	}
	mut out := OutputWriter{
		dst: dst.data
	}
	write_progress(mut out, p.label, percent, final_draw)
	p.has_drawn = true
	p.last_draw_ns = now
	return ProgressOutcome{
		emitted:       true
		bytes_written: out.len
		percent:       percent
	}
}

fn write_progress(mut out OutputWriter, label string, percent u8, final_draw bool) {
	out.byte(`\r`)
	if label != '' {
		out.text(label)
		out.byte(` `)
	}
	out.decimal(u64(percent))
	out.byte(`%`)
	if final_draw {
		out.byte(`\n`)
	}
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

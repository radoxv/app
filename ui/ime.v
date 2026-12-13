// Dedicated preallocated UTF-8 IME preedit buffer for app.ui.
// Borrowed preedit text stays out of UiEvent to prevent dangling references.
module ui

import base.errors
import codec.text
import memory

// ImeState tracks the lifecycle of an IME composition session. Zero value .unset fails closed.
pub enum ImeState {
	unset
	inactive
	composing
}

// ImePreeditView is a non-owning borrowed view of the active IME preedit buffer.
// Valid only until the owning ImePreedit is mutated or destroyed.
pub struct ImePreeditView {
pub:
	state      ImeState
	bytes      memory.View[u8]
	cursor     int
	sel_start  int
	sel_end    int
	generation u64
}

// ImePreedit owns a preallocated UTF-8 composition buffer for Input Method Editor preedit state.
// Single owner; call destroy() idempotently under -gc none.
pub struct ImePreedit {
mut:
	buf         memory.Buffer[u8]
	byte_len    int
	cursor      int
	sel_start   int
	sel_end     int
	cur_state   ImeState
	generation  u64
	initialized bool
}

fn is_utf8_boundary(s string, pos int) bool {
	if pos == 0 || pos == s.len {
		return true
	}
	if pos < 0 || pos > s.len {
		return false
	}
	return (s[pos] & 0xc0) != 0x80
}

// new_ime_preedit allocates a bounded IME composition buffer with max_bytes > 0.
pub fn new_ime_preedit(max_bytes int) !ImePreedit {
	if max_bytes <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'ime preedit max_bytes must be positive')
	}
	buf := memory.buffer[u8](max_bytes) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'ime preedit buffer allocation failed')
	}
	return ImePreedit{
		buf:         buf
		byte_len:    0
		cursor:      0
		sel_start:   0
		sel_end:     0
		cur_state:   .inactive
		generation:  0
		initialized: true
	}
}

// is_valid reports whether p is initialized and backed by live storage.
pub fn (p &ImePreedit) is_valid() bool {
	return p.initialized && p.buf.is_valid() && p.cur_state != .unset
}

// state returns the current ImeState (.unset if uninitialized/destroyed).
pub fn (p &ImePreedit) state() ImeState {
	if !p.is_valid() {
		return .unset
	}
	return p.cur_state
}

// len returns the current UTF-8 preedit byte length.
pub fn (p &ImePreedit) len() int {
	if !p.is_valid() {
		return 0
	}
	return p.byte_len
}

// capacity returns the preallocated byte capacity.
pub fn (p &ImePreedit) capacity() int {
	if !p.is_valid() {
		return 0
	}
	return p.buf.len()
}

// begin transitions an inactive IME session into .composing state.
// Fails closed if uninitialized or already composing.
pub fn (mut p ImePreedit) begin() ! {
	if !p.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized ime preedit')
	}
	if p.cur_state != .inactive {
		return errors.new_literal(err_invalid_input, .invalid_input, 'ime preedit already composing')
	}
	p.byte_len = 0
	p.cursor = 0
	p.sel_start = 0
	p.sel_end = 0
	p.cur_state = .composing
	p.generation++
}

// update validates UTF-8 preedit text and character-boundary cursor/selection offsets,
// then copies into the preallocated buffer with zero heap allocations (error-atomic).
pub fn (mut p ImePreedit) update(preedit_text string, cursor int, sel_start int, sel_end int) ! {
	if !p.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized ime preedit')
	}
	if p.cur_state != .composing {
		return errors.new_literal(err_invalid_input, .invalid_input, 'ime preedit is not composing')
	}
	if preedit_text.len > p.buf.len() {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'ime preedit exceeds buffer capacity')
	}
	if preedit_text != '' {
		_ = text.view(preedit_text) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_input, .invalid_input, 'invalid utf-8 ime preedit text')
		}
	}
	if cursor < 0 || cursor > preedit_text.len || sel_start < 0 || sel_end < sel_start
		|| sel_end > preedit_text.len {
		return errors.new_literal(err_invalid_input, .invalid_input, 'ime preedit cursor or selection out of bounds')
	}
	if !is_utf8_boundary(preedit_text, cursor) || !is_utf8_boundary(preedit_text, sel_start)
		|| !is_utf8_boundary(preedit_text, sel_end) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'ime preedit cursor or selection splits utf-8 codepoint')
	}
	for i := 0; i < preedit_text.len; i++ {
		p.buf.set(i, preedit_text[i])!
	}
	p.byte_len = preedit_text.len
	p.cursor = cursor
	p.sel_start = sel_start
	p.sel_end = sel_end
	p.generation++
}

// commit_into copies active preedit bytes into dst, resets the session to .inactive,
// and returns the number of bytes written (error-atomic if dst is too small).
pub fn (mut p ImePreedit) commit_into(mut dst []u8) !int {
	if !p.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized ime preedit')
	}
	if p.cur_state != .composing {
		return errors.new_literal(err_invalid_input, .invalid_input, 'ime preedit is not composing')
	}
	if dst.len < p.byte_len {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'destination buffer shorter than ime preedit')
	}
	written := p.byte_len
	for i := 0; i < written; i++ {
		dst[i] = p.buf.at(i)!
	}
	p.byte_len = 0
	p.cursor = 0
	p.sel_start = 0
	p.sel_end = 0
	p.cur_state = .inactive
	p.generation++
	return written
}

// cancel clears active preedit state and returns the session to .inactive.
pub fn (mut p ImePreedit) cancel() ! {
	if !p.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized ime preedit')
	}
	p.byte_len = 0
	p.cursor = 0
	p.sel_start = 0
	p.sel_end = 0
	p.cur_state = .inactive
	p.generation++
}

// view returns a non-owning borrowed ImePreeditView over the current preedit bytes.
pub fn (p &ImePreedit) view() !ImePreeditView {
	if !p.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized ime preedit')
	}
	bytes := p.buf.view(0, p.byte_len) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'failed to slice ime preedit view')
	}
	return ImePreeditView{
		state:      p.cur_state
		bytes:      bytes
		cursor:     p.cursor
		sel_start:  p.sel_start
		sel_end:    p.sel_end
		generation: p.generation
	}
}

// destroy releases the preallocated composition buffer idempotently under -gc none.
pub fn (mut p ImePreedit) destroy() {
	if !p.initialized {
		return
	}
	p.initialized = false
	p.buf.destroy()
	p = ImePreedit{}
}

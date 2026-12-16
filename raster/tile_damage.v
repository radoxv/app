// Opt-in dirty tile bitmap damage planner (TileDamageTracker) for app.raster.
// Preserves DamageTracker (exact disjoint rectangle splitting) untouched while offering
// O(dirty_rects + tile_words) planning over a u64 tile bitset grid with exact conservative
// superset coverage, pairwise-disjoint viewport-clipped output rects, multi-backbuffer
// history (1..4), area-permille full-redraw fallback, and zero steady-state allocations.
module raster

import app.ui
import base.errors
import memory

// TileDamagePolicy selects how dirty tiles are emitted into pairwise-disjoint rectangles.
// Zero value .unset fails closed.
pub enum TileDamagePolicy {
	unset
	per_tile
	coalesce_strips
}

// TileDamageConfig configures a bounded zero-alloc TileDamageTracker. Zero value fails closed.
pub struct TileDamageConfig {
pub:
	viewport                  ui.Rect
	tile_size                 i32
	history_depth             int
	max_output_rects          int
	full_redraw_area_permille u16
	policy                    TileDamagePolicy
}

const max_tile_bitset_words = u64(1_048_576)
const max_tile_strip_scratch_bytes = u64(8_388_608)

// validate enforces positive viewport, tile_size in 1..1024, history_depth in 1..4,
// positive max_output_rects, full_redraw_area_permille in 1..1000, non-unset policy,
// and checked non-overflowing bitset/pool capacities.
pub fn (c TileDamageConfig) validate() ! {
	c.viewport.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid tile damage viewport')
	}
	if c.viewport.width <= 0 || c.viewport.height <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'tile damage viewport must be positive')
	}
	if c.tile_size < 1 || c.tile_size > 1024 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'tile_size must be in 1..1024')
	}
	if c.history_depth < 1 || c.history_depth > 4 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'tile damage history_depth must be in 1..4')
	}
	if c.max_output_rects <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'tile damage max_output_rects must be positive')
	}
	if c.full_redraw_area_permille < 1 || c.full_redraw_area_permille > 1000 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'full_redraw_area_permille must be in 1..1000')
	}
	if c.policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'tile damage policy cannot be unset')
	}
	ts := u64(c.tile_size)
	cols_u64 := (u64(c.viewport.width) - 1) / ts + 1
	rows_u64 := (u64(c.viewport.height) - 1) / ts + 1
	wpr_u64 := (cols_u64 - 1) / u64(64) + 1
	bitset_words := memory.checked_mul_u64(rows_u64, wpr_u64) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'tile bitset word count overflow')
	}
	if bitset_words > max_tile_bitset_words {
		return errors.new_literal(err_overflow, .limit_exceeded, 'tile bitset exceeds maximum word bound')
	}
	hist_words := memory.checked_mul_u64(u64(c.history_depth), bitset_words) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'tile history word count overflow')
	}
	hist_bytes := memory.checked_mul_u64(hist_words, 8) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'tile history byte size overflow')
	}
	if c.policy == .coalesce_strips {
		max_runs_u64 := (cols_u64 - 1) / u64(2) + 1
		runs_bytes := memory.checked_mul_u64(max_runs_u64, u64(sizeof(TileStrip))) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .limit_exceeded, 'tile strip scratch size overflow')
		}
		if runs_bytes > max_tile_strip_scratch_bytes || runs_bytes > u64(max_int) {
			return errors.new_literal(err_overflow, .limit_exceeded, 'tile strip scratch exceeds maximum bound')
		}
	}
	out_bytes := memory.checked_mul_u64(u64(c.max_output_rects), u64(sizeof(ui.Rect))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'tile output rect pool overflow')
	}
	if cols_u64 > u64(max_i32) || rows_u64 > u64(max_i32) || hist_bytes > u64(max_int)
		|| out_bytes > u64(max_int) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'tile damage pool capacity exceeds max_int')
	}
}

struct TileStrip {
	tx0     int
	tx1     int
	out_idx int
}

fn popcount_u64_swar(v_in u64) u64 {
	mut v := v_in
	v = v - ((v >> u64(1)) & u64(0x5555555555555555))
	v = (v & u64(0x3333333333333333)) + ((v >> u64(2)) & u64(0x3333333333333333))
	v = (v + (v >> u64(4))) & u64(0x0f0f0f0f0f0f0f0f)
	v = v + (v >> u64(8))
	v = v + (v >> u64(16))
	v = v + (v >> u64(32))
	return v & u64(0x7f)
}

fn ctz_u64_pure(v_in u64) int {
	if v_in == 0 {
		return 64
	}
	mut v := v_in
	mut n := 0
	if (v & u64(0xffffffff)) == 0 {
		n += 32
		v >>= u64(32)
	}
	if (v & u64(0xffff)) == 0 {
		n += 16
		v >>= u64(16)
	}
	if (v & u64(0xff)) == 0 {
		n += 8
		v >>= u64(8)
	}
	if (v & u64(0xf)) == 0 {
		n += 4
		v >>= u64(4)
	}
	if (v & u64(0x3)) == 0 {
		n += 2
		v >>= u64(2)
	}
	if (v & u64(0x1)) == 0 {
		n++
	}
	return n
}

fn tile_pow2_shift(ts i32) (bool, u32) {
	if ts <= 0 || (ts & (ts - 1)) != 0 {
		return false, u32(0)
	}
	mut s := u32(0)
	mut v := ts
	for v > 1 {
		v >>= 1
		s++
	}
	return true, s
}

// TileDamageTracker plans pairwise-disjoint screen damage using a row-aligned u64 tile bitset
// over a tile_size x tile_size grid with multi-backbuffer history (1..4) and zero steady-state
// allocations. Every dirty pixel is conservatively covered; output rects are viewport-clipped
// and pairwise disjoint. Single owner; call destroy() idempotently under -gc none.
pub struct TileDamageTracker {
mut:
	cfg                TileDamageConfig
	cols               int
	rows               int
	words_per_row      int
	bitset_words       int
	tile_is_pow2       bool
	tile_shift         u32
	history_bits       memory.Buffer[u64]
	history_full       memory.Buffer[bool]
	pending_bits       memory.Buffer[u64]
	candidate_bits     memory.Buffer[u64]
	union_bits         memory.Buffer[u64]
	prev_runs          memory.Buffer[TileStrip]
	curr_runs          memory.Buffer[TileStrip]
	out_pool           memory.Buffer[ui.Rect]
	head               int
	committed_frames   u64
	invalidated        bool
	pending_delta_full bool
	pending_revision   u64
	has_pending        bool
	initialized        bool
}

// new_tile_damage_tracker allocates all tile bitsets, history ring, and strip scratch buffers upfront.
pub fn new_tile_damage_tracker(cfg TileDamageConfig) !TileDamageTracker {
	cfg.validate()!
	ts := u64(cfg.tile_size)
	cols := int((u64(cfg.viewport.width) - 1) / ts + 1)
	rows := int((u64(cfg.viewport.height) - 1) / ts + 1)
	wpr := int((u64(cols) - 1) / u64(64) + 1)
	bitset_words := rows * wpr
	hist_words := cfg.history_depth * bitset_words
	max_runs_per_row := if cfg.policy == .coalesce_strips {
		if (cols + 1) / 2 > 0 {
			(cols + 1) / 2
		} else {
			1
		}
	} else {
		1
	}
	is_pow2, shift := tile_pow2_shift(cfg.tile_size)

	mut ok := false
	mut history_bits := memory.buffer[u64](hist_words) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'tile history_bits allocation failed')
	}
	defer {
		if !ok {
			history_bits.destroy()
		}
	}
	mut history_full := memory.buffer[bool](cfg.history_depth) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'tile history_full allocation failed')
	}
	defer {
		if !ok {
			history_full.destroy()
		}
	}
	history_full.fill(true) or {
		errors.destroy_error(err)
		return errors.new_literal(err_damage_invalid, .invalid_input, 'tile history_full init failed')
	}
	mut pending_bits := memory.buffer[u64](bitset_words) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'tile pending_bits allocation failed')
	}
	defer {
		if !ok {
			pending_bits.destroy()
		}
	}
	mut candidate_bits := memory.buffer[u64](bitset_words) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'tile candidate_bits allocation failed')
	}
	defer {
		if !ok {
			candidate_bits.destroy()
		}
	}
	mut union_bits := memory.buffer[u64](bitset_words) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'tile union_bits allocation failed')
	}
	defer {
		if !ok {
			union_bits.destroy()
		}
	}
	mut prev_runs := memory.buffer[TileStrip](max_runs_per_row) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'tile prev_runs allocation failed')
	}
	defer {
		if !ok {
			prev_runs.destroy()
		}
	}
	mut curr_runs := memory.buffer[TileStrip](max_runs_per_row) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'tile curr_runs allocation failed')
	}
	defer {
		if !ok {
			curr_runs.destroy()
		}
	}
	out_pool := memory.buffer[ui.Rect](cfg.max_output_rects) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'tile out_pool allocation failed')
	}
	ok = true
	return TileDamageTracker{
		cfg:                cfg
		cols:               cols
		rows:               rows
		words_per_row:      wpr
		bitset_words:       bitset_words
		tile_is_pow2:       is_pow2
		tile_shift:         shift
		history_bits:       history_bits
		history_full:       history_full
		pending_bits:       pending_bits
		candidate_bits:     candidate_bits
		union_bits:         union_bits
		prev_runs:          prev_runs
		curr_runs:          curr_runs
		out_pool:           out_pool
		head:               0
		committed_frames:   0
		invalidated:        true
		pending_delta_full: true
		pending_revision:   0
		has_pending:        false
		initialized:        true
	}
}

// is_valid reports whether t owns live bitset and scratch pools.
pub fn (t &TileDamageTracker) is_valid() bool {
	return t.initialized && t.history_bits.is_valid() && t.pending_bits.is_valid()
		&& t.out_pool.is_valid()
}

// config returns the active TileDamageConfig (reflecting any resize()).
pub fn (t &TileDamageTracker) config() TileDamageConfig {
	return t.cfg
}

// tile_cols returns the number of tile columns covering the viewport width.
pub fn (t &TileDamageTracker) tile_cols() int {
	return if t.is_valid() { t.cols } else { 0 }
}

// tile_rows returns the number of tile rows covering the viewport height.
pub fn (t &TileDamageTracker) tile_rows() int {
	return if t.is_valid() { t.rows } else { 0 }
}

// committed_count returns the number of committed frames since init or last invalidate().
pub fn (t &TileDamageTracker) committed_count() u64 {
	return if t.is_valid() { t.committed_frames } else { u64(0) }
}

// invalidate discards all committed history and pending state (call on device-lost, resize, or failed present).
pub fn (mut t TileDamageTracker) invalidate() {
	if !t.is_valid() {
		return
	}
	t.head = 0
	t.committed_frames = 0
	t.invalidated = true
	t.has_pending = false
	t.pending_delta_full = true
	t.history_full.fill(true) or { errors.destroy_error(err) }
	t.history_bits.fill(u64(0)) or { errors.destroy_error(err) }
	t.pending_bits.fill(u64(0)) or { errors.destroy_error(err) }
}

// resize atomically updates the tracked viewport and invalidates history whenever the viewport changes.
// On validation or allocation error, t remains completely unchanged.
pub fn (mut t TileDamageTracker) resize(new_viewport ui.Rect) ! {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tile damage tracker')
	}
	new_viewport.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid resize viewport')
	}
	if new_viewport.width <= 0 || new_viewport.height <= 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'resize viewport must be positive')
	}
	if new_viewport == t.cfg.viewport {
		return
	}
	next_cfg := TileDamageConfig{
		viewport:                  new_viewport
		tile_size:                 t.cfg.tile_size
		history_depth:             t.cfg.history_depth
		max_output_rects:          t.cfg.max_output_rects
		full_redraw_area_permille: t.cfg.full_redraw_area_permille
		policy:                    t.cfg.policy
	}
	next_tracker := new_tile_damage_tracker(next_cfg)!
	t.destroy()
	t = next_tracker
}

fn (mut t TileDamageTracker) mark_clipped_rect_ptr(mut bits_ptr &u64, r ui.Rect) {
	if r.width <= 0 || r.height <= 0 {
		return
	}
	vx0 := i64(t.cfg.viewport.x)
	vy0 := i64(t.cfg.viewport.y)
	vx1 := vx0 + i64(t.cfg.viewport.width)
	vy1 := vy0 + i64(t.cfg.viewport.height)
	mut rx0 := i64(r.x)
	mut ry0 := i64(r.y)
	mut rx1 := rx0 + i64(r.width)
	mut ry1 := ry0 + i64(r.height)
	if rx0 < vx0 {
		rx0 = vx0
	}
	if ry0 < vy0 {
		ry0 = vy0
	}
	if rx1 > vx1 {
		rx1 = vx1
	}
	if ry1 > vy1 {
		ry1 = vy1
	}
	if rx1 <= rx0 || ry1 <= ry0 {
		return
	}
	lx0 := rx0 - vx0
	lx1 := rx1 - vx0 - 1
	ly0 := ry0 - vy0
	ly1 := ry1 - vy0 - 1
	mut tx0 := 0
	mut tx1 := 0
	mut ty0 := 0
	mut ty1 := 0
	if t.tile_is_pow2 {
		sh := t.tile_shift
		tx0 = int(lx0 >> sh)
		tx1 = int(lx1 >> sh)
		ty0 = int(ly0 >> sh)
		ty1 = int(ly1 >> sh)
	} else {
		ts := i64(t.cfg.tile_size)
		tx0 = int(lx0 / ts)
		tx1 = int(lx1 / ts)
		ty0 = int(ly0 / ts)
		ty1 = int(ly1 / ts)
	}
	w0 := tx0 >> 6
	w1 := tx1 >> 6
	b0 := u64(tx0 & 63)
	b1 := u64(tx1 & 63)
	mask0 := ~u64(0) << b0
	mask1 := if b1 == 63 { ~u64(0) } else { (u64(1) << (b1 + 1)) - u64(1) }
	wpr := t.words_per_row
	if w0 == w1 {
		m := mask0 & mask1
		for ty := ty0; ty <= ty1; ty++ {
			unsafe {
				bits_ptr[ty * wpr + w0] |= m
			}
		}
		return
	}
	for ty := ty0; ty <= ty1; ty++ {
		row_off := ty * wpr
		unsafe {
			bits_ptr[row_off + w0] |= mask0
			for w := w0 + 1; w < w1; w++ {
				bits_ptr[row_off + w] = ~u64(0)
			}
			bits_ptr[row_off + w1] |= mask1
		}
	}
}

fn (mut t TileDamageTracker) mark_item_bounds_ptr(mut bits_ptr &u64, item PaintBounds) {
	if vb := visual_bounds_in_viewport(item, t.cfg.viewport) {
		t.mark_clipped_rect_ptr(mut bits_ptr, vb)
	}
}

fn (mut t TileDamageTracker) compute_current_delta_bits(prev []PaintBounds, next []PaintBounds) ! {
	mut mv := t.candidate_bits.as_mut_view()!
	mut bits_ptr := unsafe { &u64(mv.raw_mut_ptr()) }
	unsafe { vmemset(bits_ptr, 0, t.bitset_words * int(sizeof(u64))) }
	if prev.len == next.len {
		for i := 0; i < prev.len; i++ {
			if !paint_bounds_differs(prev[i], next[i]) {
				continue
			}
			t.mark_item_bounds_ptr(mut bits_ptr, prev[i])
			t.mark_item_bounds_ptr(mut bits_ptr, next[i])
		}
		return
	}
	min_len := if prev.len < next.len { prev.len } else { next.len }
	mut prefix := 0
	for prefix < min_len && !paint_bounds_differs(prev[prefix], next[prefix]) {
		prefix++
	}
	mut suffix := 0
	for suffix < prev.len - prefix && suffix < next.len - prefix
		&& !paint_bounds_differs(prev[prev.len - 1 - suffix], next[next.len - 1 - suffix]) {
		suffix++
	}
	for i := prefix; i < prev.len - suffix; i++ {
		t.mark_item_bounds_ptr(mut bits_ptr, prev[i])
	}
	for j := prefix; j < next.len - suffix; j++ {
		t.mark_item_bounds_ptr(mut bits_ptr, next[j])
	}
}

fn (t &TileDamageTracker) clipped_tile_rect(tx0 int, tx1 int, ty0 int, ty1 int) ui.Rect {
	ts := i64(t.cfg.tile_size)
	vx0 := i64(t.cfg.viewport.x)
	vy0 := i64(t.cfg.viewport.y)
	vx1 := vx0 + i64(t.cfg.viewport.width)
	vy1 := vy0 + i64(t.cfg.viewport.height)
	px0 := vx0 + i64(tx0) * ts
	py0 := vy0 + i64(ty0) * ts
	mut px1 := vx0 + i64(tx1) * ts
	mut py1 := vy0 + i64(ty1) * ts
	if px1 > vx1 {
		px1 = vx1
	}
	if py1 > vy1 {
		py1 = vy1
	}
	return ui.Rect{
		x:      i32(px0)
		y:      i32(py0)
		width:  i32(px1 - px0)
		height: i32(py1 - py0)
	}
}

fn (t &TileDamageTracker) compute_union_area(u_ptr &u64) u64 {
	ts := u64(t.cfg.tile_size)
	rem_w := u64(t.cfg.viewport.width) % ts
	last_col_w := if rem_w == 0 { ts } else { rem_w }
	rem_h := u64(t.cfg.viewport.height) % ts
	last_row_h := if rem_h == 0 { ts } else { rem_h }
	last_col := t.cols - 1
	last_col_word := last_col >> 6
	last_col_bit := u64(last_col & 63)
	wpr := t.words_per_row
	mut total := u64(0)
	for ty := 0; ty < t.rows; ty++ {
		row_off := ty * wpr
		mut row_tiles := u64(0)
		for w := 0; w < wpr; w++ {
			word := unsafe { u_ptr[row_off + w] }
			if word != 0 {
				row_tiles += popcount_u64_swar(word)
			}
		}
		if row_tiles == 0 {
			continue
		}
		row_h := if ty == t.rows - 1 { last_row_h } else { ts }
		last_dirty := (unsafe { u_ptr[row_off + last_col_word] } >> last_col_bit) & u64(1)
		full_tiles := row_tiles - last_dirty
		total += (full_tiles * ts + last_dirty * last_col_w) * row_h
	}
	return total
}

struct StripEmitState {
mut:
	p_idx    int
	curr_len int
	out_len  int
}

fn (mut t TileDamageTracker) extract_per_tile(u_ptr &u64) !(int, bool) {
	mut out_mv := t.out_pool.as_mut_view()!
	mut out_ptr := unsafe { &ui.Rect(out_mv.raw_mut_ptr()) }
	max_out := t.cfg.max_output_rects
	wpr := t.words_per_row
	mut out_len := 0
	for ty := 0; ty < t.rows; ty++ {
		row_off := ty * wpr
		for w := 0; w < wpr; w++ {
			mut word := unsafe { u_ptr[row_off + w] }
			base_tx := w * 64
			for word != 0 {
				b := ctz_u64_pure(word)
				tx := base_tx + b
				if out_len >= max_out {
					return 0, true
				}
				unsafe {
					out_ptr[out_len] = t.clipped_tile_rect(tx, tx + 1, ty, ty + 1)
				}
				out_len++
				word &= word - 1
			}
		}
	}
	return out_len, false
}

fn (mut t TileDamageTracker) emit_strip_run(tx0 int, tx1 int, ty int, prev_ptr &TileStrip, prev_len int, mut curr_ptr &TileStrip, mut out_ptr &ui.Rect, mut st StripEmitState, max_out int) bool {
	mut p := st.p_idx
	for p < prev_len && unsafe { prev_ptr[p].tx0 } < tx0 {
		p++
	}
	if p < prev_len && unsafe { prev_ptr[p].tx0 } == tx0 && unsafe { prev_ptr[p].tx1 } == tx1 {
		oi := unsafe { prev_ptr[p].out_idx }
		vy0 := i64(t.cfg.viewport.y)
		vy1 := vy0 + i64(t.cfg.viewport.height)
		mut py1 := vy0 + i64(ty + 1) * i64(t.cfg.tile_size)
		if py1 > vy1 {
			py1 = vy1
		}
		unsafe {
			r := out_ptr[oi]
			out_ptr[oi] = ui.Rect{
				x:      r.x
				y:      r.y
				width:  r.width
				height: i32(py1 - i64(r.y))
			}
			curr_ptr[st.curr_len] = TileStrip{
				tx0:     tx0
				tx1:     tx1
				out_idx: oi
			}
		}
		st.curr_len++
		st.p_idx = p + 1
		return true
	}
	st.p_idx = p
	if st.out_len >= max_out {
		return false
	}
	oi := st.out_len
	unsafe {
		out_ptr[oi] = t.clipped_tile_rect(tx0, tx1, ty, ty + 1)
		curr_ptr[st.curr_len] = TileStrip{
			tx0:     tx0
			tx1:     tx1
			out_idx: oi
		}
	}
	st.out_len = oi + 1
	st.curr_len++
	return true
}

fn (mut t TileDamageTracker) extract_coalesced_strips(u_ptr &u64) !(int, bool) {
	mut out_mv := t.out_pool.as_mut_view()!
	mut out_ptr := unsafe { &ui.Rect(out_mv.raw_mut_ptr()) }
	mut prev_mv := t.prev_runs.as_mut_view()!
	mut curr_mv := t.curr_runs.as_mut_view()!
	mut prev_ptr := unsafe { &TileStrip(prev_mv.raw_mut_ptr()) }
	mut curr_ptr := unsafe { &TileStrip(curr_mv.raw_mut_ptr()) }

	max_out := t.cfg.max_output_rects
	wpr := t.words_per_row
	cols := t.cols
	mut st := StripEmitState{}
	mut prev_len := 0

	for ty := 0; ty < t.rows; ty++ {
		row_off := ty * wpr
		st.curr_len = 0
		st.p_idx = 0
		mut in_run := false
		mut run_start := 0
		for w := 0; w < wpr; w++ {
			mut word := unsafe { u_ptr[row_off + w] }
			base_tx := w * 64
			if word == 0 {
				if in_run {
					if !t.emit_strip_run(run_start, base_tx, ty, prev_ptr, prev_len, mut
						curr_ptr, mut out_ptr, mut st, max_out)
					{
						return 0, true
					}
					in_run = false
				}
				continue
			}
			if word == ~u64(0) {
				if !in_run {
					in_run = true
					run_start = base_tx
				}
				continue
			}
			if in_run {
				if (word & u64(1)) == 0 {
					if !t.emit_strip_run(run_start, base_tx, ty, prev_ptr, prev_len, mut
						curr_ptr, mut out_ptr, mut st, max_out)
					{
						return 0, true
					}
					in_run = false
				} else {
					z := ctz_u64_pure(~word)
					if !t.emit_strip_run(run_start, base_tx + z, ty, prev_ptr, prev_len, mut
						curr_ptr, mut out_ptr, mut st, max_out)
					{
						return 0, true
					}
					in_run = false
					word &= ~((u64(1) << u64(z)) - u64(1))
				}
			}
			for word != 0 {
				s := ctz_u64_pure(word)
				shifted := word >> u64(s)
				all_ones := ~u64(0) >> u64(s)
				if shifted == all_ones {
					in_run = true
					run_start = base_tx + s
					break
				}
				rlen := ctz_u64_pure(~shifted)
				if !t.emit_strip_run(base_tx + s, base_tx + s + rlen, ty, prev_ptr, prev_len, mut
					curr_ptr, mut out_ptr, mut st, max_out)
				{
					return 0, true
				}
				next_bit := s + rlen
				if next_bit >= 64 {
					break
				}
				word &= ~((u64(1) << u64(next_bit)) - u64(1))
			}
		}
		if in_run {
			if !t.emit_strip_run(run_start, cols, ty, prev_ptr, prev_len, mut curr_ptr, mut
				out_ptr, mut st, max_out)
			{
				return 0, true
			}
		}
		tmp_ptr := prev_ptr
		prev_ptr = curr_ptr
		curr_ptr = tmp_ptr
		prev_len = st.curr_len
	}
	return st.out_len, false
}

fn (mut t TileDamageTracker) publish_candidate_pending(current_delta_full bool, revision u64) ! {
	cand_v := t.candidate_bits.as_view()!
	mut pend_mv := t.pending_bits.as_mut_view()!
	cand_ptr := unsafe { &u64(cand_v.raw_ptr()) }
	mut pend_ptr := unsafe { &u64(pend_mv.raw_mut_ptr()) }
	if current_delta_full {
		unsafe { vmemset(pend_ptr, 0, t.bitset_words * int(sizeof(u64))) }
	} else {
		unsafe { vmemcpy(pend_ptr, cand_ptr, t.bitset_words * int(sizeof(u64))) }
	}
	t.pending_delta_full = current_delta_full
	t.pending_revision = revision
	t.has_pending = true
}

fn (mut t TileDamageTracker) finalize_plan_into(ctx DamageFrameContext, current_delta_full bool, mut dst []ui.Rect) !DamageSummary {
	if !ctx.target_valid || !ctx.clear_opaque || current_delta_full || ctx.buffer_age < 1
		|| ctx.buffer_age > t.cfg.history_depth || u64(ctx.buffer_age - 1) > t.committed_frames {
		t.publish_candidate_pending(current_delta_full, ctx.revision)!
		return DamageSummary{
			full_redraw: true
			empty:       false
			rect_count:  0
			dirty_area:  rect_area_u64(t.cfg.viewport)
			revision:    ctx.revision
		}
	}

	h := t.cfg.history_depth
	for j := 1; j < ctx.buffer_age; j++ {
		slot := (t.head - j + h) % h
		is_full := t.history_full.at(slot) or {
			errors.destroy_error(err)
			t.publish_candidate_pending(current_delta_full, ctx.revision)!
			return DamageSummary{
				full_redraw: true
				dirty_area:  rect_area_u64(t.cfg.viewport)
				revision:    ctx.revision
			}
		}
		if is_full {
			t.publish_candidate_pending(current_delta_full, ctx.revision)!
			return DamageSummary{
				full_redraw: true
				empty:       false
				rect_count:  0
				dirty_area:  rect_area_u64(t.cfg.viewport)
				revision:    ctx.revision
			}
		}
	}

	// Union candidate_bits with prior history slots D_{t-1} .. D_{t-(age-1)} in O(bitset_words).
	cand_v := t.candidate_bits.as_view()!
	hist_v := t.history_bits.as_view()!
	mut union_mv := t.union_bits.as_mut_view()!
	cand_ptr := unsafe { &u64(cand_v.raw_ptr()) }
	hist_ptr := unsafe { &u64(hist_v.raw_ptr()) }
	mut u_ptr := unsafe { &u64(union_mv.raw_mut_ptr()) }

	bw := t.bitset_words
	unsafe { vmemcpy(u_ptr, cand_ptr, bw * int(sizeof(u64))) }
	for j := 1; j < ctx.buffer_age; j++ {
		slot := (t.head - j + h) % h
		base := slot * bw
		for w := 0; w < bw; w++ {
			unsafe {
				u_ptr[w] |= hist_ptr[base + w]
			}
		}
	}

	total_area := t.compute_union_area(u_ptr)
	if total_area == 0 {
		t.publish_candidate_pending(current_delta_full, ctx.revision)!
		return DamageSummary{
			full_redraw: false
			empty:       true
			rect_count:  0
			dirty_area:  0
			revision:    ctx.revision
		}
	}
	if exceeds_area_permille(total_area, t.cfg.viewport, t.cfg.full_redraw_area_permille) {
		t.publish_candidate_pending(current_delta_full, ctx.revision)!
		return DamageSummary{
			full_redraw: true
			empty:       false
			rect_count:  0
			dirty_area:  rect_area_u64(t.cfg.viewport)
			revision:    ctx.revision
		}
	}

	mut out_len := 0
	mut overflowed := false
	if t.cfg.policy == .per_tile {
		out_len, overflowed = t.extract_per_tile(u_ptr)!
	} else {
		out_len, overflowed = t.extract_coalesced_strips(u_ptr)!
	}
	if overflowed {
		t.publish_candidate_pending(current_delta_full, ctx.revision)!
		return DamageSummary{
			full_redraw: true
			empty:       false
			rect_count:  0
			dirty_area:  rect_area_u64(t.cfg.viewport)
			revision:    ctx.revision
		}
	}
	if dst.len < out_len {
		// Reject atomically without disturbing dst or any previously staged pending plan.
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'destination rect slice shorter than planned tile damage count')
	}
	t.publish_candidate_pending(current_delta_full, ctx.revision)!
	out_v := t.out_pool.as_view()!
	out_ptr := unsafe { &ui.Rect(out_v.raw_ptr()) }
	for i := 0; i < out_len; i++ {
		dst[i] = unsafe { out_ptr[i] }
	}
	return DamageSummary{
		full_redraw: false
		empty:       false
		rect_count:  out_len
		dirty_area:  total_area
		revision:    ctx.revision
	}
}

// plan_damage_into computes pairwise-disjoint viewport-clipped tile damage rectangles covering
// the conservative superset of current frame delta D_t and historical deltas D_{t-1} .. D_{t-(age-1)}
// directly into dst with zero steady-state allocations. On fallback to full_redraw, dst is untouched.
// Does NOT commit history; call commit_presented() after a successful present or invalidate() on failure.
pub fn (mut t TileDamageTracker) plan_damage_into(ctx DamageFrameContext, prev []PaintBounds, next []PaintBounds, mut dst []ui.Rect) !DamageSummary {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tile damage tracker')
	}
	for item in prev {
		item.validate()!
	}
	for item in next {
		item.validate()!
	}
	if ctx.buffer_age < 0 {
		return errors.new_literal(err_damage_invalid, .invalid_input, 'buffer_age must be non-negative')
	}
	current_delta_full := t.invalidated
	if !current_delta_full {
		t.compute_current_delta_bits(prev, next)!
	} else {
		t.candidate_bits.fill(u64(0)) or { errors.destroy_error(err) }
	}
	return t.finalize_plan_into(ctx, current_delta_full, mut dst)
}

// plan_rects_into plans pairwise-disjoint viewport-clipped tile damage rectangles directly from
// raw dirty rectangles into dst with zero steady-state allocations. Error-atomic on invalid rects.
pub fn (mut t TileDamageTracker) plan_rects_into(ctx DamageFrameContext, dirty_rects []ui.Rect, mut dst []ui.Rect) !DamageSummary {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tile damage tracker')
	}
	for r in dirty_rects {
		r.validate() or {
			errors.destroy_error(err)
			return errors.new_literal(err_damage_invalid, .invalid_input, 'invalid dirty rect')
		}
	}
	if ctx.buffer_age < 0 {
		return errors.new_literal(err_damage_invalid, .invalid_input, 'buffer_age must be non-negative')
	}
	current_delta_full := t.invalidated
	mut mv := t.candidate_bits.as_mut_view()!
	mut bits_ptr := unsafe { &u64(mv.raw_mut_ptr()) }
	unsafe { vmemset(bits_ptr, 0, t.bitset_words * int(sizeof(u64))) }
	if !current_delta_full {
		for r in dirty_rects {
			t.mark_clipped_rect_ptr(mut bits_ptr, r)
		}
	}
	return t.finalize_plan_into(ctx, current_delta_full, mut dst)
}

// commit_presented commits the pending tile bitset produced by the most recent plan_*_into
// into the history ring. Call ONLY after the frame has been successfully presented.
pub fn (mut t TileDamageTracker) commit_presented() ! {
	if !t.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tile damage tracker')
	}
	if !t.has_pending {
		return errors.new_literal(err_damage_invalid, .invalid_input, 'no pending tile damage plan to commit')
	}
	slot := t.head
	t.history_full.set(slot, t.pending_delta_full)!
	pend_v := t.pending_bits.as_view()!
	mut hist_mv := t.history_bits.as_mut_view()!
	pend_ptr := unsafe { &u64(pend_v.raw_ptr()) }
	mut hist_ptr := unsafe { &u64(hist_mv.raw_mut_ptr()) }
	bw := t.bitset_words
	base := slot * bw
	if t.pending_delta_full {
		unsafe { vmemset(&hist_ptr[base], 0, bw * int(sizeof(u64))) }
	} else {
		unsafe { vmemcpy(&hist_ptr[base], pend_ptr, bw * int(sizeof(u64))) }
	}
	t.head = (t.head + 1) % t.cfg.history_depth
	t.committed_frames++
	t.invalidated = false
	t.has_pending = false
}

// destroy releases all tile bitset and scratch pools idempotently under -gc none.
pub fn (mut t TileDamageTracker) destroy() {
	if !t.initialized {
		return
	}
	t.initialized = false
	t.history_bits.destroy()
	t.history_full.destroy()
	t.pending_bits.destroy()
	t.candidate_bits.destroy()
	t.union_bits.destroy()
	t.prev_runs.destroy()
	t.curr_runs.destroy()
	t.out_pool.destroy()
	t = TileDamageTracker{}
}

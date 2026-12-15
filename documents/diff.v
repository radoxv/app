// Myers O(ND) deterministic sequence, line, token, and document diffing with explicit
// max_d and max_trace_bytes caps (fail-closed) and lossless apply/roundtrip under -gc none.
module documents

import base.errors
import codec.text
import memory
import search.analyzer

const myers_invalid_x = i32(-1)
const myers_block_shift = 8
const myers_block_slots = 1 << myers_block_shift
const myers_block_mask = myers_block_slots - 1
const fnv64_offset_basis = u64(14695981039346656037)
const fnv64_prime = u64(1099511628211)

// DiffOpKind classifies one deterministic Myers edit operation.
// Zero value .unset fails closed.
pub enum DiffOpKind {
	unset
	equal
	delete
	insert
}

// DiffConfig bounds Myers O(ND) diffing against quadratic O(D^2) blowup.
// Zero value fails closed on validate().
pub struct DiffConfig {
pub:
	max_items       int
	max_d           int
	max_trace_bytes u64
}

// validate enforces positive bounds and checked diagonal/coordinate arithmetic.
pub fn (c DiffConfig) validate() ! {
	if c.max_items <= 0 || c.max_d <= 0 || c.max_trace_bytes == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid diff config')
	}
	two_d := memory.checked_mul_u64(u64(c.max_d), 2) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_d overflows 2*D+1')
	}
	diag_width := memory.checked_add_u64(two_d, 1) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_d overflows 2*D+1')
	}
	if diag_width > u64(max_i32) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_d exceeds i32 diagonal bound')
	}
	two_items := memory.checked_mul_u64(u64(c.max_items), 2) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_items overflows coordinate bound')
	}
	if two_items > u64(max_i32) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_items exceeds i32 coordinate bound')
	}
}

// DiffOp is a 0-heap value describing one contiguous equal, delete, or insert span
// using half-open element ranges [old_start, old_end) and [new_start, new_end).
// For .insert ops, [insert_offset, insert_offset + (new_end - new_start)) indexes inserted items.
pub struct DiffOp {
pub:
	kind          DiffOpKind
	old_start     int
	old_end       int
	new_start     int
	new_end       int
	insert_offset int
}

// DiffScript owns a deterministic minimal Myers edit script and its inserted items.
// Single owner; call destroy() idempotently under -gc none.
pub struct DiffScript {
mut:
	ops              []DiffOp
	inserted         []string
	edit_distance    int
	old_count        int
	new_count        int
	old_digest       u64
	trace_bytes_used u64
	initialized      bool
}

// is_valid reports whether ds is initialized.
pub fn (ds &DiffScript) is_valid() bool {
	return ds.initialized
}

// distance returns the minimal Myers edit distance D (delete=1, insert=1, substitute=2).
pub fn (ds &DiffScript) distance() int {
	if !ds.initialized {
		return 0
	}
	return ds.edit_distance
}

// old_len returns the element count of the old sequence.
pub fn (ds &DiffScript) old_len() int {
	if !ds.initialized {
		return 0
	}
	return ds.old_count
}

// new_len returns the element count of the new sequence.
pub fn (ds &DiffScript) new_len() int {
	if !ds.initialized {
		return 0
	}
	return ds.new_count
}

// op_count returns the number of coalesced DiffOps in ds.
pub fn (ds &DiffScript) op_count() int {
	if !ds.initialized {
		return 0
	}
	return ds.ops.len
}

// op_at returns the DiffOp at index or err_out_of_bounds.
pub fn (ds &DiffScript) op_at(index int) !DiffOp {
	if !ds.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized diff script')
	}
	if index < 0 || index >= ds.ops.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'diff op index out of bounds')
	}
	return ds.ops[index]
}

// inserted_count returns the number of inserted elements stored in ds.
pub fn (ds &DiffScript) inserted_count() int {
	if !ds.initialized {
		return 0
	}
	return ds.inserted.len
}

// inserted_view returns a borrowed zero-heap view of inserted item index, valid until destroy().
pub fn (ds &DiffScript) inserted_view(index int) !string {
	if !ds.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized diff script')
	}
	if index < 0 || index >= ds.inserted.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'inserted item index out of bounds')
	}
	return ds.inserted[index]
}

// trace_bytes returns the exact Myers trace table byte count used to compute ds.
pub fn (ds &DiffScript) trace_bytes() u64 {
	if !ds.initialized {
		return 0
	}
	return ds.trace_bytes_used
}

// destroy frees owned operations and inserted strings idempotently under -gc none.
pub fn (mut ds DiffScript) destroy() {
	if !ds.initialized {
		return
	}
	ds.initialized = false
	if ds.ops.cap > 0 {
		unsafe { ds.ops.free() }
	}
	free_owned_strings(mut ds.inserted)
	ds = DiffScript{}
}

// DiffSequence owns the reconstructed sequence produced by apply_diff_sequences.
// Single owner; call destroy() idempotently under -gc none.
pub struct DiffSequence {
mut:
	items       []string
	initialized bool
}

// is_valid reports whether seq is initialized.
pub fn (seq &DiffSequence) is_valid() bool {
	return seq.initialized
}

// len returns the number of elements in seq.
pub fn (seq &DiffSequence) len() int {
	if !seq.initialized {
		return 0
	}
	return seq.items.len
}

// at returns a borrowed zero-heap view of element index, valid until seq.destroy().
pub fn (seq &DiffSequence) at(index int) !string {
	if !seq.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized diff sequence')
	}
	if index < 0 || index >= seq.items.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'diff sequence index out of bounds')
	}
	return seq.items[index]
}

// destroy frees every owned string element and backing storage idempotently under -gc none.
pub fn (mut seq DiffSequence) destroy() {
	if !seq.initialized {
		return
	}
	seq.initialized = false
	free_owned_strings(mut seq.items)
	seq = DiffSequence{}
}

fn free_owned_strings(mut xs []string) {
	for i := 0; i < xs.len; i++ {
		if xs[i] != '' {
			unsafe { xs[i].free() }
		}
	}
	if xs.cap > 0 {
		unsafe { (&array(&xs)).free() }
	}
}

struct SliceRef {
	ptr &u8 = unsafe { nil }
	len int
}

fn slice_ref_eq(a SliceRef, b SliceRef) bool {
	if a.len != b.len {
		return false
	}
	if a.len == 0 {
		return true
	}
	return unsafe { vmemcmp(a.ptr, b.ptr, a.len) == 0 }
}

fn fnv64_mix_byte(h u64, b u8) u64 {
	return (h ^ u64(b)) * fnv64_prime
}

fn fnv64_mix_u64(h u64, v u64) u64 {
	mut out := h
	for shift := 0; shift < 64; shift += 8 {
		out = fnv64_mix_byte(out, u8((v >> u64(shift)) & 0xff))
	}
	return out
}

// hash_slice_refs computes a length-delimited 64-bit FNV-1a digest of the sequence
// so apply_diff_* rejects scripts applied to a different base with identical length.
fn hash_slice_refs(xs []SliceRef) u64 {
	mut h := fnv64_mix_u64(fnv64_offset_basis, u64(xs.len))
	for i := 0; i < xs.len; i++ {
		r := xs[i]
		h = fnv64_mix_u64(h, u64(r.len))
		for j := 0; j < r.len; j++ {
			h = fnv64_mix_byte(h, unsafe { r.ptr[j] })
		}
	}
	return h
}

// MyersTraceArena stores triangular i32 trace entries in fixed-size blocks capped strictly
// by max_slots so allocated backing storage never exceeds max_trace_bytes (zero doubling).
struct MyersTraceArena {
	max_slots int
mut:
	blocks    [][]i32
	len       int
	allocated int
}

fn new_myers_trace_arena(max_trace_bytes u64) MyersTraceArena {
	slots_u64 := max_trace_bytes / u64(sizeof(i32))
	max_slots := if slots_u64 > u64(max_i32) { max_i32 } else { int(slots_u64) }
	mut blocks := [][]i32{cap: 16}
	unsafe {
		blocks.flags.set(.noslices)
	}
	return MyersTraceArena{
		max_slots: max_slots
		blocks:    blocks
	}
}

fn (mut ta MyersTraceArena) push(val i32) ! {
	if ta.len >= ta.max_slots {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'myers trace exceeds max_trace_bytes')
	}
	block_idx := ta.len >> myers_block_shift
	offset := ta.len & myers_block_mask
	if block_idx >= ta.blocks.len {
		rem := ta.max_slots - ta.allocated
		chunk := if rem < myers_block_slots { rem } else { myers_block_slots }
		if chunk <= 0 {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'myers trace exceeds max_trace_bytes')
		}
		mut blk := []i32{len: chunk, cap: chunk}
		unsafe {
			blk.flags.set(.noslices)
		}
		ta.blocks << blk
		ta.allocated += chunk
	}
	ta.blocks[block_idx][offset] = val
	ta.len++
}

fn (ta &MyersTraceArena) get(idx int) i32 {
	return ta.blocks[idx >> myers_block_shift][idx & myers_block_mask]
}

fn (mut ta MyersTraceArena) destroy() {
	for i := 0; i < ta.blocks.len; i++ {
		if ta.blocks[i].cap > 0 {
			unsafe { ta.blocks[i].free() }
		}
	}
	if ta.blocks.cap > 0 {
		unsafe { ta.blocks.free() }
	}
	ta = MyersTraceArena{}
}

fn myers_trace_slots(d int) !u64 {
	d1 := memory.checked_add_u64(u64(d), 1) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'myers trace slot overflow')
	}
	d2 := memory.checked_add_u64(u64(d), 2) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'myers trace slot overflow')
	}
	half_even := if (d1 & 1) == 0 { d1 >> 1 } else { d2 >> 1 }
	other := if (d1 & 1) == 0 { d2 } else { d1 }
	return memory.checked_mul_u64(half_even, other) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'myers trace slot overflow')
	}
}

fn myers_check_trace_budget(d int, max_trace_bytes u64) !u64 {
	slots := myers_trace_slots(d)!
	if slots > u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'myers trace exceeds i32 slot bound')
	}
	bytes := memory.checked_mul_u64(slots, u64(sizeof(i32))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'myers trace byte overflow')
	}
	if bytes > max_trace_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'myers trace exceeds max_trace_bytes')
	}
	return bytes
}

fn push_rev_diff_op(mut rev_ops []DiffOp, kind DiffOpKind, os int, oe int, ns int, ne int) {
	if rev_ops.len > 0 && rev_ops[rev_ops.len - 1].kind == kind {
		prev := rev_ops[rev_ops.len - 1]
		rev_ops[rev_ops.len - 1] = DiffOp{
			kind:          kind
			old_start:     os
			old_end:       prev.old_end
			new_start:     ns
			new_end:       prev.new_end
			insert_offset: 0
		}
		return
	}
	rev_ops << DiffOp{
		kind:          kind
		old_start:     os
		old_end:       oe
		new_start:     ns
		new_end:       ne
		insert_offset: 0
	}
}

fn build_script_from_rev(rev_ops []DiffOp, b []SliceRef, edit_distance int, orig_n int, orig_m int, old_digest u64, trace_bytes u64) !DiffScript {
	mut total_ins := 0
	for i := 0; i < rev_ops.len; i++ {
		if rev_ops[i].kind == .insert {
			total_ins += rev_ops[i].new_end - rev_ops[i].new_start
		}
	}
	mut ops := []DiffOp{cap: rev_ops.len}
	mut inserted := []string{cap: total_ins}
	unsafe {
		ops.flags.set(.noslices)
		inserted.flags.set(.noslices)
	}
	mut ok := false
	defer {
		if !ok {
			if ops.cap > 0 {
				unsafe { ops.free() }
			}
			for fi := 0; fi < inserted.len; fi++ {
				if inserted[fi] != '' {
					unsafe { inserted[fi].free() }
				}
			}
			if inserted.cap > 0 {
				unsafe { (&array(&inserted)).free() }
			}
		}
	}
	for i := rev_ops.len - 1; i >= 0; i-- {
		op := rev_ops[i]
		if op.kind == .insert {
			ins_off := inserted.len
			for j := op.new_start; j < op.new_end; j++ {
				owned := alloc_owned_string(b[j].ptr, b[j].len)!
				inserted << owned
			}
			ops << DiffOp{
				kind:          .insert
				old_start:     op.old_start
				old_end:       op.old_end
				new_start:     op.new_start
				new_end:       op.new_end
				insert_offset: ins_off
			}
		} else {
			ops << op
		}
	}
	ok = true
	return DiffScript{
		ops:              ops
		inserted:         inserted
		edit_distance:    edit_distance
		old_count:        orig_n
		new_count:        orig_m
		old_digest:       old_digest
		trace_bytes_used: trace_bytes
		initialized:      true
	}
}

fn myers_diff_refs(a []SliceRef, b []SliceRef, cfg DiffConfig) !DiffScript {
	cfg.validate()!
	orig_n := a.len
	orig_m := b.len
	if orig_n > cfg.max_items || orig_m > cfg.max_items {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'sequence length exceeds max_items')
	}
	old_digest := hash_slice_refs(a)

	mut prefix := 0
	for prefix < orig_n && prefix < orig_m && slice_ref_eq(a[prefix], b[prefix]) {
		prefix++
	}
	rem_a := orig_n - prefix
	rem_b := orig_m - prefix
	max_suf := if rem_a < rem_b { rem_a } else { rem_b }
	mut suffix := 0
	for suffix < max_suf && slice_ref_eq(a[orig_n - 1 - suffix], b[orig_m - 1 - suffix]) {
		suffix++
	}

	n := orig_n - prefix - suffix
	m := orig_m - prefix - suffix

	// Fast path: identical sequences (0 trace bytes).
	if n == 0 && m == 0 {
		mut rev_ops := []DiffOp{cap: 1}
		unsafe {
			rev_ops.flags.set(.noslices)
		}
		defer {
			if rev_ops.cap > 0 {
				unsafe { rev_ops.free() }
			}
		}
		if orig_n > 0 {
			push_rev_diff_op(mut rev_ops, .equal, 0, orig_n, 0, orig_m)
		}
		return build_script_from_rev(rev_ops, b, 0, orig_n, orig_m, old_digest, 0)
	}

	// Fast path: pure insertion or pure deletion (checked against max_d, 0 trace bytes).
	if n == 0 || m == 0 {
		dist := if n == 0 { m } else { n }
		if dist > cfg.max_d {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'edit distance exceeds max_d')
		}
		mut rev_ops := []DiffOp{cap: 3}
		unsafe {
			rev_ops.flags.set(.noslices)
		}
		defer {
			if rev_ops.cap > 0 {
				unsafe { rev_ops.free() }
			}
		}
		if suffix > 0 {
			push_rev_diff_op(mut rev_ops, .equal, orig_n - suffix, orig_n, orig_m - suffix,
				orig_m)
		}
		if n == 0 {
			push_rev_diff_op(mut rev_ops, .insert, prefix, prefix, prefix, prefix + m)
		} else {
			push_rev_diff_op(mut rev_ops, .delete, prefix, prefix + n, prefix, prefix)
		}
		if prefix > 0 {
			push_rev_diff_op(mut rev_ops, .equal, 0, prefix, 0, prefix)
		}
		return build_script_from_rev(rev_ops, b, dist, orig_n, orig_m, old_digest, 0)
	}

	len_diff := if n >= m { n - m } else { m - n }
	if len_diff > cfg.max_d {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'edit distance exceeds max_d')
	}

	// Parity-compressed triangular block arena: step d stores only the (d + 1) diagonals
	// k = 2*slot - d for slot in 0..d. Total allocated i32 storage never exceeds max_trace_bytes.
	_ = myers_check_trace_budget(0, cfg.max_trace_bytes)!
	mut trace := new_myers_trace_arena(cfg.max_trace_bytes)
	defer {
		trace.destroy()
	}

	// Step d = 0: core endpoints differ by construction of prefix/suffix, so snake starts at (0,0).
	trace.push(i32(0))!

	sum_nm := n + m
	limit_d := if cfg.max_d < sum_nm { cfg.max_d } else { sum_nm }
	mut d_found := -1
	mut found_base := 0
	for d := 1; d <= limit_d; d++ {
		_ = myers_check_trace_budget(d, cfg.max_trace_bytes)!
		cur_base := trace.len
		prev_base := cur_base - d
		for slot := 0; slot <= d; slot++ {
			k := 2 * slot - d
			prev_down := if slot < d { int(trace.get(prev_base + slot)) } else { -1 }
			prev_right := if slot > 0 { int(trace.get(prev_base + slot - 1)) } else { -1 }
			can_down := prev_down >= 0 && prev_down - k <= m
			can_right := prev_right >= 0 && prev_right + 1 <= n
			if !can_down && !can_right {
				trace.push(myers_invalid_x)!
				continue
			}
			mut x := 0
			if !can_right || (can_down && prev_right < prev_down) {
				x = prev_down
			} else {
				x = prev_right + 1
			}
			mut y := x - k
			for x < n && y < m && slice_ref_eq(a[prefix + x], b[prefix + y]) {
				x++
				y++
			}
			trace.push(i32(x))!
			if x == n && y == m {
				d_found = d
				found_base = cur_base
				break
			}
		}
		if d_found >= 0 {
			break
		}
	}
	if d_found < 0 {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'edit distance exceeds max_d')
	}

	trace_bytes := u64(trace.len) * u64(sizeof(i32))
	mut rev_ops := []DiffOp{cap: d_found * 2 + 4}
	unsafe {
		rev_ops.flags.set(.noslices)
	}
	defer {
		if rev_ops.cap > 0 {
			unsafe { rev_ops.free() }
		}
	}
	if suffix > 0 {
		push_rev_diff_op(mut rev_ops, .equal, orig_n - suffix, orig_n, orig_m - suffix, orig_m)
	}

	mut x := n
	mut y := m
	mut step_base := found_base
	for d := d_found; d > 0; d-- {
		k := x - y
		slot := (k + d) >> 1
		prev_base := step_base - d
		prev_down := if slot < d { int(trace.get(prev_base + slot)) } else { -1 }
		prev_right := if slot > 0 { int(trace.get(prev_base + slot - 1)) } else { -1 }
		can_down := prev_down >= 0 && prev_down - k <= m
		can_right := prev_right >= 0 && prev_right + 1 <= n
		if !can_right || (can_down && prev_right < prev_down) {
			prev_x := prev_down
			prev_y := prev_x - (k + 1)
			edit_x := prev_x
			edit_y := prev_y + 1
			if x > edit_x {
				push_rev_diff_op(mut rev_ops, .equal, prefix + edit_x, prefix + x, prefix + edit_y,
					prefix + y)
			}
			push_rev_diff_op(mut rev_ops, .insert, prefix + prev_x, prefix + edit_x,
				prefix + prev_y, prefix + edit_y)
			x = prev_x
			y = prev_y
		} else {
			prev_x := prev_right
			prev_y := prev_x - (k - 1)
			edit_x := prev_x + 1
			edit_y := prev_y
			if x > edit_x {
				push_rev_diff_op(mut rev_ops, .equal, prefix + edit_x, prefix + x, prefix + edit_y,
					prefix + y)
			}
			push_rev_diff_op(mut rev_ops, .delete, prefix + prev_x, prefix + edit_x,
				prefix + prev_y, prefix + edit_y)
			x = prev_x
			y = prev_y
		}
		step_base = prev_base
	}
	if x > 0 {
		push_rev_diff_op(mut rev_ops, .equal, prefix, prefix + x, prefix, prefix + y)
	}
	if prefix > 0 {
		push_rev_diff_op(mut rev_ops, .equal, 0, prefix, 0, prefix)
	}
	return build_script_from_rev(rev_ops, b, d_found, orig_n, orig_m, old_digest, trace_bytes)
}

fn validate_script_for_apply(script &DiffScript, old_refs []SliceRef) ! {
	if script == unsafe { nil } || !script.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized diff script')
	}
	if old_refs.len != script.old_count {
		return errors.new_literal(err_invalid_input, .invalid_input, 'old sequence length does not match diff script')
	}
	if hash_slice_refs(old_refs) != script.old_digest {
		return errors.new_literal(err_invalid_input, .invalid_input, 'old sequence content does not match diff script')
	}
	mut cur_old := 0
	mut cur_new := 0
	mut cur_ins := 0
	mut calc_dist := 0
	for i := 0; i < script.ops.len; i++ {
		op := script.ops[i]
		if op.old_start != cur_old || op.new_start != cur_new {
			return errors.new_literal(err_invalid_input, .invalid_input, 'non-monotonic diff script interval')
		}
		if op.old_end < op.old_start || op.new_end < op.new_start || op.old_end > script.old_count
			|| op.new_end > script.new_count {
			return errors.new_literal(err_invalid_input, .invalid_input, 'invalid diff op range bounds')
		}
		match op.kind {
			.equal {
				d_old := op.old_end - op.old_start
				d_new := op.new_end - op.new_start
				if d_old <= 0 || d_old != d_new {
					return errors.new_literal(err_invalid_input, .invalid_input, 'invalid equal diff op range')
				}
			}
			.delete {
				d_old := op.old_end - op.old_start
				if d_old <= 0 || op.new_end != op.new_start {
					return errors.new_literal(err_invalid_input, .invalid_input, 'invalid delete diff op range')
				}
				calc_dist += d_old
			}
			.insert {
				ins_len := op.new_end - op.new_start
				if op.old_end != op.old_start || ins_len <= 0 || op.insert_offset != cur_ins
					|| op.insert_offset < 0 || ins_len > script.inserted.len - op.insert_offset {
					return errors.new_literal(err_invalid_input, .invalid_input, 'invalid insert diff op range')
				}
				cur_ins += ins_len
				calc_dist += ins_len
			}
			.unset {
				return errors.new_literal(err_invalid_input, .invalid_input, 'unset diff op kind')
			}
		}
		cur_old = op.old_end
		cur_new = op.new_end
	}
	if cur_old != script.old_count || cur_new != script.new_count
		|| cur_ins != script.inserted.len || calc_dist != script.edit_distance {
		return errors.new_literal(err_invalid_input, .invalid_input, 'incomplete diff script coverage')
	}
}

fn append_line_refs(src string, max_items int, mut refs []SliceRef) ! {
	if src == '' {
		return
	}
	mut start := 0
	for i := 0; i < src.len; i++ {
		if src[i] == `\n` {
			if refs.len >= max_items {
				return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'line count exceeds max_items')
			}
			end := i + 1
			refs << SliceRef{
				ptr: unsafe { &u8(src.str) + start }
				len: end - start
			}
			start = end
		}
	}
	if start < src.len {
		if refs.len >= max_items {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'line count exceeds max_items')
		}
		refs << SliceRef{
			ptr: unsafe { &u8(src.str) + start }
			len: src.len - start
		}
	}
}

fn split_lines_refs(src string, max_items int) ![]SliceRef {
	if src == '' {
		return []SliceRef{}
	}
	est := src.len / 32 + 4
	init_cap := if est < 16 {
		16
	} else if est > max_items {
		max_items
	} else {
		est
	}
	mut refs := []SliceRef{cap: init_cap}
	unsafe {
		refs.flags.set(.noslices)
	}
	mut ok := false
	defer {
		if !ok && refs.cap > 0 {
			unsafe { refs.free() }
		}
	}
	append_line_refs(src, max_items, mut refs)!
	ok = true
	return refs
}

// diff_sequences computes a minimal deterministic Myers O(ND) edit script between old_items and new_items.
// Fails closed with err_limit_exceeded if lengths exceed max_items, distance > max_d, or trace > max_trace_bytes.
pub fn diff_sequences(old_items []string, new_items []string, cfg DiffConfig) !DiffScript {
	cfg.validate()!
	if old_items.len > cfg.max_items || new_items.len > cfg.max_items {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'sequence length exceeds max_items')
	}
	mut a := []SliceRef{cap: old_items.len}
	mut b := []SliceRef{cap: new_items.len}
	unsafe {
		a.flags.set(.noslices)
		b.flags.set(.noslices)
	}
	defer {
		if a.cap > 0 {
			unsafe { a.free() }
		}
		if b.cap > 0 {
			unsafe { b.free() }
		}
	}
	for i := 0; i < old_items.len; i++ {
		a << SliceRef{
			ptr: old_items[i].str
			len: old_items[i].len
		}
	}
	for i := 0; i < new_items.len; i++ {
		b << SliceRef{
			ptr: new_items[i].str
			len: new_items[i].len
		}
	}
	return myers_diff_refs(a, b, cfg)
}

// apply_diff_sequences reconstructs the new sequence by applying script to old_items.
// Validates length and 64-bit content digest of old_items before reconstructing.
// Caller owns the returned DiffSequence and must call destroy() under -gc none.
pub fn apply_diff_sequences(old_items []string, script &DiffScript) !DiffSequence {
	mut old_refs := []SliceRef{cap: old_items.len}
	unsafe {
		old_refs.flags.set(.noslices)
	}
	defer {
		if old_refs.cap > 0 {
			unsafe { old_refs.free() }
		}
	}
	for i := 0; i < old_items.len; i++ {
		old_refs << SliceRef{
			ptr: old_items[i].str
			len: old_items[i].len
		}
	}
	validate_script_for_apply(script, old_refs)!
	if script.new_count == 0 {
		return DiffSequence{
			items:       []string{}
			initialized: true
		}
	}
	mut out := []string{cap: script.new_count}
	unsafe {
		out.flags.set(.noslices)
	}
	mut ok := false
	defer {
		if !ok {
			for fi := 0; fi < out.len; fi++ {
				if out[fi] != '' {
					unsafe { out[fi].free() }
				}
			}
			if out.cap > 0 {
				unsafe { (&array(&out)).free() }
			}
		}
	}
	for i := 0; i < script.ops.len; i++ {
		op := script.ops[i]
		match op.kind {
			.equal {
				for j := op.old_start; j < op.old_end; j++ {
					s := old_items[j]
					owned := alloc_owned_string(s.str, s.len)!
					out << owned
				}
			}
			.insert {
				count := op.new_end - op.new_start
				for k := 0; k < count; k++ {
					s := script.inserted[op.insert_offset + k]
					owned := alloc_owned_string(s.str, s.len)!
					out << owned
				}
			}
			.delete {}
			.unset {
				return errors.new_literal(err_invalid_input, .invalid_input, 'unset diff op kind')
			}
		}
	}
	ok = true
	return DiffSequence{
		items:       out
		initialized: true
	}
}

// diff_lines computes a minimal Myers O(ND) diff over UTF-8 text lines, preserving exact
// line terminators (LF, CRLF, and absent trailing newline) for lossless round-trip apply.
pub fn diff_lines(old_text string, new_text string, cfg DiffConfig) !DiffScript {
	cfg.validate()!
	_ = text.view(old_text) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in old_text')
	}
	_ = text.view(new_text) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in new_text')
	}
	mut a := split_lines_refs(old_text, cfg.max_items)!
	defer {
		if a.cap > 0 {
			unsafe { a.free() }
		}
	}
	mut b := split_lines_refs(new_text, cfg.max_items)!
	defer {
		if b.cap > 0 {
			unsafe { b.free() }
		}
	}
	return myers_diff_refs(a, b, cfg)
}

// apply_diff_lines reconstructs the exact new UTF-8 text from old_text and a diff_lines script.
// Caller owns the returned non-empty string and must free it under -gc none.
pub fn apply_diff_lines(old_text string, script &DiffScript) !string {
	if script == unsafe { nil } || !script.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized diff script')
	}
	_ = text.view(old_text) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in old_text')
	}
	limit := if script.old_count > 0 { script.old_count + 1 } else { 1 }
	mut old_refs := split_lines_refs(old_text, limit) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == err_limit_exceeded {
			return errors.new_literal(err_invalid_input, .invalid_input, 'old_text line count does not match diff script')
		}
		return errors.new_literal(err_invalid_input, .invalid_input, 'failed to split old_text lines')
	}
	defer {
		if old_refs.cap > 0 {
			unsafe { old_refs.free() }
		}
	}
	validate_script_for_apply(script, old_refs)!

	mut total_u64 := u64(0)
	for i := 0; i < script.ops.len; i++ {
		op := script.ops[i]
		match op.kind {
			.equal {
				for j := op.old_start; j < op.old_end; j++ {
					total_u64 = memory.checked_add_u64(total_u64, u64(old_refs[j].len)) or {
						errors.destroy_error(err)
						return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'reconstructed text size overflow')
					}
				}
			}
			.insert {
				count := op.new_end - op.new_start
				for k := 0; k < count; k++ {
					total_u64 = memory.checked_add_u64(total_u64, u64(script.inserted[op.insert_offset +
						k].len)) or {
						errors.destroy_error(err)
						return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'reconstructed text size overflow')
					}
				}
			}
			.delete {}
			.unset {
				return errors.new_literal(err_invalid_input, .invalid_input, 'unset diff op kind')
			}
		}
	}
	if total_u64 == 0 {
		return ''
	}
	alloc_sz := memory.checked_add_u64(total_u64, 1) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'reconstructed text allocation overflow')
	}
	if alloc_sz > u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'reconstructed text exceeds max_i32')
	}
	mut raw := unsafe { malloc_noscan(int(alloc_sz)) }
	if raw == unsafe { nil } {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'out of memory')
	}
	mut pos := 0
	for i := 0; i < script.ops.len; i++ {
		op := script.ops[i]
		match op.kind {
			.equal {
				for j := op.old_start; j < op.old_end; j++ {
					r := old_refs[j]
					if r.len > 0 {
						unsafe { vmemcpy(raw + pos, r.ptr, r.len) }
						pos += r.len
					}
				}
			}
			.insert {
				count := op.new_end - op.new_start
				for k := 0; k < count; k++ {
					s := script.inserted[op.insert_offset + k]
					if s.len > 0 {
						unsafe { vmemcpy(raw + pos, s.str, s.len) }
						pos += s.len
					}
				}
			}
			.delete {}
			.unset {}
		}
	}
	unsafe {
		raw[pos] = 0
		return tos(raw, pos)
	}
}

fn collect_stream_terms(ts &analyzer.TokenStream, max_items int, mut flat_buf []u8, mut offsets []int, mut lens []int) ! {
	n := ts.len()
	if n > max_items {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'token count exceeds max_items')
	}
	mut scratch := []u8{len: 64, cap: 64}
	unsafe {
		scratch.flags.set(.noslices)
	}
	defer {
		if scratch.cap > 0 {
			unsafe { scratch.free() }
		}
	}
	for i := 0; i < n; i++ {
		meta := ts.meta(i) or {
			errors.destroy_error(err)
			return errors.new_literal(err_out_of_bounds, .invalid_input, 'token meta index out of bounds')
		}
		tlen := meta.term_len
		if tlen > scratch.len {
			if scratch.cap > 0 {
				unsafe { scratch.free() }
			}
			scratch = []u8{len: tlen, cap: tlen}
			unsafe {
				scratch.flags.set(.noslices)
			}
		}
		mut copied := 0
		if tlen > 0 {
			copied = ts.copy_term_into(i, mut scratch) or {
				errors.destroy_error(err)
				return errors.new_literal(err_invalid_input, .invalid_input, 'failed to copy token bytes')
			}
		}
		offsets << flat_buf.len
		lens << copied
		for j := 0; j < copied; j++ {
			flat_buf << scratch[j]
		}
	}
}

fn diff_tokens_with_analyzer(ana &analyzer.Analyzer, old_text string, new_text string, cfg DiffConfig) !DiffScript {
	mut ts_old := ana.analyze(old_text) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == analyzer.err_limit_exceeded {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'analyzer token limit exceeded')
		}
		if code == analyzer.err_invalid_utf8 {
			return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in analyzer input')
		}
		return errors.new_literal(err_invalid_input, .invalid_input, 'analyzer failed on old_text')
	}
	defer {
		ts_old.destroy()
	}
	mut ts_new := ana.analyze(new_text) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == analyzer.err_limit_exceeded {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'analyzer token limit exceeded')
		}
		if code == analyzer.err_invalid_utf8 {
			return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in analyzer input')
		}
		return errors.new_literal(err_invalid_input, .invalid_input, 'analyzer failed on new_text')
	}
	defer {
		ts_new.destroy()
	}
	old_len := ts_old.len()
	new_len := ts_new.len()
	if old_len > cfg.max_items || new_len > cfg.max_items {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'token count exceeds max_items')
	}
	mut old_buf := []u8{cap: if old_text.len > 64 { old_text.len } else { 64 }}
	mut new_buf := []u8{cap: if new_text.len > 64 { new_text.len } else { 64 }}
	mut old_offs := []int{cap: old_len}
	mut old_lens := []int{cap: old_len}
	mut new_offs := []int{cap: new_len}
	mut new_lens := []int{cap: new_len}
	mut a := []SliceRef{cap: old_len}
	mut b := []SliceRef{cap: new_len}
	unsafe {
		old_buf.flags.set(.noslices)
		new_buf.flags.set(.noslices)
		old_offs.flags.set(.noslices)
		old_lens.flags.set(.noslices)
		new_offs.flags.set(.noslices)
		new_lens.flags.set(.noslices)
		a.flags.set(.noslices)
		b.flags.set(.noslices)
	}
	defer {
		if old_buf.cap > 0 {
			unsafe { old_buf.free() }
		}
		if new_buf.cap > 0 {
			unsafe { new_buf.free() }
		}
		if old_offs.cap > 0 {
			unsafe { old_offs.free() }
		}
		if old_lens.cap > 0 {
			unsafe { old_lens.free() }
		}
		if new_offs.cap > 0 {
			unsafe { new_offs.free() }
		}
		if new_lens.cap > 0 {
			unsafe { new_lens.free() }
		}
		if a.cap > 0 {
			unsafe { a.free() }
		}
		if b.cap > 0 {
			unsafe { b.free() }
		}
	}
	collect_stream_terms(&ts_old, cfg.max_items, mut old_buf, mut old_offs, mut old_lens)!
	collect_stream_terms(&ts_new, cfg.max_items, mut new_buf, mut new_offs, mut new_lens)!
	for i := 0; i < old_offs.len; i++ {
		l := old_lens[i]
		p := if l > 0 { unsafe { &u8(old_buf.data) + old_offs[i] } } else { unsafe { nil } }
		a << SliceRef{
			ptr: p
			len: l
		}
	}
	for i := 0; i < new_offs.len; i++ {
		l := new_lens[i]
		p := if l > 0 { unsafe { &u8(new_buf.data) + new_offs[i] } } else { unsafe { nil } }
		b << SliceRef{
			ptr: p
			len: l
		}
	}
	return myers_diff_refs(a, b, cfg)
}

// diff_tokens tokenizes old_text and new_text with search.analyzer and computes a minimal Myers O(ND) diff.
pub fn diff_tokens(old_text string, new_text string, ana_cfg analyzer.AnalyzerConfig, cfg DiffConfig) !DiffScript {
	cfg.validate()!
	_ = text.view(old_text) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in old_text')
	}
	_ = text.view(new_text) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_utf8, .invalid_input, 'invalid utf-8 in new_text')
	}
	ana_val := analyzer.new_analyzer(ana_cfg) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to construct search analyzer')
	}
	mut ana_ptr := unsafe { &analyzer.Analyzer(vcalloc(int(sizeof(analyzer.Analyzer)))) }
	if ana_ptr == unsafe { nil } {
		mut tmp := ana_val
		tmp.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'out of memory')
	}
	unsafe {
		*ana_ptr = ana_val
	}
	defer {
		ana_ptr.destroy()
		unsafe { free(ana_ptr) }
	}
	return diff_tokens_with_analyzer(ana_ptr, old_text, new_text, cfg)
}

// diff_document_lines computes a minimal Myers O(ND) line diff across all pages of old_doc and new_doc.
pub fn diff_document_lines(old_doc &Document, new_doc &Document, cfg DiffConfig) !DiffScript {
	if old_doc == unsafe { nil } || !old_doc.is_valid() || new_doc == unsafe { nil }
		|| !new_doc.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized document')
	}
	cfg.validate()!
	mut a := []SliceRef{cap: 16}
	mut b := []SliceRef{cap: 16}
	unsafe {
		a.flags.set(.noslices)
		b.flags.set(.noslices)
	}
	defer {
		if a.cap > 0 {
			unsafe { a.free() }
		}
		if b.cap > 0 {
			unsafe { b.free() }
		}
	}
	for p := 0; p < old_doc.page_count(); p++ {
		pv := old_doc.page(p)!
		append_line_refs(pv.text_view(), cfg.max_items, mut a)!
	}
	for p := 0; p < new_doc.page_count(); p++ {
		pv := new_doc.page(p)!
		append_line_refs(pv.text_view(), cfg.max_items, mut b)!
	}
	return myers_diff_refs(a, b, cfg)
}

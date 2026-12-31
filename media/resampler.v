// Precomputed windowed-sinc polyphase FIR lookup tables and reusable/streaming Resampler
// for app.media. Accelerates stateless AudioBuffer.resample / resample_*_into with exact
// rational phase tables (or DC-preserving 4-point cubic interpolated tables for large
// coprime ratios) and provides a stateful streaming Resampler preserving exact rational
// phase continuity, FIR history, DC gain, and absolute PTS across arbitrary chunk boundaries.
module media

import base.errors
import kernels
import math
import memory

const stateless_exact_max_phases = u64(512)
const stateless_interp_min_frames = 2048
const stateless_interp_phases = 1024
const f32_safe_input_bound = 1.0e37

struct PolyphaseTable {
mut:
	up        u64
	down      u64
	taps      int
	half      int
	exact     bool
	phase_cnt int
	weights   memory.Buffer[f64]
	wsums     memory.Buffer[f64]
	valid     bool
}

struct CubicPhaseCoeffs {
	off0 int
	off1 int
	off2 int
	off3 int
	k0   f64
	k1   f64
	k2   f64
	k3   f64
}

fn fill_phase_row(mut w_ptr &f64, row_off int, taps int, half int, fc f64, frac f64) f64 {
	mut wsum := 0.0
	half_f := f64(half)
	for j := 0; j < taps; j++ {
		d := f64(j - half + 1) - frac
		mut wt := 0.0
		if math.abs(d) < half_f {
			win := 0.5 * (1.0 + math.cos(math.pi * d / half_f))
			x := math.pi * fc * d
			s := if math.abs(x) < 1e-12 {
				1.0
			} else {
				math.sin(x) / x
			}
			wt = win * s
		}
		unsafe {
			w_ptr[row_off + j] = wt
		}
		wsum += wt
	}
	return wsum
}

fn build_polyphase_table(in_rate u32, out_rate u32, taps int, cutoff_ratio f64, max_phases int) !PolyphaseTable {
	g := gcd_u64(u64(in_rate), u64(out_rate))
	up := u64(out_rate) / g
	down := u64(in_rate) / g
	half := taps / 2
	fc := cutoff_ratio * (if out_rate < in_rate {
		f64(out_rate) / f64(in_rate)
	} else {
		1.0
	})
	exact := up <= u64(max_phases)
	phase_cnt := if exact { int(up) } else { max_phases }
	table_rows := if exact { phase_cnt } else { phase_cnt + 1 }
	total_entries := memory.checked_mul_u64(u64(table_rows), u64(taps)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'polyphase table size overflow')
	}
	total_bytes := memory.checked_mul_u64(total_entries, u64(sizeof(f64))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'polyphase table byte size overflow')
	}
	if total_entries > u64(max_int) || total_bytes > u64(max_int) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'polyphase table exceeds address space')
	}
	mut ok := false
	mut weights := memory.buffer[f64](int(total_entries)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'polyphase table allocation failed')
	}
	defer {
		if !ok {
			weights.destroy()
		}
	}
	mut wsums := memory.buffer[f64](table_rows) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'polyphase wsum allocation failed')
	}
	defer {
		if !ok {
			wsums.destroy()
		}
	}
	mut mv := weights.as_mut_view()!
	mut w_ptr := unsafe { &f64(mv.raw_mut_ptr()) }
	mut smv := wsums.as_mut_view()!
	mut s_ptr := unsafe { &f64(smv.raw_mut_ptr()) }
	if exact {
		up_f := f64(up)
		for p := 0; p < phase_cnt; p++ {
			ws := fill_phase_row(mut w_ptr, p * taps, taps, half, fc, f64(p) / up_f)
			unsafe {
				s_ptr[p] = ws
			}
		}
	} else {
		p_f := f64(phase_cnt)
		for p := 0; p <= phase_cnt; p++ {
			ws := fill_phase_row(mut w_ptr, p * taps, taps, half, fc, f64(p) / p_f)
			unsafe {
				s_ptr[p] = ws
			}
		}
	}
	ok = true
	return PolyphaseTable{
		up:        up
		down:      down
		taps:      taps
		half:      half
		exact:     exact
		phase_cnt: phase_cnt
		weights:   weights
		wsums:     wsums
		valid:     true
	}
}

fn (mut pt PolyphaseTable) destroy() {
	if !pt.valid {
		return
	}
	pt.valid = false
	pt.weights.destroy()
	pt.wsums.destroy()
	pt = PolyphaseTable{}
}

fn f64_to_i16_clamped(v f64) i16 {
	if math.is_nan(v) {
		return i16(0)
	}
	val := math.round(v)
	if val >= 32767.0 {
		return i16(32767)
	}
	if val <= -32768.0 {
		return i16(-32768)
	}
	return i16(val)
}

fn phase_interp_pos(phase u64, inv_up_p f64, p_cnt int) (int, f64) {
	pos := f64(phase) * inv_up_p
	if math.is_nan(pos) || math.is_inf(pos, 0) || pos <= 0.0 {
		return 0, 0.0
	}
	max_idx := p_cnt - 1
	if pos >= f64(max_idx) {
		alpha := if pos >= f64(p_cnt) { 1.0 } else { pos - f64(max_idx) }
		return max_idx, alpha
	}
	p_idx := int(pos)
	return p_idx, pos - f64(p_idx)
}

fn cubic_phase_coeffs(phase u64, inv_up_p f64, p_cnt int, taps int, wsum_ptr &f64) CubicPhaseCoeffs {
	p_idx, alpha := phase_interp_pos(phase, inv_up_p, p_cnt)
	mut r0 := 0
	mut t := 0.0
	if p_idx == 0 {
		r0 = 0
		t = alpha
	} else if p_idx >= p_cnt - 1 {
		r0 = p_cnt - 3
		t = 2.0 + alpha
	} else {
		r0 = p_idx - 1
		t = 1.0 + alpha
	}
	c0 := -(t - 1.0) * (t - 2.0) * (t - 3.0) / 6.0
	c1 := t * (t - 2.0) * (t - 3.0) / 2.0
	c2 := -t * (t - 1.0) * (t - 3.0) / 2.0
	c3 := t * (t - 1.0) * (t - 2.0) / 6.0
	ws0 := unsafe { wsum_ptr[r0] }
	ws1 := unsafe { wsum_ptr[r0 + 1] }
	ws2 := unsafe { wsum_ptr[r0 + 2] }
	ws3 := unsafe { wsum_ptr[r0 + 3] }
	return CubicPhaseCoeffs{
		off0: r0 * taps
		off1: (r0 + 1) * taps
		off2: (r0 + 2) * taps
		off3: (r0 + 3) * taps
		k0:   if ws0 != 0.0 { c0 / ws0 } else { 0.0 }
		k1:   if ws1 != 0.0 { c1 / ws1 } else { 0.0 }
		k2:   if ws2 != 0.0 { c2 / ws2 } else { 0.0 }
		k3:   if ws3 != 0.0 { c3 / ws3 } else { 0.0 }
	}
}

fn slices_overlap_bytes(a voidptr, a_bytes u64, b voidptr, b_bytes u64) bool {
	if a_bytes == 0 || b_bytes == 0 || a == unsafe { nil } || b == unsafe { nil } {
		return false
	}
	a0 := u64(a)
	b0 := u64(b)
	a1 := memory.checked_add_u64(a0, a_bytes) or {
		errors.destroy_error(err)
		return true
	}
	b1 := memory.checked_add_u64(b0, b_bytes) or {
		errors.destroy_error(err)
		return true
	}
	return a0 < b1 && b0 < a1
}

fn check_output_sample_bounds(out_samples_u64 u64, max_output_samples u64, elem_size u64) !int {
	if out_samples_u64 > max_output_samples || out_samples_u64 > u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'resampled sample count exceeds max_output_samples')
	}
	out_bytes := memory.checked_mul_u64(out_samples_u64, elem_size) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'resampled byte size overflow')
	}
	if out_bytes > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'resampled byte size exceeds addressable memory')
	}
	return int(out_samples_u64)
}

fn ceil_mul_div_u64(n u64, num u64, den u64) !u64 {
	if n == 0 {
		return u64(0)
	}
	q := n / den
	rem := n % den
	hi := memory.checked_mul_u64(q, num) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'resample frame count overflow')
	}
	rem_mul := memory.checked_mul_u64(rem, num) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'resample frame count overflow')
	}
	lo_num := memory.checked_add_u64(rem_mul, den - 1) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'resample frame count overflow')
	}
	return memory.checked_add_u64(hi, lo_num / den) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'resample frame count overflow')
	}
}

fn scan_f32_finite_and_bound(src []f32, reject_nan bool) !bool {
	mut needs_out_check := false
	for s in src {
		fs := f64(s)
		if reject_nan && (math.is_nan(fs) || math.is_inf(fs, 0)) {
			return errors.new_literal(err_non_finite, .invalid_input, 'non-finite audio sample')
		}
		if reject_nan && math.abs(fs) > f32_safe_input_bound {
			needs_out_check = true
		}
	}
	return needs_out_check
}

fn convolve_f32_stateless_table(pt &PolyphaseTable, src []f32, in_frames int, out_frames int, ch int, reject_nan bool, check_out bool, mut dst []f32) ! {
	wv := pt.weights.as_view()!
	w_ptr := unsafe { &f64(wv.raw_ptr()) }
	sv := pt.wsums.as_view()!
	wsum_ptr := unsafe { &f64(sv.raw_ptr()) }
	taps := pt.taps
	half := pt.half
	up := pt.up
	down := pt.down
	exact := pt.exact
	p_cnt := pt.phase_cnt
	inv_up_p := if exact { 0.0 } else { f64(p_cnt) / f64(up) }

	mut acc := if ch > 2 { []f64{len: ch, cap: ch} } else { []f64{} }
	defer {
		if acc.cap > 0 {
			unsafe { acc.free() }
		}
	}

	// If inputs are near max_f32 under .reject, pre-verify all outputs before touching dst.
	mut stage := if check_out {
		[]f32{len: out_frames * ch, cap: out_frames * ch}
	} else {
		[]f32{}
	}
	defer {
		if stage.cap > 0 {
			unsafe { stage.free() }
		}
	}
	mut target := if check_out { stage } else { dst }

	mut cur_center := u64(0)
	mut cur_phase := u64(0)
	for o := 0; o < out_frames; o++ {
		center := int(cur_center)
		phase := cur_phase
		next_p := cur_phase + down
		cur_center += next_p / up
		cur_phase = next_p % up

		k0 := center - half + 1
		interior := k0 >= 0 && k0 + taps <= in_frames
		out_base := o * ch

		if exact {
			row_off := int(phase) * taps
			wsum := unsafe { wsum_ptr[int(phase)] }
			if wsum == 0.0 {
				for c := 0; c < ch; c++ {
					target[out_base + c] = 0.0
				}
				continue
			}
			if ch == 1 {
				mut s0 := 0.0
				if interior {
					for j := 0; j < taps; j++ {
						s0 += f64(src[k0 + j]) * unsafe { w_ptr[row_off + j] }
					}
				} else {
					for j := 0; j < taps; j++ {
						k := k0 + j
						idx := if k < 0 {
							0
						} else if k >= in_frames {
							in_frames - 1
						} else {
							k
						}
						s0 += f64(src[idx]) * unsafe { w_ptr[row_off + j] }
					}
				}
				v0 := f32(s0 / wsum)
				if reject_nan && (math.is_nan(f64(v0)) || math.is_inf(f64(v0), 0)) {
					return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
				}
				target[out_base] = v0
			} else if ch == 2 {
				mut s0 := 0.0
				mut s1 := 0.0
				if interior {
					for j := 0; j < taps; j++ {
						w := unsafe { w_ptr[row_off + j] }
						base := (k0 + j) * 2
						s0 += f64(src[base]) * w
						s1 += f64(src[base + 1]) * w
					}
				} else {
					for j := 0; j < taps; j++ {
						w := unsafe { w_ptr[row_off + j] }
						k := k0 + j
						idx := if k < 0 {
							0
						} else if k >= in_frames {
							in_frames - 1
						} else {
							k
						}
						base := idx * 2
						s0 += f64(src[base]) * w
						s1 += f64(src[base + 1]) * w
					}
				}
				v0 := f32(s0 / wsum)
				v1 := f32(s1 / wsum)
				if reject_nan && (math.is_nan(f64(v0)) || math.is_inf(f64(v0), 0)
					|| math.is_nan(f64(v1)) || math.is_inf(f64(v1), 0)) {
					return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
				}
				target[out_base] = v0
				target[out_base + 1] = v1
			} else {
				for c := 0; c < ch; c++ {
					acc[c] = 0.0
				}
				for j := 0; j < taps; j++ {
					w := unsafe { w_ptr[row_off + j] }
					k := k0 + j
					idx := if interior {
						k
					} else if k < 0 {
						0
					} else if k >= in_frames {
						in_frames - 1
					} else {
						k
					}
					base := idx * ch
					for c := 0; c < ch; c++ {
						acc[c] += f64(src[base + c]) * w
					}
				}
				for c := 0; c < ch; c++ {
					v := f32(acc[c] / wsum)
					if reject_nan && (math.is_nan(f64(v)) || math.is_inf(f64(v), 0)) {
						return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
					}
					target[out_base + c] = v
				}
			}
			continue
		}

		// 4-point cubic Lagrange interpolation over normalized phase rows (O(1/P^4), DC gain = 1.0).
		cc := cubic_phase_coeffs(phase, inv_up_p, p_cnt, taps, wsum_ptr)
		if ch == 1 {
			mut s0 := 0.0
			for j := 0; j < taps; j++ {
				w := unsafe {
					cc.k0 * w_ptr[cc.off0 + j] + cc.k1 * w_ptr[cc.off1 + j] +
						cc.k2 * w_ptr[cc.off2 + j] + cc.k3 * w_ptr[cc.off3 + j]
				}
				k := k0 + j
				idx := if interior {
					k
				} else if k < 0 {
					0
				} else if k >= in_frames {
					in_frames - 1
				} else {
					k
				}
				s0 += f64(src[idx]) * w
			}
			v0 := f32(s0)
			if reject_nan && (math.is_nan(f64(v0)) || math.is_inf(f64(v0), 0)) {
				return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
			}
			target[out_base] = v0
		} else if ch == 2 {
			mut s0 := 0.0
			mut s1 := 0.0
			for j := 0; j < taps; j++ {
				w := unsafe {
					cc.k0 * w_ptr[cc.off0 + j] + cc.k1 * w_ptr[cc.off1 + j] +
						cc.k2 * w_ptr[cc.off2 + j] + cc.k3 * w_ptr[cc.off3 + j]
				}
				k := k0 + j
				idx := if interior {
					k
				} else if k < 0 {
					0
				} else if k >= in_frames {
					in_frames - 1
				} else {
					k
				}
				base := idx * 2
				s0 += f64(src[base]) * w
				s1 += f64(src[base + 1]) * w
			}
			v0 := f32(s0)
			v1 := f32(s1)
			if reject_nan && (math.is_nan(f64(v0)) || math.is_inf(f64(v0), 0)
				|| math.is_nan(f64(v1)) || math.is_inf(f64(v1), 0)) {
				return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
			}
			target[out_base] = v0
			target[out_base + 1] = v1
		} else {
			for c := 0; c < ch; c++ {
				acc[c] = 0.0
			}
			for j := 0; j < taps; j++ {
				w := unsafe {
					cc.k0 * w_ptr[cc.off0 + j] + cc.k1 * w_ptr[cc.off1 + j] +
						cc.k2 * w_ptr[cc.off2 + j] + cc.k3 * w_ptr[cc.off3 + j]
				}
				k := k0 + j
				idx := if interior {
					k
				} else if k < 0 {
					0
				} else if k >= in_frames {
					in_frames - 1
				} else {
					k
				}
				base := idx * ch
				for c := 0; c < ch; c++ {
					acc[c] += f64(src[base + c]) * w
				}
			}
			for c := 0; c < ch; c++ {
				v := f32(acc[c])
				if reject_nan && (math.is_nan(f64(v)) || math.is_inf(f64(v), 0)) {
					return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
				}
				target[out_base + c] = v
			}
		}
	}
	if check_out {
		n := out_frames * ch
		if n > 0 {
			unsafe { vmemcpy(dst.data, stage.data, n * int(sizeof(f32))) }
		}
	}
}

fn convolve_i16_stateless_table(pt &PolyphaseTable, src []i16, in_frames int, out_frames int, ch int, mut dst []i16) ! {
	wv := pt.weights.as_view()!
	w_ptr := unsafe { &f64(wv.raw_ptr()) }
	sv := pt.wsums.as_view()!
	wsum_ptr := unsafe { &f64(sv.raw_ptr()) }
	taps := pt.taps
	half := pt.half
	up := pt.up
	down := pt.down
	exact := pt.exact
	p_cnt := pt.phase_cnt
	inv_up_p := if exact { 0.0 } else { f64(p_cnt) / f64(up) }

	mut acc := if ch > 2 { []f64{len: ch, cap: ch} } else { []f64{} }
	defer {
		if acc.cap > 0 {
			unsafe { acc.free() }
		}
	}

	mut cur_center := u64(0)
	mut cur_phase := u64(0)
	for o := 0; o < out_frames; o++ {
		center := int(cur_center)
		phase := cur_phase
		next_p := cur_phase + down
		cur_center += next_p / up
		cur_phase = next_p % up

		k0 := center - half + 1
		interior := k0 >= 0 && k0 + taps <= in_frames
		out_base := o * ch

		if exact {
			row_off := int(phase) * taps
			wsum := unsafe { wsum_ptr[int(phase)] }
			if wsum == 0.0 {
				for c := 0; c < ch; c++ {
					dst[out_base + c] = 0
				}
				continue
			}
			if ch == 1 {
				mut s0 := 0.0
				if interior {
					for j := 0; j < taps; j++ {
						s0 += f64(src[k0 + j]) * unsafe { w_ptr[row_off + j] }
					}
				} else {
					for j := 0; j < taps; j++ {
						k := k0 + j
						idx := if k < 0 {
							0
						} else if k >= in_frames {
							in_frames - 1
						} else {
							k
						}
						s0 += f64(src[idx]) * unsafe { w_ptr[row_off + j] }
					}
				}
				dst[out_base] = f64_to_i16_clamped(s0 / wsum)
			} else if ch == 2 {
				mut s0 := 0.0
				mut s1 := 0.0
				if interior {
					for j := 0; j < taps; j++ {
						w := unsafe { w_ptr[row_off + j] }
						base := (k0 + j) * 2
						s0 += f64(src[base]) * w
						s1 += f64(src[base + 1]) * w
					}
				} else {
					for j := 0; j < taps; j++ {
						w := unsafe { w_ptr[row_off + j] }
						k := k0 + j
						idx := if k < 0 {
							0
						} else if k >= in_frames {
							in_frames - 1
						} else {
							k
						}
						base := idx * 2
						s0 += f64(src[base]) * w
						s1 += f64(src[base + 1]) * w
					}
				}
				dst[out_base] = f64_to_i16_clamped(s0 / wsum)
				dst[out_base + 1] = f64_to_i16_clamped(s1 / wsum)
			} else {
				for c := 0; c < ch; c++ {
					acc[c] = 0.0
				}
				for j := 0; j < taps; j++ {
					w := unsafe { w_ptr[row_off + j] }
					k := k0 + j
					idx := if interior {
						k
					} else if k < 0 {
						0
					} else if k >= in_frames {
						in_frames - 1
					} else {
						k
					}
					base := idx * ch
					for c := 0; c < ch; c++ {
						acc[c] += f64(src[base + c]) * w
					}
				}
				for c := 0; c < ch; c++ {
					dst[out_base + c] = f64_to_i16_clamped(acc[c] / wsum)
				}
			}
			continue
		}

		cc := cubic_phase_coeffs(phase, inv_up_p, p_cnt, taps, wsum_ptr)
		if ch == 1 {
			mut s0 := 0.0
			for j := 0; j < taps; j++ {
				w := unsafe {
					cc.k0 * w_ptr[cc.off0 + j] + cc.k1 * w_ptr[cc.off1 + j] +
						cc.k2 * w_ptr[cc.off2 + j] + cc.k3 * w_ptr[cc.off3 + j]
				}
				k := k0 + j
				idx := if interior {
					k
				} else if k < 0 {
					0
				} else if k >= in_frames {
					in_frames - 1
				} else {
					k
				}
				s0 += f64(src[idx]) * w
			}
			dst[out_base] = f64_to_i16_clamped(s0)
		} else if ch == 2 {
			mut s0 := 0.0
			mut s1 := 0.0
			for j := 0; j < taps; j++ {
				w := unsafe {
					cc.k0 * w_ptr[cc.off0 + j] + cc.k1 * w_ptr[cc.off1 + j] +
						cc.k2 * w_ptr[cc.off2 + j] + cc.k3 * w_ptr[cc.off3 + j]
				}
				k := k0 + j
				idx := if interior {
					k
				} else if k < 0 {
					0
				} else if k >= in_frames {
					in_frames - 1
				} else {
					k
				}
				base := idx * 2
				s0 += f64(src[base]) * w
				s1 += f64(src[base + 1]) * w
			}
			dst[out_base] = f64_to_i16_clamped(s0)
			dst[out_base + 1] = f64_to_i16_clamped(s1)
		} else {
			for c := 0; c < ch; c++ {
				acc[c] = 0.0
			}
			for j := 0; j < taps; j++ {
				w := unsafe {
					cc.k0 * w_ptr[cc.off0 + j] + cc.k1 * w_ptr[cc.off1 + j] +
						cc.k2 * w_ptr[cc.off2 + j] + cc.k3 * w_ptr[cc.off3 + j]
				}
				k := k0 + j
				idx := if interior {
					k
				} else if k < 0 {
					0
				} else if k >= in_frames {
					in_frames - 1
				} else {
					k
				}
				base := idx * ch
				for c := 0; c < ch; c++ {
					acc[c] += f64(src[base + c]) * w
				}
			}
			for c := 0; c < ch; c++ {
				dst[out_base + c] = f64_to_i16_clamped(acc[c])
			}
		}
	}
}

fn convolve_f32_stateless_direct(in_rate u32, cfg ResampleConfig, src []f32, in_frames int, out_frames int, ch int, check_out bool, mut dst []f32) ! {
	scale := f64(in_rate) / f64(cfg.target_rate)
	fc := cfg.cutoff_ratio * (if cfg.target_rate < in_rate {
		f64(cfg.target_rate) / f64(in_rate)
	} else {
		1.0
	})
	half := cfg.taps / 2
	mut acc := []f64{len: ch, cap: ch}
	defer {
		unsafe { acc.free() }
	}
	mut stage := if check_out {
		[]f32{len: out_frames * ch, cap: out_frames * ch}
	} else {
		[]f32{}
	}
	defer {
		if stage.cap > 0 {
			unsafe { stage.free() }
		}
	}
	mut target := if check_out { stage } else { dst }
	for o := 0; o < out_frames; o++ {
		for c := 0; c < ch; c++ {
			acc[c] = 0.0
		}
		src_pos := f64(o) * scale
		center := int(math.floor(src_pos))
		mut weight_sum := 0.0
		for k := center - half + 1; k <= center + half; k++ {
			d := f64(k) - src_pos
			if math.abs(d) >= f64(half) {
				continue
			}
			w := 0.5 * (1.0 + math.cos(math.pi * d / f64(half)))
			x := math.pi * fc * d
			s := if math.abs(x) < 1e-12 {
				1.0
			} else {
				math.sin(x) / x
			}
			weight := w * s
			weight_sum += weight
			idx := if k < 0 {
				0
			} else if k >= in_frames {
				in_frames - 1
			} else {
				k
			}
			base := idx * ch
			for c := 0; c < ch; c++ {
				acc[c] += f64(src[base + c]) * weight
			}
		}
		out_base := o * ch
		if weight_sum != 0.0 {
			for c := 0; c < ch; c++ {
				v := f32(acc[c] / weight_sum)
				if cfg.nan_policy == .reject
					&& (math.is_nan(f64(v)) || math.is_inf(f64(v), 0)) {
					return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
				}
				target[out_base + c] = v
			}
		} else {
			for c := 0; c < ch; c++ {
				target[out_base + c] = 0.0
			}
		}
	}
	if check_out {
		n := out_frames * ch
		if n > 0 {
			unsafe { vmemcpy(dst.data, stage.data, n * int(sizeof(f32))) }
		}
	}
}

fn convolve_i16_stateless_direct(in_rate u32, cfg ResampleConfig, src []i16, in_frames int, out_frames int, ch int, mut dst []i16) {
	scale := f64(in_rate) / f64(cfg.target_rate)
	fc := cfg.cutoff_ratio * (if cfg.target_rate < in_rate {
		f64(cfg.target_rate) / f64(in_rate)
	} else {
		1.0
	})
	half := cfg.taps / 2
	mut acc := []f64{len: ch, cap: ch}
	defer {
		unsafe { acc.free() }
	}
	for o := 0; o < out_frames; o++ {
		for c := 0; c < ch; c++ {
			acc[c] = 0.0
		}
		src_pos := f64(o) * scale
		center := int(math.floor(src_pos))
		mut weight_sum := 0.0
		for k := center - half + 1; k <= center + half; k++ {
			d := f64(k) - src_pos
			if math.abs(d) >= f64(half) {
				continue
			}
			w := 0.5 * (1.0 + math.cos(math.pi * d / f64(half)))
			x := math.pi * fc * d
			s := if math.abs(x) < 1e-12 {
				1.0
			} else {
				math.sin(x) / x
			}
			weight := w * s
			weight_sum += weight
			idx := if k < 0 {
				0
			} else if k >= in_frames {
				in_frames - 1
			} else {
				k
			}
			base := idx * ch
			for c := 0; c < ch; c++ {
				acc[c] += f64(src[base + c]) * weight
			}
		}
		out_base := o * ch
		if weight_sum != 0.0 {
			for c := 0; c < ch; c++ {
				dst[out_base + c] = f64_to_i16_clamped(acc[c] / weight_sum)
			}
		} else {
			for c := 0; c < ch; c++ {
				dst[out_base + c] = 0
			}
		}
	}
}

fn resample_f32_slice_stateless(in_rate u32, ch int, cfg ResampleConfig, src []f32, in_frames int, out_frames int, check_out bool, mut dst []f32) ! {
	if out_frames == 0 {
		return
	}
	g := gcd_u64(u64(in_rate), u64(cfg.target_rate))
	up := u64(cfg.target_rate) / g
	if up <= stateless_exact_max_phases && u64(out_frames) >= up {
		mut pt := build_polyphase_table(in_rate, cfg.target_rate, cfg.taps, cfg.cutoff_ratio,
			int(stateless_exact_max_phases))!
		defer {
			pt.destroy()
		}
		convolve_f32_stateless_table(&pt, src, in_frames, out_frames, ch, cfg.nan_policy == .reject,
			check_out, mut dst)!
		return
	}
	if up > stateless_exact_max_phases && out_frames >= stateless_interp_min_frames {
		mut pt := build_polyphase_table(in_rate, cfg.target_rate, cfg.taps, cfg.cutoff_ratio,
			stateless_interp_phases)!
		defer {
			pt.destroy()
		}
		convolve_f32_stateless_table(&pt, src, in_frames, out_frames, ch, cfg.nan_policy == .reject,
			check_out, mut dst)!
		return
	}
	convolve_f32_stateless_direct(in_rate, cfg, src, in_frames, out_frames, ch, check_out, mut
		dst)!
}

fn resample_i16_slice_stateless(in_rate u32, ch int, cfg ResampleConfig, src []i16, in_frames int, out_frames int, mut dst []i16) ! {
	if out_frames == 0 {
		return
	}
	g := gcd_u64(u64(in_rate), u64(cfg.target_rate))
	up := u64(cfg.target_rate) / g
	if up <= stateless_exact_max_phases && u64(out_frames) >= up {
		mut pt := build_polyphase_table(in_rate, cfg.target_rate, cfg.taps, cfg.cutoff_ratio,
			int(stateless_exact_max_phases))!
		defer {
			pt.destroy()
		}
		convolve_i16_stateless_table(&pt, src, in_frames, out_frames, ch, mut dst)!
		return
	}
	if up > stateless_exact_max_phases && out_frames >= stateless_interp_min_frames {
		mut pt := build_polyphase_table(in_rate, cfg.target_rate, cfg.taps, cfg.cutoff_ratio,
			stateless_interp_phases)!
		defer {
			pt.destroy()
		}
		convolve_i16_stateless_table(&pt, src, in_frames, out_frames, ch, mut dst)!
		return
	}
	convolve_i16_stateless_direct(in_rate, cfg, src, in_frames, out_frames, ch, mut dst)
}

// ResamplerConfig configures a reusable precomputed polyphase windowed-sinc Resampler.
// Zero value fails closed on validate().
pub struct ResamplerConfig {
pub:
	in_spec            AudioSpec
	target_rate        u32
	taps               int
	cutoff_ratio       f64
	nan_policy         kernels.NanPolicy
	max_phases         int
	max_output_samples u64
}

// validate enforces valid in_spec, target_rate (1..768000), even taps (4..64),
// finite cutoff_ratio in (0, 1], explicit NanPolicy, max_phases in 256..8192,
// and positive max_output_samples.
pub fn (c ResamplerConfig) validate() ! {
	c.in_spec.validate()!
	if c.target_rate == 0 || c.target_rate > 768_000 || c.taps < 4 || c.taps > 64
		|| (c.taps & 1) != 0 || c.nan_policy == .unset || c.max_output_samples == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid resampler config')
	}
	if c.max_phases < 256 || c.max_phases > 8192 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'resampler max_phases must be in 256..8192')
	}
	if math.is_nan(c.cutoff_ratio) || math.is_inf(c.cutoff_ratio, 0) {
		return errors.new_literal(err_non_finite, .invalid_input, 'resampler cutoff_ratio must be finite')
	}
	if c.cutoff_ratio <= 0.0 || c.cutoff_ratio > 1.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'resampler cutoff_ratio must be in (0, 1]')
	}
}

// Resampler owns a precomputed windowed-sinc polyphase FIR lookup table and optional
// streaming FIR history + exact rational phase accumulator for block-continuous resampling.
// Stateless methods (&Resampler) are read-only and safe for concurrent callers; streaming
// methods (mut Resampler) are single-owner. Call destroy() idempotently under -gc none.
pub struct Resampler {
mut:
	cfg                ResamplerConfig
	pt                 PolyphaseTable
	acc                memory.Buffer[f64]
	first_frame        memory.Buffer[f64]
	hist               memory.Buffer[f64]
	hist_len           int
	hist_needs_check   bool
	first_needs_check  bool
	in_frames_seen     u64
	out_frames_emitted u64
	cur_center         u64
	cur_phase          u64
	flushed            bool
	initialized        bool
}

// new_resampler validates cfg and precomputes the polyphase windowed-sinc lookup table once.
pub fn new_resampler(cfg ResamplerConfig) !Resampler {
	cfg.validate()!
	ch := int(cfg.in_spec.channels)
	mut ok := false
	mut pt := build_polyphase_table(cfg.in_spec.sample_rate, cfg.target_rate, cfg.taps,
		cfg.cutoff_ratio, cfg.max_phases)!
	defer {
		if !ok {
			pt.destroy()
		}
	}
	mut acc := memory.buffer[f64](ch) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'resampler acc allocation failed')
	}
	defer {
		if !ok {
			acc.destroy()
		}
	}
	mut first_frame := memory.buffer[f64](ch) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'resampler first_frame allocation failed')
	}
	defer {
		if !ok {
			first_frame.destroy()
		}
	}
	hist := memory.buffer[f64](cfg.taps * ch) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'resampler history allocation failed')
	}
	ok = true
	return Resampler{
		cfg:                cfg
		pt:                 pt
		acc:                acc
		first_frame:        first_frame
		hist:               hist
		hist_len:           0
		hist_needs_check:   false
		first_needs_check:  false
		in_frames_seen:     0
		out_frames_emitted: 0
		cur_center:         0
		cur_phase:          0
		flushed:            false
		initialized:        true
	}
}

// is_valid reports whether r owns a live precomputed polyphase table.
pub fn (r &Resampler) is_valid() bool {
	return r.initialized && r.pt.valid
}

// config returns r's immutable ResamplerConfig.
pub fn (r &Resampler) config() ResamplerConfig {
	return r.cfg
}

// is_exact_polyphase reports whether the rate ratio uses an exact rational phase table
// (true when target_rate / gcd(in_rate, target_rate) <= max_phases) vs linear interpolation.
pub fn (r &Resampler) is_exact_polyphase() bool {
	return r.is_valid() && r.pt.exact
}

// phase_count returns the number of phase rows (exact) or interpolation intervals in the table.
pub fn (r &Resampler) phase_count() int {
	return if r.is_valid() { r.pt.phase_cnt } else { 0 }
}

// in_frames_seen returns total input frames processed in the current stream.
pub fn (r &Resampler) in_frames_seen() u64 {
	return if r.is_valid() { r.in_frames_seen } else { u64(0) }
}

// out_frames_emitted returns total output frames emitted in the current stream.
pub fn (r &Resampler) out_frames_emitted() u64 {
	return if r.is_valid() { r.out_frames_emitted } else { u64(0) }
}

// is_flushed reports whether flush_*_into has been called on the current stream.
pub fn (r &Resampler) is_flushed() bool {
	return r.is_valid() && r.flushed
}

// output_pts_samples computes the current absolute output PTS given the stream's base input PTS.
pub fn (r &Resampler) output_pts_samples(base_in_pts i64) !i64 {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized resampler')
	}
	base_out := scale_pts_ratio(base_in_pts, r.cfg.target_rate, r.cfg.in_spec.sample_rate)!
	total := memory.checked_add_u64(u64(base_out), r.out_frames_emitted) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'stream output pts overflow')
	}
	if total > u64(max_i64) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'stream output pts exceeds i64')
	}
	return i64(total)
}

// reset clears streaming FIR history, phase accumulator, and flushed state while keeping
// the precomputed polyphase table intact for immediate reuse.
pub fn (mut r Resampler) reset() {
	if !r.is_valid() {
		return
	}
	r.hist_len = 0
	r.hist_needs_check = false
	r.first_needs_check = false
	r.in_frames_seen = 0
	r.out_frames_emitted = 0
	r.cur_center = 0
	r.cur_phase = 0
	r.flushed = false
	r.first_frame.fill(0.0) or { errors.destroy_error(err) }
	r.hist.fill(0.0) or { errors.destroy_error(err) }
}

// resample_f32_into performs stateless single-shot pcm_f32 resampling into dst using r's
// precomputed polyphase table without modifying streaming state. Error-atomic on small dst,
// overlapping src/dst, or NaN.
pub fn (r &Resampler) resample_f32_into(src []f32, mut dst []f32) !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized resampler')
	}
	if r.cfg.in_spec.format != .pcm_f32 {
		return errors.new_literal(err_invalid_format, .invalid_input, 'resampler format is not pcm_f32')
	}
	ch := int(r.cfg.in_spec.channels)
	if src.len % ch != 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'audio sample count not divisible by channels')
	}
	if u64(src.len) > r.cfg.in_spec.max_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'audio sample count exceeds in_spec.max_samples')
	}
	reject_nan := r.cfg.nan_policy == .reject
	check_out := scan_f32_finite_and_bound(src, reject_nan)!
	in_frames := src.len / ch
	out_frames_u64 := ceil_mul_div_u64(u64(in_frames), r.pt.up, r.pt.down)!
	if out_frames_u64 > u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'resampled frame count exceeds i32')
	}
	out_samples_u64 := memory.checked_mul_u64(out_frames_u64, u64(ch)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'resample sample count overflow')
	}
	out_samples := check_output_sample_bounds(out_samples_u64, r.cfg.max_output_samples,
		u64(sizeof(f32)))!
	if dst.len < out_samples {
		return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for resampled audio')
	}
	if out_samples == 0 {
		return 0
	}
	if slices_overlap_bytes(src.data, u64(src.len) * u64(sizeof(f32)), dst.data,
		u64(out_samples) * u64(sizeof(f32)))
	{
		return errors.new_literal(err_invalid_input, .invalid_input, 'source and destination audio slices must not overlap')
	}
	convolve_f32_stateless_table(&r.pt, src, in_frames, int(out_frames_u64), ch, reject_nan,
		check_out, mut dst)!
	return out_samples
}

// resample_i16_into performs stateless single-shot pcm_i16 resampling into dst using r's
// precomputed polyphase table without modifying streaming state. Error-atomic on small dst
// or overlapping src/dst.
pub fn (r &Resampler) resample_i16_into(src []i16, mut dst []i16) !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized resampler')
	}
	if r.cfg.in_spec.format != .pcm_i16 {
		return errors.new_literal(err_invalid_format, .invalid_input, 'resampler format is not pcm_i16')
	}
	ch := int(r.cfg.in_spec.channels)
	if src.len % ch != 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'audio sample count not divisible by channels')
	}
	if u64(src.len) > r.cfg.in_spec.max_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'audio sample count exceeds in_spec.max_samples')
	}
	in_frames := src.len / ch
	out_frames_u64 := ceil_mul_div_u64(u64(in_frames), r.pt.up, r.pt.down)!
	if out_frames_u64 > u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'resampled frame count exceeds i32')
	}
	out_samples_u64 := memory.checked_mul_u64(out_frames_u64, u64(ch)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'resample sample count overflow')
	}
	out_samples := check_output_sample_bounds(out_samples_u64, r.cfg.max_output_samples,
		u64(sizeof(i16)))!
	if dst.len < out_samples {
		return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for resampled audio')
	}
	if out_samples == 0 {
		return 0
	}
	if slices_overlap_bytes(src.data, u64(src.len) * u64(sizeof(i16)), dst.data,
		u64(out_samples) * u64(sizeof(i16)))
	{
		return errors.new_literal(err_invalid_input, .invalid_input, 'source and destination audio slices must not overlap')
	}
	convolve_i16_stateless_table(&r.pt, src, in_frames, int(out_frames_u64), ch, mut dst)!
	return out_samples
}

// resample_buffer performs stateless resampling of src into a newly owned AudioBuffer reusing
// r's precomputed polyphase table without modifying streaming state.
pub fn (r &Resampler) resample_buffer(src &AudioBuffer) !AudioBuffer {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized resampler')
	}
	if !src.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized audio buffer')
	}
	if src.spec.sample_rate != r.cfg.in_spec.sample_rate
		|| src.spec.channels != r.cfg.in_spec.channels || src.spec.format != r.cfg.in_spec.format {
		return errors.new_literal(err_invalid_format, .invalid_input, 'audio buffer spec does not match resampler config')
	}
	ch := int(src.spec.channels)
	in_frames := src.frame_count()
	out_frames_u64 := ceil_mul_div_u64(u64(in_frames), r.pt.up, r.pt.down)!
	if out_frames_u64 > u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'resampled frame count exceeds i32')
	}
	out_samples_u64 := memory.checked_mul_u64(out_frames_u64, u64(ch)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'resample sample count overflow')
	}
	elem_sz := if src.spec.format == .pcm_f32 { u64(sizeof(f32)) } else { u64(sizeof(i16)) }
	out_samples := check_output_sample_bounds(out_samples_u64, r.cfg.max_output_samples,
		elem_sz)!
	out_pts := scale_pts_ratio(src.pts_samples, r.cfg.target_rate, src.spec.sample_rate)!
	out_spec := AudioSpec{
		sample_rate: r.cfg.target_rate
		channels:    src.spec.channels
		format:      src.spec.format
		max_samples: r.cfg.max_output_samples
	}
	if out_samples == 0 {
		if src.spec.format == .pcm_f32 && r.cfg.nan_policy == .reject {
			_ = scan_f32_finite_and_bound(src.f32_data, true)!
		}
		return AudioBuffer{
			spec:        out_spec
			pts_samples: out_pts
			initialized: true
		}
	}
	if src.spec.format == .pcm_f32 {
		mut out_f32 := []f32{len: out_samples, cap: out_samples}
		mut ok := false
		defer {
			if !ok {
				unsafe { out_f32.free() }
			}
		}
		_ = r.resample_f32_into(src.f32_data, mut out_f32)!
		ok = true
		return AudioBuffer{
			spec:        out_spec
			pts_samples: out_pts
			f32_data:    out_f32
			initialized: true
		}
	}
	mut out_i16 := []i16{len: out_samples, cap: out_samples}
	mut ok := false
	defer {
		if !ok {
			unsafe { out_i16.free() }
		}
	}
	_ = r.resample_i16_into(src.i16_data, mut out_i16)!
	ok = true
	return AudioBuffer{
		spec:        out_spec
		pts_samples: out_pts
		i16_data:    out_i16
		initialized: true
	}
}

fn (r &Resampler) calc_process_emit_frames(chunk_frames u64) !(u64, u64) {
	new_total := memory.checked_add_u64(r.in_frames_seen, chunk_frames) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'stream input frame count overflow')
	}
	if new_total <= u64(r.pt.half) {
		return u64(0), new_total
	}
	max_center_plus_1 := new_total - u64(r.pt.half)
	limit_o := ceil_mul_div_u64(max_center_plus_1, r.pt.up, r.pt.down)!
	emit_frames := if limit_o > r.out_frames_emitted {
		limit_o - r.out_frames_emitted
	} else {
		u64(0)
	}
	return emit_frames, new_total
}

// required_process_samples returns the exact number of output samples that process_*_into
// will write for a chunk of in_samples interleaved samples at r's current stream position.
pub fn (r &Resampler) required_process_samples(in_samples int) !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized resampler')
	}
	if r.flushed {
		return errors.new_literal(err_closed, .closed, 'resampler already flushed; call reset()')
	}
	ch := int(r.cfg.in_spec.channels)
	if in_samples < 0 || in_samples % ch != 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid streaming input sample count')
	}
	if u64(in_samples) > r.cfg.in_spec.max_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'audio chunk exceeds in_spec.max_samples')
	}
	emit_frames, _ := r.calc_process_emit_frames(u64(in_samples / ch))!
	emit_samples := memory.checked_mul_u64(emit_frames, u64(ch)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'stream output sample count overflow')
	}
	elem_sz := if r.cfg.in_spec.format == .pcm_f32 { u64(sizeof(f32)) } else { u64(sizeof(i16)) }
	return check_output_sample_bounds(emit_samples, r.cfg.max_output_samples, elem_sz)
}

// required_flush_samples returns the exact number of remaining output samples flush_*_into
// will write to finish the current stream.
pub fn (r &Resampler) required_flush_samples() !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized resampler')
	}
	if r.flushed {
		return errors.new_literal(err_closed, .closed, 'resampler already flushed; call reset()')
	}
	ch := int(r.cfg.in_spec.channels)
	final_out := ceil_mul_div_u64(r.in_frames_seen, r.pt.up, r.pt.down)!
	rem_frames := if final_out > r.out_frames_emitted {
		final_out - r.out_frames_emitted
	} else {
		u64(0)
	}
	rem_samples := memory.checked_mul_u64(rem_frames, u64(ch)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'flush output sample count overflow')
	}
	elem_sz := if r.cfg.in_spec.format == .pcm_f32 { u64(sizeof(f32)) } else { u64(sizeof(i16)) }
	return check_output_sample_bounds(rem_samples, r.cfg.max_output_samples, elem_sz)
}

fn (mut r Resampler) update_hist_f32(src []f32, chunk_frames int, ch int) ! {
	if chunk_frames == 0 {
		return
	}
	taps := r.pt.taps
	mut h_mv := r.hist.as_mut_view()!
	mut h_ptr := unsafe { &f64(h_mv.raw_mut_ptr()) }
	if chunk_frames >= taps {
		start := (chunk_frames - taps) * ch
		n := taps * ch
		mut risk := false
		for i := 0; i < n; i++ {
			v := f64(src[start + i])
			if math.abs(v) > f32_safe_input_bound {
				risk = true
			}
			unsafe {
				h_ptr[i] = v
			}
		}
		r.hist_len = taps
		r.hist_needs_check = risk
		return
	}
	total_keep := if r.hist_len + chunk_frames > taps {
		taps
	} else {
		r.hist_len + chunk_frames
	}
	keep_old := total_keep - chunk_frames
	if keep_old > 0 && keep_old < r.hist_len {
		shift := (r.hist_len - keep_old) * ch
		unsafe { vmemmove(h_ptr, &h_ptr[shift], keep_old * ch * int(sizeof(f64))) }
	}
	dst_off := keep_old * ch
	n_new := chunk_frames * ch
	for i := 0; i < n_new; i++ {
		unsafe {
			h_ptr[dst_off + i] = f64(src[i])
		}
	}
	r.hist_len = total_keep
	mut risk := false
	total_n := total_keep * ch
	for i := 0; i < total_n; i++ {
		if math.abs(unsafe { h_ptr[i] }) > f32_safe_input_bound {
			risk = true
			break
		}
	}
	r.hist_needs_check = risk
}

fn (mut r Resampler) update_hist_i16(src []i16, chunk_frames int, ch int) ! {
	if chunk_frames == 0 {
		return
	}
	taps := r.pt.taps
	mut h_mv := r.hist.as_mut_view()!
	mut h_ptr := unsafe { &f64(h_mv.raw_mut_ptr()) }
	if chunk_frames >= taps {
		start := (chunk_frames - taps) * ch
		n := taps * ch
		for i := 0; i < n; i++ {
			unsafe {
				h_ptr[i] = f64(src[start + i])
			}
		}
		r.hist_len = taps
		return
	}
	total_keep := if r.hist_len + chunk_frames > taps {
		taps
	} else {
		r.hist_len + chunk_frames
	}
	keep_old := total_keep - chunk_frames
	if keep_old > 0 && keep_old < r.hist_len {
		shift := (r.hist_len - keep_old) * ch
		unsafe { vmemmove(h_ptr, &h_ptr[shift], keep_old * ch * int(sizeof(f64))) }
	}
	dst_off := keep_old * ch
	n_new := chunk_frames * ch
	for i := 0; i < n_new; i++ {
		unsafe {
			h_ptr[dst_off + i] = f64(src[i])
		}
	}
	r.hist_len = total_keep
}

// process_f32_into resamples one streaming pcm_f32 chunk into dst with exact rational phase
// and FIR history continuity across chunk boundaries. Error-atomic on validation, NaN/Inf,
// overlapping src/dst, or small dst.
pub fn (mut r Resampler) process_f32_into(src []f32, mut dst []f32) !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized resampler')
	}
	if r.flushed {
		return errors.new_literal(err_closed, .closed, 'resampler already flushed; call reset()')
	}
	if r.cfg.in_spec.format != .pcm_f32 {
		return errors.new_literal(err_invalid_format, .invalid_input, 'resampler format is not pcm_f32')
	}
	ch := int(r.cfg.in_spec.channels)
	if src.len % ch != 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'audio sample count not divisible by channels')
	}
	if u64(src.len) > r.cfg.in_spec.max_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'audio chunk exceeds in_spec.max_samples')
	}
	reject_nan := r.cfg.nan_policy == .reject
	check_out := scan_f32_finite_and_bound(src, reject_nan)!
	chunk_frames := src.len / ch
	emit_frames_u64, new_total := r.calc_process_emit_frames(u64(chunk_frames))!
	emit_samples_u64 := memory.checked_mul_u64(emit_frames_u64, u64(ch)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'stream output sample count overflow')
	}
	emit_samples := check_output_sample_bounds(emit_samples_u64, r.cfg.max_output_samples,
		u64(sizeof(f32)))!
	if dst.len < emit_samples {
		return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for streaming chunk')
	}
	if emit_samples > 0 && src.len > 0 && slices_overlap_bytes(src.data,
		u64(src.len) * u64(sizeof(f32)), dst.data, u64(emit_samples) * u64(sizeof(f32)))
	{
		return errors.new_literal(err_invalid_input, .invalid_input, 'source and destination audio slices must not overlap')
	}

	had_first := r.in_frames_seen > 0
	ffv := r.first_frame.as_view()!
	ff_ptr := unsafe { &f64(ffv.raw_ptr()) }
	wv := r.pt.weights.as_view()!
	w_ptr := unsafe { &f64(wv.raw_ptr()) }
	sv := r.pt.wsums.as_view()!
	wsum_ptr := unsafe { &f64(sv.raw_ptr()) }
	hv := r.hist.as_view()!
	h_ptr := unsafe { &f64(hv.raw_ptr()) }
	mut acc_mv := r.acc.as_mut_view()!
	mut acc_ptr := unsafe { &f64(acc_mv.raw_mut_ptr()) }

	taps := r.pt.taps
	half := r.pt.half
	up := r.pt.up
	down := r.pt.down
	exact := r.pt.exact
	p_cnt := r.pt.phase_cnt
	inv_up_p := if exact { 0.0 } else { f64(p_cnt) / f64(up) }
	base_seen := i64(r.in_frames_seen)
	hist_start := base_seen - i64(r.hist_len)
	emit_frames := int(emit_frames_u64)

	mut cur_center := r.cur_center
	mut cur_phase := r.cur_phase
	// Check risky chunks before committing any sample; ordinary input needs only one pass.
	mut checking := reject_nan && (check_out || r.hist_needs_check || r.first_needs_check)
	for {
		cur_center = r.cur_center
		cur_phase = r.cur_phase
		for o := 0; o < emit_frames; o++ {
			center := i64(cur_center)
			phase := cur_phase
			next_p := cur_phase + down
			cur_center += next_p / up
			cur_phase = next_p % up

			k0 := center - i64(half) + 1
			in_chunk := k0 >= base_seen
			out_base := o * ch

			if exact {
				row_off := int(phase) * taps
				wsum := unsafe { wsum_ptr[int(phase)] }
				if wsum == 0.0 {
					if !checking {
						for c := 0; c < ch; c++ {
							dst[out_base + c] = 0.0
						}
					}
					continue
				}
				if in_chunk {
					local_k0 := int(k0 - base_seen)
					if ch == 1 {
						mut s0 := 0.0
						for j := 0; j < taps; j++ {
							s0 += f64(src[local_k0 + j]) * unsafe { w_ptr[row_off + j] }
						}
						v0 := f32(s0 / wsum)
						if checking && (math.is_nan(f64(v0)) || math.is_inf(f64(v0), 0)) {
							return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
						}
						if !checking {
							dst[out_base] = v0
						}
					} else if ch == 2 {
						mut s0 := 0.0
						mut s1 := 0.0
						for j := 0; j < taps; j++ {
							w := unsafe { w_ptr[row_off + j] }
							idx := (local_k0 + j) * 2
							s0 += f64(src[idx]) * w
							s1 += f64(src[idx + 1]) * w
						}
						v0 := f32(s0 / wsum)
						v1 := f32(s1 / wsum)
						if checking && (math.is_nan(f64(v0)) || math.is_inf(f64(v0), 0)
							|| math.is_nan(f64(v1)) || math.is_inf(f64(v1), 0)) {
							return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
						}
						if !checking {
							dst[out_base] = v0
							dst[out_base + 1] = v1
						}
					} else {
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] = 0.0
							}
						}
						for j := 0; j < taps; j++ {
							w := unsafe { w_ptr[row_off + j] }
							idx := (local_k0 + j) * ch
							for c := 0; c < ch; c++ {
								unsafe {
									acc_ptr[c] += f64(src[idx + c]) * w
								}
							}
						}
						for c := 0; c < ch; c++ {
							v := f32(unsafe { acc_ptr[c] } / wsum)
							if checking && (math.is_nan(f64(v)) || math.is_inf(f64(v), 0)) {
								return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
							}
							if !checking {
								dst[out_base + c] = v
							}
						}
					}
				} else {
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] = 0.0
						}
					}
					for j := 0; j < taps; j++ {
						w := unsafe { w_ptr[row_off + j] }
						k := k0 + i64(j)
						if k < 0 {
							if had_first {
								for c := 0; c < ch; c++ {
									unsafe {
										acc_ptr[c] += ff_ptr[c] * w
									}
								}
							} else {
								for c := 0; c < ch; c++ {
									unsafe {
										acc_ptr[c] += f64(src[c]) * w
									}
								}
							}
						} else if k < base_seen {
							h_off := int(k - hist_start) * ch
							for c := 0; c < ch; c++ {
								unsafe {
									acc_ptr[c] += h_ptr[h_off + c] * w
								}
							}
						} else {
							s_off := int(k - base_seen) * ch
							for c := 0; c < ch; c++ {
								unsafe {
									acc_ptr[c] += f64(src[s_off + c]) * w
								}
							}
						}
					}
					for c := 0; c < ch; c++ {
						v := f32(unsafe { acc_ptr[c] } / wsum)
						if checking && (math.is_nan(f64(v)) || math.is_inf(f64(v), 0)) {
							return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
						}
						if !checking {
							dst[out_base + c] = v
						}
					}
				}
				continue
			}

			cc := cubic_phase_coeffs(phase, inv_up_p, p_cnt, taps, wsum_ptr)
			for c := 0; c < ch; c++ {
				unsafe {
					acc_ptr[c] = 0.0
				}
			}
			for j := 0; j < taps; j++ {
				w := unsafe {
					cc.k0 * w_ptr[cc.off0 + j] + cc.k1 * w_ptr[cc.off1 + j] +
						cc.k2 * w_ptr[cc.off2 + j] + cc.k3 * w_ptr[cc.off3 + j]
				}
				k := k0 + i64(j)
				if k < 0 {
					if had_first {
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += ff_ptr[c] * w
							}
						}
					} else {
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += f64(src[c]) * w
							}
						}
					}
				} else if k < base_seen {
					h_off := int(k - hist_start) * ch
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] += h_ptr[h_off + c] * w
						}
					}
				} else {
					s_off := int(k - base_seen) * ch
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] += f64(src[s_off + c]) * w
						}
					}
				}
			}
			for c := 0; c < ch; c++ {
				v := f32(unsafe { acc_ptr[c] })
				if checking && (math.is_nan(f64(v)) || math.is_inf(f64(v), 0)) {
					return errors.new_literal(err_non_finite, .invalid_input, 'resampled audio sample overflowed to non-finite f32')
				}
				if !checking {
					dst[out_base + c] = v
				}
			}
		}
		if !checking {
			break
		}
		checking = false
	}
	if !had_first && chunk_frames > 0 {
		mut ff_mv := r.first_frame.as_mut_view()!
		mut ff_mut := unsafe { &f64(ff_mv.raw_mut_ptr()) }
		mut ff_risk := false
		for c := 0; c < ch; c++ {
			fv := f64(src[c])
			if math.abs(fv) > f32_safe_input_bound {
				ff_risk = true
			}
			unsafe {
				ff_mut[c] = fv
			}
		}
		r.first_needs_check = ff_risk
	}
	r.update_hist_f32(src, chunk_frames, ch)!
	r.in_frames_seen = new_total
	r.out_frames_emitted += emit_frames_u64
	r.cur_center = cur_center
	r.cur_phase = cur_phase
	return emit_samples
}

// process_i16_into resamples one streaming pcm_i16 chunk into dst with exact rational phase
// and FIR history continuity across chunk boundaries. Error-atomic on validation,
// overlapping src/dst, or small dst.
pub fn (mut r Resampler) process_i16_into(src []i16, mut dst []i16) !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized resampler')
	}
	if r.flushed {
		return errors.new_literal(err_closed, .closed, 'resampler already flushed; call reset()')
	}
	if r.cfg.in_spec.format != .pcm_i16 {
		return errors.new_literal(err_invalid_format, .invalid_input, 'resampler format is not pcm_i16')
	}
	ch := int(r.cfg.in_spec.channels)
	if src.len % ch != 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'audio sample count not divisible by channels')
	}
	if u64(src.len) > r.cfg.in_spec.max_samples {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'audio chunk exceeds in_spec.max_samples')
	}
	chunk_frames := src.len / ch
	emit_frames_u64, new_total := r.calc_process_emit_frames(u64(chunk_frames))!
	emit_samples_u64 := memory.checked_mul_u64(emit_frames_u64, u64(ch)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'stream output sample count overflow')
	}
	emit_samples := check_output_sample_bounds(emit_samples_u64, r.cfg.max_output_samples,
		u64(sizeof(i16)))!
	if dst.len < emit_samples {
		return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for streaming chunk')
	}
	if emit_samples > 0 && src.len > 0 && slices_overlap_bytes(src.data,
		u64(src.len) * u64(sizeof(i16)), dst.data, u64(emit_samples) * u64(sizeof(i16)))
	{
		return errors.new_literal(err_invalid_input, .invalid_input, 'source and destination audio slices must not overlap')
	}

	had_first := r.in_frames_seen > 0
	ffv := r.first_frame.as_view()!
	ff_ptr := unsafe { &f64(ffv.raw_ptr()) }
	wv := r.pt.weights.as_view()!
	w_ptr := unsafe { &f64(wv.raw_ptr()) }
	sv := r.pt.wsums.as_view()!
	wsum_ptr := unsafe { &f64(sv.raw_ptr()) }
	hv := r.hist.as_view()!
	h_ptr := unsafe { &f64(hv.raw_ptr()) }
	mut acc_mv := r.acc.as_mut_view()!
	mut acc_ptr := unsafe { &f64(acc_mv.raw_mut_ptr()) }

	taps := r.pt.taps
	half := r.pt.half
	up := r.pt.up
	down := r.pt.down
	exact := r.pt.exact
	p_cnt := r.pt.phase_cnt
	inv_up_p := if exact { 0.0 } else { f64(p_cnt) / f64(up) }
	base_seen := i64(r.in_frames_seen)
	hist_start := base_seen - i64(r.hist_len)
	emit_frames := int(emit_frames_u64)

	mut cur_center := r.cur_center
	mut cur_phase := r.cur_phase
	for o := 0; o < emit_frames; o++ {
		center := i64(cur_center)
		phase := cur_phase
		next_p := cur_phase + down
		cur_center += next_p / up
		cur_phase = next_p % up

		k0 := center - i64(half) + 1
		in_chunk := k0 >= base_seen
		out_base := o * ch

		if exact {
			row_off := int(phase) * taps
			wsum := unsafe { wsum_ptr[int(phase)] }
			if wsum == 0.0 {
				for c := 0; c < ch; c++ {
					dst[out_base + c] = 0
				}
				continue
			}
			if in_chunk {
				local_k0 := int(k0 - base_seen)
				if ch == 1 {
					mut s0 := 0.0
					for j := 0; j < taps; j++ {
						s0 += f64(src[local_k0 + j]) * unsafe { w_ptr[row_off + j] }
					}
					dst[out_base] = f64_to_i16_clamped(s0 / wsum)
				} else if ch == 2 {
					mut s0 := 0.0
					mut s1 := 0.0
					for j := 0; j < taps; j++ {
						w := unsafe { w_ptr[row_off + j] }
						idx := (local_k0 + j) * 2
						s0 += f64(src[idx]) * w
						s1 += f64(src[idx + 1]) * w
					}
					dst[out_base] = f64_to_i16_clamped(s0 / wsum)
					dst[out_base + 1] = f64_to_i16_clamped(s1 / wsum)
				} else {
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] = 0.0
						}
					}
					for j := 0; j < taps; j++ {
						w := unsafe { w_ptr[row_off + j] }
						idx := (local_k0 + j) * ch
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += f64(src[idx + c]) * w
							}
						}
					}
					for c := 0; c < ch; c++ {
						dst[out_base + c] = f64_to_i16_clamped(unsafe { acc_ptr[c] } / wsum)
					}
				}
			} else {
				for c := 0; c < ch; c++ {
					unsafe {
						acc_ptr[c] = 0.0
					}
				}
				for j := 0; j < taps; j++ {
					w := unsafe { w_ptr[row_off + j] }
					k := k0 + i64(j)
					if k < 0 {
						if had_first {
							for c := 0; c < ch; c++ {
								unsafe {
									acc_ptr[c] += ff_ptr[c] * w
								}
							}
						} else {
							for c := 0; c < ch; c++ {
								unsafe {
									acc_ptr[c] += f64(src[c]) * w
								}
							}
						}
					} else if k < base_seen {
						h_off := int(k - hist_start) * ch
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += h_ptr[h_off + c] * w
							}
						}
					} else {
						s_off := int(k - base_seen) * ch
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += f64(src[s_off + c]) * w
							}
						}
					}
				}
				for c := 0; c < ch; c++ {
					dst[out_base + c] = f64_to_i16_clamped(unsafe { acc_ptr[c] } / wsum)
				}
			}
			continue
		}

		cc := cubic_phase_coeffs(phase, inv_up_p, p_cnt, taps, wsum_ptr)
		for c := 0; c < ch; c++ {
			unsafe {
				acc_ptr[c] = 0.0
			}
		}
		for j := 0; j < taps; j++ {
			w := unsafe {
				cc.k0 * w_ptr[cc.off0 + j] + cc.k1 * w_ptr[cc.off1 + j] +
					cc.k2 * w_ptr[cc.off2 + j] + cc.k3 * w_ptr[cc.off3 + j]
			}
			k := k0 + i64(j)
			if k < 0 {
				if had_first {
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] += ff_ptr[c] * w
						}
					}
				} else {
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] += f64(src[c]) * w
						}
					}
				}
			} else if k < base_seen {
				h_off := int(k - hist_start) * ch
				for c := 0; c < ch; c++ {
					unsafe {
						acc_ptr[c] += h_ptr[h_off + c] * w
					}
				}
			} else {
				s_off := int(k - base_seen) * ch
				for c := 0; c < ch; c++ {
					unsafe {
						acc_ptr[c] += f64(src[s_off + c]) * w
					}
				}
			}
		}
		for c := 0; c < ch; c++ {
			dst[out_base + c] = f64_to_i16_clamped(unsafe { acc_ptr[c] })
		}
	}
	if !had_first && chunk_frames > 0 {
		mut ff_mv := r.first_frame.as_mut_view()!
		mut ff_mut := unsafe { &f64(ff_mv.raw_mut_ptr()) }
		for c := 0; c < ch; c++ {
			unsafe {
				ff_mut[c] = f64(src[c])
			}
		}
	}
	r.update_hist_i16(src, chunk_frames, ch)!
	r.in_frames_seen = new_total
	r.out_frames_emitted += emit_frames_u64
	r.cur_center = cur_center
	r.cur_phase = cur_phase
	return emit_samples
}

// flush_f32_into emits the remaining tail output frames for a pcm_f32 stream into dst
// using edge replication matching AudioBuffer.resample(A || B). Error-atomic on small dst.
pub fn (mut r Resampler) flush_f32_into(mut dst []f32) !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized resampler')
	}
	if r.flushed {
		return errors.new_literal(err_closed, .closed, 'resampler already flushed; call reset()')
	}
	if r.cfg.in_spec.format != .pcm_f32 {
		return errors.new_literal(err_invalid_format, .invalid_input, 'resampler format is not pcm_f32')
	}
	rem_samples := r.required_flush_samples()!
	if dst.len < rem_samples {
		return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for flush')
	}
	if rem_samples == 0 {
		r.flushed = true
		return 0
	}
	ch := int(r.cfg.in_spec.channels)
	rem_frames := rem_samples / ch
	wv := r.pt.weights.as_view()!
	w_ptr := unsafe { &f64(wv.raw_ptr()) }
	sv := r.pt.wsums.as_view()!
	wsum_ptr := unsafe { &f64(sv.raw_ptr()) }
	ffv := r.first_frame.as_view()!
	ff_ptr := unsafe { &f64(ffv.raw_ptr()) }
	hv := r.hist.as_view()!
	h_ptr := unsafe { &f64(hv.raw_ptr()) }
	mut acc_mv := r.acc.as_mut_view()!
	mut acc_ptr := unsafe { &f64(acc_mv.raw_mut_ptr()) }

	taps := r.pt.taps
	half := r.pt.half
	up := r.pt.up
	down := r.pt.down
	exact := r.pt.exact
	p_cnt := r.pt.phase_cnt
	inv_up_p := if exact { 0.0 } else { f64(p_cnt) / f64(up) }
	base_seen := i64(r.in_frames_seen)
	hist_start := base_seen - i64(r.hist_len)
	last_h_off := (r.hist_len - 1) * ch

	mut cur_center := r.cur_center
	mut cur_phase := r.cur_phase
	mut checking := r.cfg.nan_policy == .reject
	for {
		cur_center = r.cur_center
		cur_phase = r.cur_phase
		for o := 0; o < rem_frames; o++ {
			center := i64(cur_center)
			phase := cur_phase
			next_p := cur_phase + down
			cur_center += next_p / up
			cur_phase = next_p % up

			k0 := center - i64(half) + 1
			out_base := o * ch
			if exact {
				row_off := int(phase) * taps
				wsum := unsafe { wsum_ptr[int(phase)] }
				if wsum == 0.0 {
					if !checking {
						for c := 0; c < ch; c++ {
							dst[out_base + c] = 0.0
						}
					}
					continue
				}
				for c := 0; c < ch; c++ {
					unsafe {
						acc_ptr[c] = 0.0
					}
				}
				for j := 0; j < taps; j++ {
					w := unsafe { w_ptr[row_off + j] }
					k := k0 + i64(j)
					if k < 0 {
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += ff_ptr[c] * w
							}
						}
					} else if k < base_seen {
						h_off := int(k - hist_start) * ch
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += h_ptr[h_off + c] * w
							}
						}
					} else {
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += h_ptr[last_h_off + c] * w
							}
						}
					}
				}
				for c := 0; c < ch; c++ {
					v := f32(unsafe { acc_ptr[c] } / wsum)
					if checking && (math.is_nan(f64(v)) || math.is_inf(f64(v), 0)) {
						return errors.new_literal(err_non_finite, .invalid_input, 'flushed audio sample overflowed to non-finite f32')
					}
					if !checking {
						dst[out_base + c] = v
					}
				}
			} else {
				cc := cubic_phase_coeffs(phase, inv_up_p, p_cnt, taps, wsum_ptr)
				for c := 0; c < ch; c++ {
					unsafe {
						acc_ptr[c] = 0.0
					}
				}
				for j := 0; j < taps; j++ {
					w := unsafe {
						cc.k0 * w_ptr[cc.off0 + j] + cc.k1 * w_ptr[cc.off1 + j] +
							cc.k2 * w_ptr[cc.off2 + j] + cc.k3 * w_ptr[cc.off3 + j]
					}
					k := k0 + i64(j)
					if k < 0 {
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += ff_ptr[c] * w
							}
						}
					} else if k < base_seen {
						h_off := int(k - hist_start) * ch
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += h_ptr[h_off + c] * w
							}
						}
					} else {
						for c := 0; c < ch; c++ {
							unsafe {
								acc_ptr[c] += h_ptr[last_h_off + c] * w
							}
						}
					}
				}
				for c := 0; c < ch; c++ {
					v := f32(unsafe { acc_ptr[c] })
					if checking && (math.is_nan(f64(v)) || math.is_inf(f64(v), 0)) {
						return errors.new_literal(err_non_finite, .invalid_input, 'flushed audio sample overflowed to non-finite f32')
					}
					if !checking {
						dst[out_base + c] = v
					}
				}
			}
		}
		if !checking {
			break
		}
		checking = false
	}
	r.out_frames_emitted += u64(rem_frames)
	r.cur_center = cur_center
	r.cur_phase = cur_phase
	r.flushed = true
	return rem_samples
}

// flush_i16_into emits the remaining tail output frames for a pcm_i16 stream into dst
// using edge replication matching AudioBuffer.resample(A || B). Error-atomic on small dst.
pub fn (mut r Resampler) flush_i16_into(mut dst []i16) !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized resampler')
	}
	if r.flushed {
		return errors.new_literal(err_closed, .closed, 'resampler already flushed; call reset()')
	}
	if r.cfg.in_spec.format != .pcm_i16 {
		return errors.new_literal(err_invalid_format, .invalid_input, 'resampler format is not pcm_i16')
	}
	rem_samples := r.required_flush_samples()!
	if dst.len < rem_samples {
		return errors.new_literal(err_buffer_too_small, .limit_exceeded, 'destination buffer too small for flush')
	}
	if rem_samples == 0 {
		r.flushed = true
		return 0
	}
	ch := int(r.cfg.in_spec.channels)
	rem_frames := rem_samples / ch

	wv := r.pt.weights.as_view()!
	w_ptr := unsafe { &f64(wv.raw_ptr()) }
	sv := r.pt.wsums.as_view()!
	wsum_ptr := unsafe { &f64(sv.raw_ptr()) }
	ffv := r.first_frame.as_view()!
	ff_ptr := unsafe { &f64(ffv.raw_ptr()) }
	hv := r.hist.as_view()!
	h_ptr := unsafe { &f64(hv.raw_ptr()) }
	mut acc_mv := r.acc.as_mut_view()!
	mut acc_ptr := unsafe { &f64(acc_mv.raw_mut_ptr()) }

	taps := r.pt.taps
	half := r.pt.half
	up := r.pt.up
	down := r.pt.down
	exact := r.pt.exact
	p_cnt := r.pt.phase_cnt
	inv_up_p := if exact { 0.0 } else { f64(p_cnt) / f64(up) }
	base_seen := i64(r.in_frames_seen)
	hist_start := base_seen - i64(r.hist_len)
	last_h_off := (r.hist_len - 1) * ch

	mut cur_center := r.cur_center
	mut cur_phase := r.cur_phase
	for o := 0; o < rem_frames; o++ {
		center := i64(cur_center)
		phase := cur_phase
		next_p := cur_phase + down
		cur_center += next_p / up
		cur_phase = next_p % up

		k0 := center - i64(half) + 1
		out_base := o * ch
		if exact {
			row_off := int(phase) * taps
			wsum := unsafe { wsum_ptr[int(phase)] }
			if wsum == 0.0 {
				for c := 0; c < ch; c++ {
					dst[out_base + c] = 0
				}
				continue
			}
			for c := 0; c < ch; c++ {
				unsafe {
					acc_ptr[c] = 0.0
				}
			}
			for j := 0; j < taps; j++ {
				w := unsafe { w_ptr[row_off + j] }
				k := k0 + i64(j)
				if k < 0 {
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] += ff_ptr[c] * w
						}
					}
				} else if k < base_seen {
					h_off := int(k - hist_start) * ch
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] += h_ptr[h_off + c] * w
						}
					}
				} else {
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] += h_ptr[last_h_off + c] * w
						}
					}
				}
			}
			for c := 0; c < ch; c++ {
				dst[out_base + c] = f64_to_i16_clamped(unsafe { acc_ptr[c] } / wsum)
			}
		} else {
			cc := cubic_phase_coeffs(phase, inv_up_p, p_cnt, taps, wsum_ptr)
			for c := 0; c < ch; c++ {
				unsafe {
					acc_ptr[c] = 0.0
				}
			}
			for j := 0; j < taps; j++ {
				w := unsafe {
					cc.k0 * w_ptr[cc.off0 + j] + cc.k1 * w_ptr[cc.off1 + j] +
						cc.k2 * w_ptr[cc.off2 + j] + cc.k3 * w_ptr[cc.off3 + j]
				}
				k := k0 + i64(j)
				if k < 0 {
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] += ff_ptr[c] * w
						}
					}
				} else if k < base_seen {
					h_off := int(k - hist_start) * ch
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] += h_ptr[h_off + c] * w
						}
					}
				} else {
					for c := 0; c < ch; c++ {
						unsafe {
							acc_ptr[c] += h_ptr[last_h_off + c] * w
						}
					}
				}
			}
			for c := 0; c < ch; c++ {
				dst[out_base + c] = f64_to_i16_clamped(unsafe { acc_ptr[c] })
			}
		}
	}
	r.out_frames_emitted += u64(rem_frames)
	r.cur_center = cur_center
	r.cur_phase = cur_phase
	r.flushed = true
	return rem_samples
}

// destroy releases the precomputed polyphase table and streaming buffers idempotently under -gc none.
pub fn (mut r Resampler) destroy() {
	if !r.initialized {
		return
	}
	r.initialized = false
	r.pt.destroy()
	r.acc.destroy()
	r.first_frame.destroy()
	r.hist.destroy()
	r = Resampler{}
}

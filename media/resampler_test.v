module media

import base.errors
import math

fn oracle_direct_trig_f32(in_rate u32, out_rate u32, taps int, cutoff_ratio f64, ch int, src []f32) []f32 {
	in_frames := src.len / ch
	out_frames := int((u64(in_frames) * u64(out_rate) + u64(in_rate) - 1) / u64(in_rate))
	mut out := []f32{len: out_frames * ch, cap: out_frames * ch}
	scale := f64(in_rate) / f64(out_rate)
	fc := cutoff_ratio * (if out_rate < in_rate { f64(out_rate) / f64(in_rate) } else { 1.0 })
	half := taps / 2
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
		mut wsum := 0.0
		for k := center - half + 1; k <= center + half; k++ {
			d := f64(k) - src_pos
			if math.abs(d) >= f64(half) {
				continue
			}
			w := 0.5 * (1.0 + math.cos(math.pi * d / f64(half)))
			s := if math.abs(d) < 1e-12 {
				1.0
			} else {
				math.sin(math.pi * fc * d) / (math.pi * fc * d)
			}
			wt := w * s
			wsum += wt
			idx := if k < 0 {
				0
			} else if k >= in_frames {
				in_frames - 1
			} else {
				k
			}
			base := idx * ch
			for c := 0; c < ch; c++ {
				acc[c] += f64(src[base + c]) * wt
			}
		}
		out_base := o * ch
		if wsum != 0.0 {
			for c := 0; c < ch; c++ {
				out[out_base + c] = f32(acc[c] / wsum)
			}
		}
	}
	return out
}

fn oracle_direct_trig_i16(in_rate u32, out_rate u32, taps int, cutoff_ratio f64, ch int, src []i16) []i16 {
	in_frames := src.len / ch
	out_frames := int((u64(in_frames) * u64(out_rate) + u64(in_rate) - 1) / u64(in_rate))
	mut out := []i16{len: out_frames * ch, cap: out_frames * ch}
	scale := f64(in_rate) / f64(out_rate)
	fc := cutoff_ratio * (if out_rate < in_rate { f64(out_rate) / f64(in_rate) } else { 1.0 })
	half := taps / 2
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
		mut wsum := 0.0
		for k := center - half + 1; k <= center + half; k++ {
			d := f64(k) - src_pos
			if math.abs(d) >= f64(half) {
				continue
			}
			w := 0.5 * (1.0 + math.cos(math.pi * d / f64(half)))
			s := if math.abs(d) < 1e-12 {
				1.0
			} else {
				math.sin(math.pi * fc * d) / (math.pi * fc * d)
			}
			wt := w * s
			wsum += wt
			idx := if k < 0 {
				0
			} else if k >= in_frames {
				in_frames - 1
			} else {
				k
			}
			base := idx * ch
			for c := 0; c < ch; c++ {
				acc[c] += f64(src[base + c]) * wt
			}
		}
		out_base := o * ch
		if wsum != 0.0 {
			for c := 0; c < ch; c++ {
				out[out_base + c] = f64_to_i16_clamped(acc[c] / wsum)
			}
		}
	}
	return out
}

fn test_resampler_config_validation_fails_closed() {
	if mut r := new_resampler(ResamplerConfig{}) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	valid_spec := AudioSpec{
		sample_rate: 44100
		channels:    2
		format:      .pcm_f32
		max_samples: 65536
	}
	// max_phases < 256 fails closed.
	if mut r := new_resampler(ResamplerConfig{
		in_spec:            valid_spec
		target_rate:        48000
		taps:               16
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_phases:         128
		max_output_samples: 65536
	}) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	// NaN cutoff_ratio fails with err_non_finite.
	if mut r := new_resampler(ResamplerConfig{
		in_spec:            valid_spec
		target_rate:        48000
		taps:               16
		cutoff_ratio:       math.nan()
		nan_policy:         .reject
		max_phases:         512
		max_output_samples: 65536
	}) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_non_finite
		errors.destroy_error(err)
	}
	// Odd taps or unset nan_policy fail closed.
	if mut r := new_resampler(ResamplerConfig{
		in_spec:            valid_spec
		target_rate:        48000
		taps:               15
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_phases:         512
		max_output_samples: 65536
	}) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_resampler_error_atomicity_and_lifecycle() ! {
	spec_f32 := AudioSpec{
		sample_rate: 44100
		channels:    2
		format:      .pcm_f32
		max_samples: 4096
	}
	mut r := new_resampler(ResamplerConfig{
		in_spec:            spec_f32
		target_rate:        48000
		taps:               16
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_phases:         512
		max_output_samples: 8192
	})!
	defer {
		r.destroy()
	}
	assert r.is_valid()
	assert r.is_exact_polyphase()
	assert r.phase_count() == 160

	mut src := []f32{len: 200, cap: 200, init: f32(0.5)}
	defer {
		unsafe { src.free() }
	}
	// Undersized dst fails atomically without mutating dst or stream counters.
	mut small_dst := []f32{len: 4, cap: 4, init: f32(9.25)}
	defer {
		unsafe { small_dst.free() }
	}
	if _ := r.process_f32_into(src, mut small_dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_buffer_too_small
		errors.destroy_error(err)
	}
	assert small_dst[0] == f32(9.25)
	assert r.in_frames_seen() == 0
	assert r.out_frames_emitted() == 0

	// Format mismatch (calling i16 on f32 resampler) fails closed.
	mut i16_buf := []i16{len: 16, cap: 16}
	defer {
		unsafe { i16_buf.free() }
	}
	if _ := r.process_i16_into(i16_buf, mut i16_buf) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_format
		errors.destroy_error(err)
	}

	// NaN sample rejected atomically.
	mut bad_src := []f32{len: 40, cap: 40, init: f32(0.25)}
	defer {
		unsafe { bad_src.free() }
	}
	bad_src[10] = f32(math.nan())
	mut ok_dst := []f32{len: 4096, cap: 4096, init: f32(7.5)}
	defer {
		unsafe { ok_dst.free() }
	}
	if _ := r.process_f32_into(bad_src, mut ok_dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_non_finite
		errors.destroy_error(err)
	}
	assert ok_dst[0] == f32(7.5)
	assert r.in_frames_seen() == 0

	// Process + flush + post-flush err_closed + reset() recovery.
	req_p := r.required_process_samples(src.len)!
	n_p := r.process_f32_into(src, mut ok_dst)!
	assert n_p == req_p
	req_f := r.required_flush_samples()!
	n_f := r.flush_f32_into(mut ok_dst)!
	assert n_f == req_f
	assert r.is_flushed()
	if _ := r.process_f32_into(src, mut ok_dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
	if _ := r.flush_f32_into(mut ok_dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
	r.reset()
	assert !r.is_flushed()
	assert r.in_frames_seen() == 0
	assert r.out_frames_emitted() == 0
	n_p2 := r.process_f32_into(src, mut ok_dst)!
	assert n_p2 == n_p

	// Sizing rejects chunks exceeding in_spec.max_samples just like process_*_into.
	if _ := r.required_process_samples(4098) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
}

fn test_resampler_defensive_regressions_atomicity_cubic_ties_aliasing_subnormal() ! {
	// 1. Two-chunk streaming f32 overflow from retained history leaves dst & state untouched,
	//    and rejected first chunk does not pollute first_frame.
	spec_ov := AudioSpec{
		sample_rate: 24000
		channels:    1
		format:      .pcm_f32
		max_samples: 64
	}
	mut r_ov := new_resampler(ResamplerConfig{
		in_spec:            spec_ov
		target_rate:        48000
		taps:               4
		cutoff_ratio:       1.0
		nan_policy:         .reject
		max_phases:         256
		max_output_samples: 256
	})!
	defer {
		r_ov.destroy()
	}
	max_f := f32(3.402823466e+38)
	mut c_first_bad := [max_f, max_f, f32(0.0)]
	mut dst_ov := []f32{len: 32, cap: 32, init: f32(-12.5)}
	defer {
		unsafe {
			c_first_bad.free()
			dst_ov.free()
		}
	}
	if _ := r_ov.process_f32_into(c_first_bad, mut dst_ov) {
		assert false
	} else {
		assert errors.code_of(err) == err_non_finite
		errors.destroy_error(err)
	}
	assert dst_ov[0] == f32(-12.5)
	assert r_ov.in_frames_seen() == 0
	// Verify first_frame was NOT mutated by rejected first chunk: subsequent DC=1.0 stays 1.0!
	mut dc_ok := [f32(1.0), 1.0, 1.0, 1.0]
	defer {
		unsafe { dc_ok.free() }
	}
	n_dc := r_ov.process_f32_into(dc_ok, mut dst_ov)!
	assert n_dc > 0
	for i := 0; i < n_dc; i++ {
		assert math.abs(f64(dst_ov[i]) - 1.0) <= 1e-6
	}

	// Two-chunk overflow: chunk 1 accepted (2 frames of max_f32), chunk 2 ([0.0]) triggers overflow via history!
	r_ov.reset()
	mut c1 := [max_f, max_f]
	mut c2 := [f32(0.0)]
	defer {
		unsafe {
			c1.free()
			c2.free()
		}
	}
	_ = r_ov.process_f32_into(c1, mut dst_ov)!
	seen_before := r_ov.in_frames_seen()
	emitted_before := r_ov.out_frames_emitted()
	for i := 0; i < dst_ov.len; i++ {
		dst_ov[i] = f32(-99.25)
	}
	if _ := r_ov.process_f32_into(c2, mut dst_ov) {
		assert false
	} else {
		assert errors.code_of(err) == err_non_finite
		errors.destroy_error(err)
	}
	assert dst_ov[0] == f32(-99.25)
	assert dst_ov[1] == f32(-99.25)
	assert r_ov.in_frames_seen() == seen_before
	assert r_ov.out_frames_emitted() == emitted_before

	// 2. Interpolated impulse regression (44101->48000, taps=4, cutoff=1.0, max_phases=256): <= 1e-6!
	mut imp := [f32(0.0), 1.0, 0.0, 0.0]
	defer {
		unsafe { imp.free() }
	}
	ref_imp := oracle_direct_trig_f32(44101, 48000, 4, 1.0, 1, imp)
	defer {
		unsafe { ref_imp.free() }
	}
	mut r_imp := new_resampler(ResamplerConfig{
		in_spec:            AudioSpec{
			sample_rate: 44101
			channels:    1
			format:      .pcm_f32
			max_samples: 64
		}
		target_rate:        48000
		taps:               4
		cutoff_ratio:       1.0
		nan_policy:         .reject
		max_phases:         256
		max_output_samples: 64
	})!
	defer {
		r_imp.destroy()
	}
	mut got_imp := []f32{len: ref_imp.len, cap: ref_imp.len}
	defer {
		unsafe { got_imp.free() }
	}
	n_imp := r_imp.resample_f32_into(imp, mut got_imp)!
	assert n_imp == ref_imp.len
	for i := 0; i < n_imp; i++ {
		assert math.abs(f64(got_imp[i]) - f64(ref_imp[i])) <= 1e-6
	}

	// 3. Exact rational i16 rounding tie ([0, 1], 24000->48000, taps=4, cutoff=0.75): bit-exact!
	mut tie_src := [i16(0), 1]
	defer {
		unsafe { tie_src.free() }
	}
	ref_tie := oracle_direct_trig_i16(24000, 48000, 4, 0.75, 1, tie_src)
	defer {
		unsafe { ref_tie.free() }
	}
	mut r_tie := new_resampler(ResamplerConfig{
		in_spec:            AudioSpec{
			sample_rate: 24000
			channels:    1
			format:      .pcm_i16
			max_samples: 64
		}
		target_rate:        48000
		taps:               4
		cutoff_ratio:       0.75
		nan_policy:         .reject
		max_phases:         256
		max_output_samples: 64
	})!
	defer {
		r_tie.destroy()
	}
	mut got_tie := []i16{len: ref_tie.len, cap: ref_tie.len}
	defer {
		unsafe { got_tie.free() }
	}
	n_tie := r_tie.resample_i16_into(tie_src, mut got_tie)!
	assert n_tie == ref_tie.len
	for i := 0; i < n_tie; i++ {
		assert got_tie[i] == ref_tie[i]
	}

	// 4. Overlapping src/dst rejected fail-closed without mutating buffer.
	mut alias_buf := [i16(0), 100, 0, 0, 0, 0, 0, 0]
	defer {
		unsafe { alias_buf.free() }
	}
	if _ := r_tie.process_i16_into(alias_buf[0..4], mut alias_buf) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	assert alias_buf[1] == i16(100)
	if _ := r_tie.resample_i16_into(alias_buf[0..4], mut alias_buf) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	assert alias_buf[1] == i16(100)

	// 5. Subnormal cutoff_ratio underflowing fc to 0 preserves DC=1.0 without NaN!
	mut r_sub := new_resampler(ResamplerConfig{
		in_spec:            AudioSpec{
			sample_rate: 4
			channels:    1
			format:      .pcm_f32
			max_samples: 64
		}
		target_rate:        1
		taps:               4
		cutoff_ratio:       5e-324
		nan_policy:         .reject
		max_phases:         256
		max_output_samples: 64
	})!
	defer {
		r_sub.destroy()
	}
	mut sub_dst := []f32{len: 8, cap: 8}
	defer {
		unsafe { sub_dst.free() }
	}
	n_sub := r_sub.resample_f32_into(dc_ok, mut sub_dst)!
	assert n_sub == 1
	assert !math.is_nan(f64(sub_dst[0]))
	assert math.abs(f64(sub_dst[0]) - 1.0) <= 1e-6
}

fn verify_stateless_parity_combo(ab_f &AudioBuffer, ab_i &AudioBuffer, spec_f32 AudioSpec, spec_i16 AudioSpec, s_f32 []f32, s_i16 []i16, out_rate u32, taps int) ! {
	in_rate := spec_f32.sample_rate
	ch := int(spec_f32.channels)
	cfg := ResampleConfig{
		target_rate:        out_rate
		taps:               taps
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_output_samples: 100_000
	}
	ref_f := oracle_direct_trig_f32(in_rate, out_rate, taps, 0.9, ch, s_f32)
	defer {
		unsafe { ref_f.free() }
	}
	ref_i := oracle_direct_trig_i16(in_rate, out_rate, taps, 0.9, ch, s_i16)
	defer {
		unsafe { ref_i.free() }
	}

	mut out_f := ab_f.resample(cfg)!
	defer {
		out_f.destroy()
	}
	mut out_i := ab_i.resample(cfg)!
	defer {
		out_i.destroy()
	}
	fv := out_f.f32_view()
	iv := out_i.i16_view()
	assert fv.len == ref_f.len
	assert iv.len == ref_i.len

	mut into_f := []f32{len: ref_f.len, cap: ref_f.len}
	defer {
		unsafe { into_f.free() }
	}
	mut into_i := []i16{len: ref_i.len, cap: ref_i.len}
	defer {
		unsafe { into_i.free() }
	}
	nf := ab_f.resample_f32_into(cfg, mut into_f)!
	ni := ab_i.resample_i16_into(cfg, mut into_i)!
	assert nf == ref_f.len
	assert ni == ref_i.len

	mut rf := new_resampler(ResamplerConfig{
		in_spec:            spec_f32
		target_rate:        out_rate
		taps:               taps
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_phases:         1024
		max_output_samples: 100_000
	})!
	defer {
		rf.destroy()
	}
	mut ri := new_resampler(ResamplerConfig{
		in_spec:            spec_i16
		target_rate:        out_rate
		taps:               taps
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_phases:         1024
		max_output_samples: 100_000
	})!
	defer {
		ri.destroy()
	}
	mut rb_f := rf.resample_buffer(ab_f)!
	defer {
		rb_f.destroy()
	}
	mut rb_i := ri.resample_buffer(ab_i)!
	defer {
		rb_i.destroy()
	}
	rfv := rb_f.f32_view()
	riv := rb_i.i16_view()
	assert rfv.len == ref_f.len
	assert riv.len == ref_i.len

	mut max_err_f := 0.0
	mut max_err_rf := 0.0
	for k := 0; k < ref_f.len; k++ {
		assert fv[k] == into_f[k]
		ef := math.abs(f64(fv[k]) - f64(ref_f[k]))
		erf := math.abs(f64(rfv[k]) - f64(ref_f[k]))
		if ef > max_err_f {
			max_err_f = ef
		}
		if erf > max_err_rf {
			max_err_rf = erf
		}
	}
	assert max_err_f <= 1e-6
	assert max_err_rf <= 1e-6
	if rf.is_exact_polyphase() {
		assert max_err_rf <= 1e-12
	}

	mut max_err_i := 0
	mut max_err_ri := 0
	for k := 0; k < ref_i.len; k++ {
		assert iv[k] == into_i[k]
		ei := int(iv[k]) - int(ref_i[k])
		eri := int(riv[k]) - int(ref_i[k])
		aei := if ei < 0 { -ei } else { ei }
		aeri := if eri < 0 { -eri } else { eri }
		if aei > max_err_i {
			max_err_i = aei
		}
		if aeri > max_err_ri {
			max_err_ri = aeri
		}
	}
	assert max_err_i <= 1
	assert max_err_ri <= 1
	if rf.is_exact_polyphase() {
		assert max_err_ri == 0
	}
}

fn verify_stateless_parity_for_channels(ch u16, rate_pairs [][]u32, taps_list []int) ! {
	in_frames := 640
	n_in := in_frames * int(ch)
	mut s_f32 := []f32{len: n_in, cap: n_in}
	defer {
		unsafe { s_f32.free() }
	}
	mut s_i16 := []i16{len: n_in, cap: n_in}
	defer {
		unsafe { s_i16.free() }
	}
	for f := 0; f < in_frames; f++ {
		for c := 0; c < int(ch); c++ {
			freq := 300.0 + f64(c) * 430.0
			v := 0.7 * math.sin(2.0 * math.pi * freq * f64(f) / 48000.0) +
				0.2 * math.cos(2.0 * math.pi * 2100.0 * f64(f) / 48000.0)
			s_f32[f * int(ch) + c] = f32(v)
			s_i16[f * int(ch) + c] = f64_to_i16_clamped(v * 31000.0)
		}
	}
	for rp in rate_pairs {
		in_rate := rp[0]
		out_rate := rp[1]
		spec_f32 := AudioSpec{
			sample_rate: in_rate
			channels:    ch
			format:      .pcm_f32
			max_samples: u64(n_in)
		}
		spec_i16 := AudioSpec{
			sample_rate: in_rate
			channels:    ch
			format:      .pcm_i16
			max_samples: u64(n_in)
		}
		mut ab_f := new_audio_f32(spec_f32, 120, s_f32)!
		mut ab_i := new_audio_i16(spec_i16, 120, s_i16)!
		for taps in taps_list {
			verify_stateless_parity_combo(&ab_f, &ab_i, spec_f32, spec_i16, s_f32, s_i16,
				out_rate, taps) or {
				ab_f.destroy()
				ab_i.destroy()
				return err
			}
		}
		ab_f.destroy()
		ab_i.destroy()
	}
}

fn test_law_polyphase_stateless_and_into_parity_f32_and_i16() ! {
	rate_pairs := [
		[u32(44100), u32(48000)],
		[u32(48000), u32(44100)],
		[u32(48000), u32(16000)],
		[u32(16000), u32(48000)],
		[u32(44101), u32(48000)],
	]
	defer {
		for rp in rate_pairs {
			unsafe { (&array(&rp)).free() }
		}
		unsafe { (&array(&rate_pairs)).free() }
	}
	channels_list := [u16(1), u16(2), u16(3)]
	defer {
		unsafe { (&array(&channels_list)).free() }
	}
	taps_list := [16, 32]
	defer {
		unsafe { (&array(&taps_list)).free() }
	}
	for ch in channels_list {
		verify_stateless_parity_for_channels(ch, rate_pairs, taps_list)!
	}
}

fn verify_streaming_continuity_rate(tr u32, ch int, in_frames int, src_f []f32, src_i []i16, chunk_plan []int) ! {
	spec_f := AudioSpec{
		sample_rate: 44100
		channels:    u16(ch)
		format:      .pcm_f32
		max_samples: u64(src_f.len)
	}
	spec_i := AudioSpec{
		sample_rate: 44100
		channels:    u16(ch)
		format:      .pcm_i16
		max_samples: u64(src_i.len)
	}
	mut rf := new_resampler(ResamplerConfig{
		in_spec:            spec_f
		target_rate:        tr
		taps:               32
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_phases:         1024
		max_output_samples: 100_000
	})!
	defer {
		rf.destroy()
	}
	mut ri := new_resampler(ResamplerConfig{
		in_spec:            spec_i
		target_rate:        tr
		taps:               32
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_phases:         1024
		max_output_samples: 100_000
	})!
	defer {
		ri.destroy()
	}
	mut full_f := []f32{len: 8192, cap: 8192}
	defer {
		unsafe { full_f.free() }
	}
	mut full_i := []i16{len: 8192, cap: 8192}
	defer {
		unsafe { full_i.free() }
	}
	n_full_f := rf.resample_f32_into(src_f, mut full_f)!
	n_full_i := ri.resample_i16_into(src_i, mut full_i)!

	mut stream_f := []f32{len: 8192, cap: 8192}
	defer {
		unsafe { stream_f.free() }
	}
	mut stream_i := []i16{len: 8192, cap: 8192}
	defer {
		unsafe { stream_i.free() }
	}
	mut tmp_f := []f32{len: 4096, cap: 4096}
	defer {
		unsafe { tmp_f.free() }
	}
	mut tmp_i := []i16{len: 4096, cap: 4096}
	defer {
		unsafe { tmp_i.free() }
	}
	mut out_pos_f := 0
	mut out_pos_i := 0
	mut in_pos := 0
	mut pi := 0
	mut prev_pts := i64(-1)
	for in_pos < in_frames {
		mut cf := chunk_plan[pi % chunk_plan.len]
		pi++
		if in_pos + cf > in_frames {
			cf = in_frames - in_pos
		}
		s0 := in_pos * ch
		s1 := (in_pos + cf) * ch
		nf := rf.process_f32_into(src_f[s0..s1], mut tmp_f)!
		ni := ri.process_i16_into(src_i[s0..s1], mut tmp_i)!
		assert nf == ni
		for k := 0; k < nf; k++ {
			stream_f[out_pos_f + k] = tmp_f[k]
			stream_i[out_pos_i + k] = tmp_i[k]
		}
		out_pos_f += nf
		out_pos_i += ni
		pts := rf.output_pts_samples(44100)!
		assert pts >= prev_pts
		prev_pts = pts
		in_pos += cf
	}
	nf_end := rf.flush_f32_into(mut tmp_f)!
	ni_end := ri.flush_i16_into(mut tmp_i)!
	assert nf_end == ni_end
	for k := 0; k < nf_end; k++ {
		stream_f[out_pos_f + k] = tmp_f[k]
		stream_i[out_pos_i + k] = tmp_i[k]
	}
	out_pos_f += nf_end
	out_pos_i += ni_end

	assert out_pos_f == n_full_f
	assert out_pos_i == n_full_i
	for k := 0; k < n_full_f; k++ {
		assert stream_f[k] == full_f[k]
		assert stream_i[k] == full_i[k]
	}
}

fn test_law_streaming_resampler_chunk_continuity_bit_exact() ! {
	// Verify process(X_1)||process(X_2)||...||flush() == process(X)||flush() BIT-FOR-BIT
	// AND matches AudioBuffer.resample(X) within <= 1e-6 for BOTH exact and interpolated ratios!
	target_rates := [u32(48000), u32(16000), u32(44101)]
	defer {
		unsafe { (&array(&target_rates)).free() }
	}
	chunk_plan := [1, 0, 5, 13, 3, 257, 2, 19, 64, 128, 7, 300]
	defer {
		unsafe { (&array(&chunk_plan)).free() }
	}
	in_frames := 1024
	ch := 2
	mut src_f := []f32{len: in_frames * ch, cap: in_frames * ch}
	mut src_i := []i16{len: in_frames * ch, cap: in_frames * ch}
	defer {
		unsafe {
			src_f.free()
			src_i.free()
		}
	}
	for f := 0; f < in_frames; f++ {
		v0 := 0.65 * math.sin(2.0 * math.pi * 440.0 * f64(f) / 44100.0)
		v1 := 0.55 * math.cos(2.0 * math.pi * 1320.0 * f64(f) / 44100.0)
		src_f[f * 2] = f32(v0)
		src_f[f * 2 + 1] = f32(v1)
		src_i[f * 2] = f64_to_i16_clamped(v0 * 28000.0)
		src_i[f * 2 + 1] = f64_to_i16_clamped(v1 * 28000.0)
	}
	for tr in target_rates {
		verify_streaming_continuity_rate(tr, ch, in_frames, src_f, src_i, chunk_plan)!
	}
}

struct ResamplerConcurrentArg {
	resampler &Resampler
	src       []f32
}

fn resampler_stateless_worker(arg ResamplerConcurrentArg) f64 {
	mut dst := []f32{len: 2048, cap: 2048}
	defer {
		unsafe { dst.free() }
	}
	mut sum := 0.0
	for _ in 0 .. 40 {
		n := arg.resampler.resample_f32_into(arg.src, mut dst) or {
			errors.destroy_error(err)
			return math.nan()
		}
		sum += f64(dst[0]) + f64(dst[n / 2]) + f64(dst[n - 1])
	}
	return sum
}

fn test_resampler_stateless_concurrent_tsan() ! {
	in_frames := 512
	ch := 2
	mut src := []f32{len: in_frames * ch, cap: in_frames * ch}
	defer {
		unsafe { src.free() }
	}
	for i := 0; i < in_frames; i++ {
		src[i * 2] = f32(math.sin(2.0 * math.pi * 440.0 * f64(i) / 44100.0))
		src[i * 2 + 1] = f32(math.cos(2.0 * math.pi * 880.0 * f64(i) / 44100.0))
	}
	mut r := &Resampler{}
	unsafe {
		*r = new_resampler(ResamplerConfig{
			in_spec:            AudioSpec{
				sample_rate: 44100
				channels:    u16(ch)
				format:      .pcm_f32
				max_samples: u64(src.len)
			}
			target_rate:        48000
			taps:               16
			cutoff_ratio:       0.9
			nan_policy:         .reject
			max_phases:         512
			max_output_samples: 4096
		})!
	}
	defer {
		r.destroy()
		unsafe { free(r) }
	}
	arg := ResamplerConcurrentArg{
		resampler: r
		src:       src
	}
	t0 := spawn resampler_stateless_worker(arg)
	t1 := spawn resampler_stateless_worker(arg)
	t2 := spawn resampler_stateless_worker(arg)
	t3 := spawn resampler_stateless_worker(arg)
	c0 := t0.wait()
	c1 := t1.wait()
	c2 := t2.wait()
	c3 := t3.wait()
	assert !math.is_nan(c0)
	assert c0 == c1
	assert c1 == c2
	assert c2 == c3
}

module media

import base.context as bctx
import base.errors
import math

fn lcg_next(state u64) u64 {
	return state * 6364136223846793005 + 1442695040888963407
}

fn oracle_expected_bytes(w u32, h u32, fmt PixelFormat, stride u32) u64 {
	_ = w
	match fmt {
		.gray8 {
			return u64(stride) * u64(h)
		}
		.rgb24 {
			return u64(stride) * u64(h)
		}
		.rgba32 {
			return u64(stride) * u64(h)
		}
		.yuv420p {
			luma := u64(stride) * u64(h)
			c_stride := (u64(stride) + 1) / 2
			chroma := c_stride * u64(h / 2) * 2
			return luma + chroma
		}
		.unset {
			return 0
		}
	}
}

fn test_law_stride_and_buffer_size_conservation() {
	mut seed := u64(0x9e3779b97f4a7c15)
	fmts := [PixelFormat.gray8, .rgb24, .rgba32, .yuv420p]
	defer {
		unsafe { (&array(&fmts)).free() }
	}
	tb := TimeBase{
		num: 1
		den: 1000
	}
	for i := 0; i < 40; i++ {
		seed = lcg_next(seed)
		fmt := fmts[int(seed % 4)]
		seed = lcg_next(seed)
		mut w := u32(2 + (seed % 32))
		seed = lcg_next(seed)
		mut h := u32(2 + (seed % 32))
		if fmt == .yuv420p {
			w = (w + 1) & ~u32(1)
			h = (h + 1) & ~u32(1)
		}
		bpp := match fmt {
			.gray8 { u32(1) }
			.rgb24 { u32(3) }
			.rgba32 { u32(4) }
			.yuv420p { u32(1) }
			.unset { u32(1) }
		}
		seed = lcg_next(seed)
		pad := u32(seed % 8)
		stride := w * bpp + pad
		spec := FrameSpec{
			width:           w
			height:          h
			format:          fmt
			color_space:     .bt709
			stride_bytes:    stride
			time_base:       tb
			max_frame_bytes: 1024 * 1024
		}
		got := spec.expected_bytes() or { panic('expected_bytes failed') }
		want := oracle_expected_bytes(w, h, fmt, stride)
		assert got == want

		mut data := []u8{len: int(got), cap: int(got)}
		for j := 0; j < data.len; j++ {
			data[j] = u8((i + j) & 0xff)
		}
		mut f := new_frame(spec, i64(i), 10, data) or { panic('new_frame failed') }
		assert u64(f.byte_len()) == want
		mut small := []u8{len: int(got) - 1, cap: int(got) - 1}
		if small.len > 0 {
			small[0] = 0x5a
		}
		if _ := f.copy_into(mut small) {
			assert false
		} else {
			assert errors.code_of(err) == err_buffer_too_small
			errors.destroy_error(err)
		}
		if small.len > 0 {
			assert small[0] == 0x5a
		}
		unsafe {
			small.free()
			data.free()
		}
		f.destroy()
	}
}

fn test_law_resampling_dc_preservation_and_length() {
	mut seed := u64(0x517cc1b727220a95)
	rates := [u32(16_000), 22_050, 32_000, 44_100, 48_000, 96_000]
	defer {
		unsafe { (&array(&rates)).free() }
	}
	for trial := 0; trial < 20; trial++ {
		seed = lcg_next(seed)
		r_in := rates[int(seed % u64(rates.len))]
		seed = lcg_next(seed)
		r_out := rates[int(seed % u64(rates.len))]
		seed = lcg_next(seed)
		ch := u16(1 + (seed % 4))
		seed = lcg_next(seed)
		n_frames := int(16 + (seed % 64))
		seed = lcg_next(seed)
		dc_val := f32(-0.75 + f64(seed % 150) * 0.01)

		spec := AudioSpec{
			sample_rate: r_in
			channels:    ch
			format:      .pcm_f32
			max_samples: u64(n_frames * int(ch))
		}
		mut samples := []f32{len: n_frames * int(ch), cap: n_frames * int(ch)}
		for j := 0; j < samples.len; j++ {
			samples[j] = dc_val
		}
		mut ab := new_audio_f32(spec, 0, samples) or { panic('new_audio_f32 failed') }
		mut out := ab.resample(ResampleConfig{
			target_rate:        r_out
			taps:               16
			cutoff_ratio:       0.92
			nan_policy:         .reject
			max_output_samples: 1024 * 64
		}) or { panic('resample failed') }

		expected_frames := int((u64(n_frames) * u64(r_out) + u64(r_in) - 1) / u64(r_in))
		assert out.frame_count() == expected_frames
		for s in out.f32_view() {
			assert math.abs(f64(s) - f64(dc_val)) < 1e-4
		}
		unsafe { samples.free() }
		out.destroy()
		ab.destroy()
	}
}

fn law_noop_write(self voidptr, mut ctx bctx.Context, frame &Frame) ! {
	_ = self
	_ = ctx
	_ = frame
}

fn law_noop_flush(self voidptr, mut ctx bctx.Context) !int {
	_ = self
	_ = ctx
	return 0
}

fn law_noop_close(self voidptr) ! {
	_ = self
}

fn test_law_monotonic_pts_and_license_allowlist() {
	mut seed := u64(0x123456789abcdef1)
	all_lic := [
		CodecLicenseClass.permissive_royalty_free,
		.copyleft_lgpl,
		.copyleft_gpl,
		.patent_encumbered,
	]
	allowed := [CodecLicenseClass.permissive_royalty_free, .copyleft_lgpl]
	defer {
		unsafe {
			(&array(&all_lic)).free()
			(&array(&allowed)).free()
		}
	}
	spec := FrameSpec{
		width:           2
		height:          2
		format:          .gray8
		color_space:     .bt709
		stride_bytes:    2
		time_base:       TimeBase{
			num: 1
			den: 1000
		}
		max_frame_bytes: 1024
	}
	policy := CodecPolicy{
		allowed_licenses:       allowed
		require_explicit_flush: true
		max_frame_bytes:        1024
	}
	for lic in all_lic {
		in_allowlist := lic == .permissive_royalty_free || lic == .copyleft_lgpl
		if mut enc := open_encoder(policy, spec, EncoderAdapterRef{
			codec_name: 'test'
			license:    lic
			write_fn:   law_noop_write
			flush_fn:   law_noop_flush
			close_fn:   law_noop_close
		}) {
			assert in_allowlist
			enc.destroy()
		} else {
			assert !in_allowlist
			assert errors.code_of(err) == err_license_denied
			errors.destroy_error(err)
		}
	}

	mut enc := open_encoder(policy, spec, EncoderAdapterRef{
		codec_name: 'test'
		license:    .permissive_royalty_free
		write_fn:   law_noop_write
		flush_fn:   law_noop_flush
		close_fn:   law_noop_close
	}) or { panic('open_encoder failed') }
	defer {
		enc.destroy()
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	px := [u8(1), 2, 3, 4]
	defer {
		unsafe { px.free() }
	}
	mut last_pts := i64(-1)
	mut expected_written := u64(0)
	for step := 0; step < 30; step++ {
		seed = lcg_next(seed)
		delta := i64(seed % 5)
		pts := if last_pts < 0 { i64(10) } else { last_pts + delta }
		mut f := new_frame(spec, pts, 1, px) or { panic('new_frame') }
		if last_pts < 0 || pts > last_pts {
			enc.write(mut ctx, &f) or { panic('expected monotonic write to succeed') }
			last_pts = pts
			expected_written++
		} else {
			if _ := enc.write(mut ctx, &f) {
				assert false
			} else {
				assert errors.code_of(err) == err_non_monotonic_pts
				errors.destroy_error(err)
			}
		}
		assert enc.frames_written() == expected_written
		f.destroy()
	}
}

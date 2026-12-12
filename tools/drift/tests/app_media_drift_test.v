module main

import app.media
import base.context as bctx
import base.errors
import drift_v
import math
import x.json2

fn media_noop_write(self voidptr, mut ctx bctx.Context, frame &media.Frame) ! {
	_ = self
	_ = ctx
	_ = frame
}

fn media_noop_flush(self voidptr, mut ctx bctx.Context) !int {
	_ = self
	_ = ctx
	return 0
}

fn media_noop_close(self voidptr) ! {
	_ = self
}

fn run_media_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut status := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	observed_writes := []string{}

	tb := media.TimeBase{
		num: 1
		den: 1000
	}

	match op {
		'media_unset_format' {
			if _ := (media.FrameSpec{
				width:           4
				height:          4
				format:          .unset
				color_space:     .bt709
				stride_bytes:    16
				time_base:       tb
				max_frame_bytes: 1024
			}).expected_bytes() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'media_bad_stride' {
			if _ := (media.FrameSpec{
				width:           4
				height:          4
				format:          .rgba32
				color_space:     .bt709
				stride_bytes:    12
				time_base:       tb
				max_frame_bytes: 1024
			}).expected_bytes() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'media_odd_yuv420p' {
			if _ := (media.FrameSpec{
				width:           5
				height:          4
				format:          .yuv420p
				color_space:     .bt709
				stride_bytes:    5
				time_base:       tb
				max_frame_bytes: 1024
			}).expected_bytes() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'media_copy_into_small_dst' {
			spec := media.FrameSpec{
				width:           2
				height:          2
				format:          .rgba32
				color_space:     .linear_srgb
				stride_bytes:    8
				time_base:       tb
				max_frame_bytes: 1024
			}
			px := [u8(1), 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
			defer {
				unsafe { px.free() }
			}
			mut f := media.new_frame(spec, 0, 10, px)!
			defer {
				f.destroy()
			}
			mut dst := [u8(0x55), 0x66]
			defer {
				unsafe { dst.free() }
			}
			if _ := f.copy_into(mut dst) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = dst[0] == 0x55 && dst[1] == 0x66
		}
		'media_resample_dc' {
			aspec := media.AudioSpec{
				sample_rate: 48_000
				channels:    2
				format:      .pcm_f32
				max_samples: 4096
			}
			mut samples := []f32{len: 128, cap: 128}
			defer {
				unsafe { samples.free() }
			}
			for i := 0; i < 128; i++ {
				samples[i] = 0.25
			}
			mut ab := media.new_audio_f32(aspec, 0, samples)!
			defer {
				ab.destroy()
			}
			mut res := ab.resample(media.ResampleConfig{
				target_rate:        72_000
				taps:               16
				cutoff_ratio:       0.95
				nan_policy:         .reject
				max_output_samples: 4096
			})!
			defer {
				res.destroy()
			}
			int_out = i64(res.frame_count())
			mut dc_ok := true
			for s in res.f32_view() {
				dc_ok = !math.is_nan(f64(s)) && !math.is_inf(f64(s), 0)
					&& math.abs(f64(s) - 0.25) < 1e-4
				if !dc_ok {
					break
				}
			}
			bool_out = dc_ok
		}
		'media_resample_nan' {
			aspec := media.AudioSpec{
				sample_rate: 48_000
				channels:    1
				format:      .pcm_f32
				max_samples: 64
			}
			mut samples := [f32(0.1), f32(math.nan())]
			defer {
				unsafe { samples.free() }
			}
			mut ab := media.new_audio_f32(aspec, 0, samples)!
			defer {
				ab.destroy()
			}
			if _ := ab.resample(media.ResampleConfig{
				target_rate:        44_100
				taps:               8
				cutoff_ratio:       0.9
				nan_policy:         .reject
				max_output_samples: 64
			}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'media_license_denied' {
			spec := media.FrameSpec{
				width:           2
				height:          2
				format:          .gray8
				color_space:     .bt709
				stride_bytes:    2
				time_base:       tb
				max_frame_bytes: 1024
			}
			allowed := [media.CodecLicenseClass.permissive_royalty_free]
			defer {
				unsafe { (&array(&allowed)).free() }
			}
			policy := media.CodecPolicy{
				allowed_licenses:       allowed
				require_explicit_flush: true
				max_frame_bytes:        1024
			}
			if _ := media.open_encoder(policy, spec, media.EncoderAdapterRef{
				codec_name: 'patented'
				license:    .patent_encumbered
				write_fn:   media_noop_write
				flush_fn:   media_noop_flush
				close_fn:   media_noop_close
			}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'media_non_monotonic_pts' {
			spec := media.FrameSpec{
				width:           2
				height:          2
				format:          .gray8
				color_space:     .bt709
				stride_bytes:    2
				time_base:       tb
				max_frame_bytes: 1024
			}
			allowed := [media.CodecLicenseClass.permissive_royalty_free]
			defer {
				unsafe { (&array(&allowed)).free() }
			}
			policy := media.CodecPolicy{
				allowed_licenses:       allowed
				require_explicit_flush: false
				max_frame_bytes:        1024
			}
			mut enc := media.open_encoder(policy, spec, media.EncoderAdapterRef{
				codec_name: 'raw'
				license:    .permissive_royalty_free
				write_fn:   media_noop_write
				flush_fn:   media_noop_flush
				close_fn:   media_noop_close
			})!
			defer {
				enc.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			px := [u8(1), 2, 3, 4]
			defer {
				unsafe { px.free() }
			}
			mut f1 := media.new_frame(spec, 10, 1, px)!
			defer {
				f1.destroy()
			}
			mut f2 := media.new_frame(spec, 20, 1, px)!
			defer {
				f2.destroy()
			}
			mut f_bad := media.new_frame(spec, 20, 1, px)!
			defer {
				f_bad.destroy()
			}
			enc.write(mut bctx_val, &f1)!
			enc.write(mut bctx_val, &f2)!
			if _ := enc.write(mut bctx_val, &f_bad) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(enc.frames_written())
		}
		'media_explicit_flush_lifecycle' {
			spec := media.FrameSpec{
				width:           2
				height:          2
				format:          .gray8
				color_space:     .bt709
				stride_bytes:    2
				time_base:       tb
				max_frame_bytes: 1024
			}
			allowed := [media.CodecLicenseClass.permissive_royalty_free]
			defer {
				unsafe { (&array(&allowed)).free() }
			}
			policy := media.CodecPolicy{
				allowed_licenses:       allowed
				require_explicit_flush: true
				max_frame_bytes:        1024
			}
			mut codec := media.new_raw_codec(4)!
			defer {
				codec.destroy()
			}
			mut enc := media.open_encoder(policy, spec, codec.encoder_adapter())!
			defer {
				enc.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			px := [u8(1), 2, 3, 4]
			defer {
				unsafe { px.free() }
			}
			mut f1 := media.new_frame(spec, 10, 1, px)!
			defer {
				f1.destroy()
			}
			enc.write(mut bctx_val, &f1)!
			mut pre_code := 0
			if _ := enc.close() {
				pre_code = 0
			} else {
				pre_code = errors.code_of(err)
				errors.destroy_error(err)
			}
			_ = enc.flush(mut bctx_val)!
			enc.close()!
			status = '${pre_code}->flushed->closed'
			bool_out = enc.is_valid()
		}
		'media_raw_roundtrip' {
			spec := media.FrameSpec{
				width:           2
				height:          2
				format:          .gray8
				color_space:     .bt709
				stride_bytes:    2
				time_base:       tb
				max_frame_bytes: 1024
			}
			allowed := [media.CodecLicenseClass.permissive_royalty_free]
			defer {
				unsafe { (&array(&allowed)).free() }
			}
			policy := media.CodecPolicy{
				allowed_licenses:       allowed
				require_explicit_flush: true
				max_frame_bytes:        1024
			}
			mut codec := media.new_raw_codec(4)!
			defer {
				codec.destroy()
			}
			mut enc := media.open_encoder(policy, spec, codec.encoder_adapter())!
			defer {
				enc.destroy()
			}
			mut dec := media.open_decoder(policy, codec.decoder_adapter())!
			defer {
				dec.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			px := [u8(9), 8, 7, 6]
			defer {
				unsafe { px.free() }
			}
			mut f := media.new_frame(spec, 30, 10, px)!
			defer {
				f.destroy()
			}
			enc.write(mut bctx_val, &f)!
			mut out_f, got := dec.next(mut bctx_val)!
			defer {
				out_f.destroy()
			}
			int_out = out_f.pts
			v := out_f.data_view()
			bool_out = got && v.len == 4 && v[0] == 9 && v[1] == 8 && v[2] == 7 && v[3] == 6
		}
		'media_pipe_drop_oldest' {
			spec := media.FrameSpec{
				width:           2
				height:          2
				format:          .gray8
				color_space:     .bt709
				stride_bytes:    2
				time_base:       tb
				max_frame_bytes: 1024
			}
			mut pipe := media.new_frame_pipe(media.PipelineConfig{
				capacity:     2
				backpressure: .drop_oldest
			})!
			defer {
				pipe.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			px := [u8(1), 2, 3, 4]
			defer {
				unsafe { px.free() }
			}
			mut f1 := media.new_frame(spec, 10, 1, px)!
			defer {
				f1.destroy()
			}
			mut f2 := media.new_frame(spec, 20, 1, px)!
			defer {
				f2.destroy()
			}
			mut f3 := media.new_frame(spec, 30, 1, px)!
			defer {
				f3.destroy()
			}
			_ = pipe.send(mut bctx_val, mut f1)!
			_ = pipe.send(mut bctx_val, mut f2)!
			_ = pipe.send(mut bctx_val, mut f3)!
			mut r1, _ := pipe.recv(mut bctx_val)!
			defer {
				r1.destroy()
			}
			mut r2, _ := pipe.recv(mut bctx_val)!
			defer {
				r2.destroy()
			}
			int_out = r1.pts
			int_sec = r2.pts
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['status'] = json2.Any(status)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if status != '' {
				status.free()
			}
			if text_out != '' {
				text_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_app_media_contract() ! {
	cases := [
		'unset-pixel-format-fails-closed',
		'undersized-stride-fails-closed',
		'odd-yuv420p-dimensions-rejected',
		'frame-copy-into-error-atomic-on-small-dst',
		'audio-polyphase-resample-preserves-dc-and-frame-count',
		'audio-resample-rejects-nan-under-reject-policy',
		'codec-policy-denies-unlisted-patent-encumbered-license',
		'encoder-rejects-non-monotonic-pts-atomically',
		'close-before-explicit-flush-rejected-then-succeeds-after-flush',
		'raw-codec-roundtrip-preserves-frame-bytes-and-pts',
		'frame-pipe-drop-oldest-evicts-cleanly-and-delivers-newest',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'app-media'
		test:     'tools.drift.tests.app_media_drift_test#test_app_media_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_media_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}

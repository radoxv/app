module media

import base.context as bctx
import base.errors
import math
import sync
import time

fn make_rgba_spec(w u32, h u32) FrameSpec {
	return FrameSpec{
		width:           w
		height:          h
		format:          .rgba32
		color_space:     .linear_srgb
		stride_bytes:    w * 4
		time_base:       TimeBase{
			num: 1
			den: 1000
		}
		max_frame_bytes: 1024 * 1024
	}
}

fn test_timebase_and_frame_spec_validation() {
	if _ := (TimeBase{}).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	tb := TimeBase{
		num: 1
		den: 90_000
	}
	ns := tb.pts_to_ns(90_000) or { panic('unexpected error') }
	assert ns == 1_000_000_000

	if _ := tb.pts_to_ns(-1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	if _ := (FrameSpec{
		width:           4
		height:          4
		format:          .unset
		color_space:     .bt709
		stride_bytes:    16
		time_base:       tb
		max_frame_bytes: 1024
	}).expected_bytes() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_format
		errors.destroy_error(err)
	}

	if _ := (FrameSpec{
		width:           4
		height:          4
		format:          .rgba32
		color_space:     .bt709
		stride_bytes:    12
		time_base:       tb
		max_frame_bytes: 1024
	}).expected_bytes() {
		assert false
	} else {
		assert errors.code_of(err) == err_stride_invalid
		errors.destroy_error(err)
	}

	if _ := (FrameSpec{
		width:           5
		height:          4
		format:          .yuv420p
		color_space:     .bt709
		stride_bytes:    5
		time_base:       tb
		max_frame_bytes: 1024
	}).expected_bytes() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_format
		errors.destroy_error(err)
	}

	yuv_bytes := (FrameSpec{
		width:           4
		height:          4
		format:          .yuv420p
		color_space:     .bt709
		stride_bytes:    4
		time_base:       tb
		max_frame_bytes: 1024
	}).expected_bytes() or { panic('unexpected yuv420p error') }
	assert yuv_bytes == 24
}

fn test_frame_copy_into_clone_and_destroy() {
	spec := make_rgba_spec(2, 2)
	src := [u8(1), 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
	defer {
		unsafe { src.free() }
	}
	mut f := new_frame(spec, 10, 33, src) or { panic('new_frame failed') }
	defer {
		f.destroy()
	}
	assert f.is_valid()
	assert f.byte_len() == 16
	assert f.data_view()[0] == 1
	assert f.data_view()[15] == 16

	mut small_dst := [u8(0xaa), 0xbb, 0xcc]
	defer {
		unsafe { small_dst.free() }
	}
	if _ := f.copy_into(mut small_dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_buffer_too_small
		errors.destroy_error(err)
	}
	assert small_dst[0] == 0xaa && small_dst[1] == 0xbb && small_dst[2] == 0xcc

	mut ok_dst := []u8{len: 16, cap: 16}
	defer {
		unsafe { ok_dst.free() }
	}
	copied := f.copy_into(mut ok_dst) or { panic('copy_into failed') }
	assert copied == 16
	assert ok_dst[0] == 1 && ok_dst[15] == 16

	mut cloned := f.clone() or { panic('clone failed') }
	assert cloned.is_valid()
	assert cloned.byte_len() == 16
	cloned.destroy()
	cloned.destroy() // idempotent
	assert !cloned.is_valid()
}

fn test_audio_buffer_and_resample() {
	aspec := AudioSpec{
		sample_rate: 48_000
		channels:    2
		format:      .pcm_f32
		max_samples: 4096
	}
	mut dc := []f32{len: 128, cap: 128}
	defer {
		unsafe { dc.free() }
	}
	for i := 0; i < 128; i++ {
		dc[i] = 0.5
	}
	mut ab := new_audio_f32(aspec, 0, dc) or { panic('new_audio_f32 failed') }
	defer {
		ab.destroy()
	}
	assert ab.frame_count() == 64

	mut res := ab.resample(ResampleConfig{
		target_rate:        72_000
		taps:               16
		cutoff_ratio:       0.95
		nan_policy:         .reject
		max_output_samples: 4096
	}) or { panic('resample failed') }
	defer {
		res.destroy()
	}
	assert res.frame_count() == 96
	view := res.f32_view()
	for s in view {
		assert math.abs(f64(s) - 0.5) < 1e-4
	}

	// NaN rejection
	mut nan_samples := [f32(0.0), f32(math.nan())]
	defer {
		unsafe { nan_samples.free() }
	}
	mut nan_buf := new_audio_f32(aspec, 0, nan_samples) or { panic('new_audio_f32 nan failed') }
	defer {
		nan_buf.destroy()
	}
	if _ := nan_buf.resample(ResampleConfig{
		target_rate:        48_000
		taps:               8
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_output_samples: 1024
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_non_finite
		errors.destroy_error(err)
	}

	// i16 DC preservation
	ispec := AudioSpec{
		sample_rate: 44_100
		channels:    1
		format:      .pcm_i16
		max_samples: 1024
	}
	mut idata := []i16{len: 64, cap: 64}
	defer {
		unsafe { idata.free() }
	}
	for i := 0; i < 64; i++ {
		idata[i] = 1000
	}
	mut ibuf := new_audio_i16(ispec, 0, idata) or { panic('new_audio_i16 failed') }
	defer {
		ibuf.destroy()
	}
	mut ires := ibuf.resample(ResampleConfig{
		target_rate:        22_050
		taps:               12
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_output_samples: 1024
	}) or { panic('i16 resample failed') }
	defer {
		ires.destroy()
	}
	assert ires.frame_count() == 32
	for s in ires.i16_view() {
		assert s == 1000
	}
}

fn dummy_write(self voidptr, mut ctx bctx.Context, frame &Frame) ! {
	_ = self
	_ = ctx
	_ = frame
}

fn dummy_next(self voidptr, mut ctx bctx.Context, mut out Frame) !bool {
	_ = self
	_ = ctx
	_ = out
	return false
}

fn dummy_flush(self voidptr, mut ctx bctx.Context) !int {
	_ = self
	_ = ctx
	return 0
}

fn dummy_close(self voidptr) ! {
	_ = self
}

fn test_codec_policy_pts_and_explicit_flush() {
	spec := make_rgba_spec(2, 2)
	allowed := [CodecLicenseClass.permissive_royalty_free]
	defer {
		unsafe { (&array(&allowed)).free() }
	}
	policy := CodecPolicy{
		allowed_licenses:       allowed
		require_explicit_flush: true
		max_frame_bytes:        1024
	}

	// Patent-encumbered adapter denied
	if _ := open_encoder(policy, spec, EncoderAdapterRef{
		codec_name: 'h264-patented'
		license:    .patent_encumbered
		write_fn:   dummy_write
		flush_fn:   dummy_flush
		close_fn:   dummy_close
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_license_denied
		errors.destroy_error(err)
	}

	mut codec := new_raw_codec(8) or { panic('new_raw_codec failed') }
	defer {
		codec.destroy()
	}
	mut enc := open_encoder(policy, spec, codec.encoder_adapter()) or { panic('open_encoder failed') }
	defer {
		enc.destroy()
	}
	mut dec := open_decoder(policy, codec.decoder_adapter()) or { panic('open_decoder failed') }
	defer {
		dec.destroy()
	}
	assert !dec.has_builtin_ffmpeg()

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}

	px := [u8(10), 20, 30, 40, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
	defer {
		unsafe { px.free() }
	}
	mut f1 := new_frame(spec, 10, 10, px) or { panic('f1 failed') }
	defer {
		f1.destroy()
	}
	mut f2 := new_frame(spec, 20, 10, px) or { panic('f2 failed') }
	defer {
		f2.destroy()
	}
	mut f_bad := new_frame(spec, 20, 10, px) or { panic('f_bad failed') }
	defer {
		f_bad.destroy()
	}
	enc.write(mut ctx, &f1) or { panic('write f1 failed') }
	enc.write(mut ctx, &f2) or { panic('write f2 failed') }
	if _ := enc.write(mut ctx, &f_bad) {
		assert false
	} else {
		assert errors.code_of(err) == err_non_monotonic_pts
		errors.destroy_error(err)
	}
	assert enc.frames_written() == 2

	// Close before flush fails
	if _ := enc.close() {
		assert false
	} else {
		assert errors.code_of(err) == err_not_flushed
		errors.destroy_error(err)
	}
	_ = enc.flush(mut ctx) or { panic('enc flush failed') }
	enc.close() or { panic('enc close failed') }

	mut out1, ok1 := dec.next(mut ctx) or { panic('dec next 1 failed') }
	defer {
		out1.destroy()
	}
	assert ok1 && out1.pts == 10
	mut out2, ok2 := dec.next(mut ctx) or { panic('dec next 2 failed') }
	defer {
		out2.destroy()
	}
	assert ok2 && out2.pts == 20
	mut out3, ok3 := dec.next(mut ctx) or { panic('dec next 3 failed') }
	defer {
		out3.destroy()
	}
	assert !ok3
	_ = dec.flush(mut ctx) or { panic('dec flush failed') }
	dec.close() or { panic('dec close failed') }
	assert !dec.is_valid()
}

struct PipeRecvArgs {
mut:
	pipe      &FramePipe = unsafe { nil }
	received  int
	last_pts  i64
	saw_close bool
}

fn pipe_receiver_worker(args_ptr &PipeRecvArgs) {
	mut args := unsafe { &PipeRecvArgs(args_ptr) }
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	for {
		mut f, ok := args.pipe.recv(mut ctx) or {
			errors.destroy_error(err)
			break
		}
		if !ok {
			args.saw_close = true
			break
		}
		args.received++
		args.last_pts = f.pts
		f.destroy()
	}
}

fn test_frame_pipe_drop_oldest_and_concurrent_shutdown() {
	spec := make_rgba_spec(2, 2)
	px := []u8{len: 16, cap: 16}
	defer {
		unsafe { px.free() }
	}
	mut pipe := new_frame_pipe(PipelineConfig{
		capacity:     2
		backpressure: .drop_oldest
	}) or { panic('new_frame_pipe failed') }
	defer {
		pipe.destroy()
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	mut f1 := new_frame(spec, 10, 5, px) or { panic('f1') }
	defer {
		f1.destroy()
	}
	mut f2 := new_frame(spec, 20, 5, px) or { panic('f2') }
	defer {
		f2.destroy()
	}
	mut f3 := new_frame(spec, 30, 5, px) or { panic('f3') }
	defer {
		f3.destroy()
	}
	s1 := pipe.send(mut ctx, mut f1) or { panic('s1') }
	assert s1 == .accepted && !f1.is_valid()
	s2 := pipe.send(mut ctx, mut f2) or { panic('s2') }
	assert s2 == .accepted && !f2.is_valid()
	s3 := pipe.send(mut ctx, mut f3) or { panic('s3') }
	assert s3 == .dropped_oldest && !f3.is_valid()
	assert pipe.len() == 2

	mut r1, ok1 := pipe.recv(mut ctx) or { panic('r1') }
	defer {
		r1.destroy()
	}
	mut r2, ok2 := pipe.recv(mut ctx) or { panic('r2') }
	defer {
		r2.destroy()
	}
	assert ok1 && ok2 && r1.pts == 20 && r2.pts == 30

	// Concurrent blocked-receiver close -> join -> destroy test
	mut cpipe := &FramePipe{}
	unsafe {
		*cpipe = new_frame_pipe(PipelineConfig{
			capacity:     4
			backpressure: .block
		}) or { panic('new_frame_pipe concurrent failed') }
	}
	defer {
		cpipe.destroy()
		unsafe { free(cpipe) }
	}
	mut args := &PipeRecvArgs{
		pipe: cpipe
	}
	defer {
		unsafe { free(args) }
	}
	th := spawn pipe_receiver_worker(args)
	mut cf1 := new_frame(spec, 100, 5, px) or { panic('cf1') }
	defer {
		cf1.destroy()
	}
	mut cf2 := new_frame(spec, 200, 5, px) or { panic('cf2') }
	defer {
		cf2.destroy()
	}
	_ = cpipe.send(mut ctx, mut cf1) or { panic('cs1') }
	_ = cpipe.send(mut ctx, mut cf2) or { panic('cs2') }
	cpipe.close()
	th.wait()
	assert args.saw_close
	assert args.received == 2
	assert args.last_pts == 200
}

fn test_raw_codec_destroyed_adapters_fail_closed() {
	spec := make_rgba_spec(2, 2)
	allowed := [CodecLicenseClass.permissive_royalty_free]
	defer {
		unsafe { (&array(&allowed)).free() }
	}
	policy := CodecPolicy{
		allowed_licenses:       allowed
		require_explicit_flush: false
		max_frame_bytes:        1024
	}
	mut codec := new_raw_codec(4) or { panic('new_raw_codec failed') }
	mut enc := open_encoder(policy, spec, codec.encoder_adapter()) or { panic('open_encoder failed') }
	defer {
		enc.destroy()
	}
	mut dec := open_decoder(policy, codec.decoder_adapter()) or { panic('open_decoder failed') }
	defer {
		dec.destroy()
	}
	codec.destroy()

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	px := []u8{len: 16, cap: 16}
	defer {
		unsafe { px.free() }
	}
	mut f := new_frame(spec, 10, 5, px) or { panic('new_frame failed') }
	defer {
		f.destroy()
	}

	if _ := enc.write(mut ctx, &f) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := enc.flush(mut ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := enc.close() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _, _ := dec.next(mut ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := dec.flush(mut ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := dec.close() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
}

struct ReentrantEncState {
mut:
	enc           &Encoder = unsafe { nil }
	inner_frame   &Frame   = unsafe { nil }
	reentrant_err int
}

fn reentrant_write_fn(self voidptr, mut ctx bctx.Context, frame &Frame) ! {
	_ = frame
	mut st := unsafe { &ReentrantEncState(self) }
	if _ := st.enc.write(mut ctx, st.inner_frame) {
		st.reentrant_err = 0
	} else {
		st.reentrant_err = errors.code_of(err)
		errors.destroy_error(err)
	}
}

fn test_encoder_reentrancy_rejected() {
	spec := make_rgba_spec(2, 2)
	allowed := [CodecLicenseClass.permissive_royalty_free]
	defer {
		unsafe { (&array(&allowed)).free() }
	}
	policy := CodecPolicy{
		allowed_licenses:       allowed
		require_explicit_flush: false
		max_frame_bytes:        1024
	}
	px := []u8{len: 16, cap: 16}
	defer {
		unsafe { px.free() }
	}
	mut f1 := new_frame(spec, 10, 5, px) or { panic('f1') }
	defer {
		f1.destroy()
	}
	mut f2 := new_frame(spec, 20, 5, px) or { panic('f2') }
	defer {
		f2.destroy()
	}
	mut st := &ReentrantEncState{
		inner_frame: &f2
	}
	defer {
		unsafe { free(st) }
	}
	mut enc := &Encoder{}
	unsafe {
		*enc = open_encoder(policy, spec, EncoderAdapterRef{
			self:       voidptr(st)
			codec_name: 'reentrant-test'
			license:    .permissive_royalty_free
			write_fn:   reentrant_write_fn
			flush_fn:   dummy_flush
			close_fn:   dummy_close
		}) or { panic('open_encoder failed') }
	}
	defer {
		enc.destroy()
		unsafe { free(enc) }
	}
	st.enc = enc

	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	enc.write(mut ctx, &f1) or { panic('outer write failed') }
	assert st.reentrant_err == err_invalid_input
	assert enc.frames_written() == 1
	assert (enc.last_pts() or { -1 }) == 10
}

fn test_resample_pts_overflow_and_f32_ringing_non_finite() {
	aspec := AudioSpec{
		sample_rate: 44_100
		channels:    1
		format:      .pcm_f32
		max_samples: 64
	}
	s_ok := [f32(0.1), f32(0.2)]
	defer {
		unsafe { (&array(&s_ok)).free() }
	}
	mut big_pts := new_audio_f32(aspec, i64(1) << 62, s_ok) or { panic('new_audio_f32 big pts') }
	defer {
		big_pts.destroy()
	}
	if mut out := big_pts.resample(ResampleConfig{
		target_rate:        96_000
		taps:               8
		cutoff_ratio:       0.9
		nan_policy:         .reject
		max_output_samples: 64
	}) {
		out.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		errors.destroy_error(err)
	}

	rspec := AudioSpec{
		sample_rate: 48_000
		channels:    1
		format:      .pcm_f32
		max_samples: 64
	}
	ring := [f32(-3.4e38), f32(3.4e38), f32(3.4e38), f32(-3.4e38)]
	defer {
		unsafe { (&array(&ring)).free() }
	}
	mut rbuf := new_audio_f32(rspec, 0, ring) or { panic('new_audio_f32 ring') }
	defer {
		rbuf.destroy()
	}
	if mut out := rbuf.resample(ResampleConfig{
		target_rate:        96_000
		taps:               8
		cutoff_ratio:       1.0
		nan_policy:         .reject
		max_output_samples: 64
	}) {
		out.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_non_finite
		errors.destroy_error(err)
	}
}

struct BlockedRecvArgs {
mut:
	pipe          &FramePipe  = unsafe { nil }
	mtx           &sync.Mutex = unsafe { nil }
	entering_recv bool
	saw_close     bool
	got_err       bool
}

fn blocked_receiver_worker(args_ptr &BlockedRecvArgs) {
	mut args := unsafe { &BlockedRecvArgs(args_ptr) }
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	args.mtx.lock()
	args.entering_recv = true
	args.mtx.unlock()
	mut f, ok := args.pipe.recv(mut ctx) or {
		errors.destroy_error(err)
		args.mtx.lock()
		args.got_err = true
		args.mtx.unlock()
		return
	}
	if !ok {
		args.mtx.lock()
		args.saw_close = true
		args.mtx.unlock()
	} else {
		f.destroy()
	}
}

fn test_frame_pipe_blocked_receiver_shutdown() {
	mut bpipe := &FramePipe{}
	unsafe {
		*bpipe = new_frame_pipe(PipelineConfig{
			capacity:     2
			backpressure: .block
		}) or { panic('new_frame_pipe failed') }
	}
	defer {
		bpipe.destroy()
		unsafe { free(bpipe) }
	}
	mut mtx := sync.new_mutex()
	defer {
		mtx.destroy()
		unsafe { free(mtx) }
	}
	mut args := &BlockedRecvArgs{
		pipe: bpipe
		mtx:  mtx
	}
	defer {
		unsafe { free(args) }
	}
	th := spawn blocked_receiver_worker(args)
	for i := 0; i < 1000; i++ {
		mtx.lock()
		entered := args.entering_recv
		mtx.unlock()
		if entered {
			break
		}
		time.sleep(1 * time.millisecond)
	}
	time.sleep(10 * time.millisecond)
	bpipe.close()
	th.wait()
	assert !args.got_err
	assert args.saw_close
}

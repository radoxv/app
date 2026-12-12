// Module media provides bounded video/image Frames with explicit pixel format,
// color space, checked stride and rational timestamps, AudioBuffer with
// deterministic windowed-sinc polyphase FIR resampling, license-gated Decoder
// and Encoder lifecycles enforcing explicit flush and monotonic PTS, built-in
// RawFrameCodec, and a leak-free flow.Channel-backed FramePipe.
module media

import base.context as bctx
import base.errors
import flow
import kernels
import math
import memory
import memory.layout
import sync

// Local stable error codes for module app.media (160300..160399).
pub const err_invalid_config = 160301
pub const err_uninitialized = 160302
pub const err_invalid_input = 160303
pub const err_invalid_format = 160304
pub const err_stride_invalid = 160305
pub const err_non_monotonic_pts = 160306
pub const err_limit_exceeded = 160307
pub const err_buffer_too_small = 160308
pub const err_overflow = 160309
pub const err_closed = 160310
pub const err_not_flushed = 160311
pub const err_adapter_unavailable = 160312
pub const err_license_denied = 160313
pub const err_canceled = 160314
pub const err_non_finite = 160315

// PixelFormat identifies the exact pixel memory layout of a Frame. Zero value .unset fails closed.
pub enum PixelFormat {
	unset
	gray8
	rgb24
	rgba32
	yuv420p
}

// ColorSpace declares the explicit colorimetry of a Frame. Zero value .unset fails closed.
pub enum ColorSpace {
	unset
	linear_srgb
	bt709
	bt601
	bt2020
}

// SampleFormat identifies the interleaved audio sample format of an AudioBuffer. Zero value .unset fails closed.
pub enum SampleFormat {
	unset
	pcm_i16
	pcm_f32
}

// CodecLicenseClass classifies a codec adapter's licensing terms for explicit policy gating.
// Zero value .unset fails closed.
pub enum CodecLicenseClass {
	unset
	permissive_royalty_free
	copyleft_lgpl
	copyleft_gpl
	patent_encumbered
}

// TimeBase represents a positive rational timestamp unit num/den seconds per tick.
// Zero value fails closed on validate().
pub struct TimeBase {
pub:
	num u32
	den u32
}

// validate rejects zero num or zero den.
pub fn (tb TimeBase) validate() ! {
	if tb.num == 0 || tb.den == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'time base numerator and denominator must be positive')
	}
}

fn gcd_u64(a_in u64, b_in u64) u64 {
	mut a := a_in
	mut b := b_in
	for b != 0 {
		t := a % b
		a = b
		b = t
	}
	return if a == 0 { u64(1) } else { a }
}

// pts_to_ns converts a non-negative PTS in tb units to nanoseconds using reduced quotient/remainder
// arithmetic so representable timestamps never suffer premature intermediate overflow.
pub fn (tb TimeBase) pts_to_ns(pts i64) !i64 {
	tb.validate()!
	if pts < 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'negative pts')
	}
	g0 := gcd_u64(u64(tb.num), u64(tb.den))
	num0 := u64(tb.num) / g0
	den0 := u64(tb.den) / g0
	g1 := gcd_u64(u64(1_000_000_000), den0)
	scale := u64(1_000_000_000) / g1
	den := den0 / g1
	num := memory.checked_mul_u64(num0, scale) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'time base scale overflow')
	}
	p := u64(pts)
	q := p / den
	r := p % den
	hi := memory.checked_mul_u64(q, num) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'pts nanosecond conversion overflow')
	}
	// Exact floor(r * num / den) without intermediate u64 overflow via repeated reduction.
	mut lo := u64(0)
	if r != 0 {
		if r_mul := memory.checked_mul_u64(r, num) {
			lo = r_mul / den
		} else {
			errors.destroy_error(err)
			q_num := num / den
			r_num := num % den
			t1 := memory.checked_mul_u64(r, q_num) or {
				errors.destroy_error(err)
				return errors.new_literal(err_overflow, .limit_exceeded, 'pts remainder overflow')
			}
			t2 := memory.checked_mul_u64(r, r_num) or {
				errors.destroy_error(err)
				return errors.new_literal(err_overflow, .limit_exceeded, 'pts remainder overflow')
			}
			lo = memory.checked_add_u64(t1, t2 / den) or {
				errors.destroy_error(err)
				return errors.new_literal(err_overflow, .limit_exceeded, 'pts remainder overflow')
			}
		}
	}
	res := memory.checked_add_u64(hi, lo) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'pts nanosecond conversion overflow')
	}
	if res > u64(max_i64) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'pts nanoseconds exceeds i64')
	}
	return i64(res)
}

// FrameSpec defines explicit dimensions, pixel format, color space, stride, time base, and byte cap.
// Zero value fails closed on validate().
pub struct FrameSpec {
pub:
	width           u32
	height          u32
	format          PixelFormat
	color_space     ColorSpace
	stride_bytes    u32
	time_base       TimeBase
	max_frame_bytes u64
}

// expected_bytes validates FrameSpec and returns the exact required byte length of the plane buffer.
pub fn (s FrameSpec) expected_bytes() !u64 {
	if s.format == .unset || s.color_space == .unset {
		return errors.new_literal(err_invalid_format, .invalid_input, 'unset pixel format or color space')
	}
	if s.width == 0 || s.height == 0 || s.max_frame_bytes == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'frame dimensions and max_frame_bytes must be positive')
	}
	s.time_base.validate()!
	min_row := match s.format {
		.gray8 {
			u64(s.width)
		}
		.rgb24 {
			memory.checked_mul_u64(u64(s.width), 3) or {
				errors.destroy_error(err)
				return errors.new_literal(err_overflow, .limit_exceeded, 'rgb24 row byte overflow')
			}
		}
		.rgba32 {
			memory.checked_mul_u64(u64(s.width), 4) or {
				errors.destroy_error(err)
				return errors.new_literal(err_overflow, .limit_exceeded, 'rgba32 row byte overflow')
			}
		}
		.yuv420p {
			if (s.width & 1) != 0 || (s.height & 1) != 0 {
				return errors.new_literal(err_invalid_format, .invalid_input, 'yuv420p requires even width and height')
			}
			u64(s.width)
		}
		.unset {
			return errors.new_literal(err_invalid_format, .invalid_input, 'unset pixel format')
		}
	}
	if u64(s.stride_bytes) < min_row {
		return errors.new_literal(err_stride_invalid, .invalid_input, 'stride_bytes smaller than minimum row bytes')
	}
	mut row_lay := layout.from_size_align(u64(s.stride_bytes), 1) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stride_invalid, .invalid_input, 'invalid stride layout')
	}
	row_lay.destroy()
	luma_bytes := memory.checked_mul_u64(u64(s.stride_bytes), u64(s.height)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'frame plane size overflow')
	}
	mut total := luma_bytes
	if s.format == .yuv420p {
		chroma_stride := (u64(s.stride_bytes) + 1) / 2
		chroma_plane := memory.checked_mul_u64(chroma_stride, u64(s.height / 2)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .limit_exceeded, 'chroma plane size overflow')
		}
		both_chroma := memory.checked_mul_u64(chroma_plane, 2) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .limit_exceeded, 'chroma size overflow')
		}
		total = memory.checked_add_u64(luma_bytes, both_chroma) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .limit_exceeded, 'yuv420p total size overflow')
		}
	}
	if total > s.max_frame_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'frame size exceeds max_frame_bytes')
	}
	if total > u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'frame size exceeds 2 GiB addressable limit')
	}
	return total
}

// validate verifies FrameSpec format, stride, time base, and byte ceiling.
pub fn (s FrameSpec) validate() ! {
	_ = s.expected_bytes()!
}

// Frame owns a single validated video/image frame with explicit PTS, duration, and pixel data.
// Single owner; call destroy() idempotently under -gc none.
pub struct Frame {
pub:
	spec     FrameSpec
	pts      i64
	duration i64
mut:
	data        []u8
	initialized bool
}

// new_frame validates spec, timestamps, and exact data length, copying data into an owned Frame.
pub fn new_frame(spec FrameSpec, pts i64, duration i64, data []u8) !Frame {
	_ = spec.expected_bytes()!
	_ = pts
	_ = duration
	_ = data
	return errors.new_literal(err_uninitialized, .unavailable, 'media.new_frame not implemented in phase 3 interface')
}

// is_valid reports whether f is initialized.
pub fn (f &Frame) is_valid() bool {
	return f.initialized
}

// byte_len returns the length in bytes of the owned frame buffer.
pub fn (f &Frame) byte_len() int {
	return f.data.len
}

// data_view returns a borrowed read-only view of the frame pixel bytes.
pub fn (f &Frame) data_view() []u8 {
	return f.data
}

// copy_into copies the frame pixel bytes into dst (error-atomic if dst.len < byte_len).
pub fn (f &Frame) copy_into(mut dst []u8) !int {
	_ = f
	_ = dst
	return errors.new_literal(err_uninitialized, .unavailable, 'media.Frame.copy_into not implemented in phase 3 interface')
}

// clone returns an independent deep-cloned Frame owned by the caller.
pub fn (f &Frame) clone() !Frame {
	_ = f
	return errors.new_literal(err_uninitialized, .unavailable, 'media.Frame.clone not implemented in phase 3 interface')
}

// destroy frees the owned pixel buffer idempotently under -gc none.
pub fn (mut f Frame) destroy() {
	if !f.initialized {
		return
	}
	f.initialized = false
	if f.data.cap > 0 {
		unsafe { f.data.free() }
	}
	f = Frame{}
}

// AudioSpec defines sample rate, channel count, sample format, and bounded sample ceiling.
// Zero value fails closed on validate().
pub struct AudioSpec {
pub:
	sample_rate u32
	channels    u16
	format      SampleFormat
	max_samples u64
}

// validate enforces bounded sample_rate (1..768000), channels (1..32), non-unset format, and positive max_samples.
pub fn (a AudioSpec) validate() ! {
	if a.format == .unset || a.sample_rate == 0 || a.sample_rate > 768_000 || a.channels == 0
		|| a.channels > 32 || a.max_samples == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid audio spec')
	}
}

// ResampleConfig configures deterministic windowed-sinc polyphase audio resampling.
// Zero value fails closed on validate().
pub struct ResampleConfig {
pub:
	target_rate        u32
	taps               int
	cutoff_ratio       f64
	nan_policy         kernels.NanPolicy
	max_output_samples u64
}

// validate enforces valid target_rate, even taps in 4..64, finite cutoff_ratio in (0, 1], and explicit NanPolicy.
pub fn (c ResampleConfig) validate() ! {
	if c.target_rate == 0 || c.target_rate > 768_000 || c.taps < 4 || c.taps > 64
		|| (c.taps & 1) != 0 || c.nan_policy == .unset || c.max_output_samples == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid resample config')
	}
	if math.is_nan(c.cutoff_ratio) || math.is_inf(c.cutoff_ratio, 0) {
		return errors.new_literal(err_non_finite, .invalid_input, 'resample cutoff_ratio must be finite')
	}
	if c.cutoff_ratio <= 0.0 || c.cutoff_ratio > 1.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'resample cutoff_ratio must be in (0, 1]')
	}
}

// AudioBuffer owns interleaved PCM f32 or i16 audio samples with an explicit sample PTS.
// Single owner; call destroy() idempotently under -gc none.
pub struct AudioBuffer {
pub:
	spec        AudioSpec
	pts_samples i64
mut:
	f32_data    []f32
	i16_data    []i16
	initialized bool
}

// new_audio_f32 constructs an owned pcm_f32 AudioBuffer after validating spec and sample alignment.
pub fn new_audio_f32(spec AudioSpec, pts_samples i64, samples []f32) !AudioBuffer {
	spec.validate()!
	_ = pts_samples
	_ = samples
	return errors.new_literal(err_uninitialized, .unavailable, 'media.new_audio_f32 not implemented in phase 3 interface')
}

// new_audio_i16 constructs an owned pcm_i16 AudioBuffer after validating spec and sample alignment.
pub fn new_audio_i16(spec AudioSpec, pts_samples i64, samples []i16) !AudioBuffer {
	spec.validate()!
	_ = pts_samples
	_ = samples
	return errors.new_literal(err_uninitialized, .unavailable, 'media.new_audio_i16 not implemented in phase 3 interface')
}

// is_valid reports whether a is initialized.
pub fn (a &AudioBuffer) is_valid() bool {
	return a.initialized
}

// sample_count returns total interleaved samples across all channels.
pub fn (a &AudioBuffer) sample_count() int {
	if a.spec.format == .pcm_f32 {
		return a.f32_data.len
	}
	return a.i16_data.len
}

// frame_count returns samples per channel.
pub fn (a &AudioBuffer) frame_count() int {
	if !a.initialized || a.spec.channels == 0 {
		return 0
	}
	return a.sample_count() / int(a.spec.channels)
}

// f32_view returns a borrowed read-only view of pcm_f32 samples (empty for pcm_i16).
pub fn (a &AudioBuffer) f32_view() []f32 {
	return a.f32_data
}

// i16_view returns a borrowed read-only view of pcm_i16 samples (empty for pcm_f32).
pub fn (a &AudioBuffer) i16_view() []i16 {
	return a.i16_data
}

// resample performs deterministic windowed-sinc polyphase FIR resampling into a newly owned AudioBuffer.
pub fn (a &AudioBuffer) resample(cfg ResampleConfig) !AudioBuffer {
	_ = a
	cfg.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'media.AudioBuffer.resample not implemented in phase 3 interface')
}

// clone returns an independent deep-cloned AudioBuffer owned by the caller.
pub fn (a &AudioBuffer) clone() !AudioBuffer {
	_ = a
	return errors.new_literal(err_uninitialized, .unavailable, 'media.AudioBuffer.clone not implemented in phase 3 interface')
}

// destroy frees owned audio sample buffers idempotently under -gc none.
pub fn (mut a AudioBuffer) destroy() {
	if !a.initialized {
		return
	}
	a.initialized = false
	if a.f32_data.cap > 0 {
		unsafe { a.f32_data.free() }
	}
	if a.i16_data.cap > 0 {
		unsafe { a.i16_data.free() }
	}
	a = AudioBuffer{}
}

// CodecPolicy enforces explicit codec license allowlists, flush rules, and frame byte ceilings.
// Zero value fails closed on validate().
pub struct CodecPolicy {
pub:
	allowed_licenses       []CodecLicenseClass
	require_explicit_flush bool
	max_frame_bytes        u64
}

// validate requires non-empty allowed_licenses without .unset and positive max_frame_bytes.
pub fn (p CodecPolicy) validate() ! {
	if p.allowed_licenses.len == 0 || p.max_frame_bytes == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid codec policy')
	}
	for lic in p.allowed_licenses {
		if lic == .unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'unset license class in codec policy')
		}
	}
}

// DecoderNextFn decodes the next frame into out_frame, returning false on clean EOF.
pub type DecoderNextFn = fn (self voidptr, mut ctx bctx.Context, mut out_frame Frame) !bool

// DecoderFlushFn drains buffered decoder state, returning the number of flushed frames.
pub type DecoderFlushFn = fn (self voidptr, mut ctx bctx.Context) !int

// DecoderCloseFn closes the underlying decoder adapter.
pub type DecoderCloseFn = fn (self voidptr) !

// DecoderAdapterRef is a borrowed vtable bridging app.media to an external (e.g. FFmpeg) or built-in decoder.
pub struct DecoderAdapterRef {
pub:
	self       voidptr
	codec_name string
	license    CodecLicenseClass
	next_fn    DecoderNextFn  = unsafe { nil }
	flush_fn   DecoderFlushFn = unsafe { nil }
	close_fn   DecoderCloseFn = unsafe { nil }
}

// validate rejects empty codec_name, .unset license, or nil callbacks with err_adapter_unavailable.
pub fn (a DecoderAdapterRef) validate() ! {
	if a.codec_name.len == 0 || a.license == .unset || a.next_fn == unsafe { nil }
		|| a.flush_fn == unsafe { nil } || a.close_fn == unsafe { nil } {
		return errors.new_literal(err_adapter_unavailable, .unavailable, 'missing or incomplete decoder adapter')
	}
}

// Decoder wraps a license-checked DecoderAdapterRef with explicit flush and close lifecycle.
// Single owner; call destroy() idempotently under -gc none.
pub struct Decoder {
mut:
	policy      CodecPolicy
	allowed     []CodecLicenseClass
	adapter     DecoderAdapterRef
	flushed     bool
	closed      bool
	frames_read u64
	initialized bool
}

// open_decoder validates policy and adapter, enforcing CodecPolicy.allowed_licenses fail-closed.
pub fn open_decoder(policy CodecPolicy, adapter DecoderAdapterRef) !Decoder {
	policy.validate()!
	adapter.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'media.open_decoder not implemented in phase 3 interface')
}

// is_valid reports whether d is initialized and open.
pub fn (d &Decoder) is_valid() bool {
	return d.initialized && !d.closed
}

// is_flushed reports whether flush() has been completed since the last decoded frame.
pub fn (d &Decoder) is_flushed() bool {
	return d.flushed
}

// has_builtin_ffmpeg reports whether app.media links FFmpeg directly (always false).
pub fn (d &Decoder) has_builtin_ffmpeg() bool {
	_ = d
	return false
}

// next decodes the next Frame or returns (Frame{}, false) on clean EOF.
pub fn (mut d Decoder) next(mut ctx bctx.Context) !(Frame, bool) {
	_ = d
	_ = ctx
	return errors.new_literal(err_uninitialized, .unavailable, 'media.Decoder.next not implemented in phase 3 interface')
}

// flush explicitly flushes buffered decoder state before close().
pub fn (mut d Decoder) flush(mut ctx bctx.Context) !int {
	_ = d
	_ = ctx
	return errors.new_literal(err_uninitialized, .unavailable, 'media.Decoder.flush not implemented in phase 3 interface')
}

// close terminates the decoder; fails with err_not_flushed if require_explicit_flush and unflushed.
pub fn (mut d Decoder) close() ! {
	_ = d
	return errors.new_literal(err_uninitialized, .unavailable, 'media.Decoder.close not implemented in phase 3 interface')
}

// destroy frees owned decoder state idempotently under -gc none.
pub fn (mut d Decoder) destroy() {
	if !d.initialized {
		return
	}
	d.initialized = false
	if d.allowed.cap > 0 {
		unsafe { d.allowed.free() }
	}
	d = Decoder{}
}

// EncoderWriteFn encodes one validated Frame through an external or built-in encoder adapter.
pub type EncoderWriteFn = fn (self voidptr, mut ctx bctx.Context, frame &Frame) !

// EncoderFlushFn flushes buffered encoder state, returning flushed packet/frame count.
pub type EncoderFlushFn = fn (self voidptr, mut ctx bctx.Context) !int

// EncoderCloseFn closes the underlying encoder adapter.
pub type EncoderCloseFn = fn (self voidptr) !

// EncoderAdapterRef is a borrowed vtable bridging app.media to an external or built-in encoder.
pub struct EncoderAdapterRef {
pub:
	self       voidptr
	codec_name string
	license    CodecLicenseClass
	write_fn   EncoderWriteFn = unsafe { nil }
	flush_fn   EncoderFlushFn = unsafe { nil }
	close_fn   EncoderCloseFn = unsafe { nil }
}

// validate rejects empty codec_name, .unset license, or nil callbacks with err_adapter_unavailable.
pub fn (a EncoderAdapterRef) validate() ! {
	if a.codec_name.len == 0 || a.license == .unset || a.write_fn == unsafe { nil }
		|| a.flush_fn == unsafe { nil } || a.close_fn == unsafe { nil } {
		return errors.new_literal(err_adapter_unavailable, .unavailable, 'missing or incomplete encoder adapter')
	}
}

// Encoder enforces license allowlist, FrameSpec parity, strictly monotonic PTS, and explicit flush.
// Single owner; call destroy() idempotently under -gc none.
pub struct Encoder {
mut:
	policy        CodecPolicy
	allowed       []CodecLicenseClass
	spec          FrameSpec
	adapter       EncoderAdapterRef
	has_pts       bool
	last_pts_val  i64
	written_count u64
	flushed       bool
	closed        bool
	initialized   bool
}

// open_encoder validates policy, spec, and adapter license before opening the encoder.
pub fn open_encoder(policy CodecPolicy, spec FrameSpec, adapter EncoderAdapterRef) !Encoder {
	policy.validate()!
	spec.validate()!
	adapter.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'media.open_encoder not implemented in phase 3 interface')
}

// is_valid reports whether e is initialized and open.
pub fn (e &Encoder) is_valid() bool {
	return e.initialized && !e.closed
}

// frames_written returns the count of accepted frames.
pub fn (e &Encoder) frames_written() u64 {
	return e.written_count
}

// last_pts returns the PTS of the last accepted frame, or none before the first write.
pub fn (e &Encoder) last_pts() ?i64 {
	if !e.initialized || !e.has_pts {
		return none
	}
	return e.last_pts_val
}

// write verifies frame.spec and strictly monotonic PTS (frame.pts > last_pts) before invoking the adapter.
// Error-atomic on non-monotonic PTS or format mismatch.
pub fn (mut e Encoder) write(mut ctx bctx.Context, frame &Frame) ! {
	_ = e
	_ = ctx
	_ = frame
	return errors.new_literal(err_uninitialized, .unavailable, 'media.Encoder.write not implemented in phase 3 interface')
}

// flush explicitly flushes buffered encoder state before close().
pub fn (mut e Encoder) flush(mut ctx bctx.Context) !int {
	_ = e
	_ = ctx
	return errors.new_literal(err_uninitialized, .unavailable, 'media.Encoder.flush not implemented in phase 3 interface')
}

// close terminates the encoder; fails with err_not_flushed if require_explicit_flush and unflushed.
pub fn (mut e Encoder) close() ! {
	_ = e
	return errors.new_literal(err_uninitialized, .unavailable, 'media.Encoder.close not implemented in phase 3 interface')
}

// destroy frees owned encoder state idempotently under -gc none.
pub fn (mut e Encoder) destroy() {
	if !e.initialized {
		return
	}
	e.initialized = false
	if e.allowed.cap > 0 {
		unsafe { e.allowed.free() }
	}
	e = Encoder{}
}

// RawFrameCodec is a built-in pure-V royalty-free bounded raw frame loopback codec for testing and pipelines.
// Single owner; call destroy() idempotently under -gc none.
pub struct RawFrameCodec {
mut:
	mtx         &sync.Mutex = unsafe { nil }
	buf         []Frame
	head        int
	count       int
	cap_frames  int
	initialized bool
}

// new_raw_codec constructs a bounded RawFrameCodec storing up to capacity frames.
pub fn new_raw_codec(capacity int) !RawFrameCodec {
	if capacity <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'raw codec capacity must be positive')
	}
	return errors.new_literal(err_uninitialized, .unavailable, 'media.new_raw_codec not implemented in phase 3 interface')
}

// encoder_adapter returns a borrowed EncoderAdapterRef targeting c.
pub fn (mut c RawFrameCodec) encoder_adapter() EncoderAdapterRef {
	_ = c
	return EncoderAdapterRef{}
}

// decoder_adapter returns a borrowed DecoderAdapterRef targeting c.
pub fn (mut c RawFrameCodec) decoder_adapter() DecoderAdapterRef {
	_ = c
	return DecoderAdapterRef{}
}

// destroy frees all buffered Frames and mutex state idempotently under -gc none.
pub fn (mut c RawFrameCodec) destroy() {
	if !c.initialized {
		return
	}
	c.initialized = false
	for i := 0; i < c.buf.len; i++ {
		c.buf[i].destroy()
	}
	if c.buf.cap > 0 {
		unsafe { c.buf.free() }
	}
	if c.mtx != unsafe { nil } {
		c.mtx.destroy()
		unsafe { free(c.mtx) }
		c.mtx = unsafe { nil }
	}
	c = RawFrameCodec{}
}

// PipelineConfig configures a bounded concurrent FramePipe backed by flow.Channel.
// Zero value fails closed on validate().
pub struct PipelineConfig {
pub:
	capacity     int
	backpressure flow.BackpressurePolicy
}

// validate enforces positive capacity and non-unset flow.BackpressurePolicy.
pub fn (c PipelineConfig) validate() ! {
	if c.capacity <= 0 || c.backpressure == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid pipeline config')
	}
}

// FramePipe is a bounded concurrent streaming Frame channel that destroys evicted and drained Frames cleanly.
// Shutdown contract: call close(), join ALL concurrent senders AND receivers, then call destroy().
pub struct FramePipe {
mut:
	ch          flow.Channel[Frame]
	initialized bool
}

// new_frame_pipe creates a bounded FramePipe backed by flow.Channel[Frame].
pub fn new_frame_pipe(cfg PipelineConfig) !FramePipe {
	cfg.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'media.new_frame_pipe not implemented in phase 3 interface')
}

// is_valid reports whether p is initialized.
pub fn (p &FramePipe) is_valid() bool {
	return p.initialized
}

// len returns the current number of buffered Frames.
pub fn (p &FramePipe) len() int {
	if !p.initialized {
		return 0
	}
	return p.ch.len()
}

// send transfers ownership of frame into p on any consuming outcome (.accepted, .dropped_newest, .dropped_oldest),
// zeroing the caller's frame so an unconditional `defer { frame.destroy() }` is always safe.
// On error (canceled, closed, fail_fast full), frame remains intact and caller-owned.
pub fn (mut p FramePipe) send(mut ctx bctx.Context, mut frame Frame) !flow.SendStatus {
	_ = p
	_ = ctx
	_ = frame
	return errors.new_literal(err_uninitialized, .unavailable, 'media.FramePipe.send not implemented in phase 3 interface')
}

// recv receives the next owned Frame or returns (Frame{}, false) when closed and drained.
pub fn (mut p FramePipe) recv(mut ctx bctx.Context) !(Frame, bool) {
	_ = p
	_ = ctx
	return errors.new_literal(err_uninitialized, .unavailable, 'media.FramePipe.recv not implemented in phase 3 interface')
}

// close closes the FramePipe so no further frames are accepted while buffered frames remain readable.
pub fn (mut p FramePipe) close() {
	if p.initialized {
		p.ch.close()
	}
}

// destroy drains and destroys all remaining buffered Frames and tears down the underlying flow.Channel.
pub fn (mut p FramePipe) destroy() {
	if !p.initialized {
		return
	}
	p.initialized = false
	p.ch.close()
	for {
		res := p.ch.try_recv() or {
			errors.destroy_error(err)
			break
		}
		if res.status == .item {
			mut f := res.value
			f.destroy()
		} else {
			break
		}
	}
	p.ch.destroy()
	p = FramePipe{}
}

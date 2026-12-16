# Module `app.media` — Bounded Frames, Polyphase Resampling & Codec Lifecycle

- **V6 Surface:** `media` (P2)
- **Error Code Range:** `160300..160399`
- **DRIFT Contract:** [`.drift/contracts/app-media.toml`](../../.drift/contracts/app-media.toml)
- **Runtime Imports:** `base.context as bctx`, `base.errors`, `flow`, `kernels`, `math`, `memory`, `memory.layout`, `sync`

## Purpose

Defines explicit, bounded media frames (`PixelFormat`, `ColorSpace`, checked
`stride_bytes`, rational `TimeBase`, PTS/duration), interleaved `AudioBuffer`
with deterministic windowed-sinc polyphase FIR `resample()`, license-policy-gated
`Decoder` and `Encoder` codec lifecycles enforcing explicit `flush()` and
strictly monotonic encoder PTS, a pure-V deterministic `RawFrameCodec`, and a
`flow.Channel`-backed leak-free `FramePipe`.

## Error Codes

| Constant | Code | Category | Meaning |
| --- | --- | --- | --- |
| `err_invalid_config` | `160301` | `invalid_input` | Invalid dimensions, time base, audio/resample/pipeline/codec config |
| `err_uninitialized` | `160302` | `invalid_input` | Zero-value or destroyed media handle |
| `err_invalid_input` | `160303` | `invalid_input` | Negative PTS/duration or wrong input buffer length |
| `err_invalid_format` | `160304` | `invalid_input` | `.unset` format/color space or odd `yuv420p` dimensions |
| `err_stride_invalid` | `160305` | `invalid_input` | `stride_bytes` smaller than minimum row bytes |
| `err_non_monotonic_pts` | `160306` | `conflict` | `Encoder.write` received `pts <= last_pts` |
| `err_limit_exceeded` | `160307` | `limit_exceeded` | Frame/audio size exceeds configured cap or 2 GiB addressable limit |
| `err_buffer_too_small` | `160308` | `limit_exceeded` | `dst.len` smaller than required byte length (error-atomic) |
| `err_overflow` | `160309` | `limit_exceeded` | Checked arithmetic overflow in plane size or `pts_to_ns` |
| `err_closed` | `160310` | `closed` | Operation on closed `Decoder`, `Encoder`, or `FramePipe` |
| `err_not_flushed` | `160311` | `conflict` | `close()` called before explicit `flush()` under `require_explicit_flush` |
| `err_adapter_unavailable` | `160312` | `unavailable` | Missing or incomplete `DecoderAdapterRef` / `EncoderAdapterRef` |
| `err_license_denied` | `160313` | `conflict` | Adapter `CodecLicenseClass` absent from `CodecPolicy.allowed_licenses` |
| `err_canceled` | `160314` | `canceled` | Context canceled during codec or pipe operation |
| `err_non_finite` | `160315` | `invalid_input` | `NaN` or `+/-Inf` audio sample or `cutoff_ratio` |

## Public API Summary

- Enums (`.unset` first): `PixelFormat`, `ColorSpace`, `SampleFormat`, `CodecLicenseClass`
- Video/Image Frames: `TimeBase` (`validate() !`, `pts_to_ns(pts i64) !i64`), `FrameSpec` (`validate() !`, `expected_bytes() !u64`), `Frame` (`new_frame(spec, pts, duration, data) !Frame`, `is_valid`, `byte_len`, `data_view`, `copy_into(mut dst []u8) !int`, `clone`, `destroy`)
- Audio & Precomputed Polyphase Resampling (`media/media.v`, `media/resampler.v`):
  - `AudioSpec` (`validate() !`), `ResampleConfig` (`validate() !`)
  - `AudioBuffer` (`new_audio_f32`, `new_audio_i16`, `frame_count`, `sample_count`, `resample(cfg ResampleConfig) !AudioBuffer`, `resample_f32_into(cfg ResampleConfig, mut dst []f32) !int`, `resample_i16_into(cfg ResampleConfig, mut dst []i16) !int`, `clone`, `destroy`)
  - `ResamplerConfig` (`validate() !`: explicit `in_spec`, `target_rate`, even `taps` 4..64, `cutoff_ratio`, `nan_policy`, `max_phases` 256..8192, `max_output_samples`)
  - `Resampler` (`new_resampler`, `is_valid`, `config`, `is_exact_polyphase`, `phase_count`, `in_frames_seen`, `out_frames_emitted`, `is_flushed`, `output_pts_samples`, `resample_buffer`, `resample_f32_into`, `resample_i16_into`, `required_process_samples`, `required_flush_samples`, `process_f32_into`, `process_i16_into`, `flush_f32_into`, `flush_i16_into`, `reset`, `destroy`)
- Codec Lifecycle & Adapters:
  - `CodecPolicy` (`validate() !`: explicit `allowed_licenses`, `require_explicit_flush`, `max_frame_bytes`)
  - `DecoderAdapterRef` (`validate() !`), `Decoder` (`open_decoder`, `next(mut ctx) !(Frame, bool)`, `flush(mut ctx) !int`, `close() !`, `is_flushed`, `has_builtin_ffmpeg() bool` always `false`, `destroy`)
  - `EncoderAdapterRef` (`validate() !`), `Encoder` (`open_encoder`, `write(mut ctx, frame &Frame) !`, `flush(mut ctx) !int`, `close() !`, `frames_written`, `last_pts`, `destroy`)
  - Built-in pure-V `RawFrameCodec` (`new_raw_codec(capacity int) !RawFrameCodec`, `encoder_adapter() EncoderAdapterRef`, `decoder_adapter() DecoderAdapterRef`, `destroy`)
- Streaming Pipeline: `PipelineConfig` (`validate() !`), `FramePipe` (`new_frame_pipe`, `send(mut ctx, mut frame Frame) !flow.SendStatus`, `recv(mut ctx) !(Frame, bool)`, `close`, `len`, `destroy`)

## Ownership, Concurrency & Honest Boundaries

- External FFmpeg or hardware codecs are plugged in through
  `DecoderAdapterRef` / `EncoderAdapterRef` and vetted against
  `CodecPolicy.allowed_licenses`; `has_builtin_ffmpeg()` returns `false`.
- `FramePipe.send(mut ctx, mut frame)` clears `frame` on every consuming outcome
  (`.accepted`, `.dropped_newest`, `.dropped_oldest`) and leaves `frame` intact
  on error so callers can safely `defer { frame.destroy() }` unconditionally.
- **Shutdown contract for `FramePipe`:** callers MUST call `close()`, join ALL
  concurrent senders AND receivers, and only then call `destroy()`.
- YUV420p requires even `width` and `height` and computes checked luma + chroma
  plane bytes (`stride * height + ((stride + 1)/2) * (height/2) * 2`).
- `Resampler` stateless methods (`&Resampler`: `resample_buffer`,
  `resample_f32_into`, `resample_i16_into`) are read-only and safe for
  concurrent callers sharing an immutable `&Resampler` (verified under TSan);
  streaming methods (`mut Resampler`: `process_*_into`, `flush_*_into`, `reset`)
  are single-owner / externally synchronized.

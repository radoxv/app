// Module raster provides a 100% Pure-V RGBA8 software SDF rasterizer (Layer 2 over app.ui)
// with owned framebuffers, anti-aliased rounded boxes/borders/drop shadows, rectangular clip
// stacks, 9-slice interior fast paths, disjoint multi-rect damage rendering, and a
// SoftwareWindowAdapter implementing ui.WindowAdapterRef.
//
// Honest scope boundaries: draw_text (font rasterization), glyph/image atlas UV sampling,
// multi-stop gradients, and scRGB/HDR pipelines are outside the RGBA8 subset of this module.
// app.ui remains 100% free of built-in backends (Window.has_builtin_native_backend() == false).
module raster

import app.ui
import base.errors
import memory

// Local stable error codes for module app.raster (160700..160799).
pub const err_invalid_config = 160701
pub const err_uninitialized = 160702
pub const err_invalid_input = 160703
pub const err_limit_exceeded = 160704
pub const err_overflow = 160705
pub const err_clip_stack_underflow = 160706
pub const err_clip_stack_overflow = 160707
pub const err_damage_invalid = 160708
pub const err_closed = 160709

// Surface owns a contiguous RGBA8 (packed 0xRRGGBBAA) software framebuffer.
// Single owner; call destroy() idempotently under -gc none.
pub struct Surface {
mut:
	w           i32
	h           i32
	pixels      memory.Buffer[u32]
	initialized bool
}

// new_surface allocates a zero-initialized RGBA8 framebuffer with checked width * height.
pub fn new_surface(width i32, height i32) !Surface {
	if width <= 0 || height <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'surface width and height must be positive')
	}
	pixel_count_u64 := memory.checked_mul_u64(u64(width), u64(height)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'surface pixel count overflow')
	}
	byte_count_u64 := memory.checked_mul_u64(pixel_count_u64, 4) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'surface byte size overflow')
	}
	if pixel_count_u64 > u64(max_int) || byte_count_u64 > u64(max_int) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'surface exceeds max_int address space')
	}
	pixels := memory.buffer[u32](int(pixel_count_u64)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'surface pixel buffer allocation failed')
	}
	return Surface{
		w:           width
		h:           height
		pixels:      pixels
		initialized: true
	}
}

// is_valid reports whether s owns a live framebuffer.
pub fn (s &Surface) is_valid() bool {
	return s.initialized && s.pixels.is_valid() && s.w > 0 && s.h > 0
}

// width returns the surface width in pixels (0 if uninitialized).
pub fn (s &Surface) width() i32 {
	return if s.is_valid() { s.w } else { i32(0) }
}

// height returns the surface height in pixels (0 if uninitialized).
pub fn (s &Surface) height() i32 {
	return if s.is_valid() { s.h } else { i32(0) }
}

// pixel_count returns width * height (0 if uninitialized).
pub fn (s &Surface) pixel_count() int {
	return if s.is_valid() { s.pixels.len() } else { 0 }
}

// pixels_view returns a non-owning read-only memory.View[u32] over the packed 0xRRGGBBAA pixels.
// Valid only until s.destroy() is called; never free the view.
pub fn (s &Surface) pixels_view() memory.View[u32] {
	if !s.is_valid() {
		return memory.View[u32]{}
	}
	return s.pixels.as_view() or {
		errors.destroy_error(err)
		return memory.View[u32]{}
	}
}

// pixel_at returns the packed 0xRRGGBBAA pixel at (x, y), failing closed on OOB or uninitialized.
pub fn (s &Surface) pixel_at(x i32, y i32) !u32 {
	if !s.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized surface')
	}
	if x < 0 || x >= s.w || y < 0 || y >= s.h {
		return errors.new_literal(err_invalid_input, .invalid_input, 'surface pixel coordinates out of bounds')
	}
	idx := int(i64(y) * i64(s.w) + i64(x))
	return s.pixels.at(idx) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'surface pixel read out of bounds')
	}
}

// set_pixel writes a packed 0xRRGGBBAA pixel at (x, y), failing closed on OOB or uninitialized.
pub fn (mut s Surface) set_pixel(x i32, y i32, rgba u32) ! {
	if !s.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized surface')
	}
	if x < 0 || x >= s.w || y < 0 || y >= s.h {
		return errors.new_literal(err_invalid_input, .invalid_input, 'surface pixel coordinates out of bounds')
	}
	idx := int(i64(y) * i64(s.w) + i64(x))
	s.pixels.set(idx, rgba) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'surface pixel write out of bounds')
	}
}

// clear fills the entire framebuffer with packed 0xRRGGBBAA color rgba.
pub fn (mut s Surface) clear(rgba u32) ! {
	if !s.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized surface')
	}
	mut mv := s.pixels.as_mut_view() or {
		errors.destroy_error(err)
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized surface')
	}
	raw := unsafe { &u32(mv.raw_mut_ptr()) }
	cnt := s.pixels.len()
	for i := 0; i < cnt; i++ {
		unsafe {
			raw[i] = rgba
		}
	}
}

// clear_rect fills the clamped intersection of rect with the surface bounds.
pub fn (mut s Surface) clear_rect(rect ui.Rect, rgba u32) ! {
	if !s.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized surface')
	}
	rect.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid clear rect')
	}
	mut rx0 := i64(rect.x)
	mut ry0 := i64(rect.y)
	mut rx1 := rx0 + i64(rect.width)
	mut ry1 := ry0 + i64(rect.height)
	if rx0 < 0 {
		rx0 = 0
	}
	if ry0 < 0 {
		ry0 = 0
	}
	if rx1 > i64(s.w) {
		rx1 = i64(s.w)
	}
	if ry1 > i64(s.h) {
		ry1 = i64(s.h)
	}
	if rx1 <= rx0 || ry1 <= ry0 {
		return
	}
	mut mv := s.pixels.as_mut_view() or {
		errors.destroy_error(err)
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized surface')
	}
	raw := unsafe { &u32(mv.raw_mut_ptr()) }
	w64 := i64(s.w)
	for y := ry0; y < ry1; y++ {
		row_base := int(y * w64)
		for x := int(rx0); x < int(rx1); x++ {
			unsafe {
				raw[row_base + x] = rgba
			}
		}
	}
}

// copy_rgba8_into unpacks all pixels as contiguous [R, G, B, A] bytes into dst
// and returns the number of bytes written (error-atomic if dst is too small).
pub fn (s &Surface) copy_rgba8_into(mut dst []u8) !int {
	if !s.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized surface')
	}
	cnt := s.pixels.len()
	byte_len_u64 := memory.checked_mul_u64(u64(cnt), 4) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'rgba8 copy byte count overflow')
	}
	if byte_len_u64 > u64(max_int) || u64(dst.len) < byte_len_u64 {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'destination byte slice shorter than surface rgba8 size')
	}
	v := s.pixels_view()
	raw := unsafe { &u32(v.raw_ptr()) }
	for i := 0; i < cnt; i++ {
		px := unsafe { raw[i] }
		off := i * 4
		dst[off] = u8((px >> 24) & 0xff)
		dst[off + 1] = u8((px >> 16) & 0xff)
		dst[off + 2] = u8((px >> 8) & 0xff)
		dst[off + 3] = u8(px & 0xff)
	}
	return int(byte_len_u64)
}

// destroy releases the owned pixel buffer idempotently under -gc none.
pub fn (mut s Surface) destroy() {
	if !s.initialized {
		return
	}
	s.initialized = false
	s.pixels.destroy()
	s = Surface{}
}

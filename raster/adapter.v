// Headless SoftwareWindowAdapter bridging app.raster (Surface + SoftwareRasterizer)
// to app.ui.WindowAdapterRef, implementing both present_fn (RenderList) and
// present_damaged_fn (RenderFrameView + disjoint dirty rects).
module raster

import app.ui
import base.context as bctx
import base.errors
import memory

// SoftwareAdapterConfig configures a SoftwareWindowAdapter. Zero value fails closed.
pub struct SoftwareAdapterConfig {
pub:
	width      i32
	height     i32
	max_events int
	thread_id  u64
	raster     RasterConfig
}

// validate enforces positive dimensions, event capacity, non-zero UI thread_id, and valid RasterConfig.
pub fn (c SoftwareAdapterConfig) validate() ! {
	if c.width <= 0 || c.height <= 0 || c.max_events <= 0 || c.thread_id == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid software window adapter config')
	}
	c.raster.validate()!
}

// SoftwareWindowAdapter owns a Surface, SoftwareRasterizer, and bounded input event ring queue,
// exposing a ui.WindowAdapterRef vtable for app.ui.open_window().
// Single owner on the UI thread; keep address stable while Window is open; call destroy() idempotently.
pub struct SoftwareWindowAdapter {
mut:
	surf             Surface
	rast             SoftwareRasterizer
	events           memory.Buffer[ui.UiEvent]
	ev_head          int
	ev_len           int
	tid              u64
	presented_cnt    u64
	damaged_cnt      u64
	last_pass_report RenderPassReport
	closed           bool
	initialized      bool
}

// new_software_window_adapter allocates the Surface, SoftwareRasterizer, and bounded event queue.
pub fn new_software_window_adapter(cfg SoftwareAdapterConfig) !SoftwareWindowAdapter {
	cfg.validate()!
	mut surf := new_surface(cfg.width, cfg.height)!
	mut rast := new_software_rasterizer(cfg.raster) or {
		surf.destroy()
		return err
	}
	events := memory.buffer[ui.UiEvent](cfg.max_events) or {
		errors.destroy_error(err)
		rast.destroy()
		surf.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'software adapter event queue allocation failed')
	}
	return SoftwareWindowAdapter{
		surf:        surf
		rast:        rast
		events:      events
		ev_head:     0
		ev_len:      0
		tid:         cfg.thread_id
		closed:      false
		initialized: true
	}
}

// is_valid reports whether a is initialized and open.
pub fn (a &SoftwareWindowAdapter) is_valid() bool {
	return a.initialized && !a.closed && a.surf.is_valid() && a.rast.is_valid()
}

// surface returns a read-only pointer to the owned RGBA8 framebuffer.
pub fn (a &SoftwareWindowAdapter) surface() &Surface {
	return &a.surf
}

// presented_frames returns the total number of presented frames (full + damaged).
pub fn (a &SoftwareWindowAdapter) presented_frames() u64 {
	return a.presented_cnt
}

// damaged_frames returns the number of frames submitted via present_damaged_fn.
pub fn (a &SoftwareWindowAdapter) damaged_frames() u64 {
	return a.damaged_cnt
}

// last_report returns the RenderPassReport from the most recent damaged present call.
pub fn (a &SoftwareWindowAdapter) last_report() RenderPassReport {
	return a.last_pass_report
}

// set_thread_id updates the thread ID reported by thread_id_fn (useful for deterministic affinity tests).
pub fn (mut a SoftwareWindowAdapter) set_thread_id(tid u64) ! {
	if !a.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized software adapter')
	}
	if tid == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'thread id must be non-zero')
	}
	a.tid = tid
}

// push_event enqueues a validated UiEvent into the bounded FIFO ring buffer.
pub fn (mut a SoftwareWindowAdapter) push_event(ev ui.UiEvent) ! {
	if !a.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized software adapter')
	}
	if a.closed {
		return errors.new_literal(err_closed, .closed, 'software adapter is closed')
	}
	ev.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid ui event')
	}
	cap := a.events.len()
	if a.ev_len >= cap {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'software adapter event queue full')
	}
	slot := (a.ev_head + a.ev_len) % cap
	a.events.set(slot, ev)!
	a.ev_len++
}

fn sw_adapter_poll(self voidptr, mut ctx bctx.Context, mut out_event ui.UiEvent) !bool {
	_ = ctx
	mut a := unsafe { &SoftwareWindowAdapter(self) }
	if !a.initialized || a.closed {
		return errors.new_literal(err_closed, .closed, 'software adapter is closed')
	}
	if a.ev_len == 0 {
		return false
	}
	ev := a.events.at(a.ev_head)!
	a.ev_head = (a.ev_head + 1) % a.events.len()
	a.ev_len--
	out_event = ev
	return true
}

fn sw_adapter_present(self voidptr, frame &ui.RenderList) ! {
	mut a := unsafe { &SoftwareWindowAdapter(self) }
	if !a.initialized || a.closed {
		return errors.new_literal(err_closed, .closed, 'software adapter is closed')
	}
	a.rast.render_list(mut a.surf, frame)!
	a.presented_cnt++
	a.last_pass_report = RenderPassReport{
		used_partial_damage: false
		rects_rendered:      1
		full_redraw:         true
	}
}

fn sw_adapter_present_damaged(self voidptr, frame &ui.RenderFrameView, dirty []ui.Rect, full_redraw bool) ! {
	mut a := unsafe { &SoftwareWindowAdapter(self) }
	if !a.initialized || a.closed {
		return errors.new_literal(err_closed, .closed, 'software adapter is closed')
	}
	rep := a.rast.render_frame_damaged(mut a.surf, frame, dirty, full_redraw)!
	a.presented_cnt++
	a.damaged_cnt++
	a.last_pass_report = rep
}

fn sw_adapter_tid(self voidptr) u64 {
	a := unsafe { &SoftwareWindowAdapter(self) }
	return a.tid
}

fn sw_adapter_close(self voidptr) ! {
	mut a := unsafe { &SoftwareWindowAdapter(self) }
	if !a.initialized || a.closed {
		return errors.new_literal(err_closed, .closed, 'software adapter is already closed')
	}
	a.closed = true
}

// adapter_ref builds a borrowed ui.WindowAdapterRef bound to a.
// Caller must keep a alive at a stable address until the owning ui.Window is destroyed.
pub fn (mut a SoftwareWindowAdapter) adapter_ref() !ui.WindowAdapterRef {
	if !a.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized or closed software adapter')
	}
	return ui.WindowAdapterRef{
		self:               voidptr(&a)
		name:               'app.raster.software'
		poll_fn:            sw_adapter_poll
		present_fn:         sw_adapter_present
		present_damaged_fn: sw_adapter_present_damaged
		thread_id_fn:       sw_adapter_tid
		close_fn:           sw_adapter_close
	}
}

// destroy releases the owned Surface, SoftwareRasterizer, and event queue idempotently under -gc none.
pub fn (mut a SoftwareWindowAdapter) destroy() {
	if !a.initialized {
		return
	}
	a.initialized = false
	a.surf.destroy()
	a.rast.destroy()
	a.events.destroy()
	a = SoftwareWindowAdapter{}
}

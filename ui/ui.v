// Module ui separates pure state-backed UI model transitions from deterministic
// row/column layout, immediate/retained render command lists, WCAG accessibility
// validation, keyboard focus traversal, and UI-thread-affinity window adapters.
module ui

import app
import base.context as bctx
import base.errors
import codec.text
import memory
import state
import sync

// Local stable error codes for module app.ui (160100..160199).
pub const err_invalid_config = 160101
pub const err_uninitialized = 160102
pub const err_invalid_input = 160103
pub const err_thread_affinity = 160104
pub const err_not_found = 160105
pub const err_duplicate_node = 160106
pub const err_limit_exceeded = 160107
pub const err_adapter_unavailable = 160108
pub const err_layout_overflow = 160109
pub const err_accessibility_invalid = 160110
pub const err_closed = 160111
pub const err_canceled = 160112

// EventKind classifies normalized UI input and window events. Zero value .unset fails closed.
pub enum EventKind {
	unset
	key_down
	key_up
	text_input
	pointer_move
	pointer_down
	pointer_up
	focus_next
	focus_prev
	resize
	close_request
	scroll_wheel
	ime_preedit
	ime_commit
}

// LayoutDirection selects row or column child layout progression. Zero value .unset fails closed.
pub enum LayoutDirection {
	unset
	row
	column
}

// SizeMode selects fixed, fill, or content-derived node sizing. Zero value .unset fails closed.
pub enum SizeMode {
	unset
	fixed
	fill
	content
}

// AlignMode selects cross-axis child alignment. Zero value .unset fails closed.
pub enum AlignMode {
	unset
	start
	center
	end
	stretch
}

// RenderMode selects immediate re-emission vs retained revision caching. Zero value .unset fails closed.
pub enum RenderMode {
	unset
	immediate
	retained
}

// A11yRole identifies the WCAG accessibility role of a UI node. Zero value .unset fails closed.
pub enum A11yRole {
	unset
	window
	container
	button
	text
	input
	list
	list_item
	checkbox
	heading
	dialog
}

// DrawCmdKind classifies backend-independent rendering commands in RenderList. Zero value .unset fails closed.
pub enum DrawCmdKind {
	unset
	fill_rect
	draw_border
	draw_text
	clip_push
	clip_pop
}

// Rect is an axis-aligned integer rectangle with non-negative width and height.
pub struct Rect {
pub:
	x      i32
	y      i32
	width  i32
	height i32
}

// validate rejects negative dimensions or overflowing right/bottom bounds.
pub fn (r Rect) validate() ! {
	if r.width < 0 || r.height < 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'rect dimensions must be non-negative')
	}
	if r.x >= 0 {
		sum_x := memory.checked_add_u64(u64(r.x), u64(r.width)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_layout_overflow, .limit_exceeded, 'rect x+width overflow')
		}
		if sum_x > u64(max_i32) {
			return errors.new_literal(err_layout_overflow, .limit_exceeded, 'rect exceeds i32 coordinate space')
		}
	}
	if r.y >= 0 {
		sum_y := memory.checked_add_u64(u64(r.y), u64(r.height)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_layout_overflow, .limit_exceeded, 'rect y+height overflow')
		}
		if sum_y > u64(max_i32) {
			return errors.new_literal(err_layout_overflow, .limit_exceeded, 'rect exceeds i32 coordinate space')
		}
	}
}

// contains_rect reports whether inner fits completely inside r.
pub fn (r Rect) contains_rect(inner Rect) bool {
	if r.width < 0 || r.height < 0 || inner.width < 0 || inner.height < 0 {
		return false
	}
	return i64(inner.x) >= i64(r.x) && i64(inner.y) >= i64(r.y)
		&& i64(inner.x) + i64(inner.width) <= i64(r.x) + i64(r.width)
		&& i64(inner.y) + i64(inner.height) <= i64(r.y) + i64(r.height)
}

// SizeConstraint declares explicit sizing rules along one axis.
// Zero value fails closed on validate().
pub struct SizeConstraint {
pub:
	mode      SizeMode
	value     i32
	min_value i32
	max_value i32
}

// validate verifies non-unset mode and ordered non-negative bounds.
pub fn (s SizeConstraint) validate() ! {
	if s.mode == .unset || s.value < 0 || s.min_value < 0 || s.max_value < 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid size constraint')
	}
	if s.max_value > 0 && s.min_value > s.max_value {
		return errors.new_literal(err_invalid_config, .invalid_input, 'size constraint min exceeds max')
	}
	if s.mode == .fixed && s.value == 0 && s.min_value == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'fixed size constraint requires positive value')
	}
}

// A11yProps holds explicit WCAG accessibility metadata for a UI node.
// Interactive roles (.button, .input, .checkbox) require a non-empty valid UTF-8 label.
pub struct A11yProps {
pub:
	role        A11yRole
	label       string
	focusable   bool
	tab_index   i32
	disabled    bool
	live_polite bool
}

// validate enforces non-unset role, valid UTF-8 label, and mandatory labels on interactive controls.
pub fn (a A11yProps) validate() ! {
	if a.role == .unset {
		return errors.new_literal(err_accessibility_invalid, .invalid_input, 'unset accessibility role')
	}
	if a.label.len > 0 {
		_ = text.view(a.label) or {
			errors.destroy_error(err)
			return errors.new_literal(err_accessibility_invalid, .invalid_input, 'invalid utf-8 accessibility label')
		}
	}
	is_interactive := a.role == .button || a.role == .input || a.role == .checkbox
	if is_interactive && a.label.len == 0 {
		return errors.new_literal(err_accessibility_invalid, .invalid_input, 'interactive widget requires non-empty accessibility label')
	}
}

// UiEvent is a value-type normalized input event passed to pure model reducers.
pub struct UiEvent {
pub:
	kind       EventKind
	target_id  u32
	key_code   u32
	codepoint  u32
	pointer_x  i32
	pointer_y  i32
	viewport_w i32
	viewport_h i32
	scroll_dx  i32
	scroll_dy  i32
	modifiers  u16
}

// validate rejects .unset EventKind or negative resize dimensions.
pub fn (e UiEvent) validate() ! {
	if e.kind == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'unset ui event kind')
	}
	if e.kind == .resize && (e.viewport_w < 0 || e.viewport_h < 0) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'negative resize viewport')
	}
}

// ModelUpdateFn[S] is a pure state reducer delegating side effects to state.EffectCollector.
pub type ModelUpdateFn[S] = fn (&S, &state.Event[UiEvent], mut state.EffectCollector, voidptr) !S

// apply_model_update validates event.payload and executes a pure state.transition[S, UiEvent],
// forwarding invariant so TransitionConfig{ invariant_policy: .required } is fully supported.
pub fn apply_model_update[S](current S, rev state.Revision, event state.Event[UiEvent], cfg state.TransitionConfig, update_fn ModelUpdateFn[S], invariant state.InvariantFn[S], user_data voidptr) !state.Transition[S] {
	event.payload.validate()!
	return state.transition[S, UiEvent](current, rev, event, cfg, update_fn, invariant,
		user_data)
}

// PaintStyle describes backend-independent RGBA8 paint styling aligned with app.raster.
// Value type with zero heap allocations. When has_style is false (default in NodeSpec),
// styling is inactive so existing consumers experience zero drift.
pub struct PaintStyle {
pub:
	fill_rgba       u32
	border_rgba     u32
	border_width_px i32
	radius_tl       u16
	radius_tr       u16
	radius_br       u16
	radius_bl       u16
	shadow_rgba     u32
	shadow_blur_px  i32
	shadow_off_x_px i32
	shadow_off_y_px i32
	opacity_u8      u8
	has_style       bool
}

// validate rejects negative border width or shadow blur when has_style is true.
pub fn (p PaintStyle) validate() ! {
	if !p.has_style {
		return
	}
	if p.border_width_px < 0 || p.shadow_blur_px < 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'paint style border width and shadow blur must be non-negative')
	}
}

// NodeSpec describes one UI layout and accessibility node to insert into View.
pub struct NodeSpec {
pub:
	id        u32
	parent_id u32
	direction LayoutDirection
	align     AlignMode
	width     SizeConstraint
	height    SizeConstraint
	padding   i32
	gap       i32
	text      string
	a11y      A11yProps
	style     PaintStyle
}

// validate enforces positive id, valid layout/size/a11y/style policies, non-negative spacing, and valid UTF-8 text.
pub fn (n NodeSpec) validate() ! {
	if n.id == 0 || n.id == n.parent_id || n.direction == .unset || n.align == .unset
		|| n.padding < 0 || n.gap < 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid ui node spec')
	}
	n.width.validate()!
	n.height.validate()!
	n.a11y.validate()!
	n.style.validate()!
	if n.text.len > 0 {
		_ = text.view(n.text) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_input, .invalid_input, 'invalid utf-8 node text')
		}
	}
}

// ViewConfig configures a bounded deterministic UI View tree.
// Zero value fails closed on validate().
pub struct ViewConfig {
pub:
	max_nodes         int
	render_mode       RenderMode
	glyph_cell_width  i32
	glyph_cell_height i32
	max_text_bytes    int
}

// validate rejects .unset RenderMode or non-positive limits/cell dimensions.
pub fn (c ViewConfig) validate() ! {
	if c.max_nodes <= 0 || c.render_mode == .unset || c.glyph_cell_width <= 0
		|| c.glyph_cell_height <= 0 || c.max_text_bytes <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid ui view config')
	}
}

struct StoredNode {
	id         u32
	parent_id  u32
	parent_idx int
	direction  LayoutDirection
	align      AlignMode
	width      SizeConstraint
	height     SizeConstraint
	padding    i32
	gap        i32
	a11y_role  A11yRole
	focusable  bool
	tab_index  i32
	disabled   bool
	live       bool
	style      PaintStyle
mut:
	text  string
	label string
}

// LayoutEntry pairs a node ID with its computed layout Rect.
pub struct LayoutEntry {
pub:
	node_id u32
	rect    Rect
}

// LayoutResult owns the computed layout rectangles for a View and viewport.
// Single owner; call destroy() idempotently under -gc none.
pub struct LayoutResult {
pub:
	viewport Rect
	revision u64
mut:
	entries     []LayoutEntry
	initialized bool
}

// is_valid reports whether lr is initialized.
pub fn (lr &LayoutResult) is_valid() bool {
	return lr.initialized
}

// len returns the number of laid-out nodes.
pub fn (lr &LayoutResult) len() int {
	return lr.entries.len
}

// rect_of returns the computed Rect for node_id, or none if absent.
pub fn (lr &LayoutResult) rect_of(node_id u32) ?Rect {
	if !lr.initialized {
		return none
	}
	for e in lr.entries {
		if e.node_id == node_id {
			return e.rect
		}
	}
	return none
}

// destroy releases entries idempotently under -gc none.
pub fn (mut lr LayoutResult) destroy() {
	if !lr.initialized {
		return
	}
	lr.initialized = false
	if lr.entries.cap > 0 {
		unsafe { lr.entries.free() }
	}
	lr = LayoutResult{}
}

struct DrawCmd {
	kind    DrawCmdKind
	node_id u32
	rect    Rect
	role    A11yRole
	style   PaintStyle
mut:
	text_val string
}

// DrawCmdView is a 0-heap borrowed view of one render primitive inside a RenderList or RenderFrameView.
// Valid only until the originating RenderList.destroy() or View/LayoutWorkspace mutation/destroy;
// never free its text string.
pub struct DrawCmdView {
pub:
	kind    DrawCmdKind
	node_id u32
	rect    Rect
	role    A11yRole
	text    string
	style   PaintStyle
}

// RenderFrameView is a non-owning borrowed view of a frame's draw commands backed by a LayoutWorkspace
// and the originating View's stored node text. Valid only until View is mutated/destroyed or the
// backing LayoutWorkspace is reused/destroyed. Has no destroy() method; never free its strings.
pub struct RenderFrameView {
pub:
	revision u64
	viewport Rect
mut:
	cmds  memory.View[DrawCmdView]
	valid bool
}

// is_valid reports whether f references a live borrowed command slice.
pub fn (f &RenderFrameView) is_valid() bool {
	return f.valid && f.cmds.is_valid()
}

// len returns the number of borrowed render commands in f.
pub fn (f &RenderFrameView) len() int {
	if !f.is_valid() {
		return 0
	}
	return f.cmds.len()
}

// at returns the borrowed DrawCmdView at index or fails closed on uninitialized/out-of-bounds.
pub fn (f &RenderFrameView) at(index int) !DrawCmdView {
	if !f.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized render frame view')
	}
	if index < 0 || index >= f.cmds.len() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'render frame command index out of bounds')
	}
	return f.cmds.at(index) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'render frame command index out of bounds')
	}
}

// commands_view returns the underlying read-only memory.View[DrawCmdView].
pub fn (f &RenderFrameView) commands_view() memory.View[DrawCmdView] {
	if !f.is_valid() {
		return memory.View[DrawCmdView]{}
	}
	return f.cmds
}

// LayoutWorkspace owns preallocated fixed-size scratch buffers for O(N) zero-alloc steady-state
// layout and borrowed RenderFrameView emission. Single owner; call destroy() idempotently under -gc none.
pub struct LayoutWorkspace {
mut:
	max_nodes_cap int
	node_len      int
	cmd_len       int
	last_revision u64
	last_viewport Rect
	rects         memory.Buffer[Rect]
	first_child   memory.Buffer[i32]
	last_child    memory.Buffer[i32]
	next_sibling  memory.Buffer[i32]
	cmds          memory.Buffer[DrawCmdView]
	initialized   bool
}

// new_layout_workspace allocates fixed-size O(N) layout and command buffers for up to max_nodes nodes.
pub fn new_layout_workspace(max_nodes int) !LayoutWorkspace {
	if max_nodes <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'layout workspace max_nodes must be positive')
	}
	max_cmds_u64 := memory.checked_mul_u64(u64(max_nodes), 3) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout workspace command capacity overflow')
	}
	if max_cmds_u64 > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout workspace command capacity exceeds max_int')
	}
	max_cmds := int(max_cmds_u64)

	mut rects := memory.buffer[Rect](max_nodes) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout workspace rects allocation failed')
	}
	mut first_child := memory.buffer[i32](max_nodes) or {
		errors.destroy_error(err)
		rects.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout workspace first_child allocation failed')
	}
	mut last_child := memory.buffer[i32](max_nodes) or {
		errors.destroy_error(err)
		first_child.destroy()
		rects.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout workspace last_child allocation failed')
	}
	mut next_sibling := memory.buffer[i32](max_nodes) or {
		errors.destroy_error(err)
		last_child.destroy()
		first_child.destroy()
		rects.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout workspace next_sibling allocation failed')
	}
	cmds := memory.buffer[DrawCmdView](max_cmds) or {
		errors.destroy_error(err)
		next_sibling.destroy()
		last_child.destroy()
		first_child.destroy()
		rects.destroy()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout workspace cmds allocation failed')
	}
	return LayoutWorkspace{
		max_nodes_cap: max_nodes
		node_len:      0
		cmd_len:       0
		rects:         rects
		first_child:   first_child
		last_child:    last_child
		next_sibling:  next_sibling
		cmds:          cmds
		initialized:   true
	}
}

// is_valid reports whether ws owns live scratch buffers.
pub fn (ws &LayoutWorkspace) is_valid() bool {
	return ws.initialized && ws.rects.is_valid() && ws.cmds.is_valid()
}

// max_nodes returns the preallocated node capacity of ws.
pub fn (ws &LayoutWorkspace) max_nodes() int {
	if !ws.is_valid() {
		return 0
	}
	return ws.max_nodes_cap
}

// node_count returns the number of nodes laid out in the last successful pass.
pub fn (ws &LayoutWorkspace) node_count() int {
	if !ws.is_valid() {
		return 0
	}
	return ws.node_len
}

// rect_at returns the laid-out Rect for node index in [0, ws.node_count()).
pub fn (ws &LayoutWorkspace) rect_at(index int) !Rect {
	if !ws.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized layout workspace')
	}
	if index < 0 || index >= ws.node_len {
		return errors.new_literal(err_invalid_input, .invalid_input, 'layout workspace rect index out of bounds')
	}
	return ws.rects.at(index) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'layout workspace rect index out of bounds')
	}
}

// destroy frees all preallocated workspace buffers idempotently under -gc none.
pub fn (mut ws LayoutWorkspace) destroy() {
	if !ws.initialized {
		return
	}
	ws.initialized = false
	ws.rects.destroy()
	ws.first_child.destroy()
	ws.last_child.destroy()
	ws.next_sibling.destroy()
	ws.cmds.destroy()
	ws = LayoutWorkspace{}
}

// RenderList owns a deterministic sequence of render commands generated for a frame.
// Single owner; call destroy() idempotently under -gc none.
pub struct RenderList {
pub:
	revision      u64
	viewport      Rect
	from_retained bool
mut:
	cmds        []DrawCmd
	initialized bool
}

// is_valid reports whether rl is initialized.
pub fn (rl &RenderList) is_valid() bool {
	return rl.initialized
}

// len returns the number of render commands.
pub fn (rl &RenderList) len() int {
	return rl.cmds.len
}

// at returns a borrowed DrawCmdView at index (valid until rl.destroy()) or err_invalid_input if out of bounds.
pub fn (rl &RenderList) at(index int) !DrawCmdView {
	if !rl.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized render list')
	}
	if index < 0 || index >= rl.cmds.len {
		return errors.new_literal(err_invalid_input, .invalid_input, 'render command index out of bounds')
	}
	c := rl.cmds[index]
	return DrawCmdView{
		kind:    c.kind
		node_id: c.node_id
		rect:    c.rect
		role:    c.role
		text:    c.text_val
		style:   c.style
	}
}

// destroy frees owned draw command text and backing slice idempotently under -gc none.
pub fn (mut rl RenderList) destroy() {
	if !rl.initialized {
		return
	}
	rl.initialized = false
	for i := 0; i < rl.cmds.len; i++ {
		if rl.cmds[i].text_val.len > 0 {
			unsafe { rl.cmds[i].text_val.free() }
		}
	}
	if rl.cmds.cap > 0 {
		unsafe { rl.cmds.free() }
	}
	rl = RenderList{}
}

// View holds a bounded widget/layout/accessibility tree and optional retained render cache.
// Single owner; call destroy() idempotently under -gc none.
pub struct View {
mut:
	cfg              ViewConfig
	nodes            []StoredNode
	rev              u64
	cached_rev       u64
	cached_viewport  Rect
	has_cache        bool
	cached_cmds      []DrawCmd
	retained_hit_cnt u64
	initialized      bool
}

fn count_graphemes(s string) i32 {
	if s == '' {
		return 0
	}
	tv := text.view(s) or {
		errors.destroy_error(err)
		return 0
	}
	mut it := tv.graphemes()
	mut cnt := i32(0)
	for {
		_ = it.next() or { break }
		cnt++
	}
	return cnt
}

fn clamp_size(raw i32, c SizeConstraint, avail i32) i32 {
	mut s := raw
	if c.min_value > 0 && s < c.min_value {
		s = c.min_value
	}
	if c.max_value > 0 && s > c.max_value {
		s = c.max_value
	}
	if s > avail {
		s = avail
	}
	if s < 0 {
		s = 0
	}
	return s
}

fn measure_node_axis(node StoredNode, is_width bool, avail i32, cell_w i32, cell_h i32) !i32 {
	c := if is_width { node.width } else { node.height }
	match c.mode {
		.fixed {
			return clamp_size(c.value, c, avail)
		}
		.fill {
			return clamp_size(avail, c, avail)
		}
		.content {
			pad2 := memory.checked_mul_u64(u64(node.padding), 2) or {
				errors.destroy_error(err)
				return errors.new_literal(err_layout_overflow, .limit_exceeded, 'padding overflow')
			}
			if is_width {
				g := count_graphemes(node.text)
				tw := memory.checked_mul_u64(u64(g), u64(cell_w)) or {
					errors.destroy_error(err)
					return errors.new_literal(err_layout_overflow, .limit_exceeded, 'text width overflow')
				}
				tot := memory.checked_add_u64(tw, pad2) or {
					errors.destroy_error(err)
					return errors.new_literal(err_layout_overflow, .limit_exceeded, 'content width overflow')
				}
				if tot > u64(max_i32) {
					return errors.new_literal(err_layout_overflow, .limit_exceeded, 'content width exceeds i32')
				}
				return clamp_size(i32(tot), c, avail)
			}
			th := if node.text == '' { u64(0) } else { u64(cell_h) }
			tot := memory.checked_add_u64(th, pad2) or {
				errors.destroy_error(err)
				return errors.new_literal(err_layout_overflow, .limit_exceeded, 'content height overflow')
			}
			if tot > u64(max_i32) {
				return errors.new_literal(err_layout_overflow, .limit_exceeded, 'content height exceeds i32')
			}
			return clamp_size(i32(tot), c, avail)
		}
		else {
			return errors.new_literal(err_invalid_config, .invalid_input, 'unset size mode')
		}
	}
}

fn free_draw_cmds(mut cmds []DrawCmd) {
	for i := 0; i < cmds.len; i++ {
		if cmds[i].text_val.len > 0 {
			unsafe { cmds[i].text_val.free() }
		}
	}
	if cmds.cap > 0 {
		unsafe { cmds.free() }
	}
}

fn clone_draw_cmds(src []DrawCmd) []DrawCmd {
	mut dst := []DrawCmd{cap: src.len}
	unsafe { dst.flags.set(.noslices) }
	for c in src {
		dst << DrawCmd{
			kind:     c.kind
			node_id:  c.node_id
			rect:     c.rect
			role:     c.role
			style:    c.style
			text_val: if c.text_val == '' { '' } else { c.text_val.clone() }
		}
	}
	return dst
}

fn ensure_ui_event_instantiated() {
	_ = state.Event[UiEvent]{}
}

// new_view constructs a bounded View from validated ViewConfig.
pub fn new_view(cfg ViewConfig) !View {
	ensure_ui_event_instantiated()
	cfg.validate()!
	mut nodes := []StoredNode{cap: cfg.max_nodes}
	unsafe { nodes.flags.set(.noslices) }
	return View{
		cfg:         cfg
		nodes:       nodes
		rev:         1
		initialized: true
	}
}

// is_valid reports whether v is initialized.
pub fn (v &View) is_valid() bool {
	return v.initialized
}

// node_count returns the number of nodes in v.
pub fn (v &View) node_count() int {
	return v.nodes.len
}

// revision returns the monotonic tree mutation revision.
pub fn (v &View) revision() u64 {
	return v.rev
}

// retained_hits returns the number of retained-mode cache hits served by render().
pub fn (v &View) retained_hits() u64 {
	return v.retained_hit_cnt
}

// add_node validates and inserts one NodeSpec into v (error-atomic).
pub fn (mut v View) add_node(spec NodeSpec) ! {
	if !v.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	spec.validate()!
	if v.nodes.len >= v.cfg.max_nodes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'ui node limit exceeded')
	}
	if spec.text.len > v.cfg.max_text_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'ui node text exceeds max_text_bytes')
	}
	for n in v.nodes {
		if n.id == spec.id {
			return errors.new_literal(err_duplicate_node, .conflict, 'duplicate ui node id')
		}
	}
	mut parent_idx := -1
	if spec.parent_id == 0 {
		for n in v.nodes {
			if n.parent_idx == -1 {
				return errors.new_literal(err_invalid_input, .invalid_input, 'view already has a root node')
			}
		}
	} else {
		mut found := false
		for i, n in v.nodes {
			if n.id == spec.parent_id {
				parent_idx = i
				found = true
				break
			}
		}
		if !found {
			return errors.new_literal(err_not_found, .not_found, 'parent ui node not found')
		}
	}
	text_copy := if spec.text == '' { '' } else { spec.text.clone() }
	label_copy := if spec.a11y.label == '' { '' } else { spec.a11y.label.clone() }
	v.nodes << StoredNode{
		id:         spec.id
		parent_id:  spec.parent_id
		parent_idx: parent_idx
		direction:  spec.direction
		align:      spec.align
		width:      spec.width
		height:     spec.height
		padding:    spec.padding
		gap:        spec.gap
		a11y_role:  spec.a11y.role
		focusable:  spec.a11y.focusable
		tab_index:  spec.a11y.tab_index
		disabled:   spec.a11y.disabled
		live:       spec.a11y.live_polite
		style:      spec.style
		text:       text_copy
		label:      label_copy
	}
	v.rev++
	v.has_cache = false
}

fn compute_layout_core(v &View, viewport Rect, mut rects memory.Buffer[Rect], mut first_child memory.Buffer[i32], mut last_child memory.Buffer[i32], mut next_sibling memory.Buffer[i32]) ! {
	n := v.nodes.len
	if n == 0 {
		return
	}
	for i := 0; i < n; i++ {
		first_child.set(i, i32(-1))!
		last_child.set(i, i32(-1))!
		next_sibling.set(i, i32(-1))!
	}
	for i := 0; i < n; i++ {
		p := v.nodes[i].parent_idx
		if p >= 0 {
			fc := first_child.at(p)!
			if fc == -1 {
				first_child.set(p, i32(i))!
				last_child.set(p, i32(i))!
			} else {
				lc := int(last_child.at(p)!)
				next_sibling.set(lc, i32(i))!
				last_child.set(p, i32(i))!
			}
		}
	}

	rw := measure_node_axis(v.nodes[0], true, viewport.width, v.cfg.glyph_cell_width,
		v.cfg.glyph_cell_height)!
	rh := measure_node_axis(v.nodes[0], false, viewport.height, v.cfg.glyph_cell_width,
		v.cfg.glyph_cell_height)!
	root_rect := Rect{
		x:      viewport.x
		y:      viewport.y
		width:  rw
		height: rh
	}
	root_rect.validate()!
	rects.set(0, root_rect)!

	for p_idx := 0; p_idx < n; p_idx++ {
		fc := first_child.at(p_idx)!
		if fc == -1 {
			continue
		}
		p_rect := rects.at(p_idx)!
		p_node := v.nodes[p_idx]
		pad2 := i64(p_node.padding) * 2
		if i64(p_rect.width) < pad2 || i64(p_rect.height) < pad2 {
			return errors.new_literal(err_layout_overflow, .limit_exceeded, 'parent padding exceeds parent dimensions')
		}
		inner_x := p_rect.x + p_node.padding
		inner_y := p_rect.y + p_node.padding
		inner_w := p_rect.width - p_node.padding * 2
		inner_h := p_rect.height - p_node.padding * 2
		inner_rect := Rect{
			x:      inner_x
			y:      inner_y
			width:  inner_w
			height: inner_h
		}

		is_row := p_node.direction == .row
		main_avail := if is_row { inner_w } else { inner_h }
		cross_avail := if is_row { inner_h } else { inner_w }

		mut child_cnt := 0
		mut used_main := i64(0)
		mut fill_cnt := 0
		mut c_idx := fc
		for c_idx != -1 {
			child_cnt++
			c_node := v.nodes[int(c_idx)]
			main_c := if is_row { c_node.width } else { c_node.height }
			if main_c.mode == .fill {
				fill_cnt++
			} else {
				sz := measure_node_axis(c_node, is_row, main_avail, v.cfg.glyph_cell_width,
					v.cfg.glyph_cell_height)!
				used_main += i64(sz)
			}
			c_idx = next_sibling.at(int(c_idx))!
		}
		total_gap := i64(p_node.gap) * i64(child_cnt - 1)
		rem_main := i64(main_avail) - used_main - total_gap
		rem_pos := if rem_main > 0 { rem_main } else { i64(0) }
		fill_share := if fill_cnt > 0 { i32(rem_pos / i64(fill_cnt)) } else { i32(0) }
		fill_rem := if fill_cnt > 0 { i32(rem_pos % i64(fill_cnt)) } else { i32(0) }

		mut cursor := i64(if is_row { inner_x } else { inner_y })
		mut fill_seen := 0
		c_idx = fc
		for c_idx != -1 {
			c_node := v.nodes[int(c_idx)]
			main_c := if is_row { c_node.width } else { c_node.height }
			cross_c := if is_row { c_node.height } else { c_node.width }
			mut main_sz := i32(0)
			if main_c.mode == .fill {
				extra := if fill_seen == fill_cnt - 1 { fill_rem } else { i32(0) }
				fill_seen++
				main_sz = clamp_size(fill_share + extra, main_c, main_avail)
			} else {
				main_sz = measure_node_axis(c_node, is_row, main_avail, v.cfg.glyph_cell_width,
					v.cfg.glyph_cell_height)!
			}
			mut cross_sz := i32(0)
			if cross_c.mode == .fill || p_node.align == .stretch {
				cross_sz = clamp_size(cross_avail, cross_c, cross_avail)
			} else {
				cross_sz = measure_node_axis(c_node, !is_row, cross_avail, v.cfg.glyph_cell_width,
					v.cfg.glyph_cell_height)!
			}
			cross_start := i64(if is_row { inner_y } else { inner_x })
			mut cross_pos := cross_start
			match p_node.align {
				.center { cross_pos = cross_start + i64(cross_avail - cross_sz) / 2 }
				.end { cross_pos = cross_start + i64(cross_avail - cross_sz) }
				else { cross_pos = cross_start }
			}
			if cursor < i64(min_i32) || cursor > i64(max_i32) || cross_pos < i64(min_i32)
				|| cross_pos > i64(max_i32) {
				return errors.new_literal(err_layout_overflow, .limit_exceeded, 'child position overflows i32')
			}
			cr := if is_row {
				Rect{
					x:      i32(cursor)
					y:      i32(cross_pos)
					width:  main_sz
					height: cross_sz
				}
			} else {
				Rect{
					x:      i32(cross_pos)
					y:      i32(cursor)
					width:  cross_sz
					height: main_sz
				}
			}
			cr.validate()!
			if !inner_rect.contains_rect(cr) {
				return errors.new_literal(err_layout_overflow, .limit_exceeded, 'child layout overflows parent inner bounds')
			}
			rects.set(int(c_idx), cr)!
			cursor += i64(main_sz) + i64(p_node.gap)
			c_idx = next_sibling.at(int(c_idx))!
		}
	}
}

// compute_layout_into computes O(N) layout directly into preallocated ws with 0 steady-state allocations.
// Returns the number of laid-out nodes. On failure, ws.node_count() is left at 0 (error-atomic).
pub fn (v &View) compute_layout_into(viewport Rect, mut ws LayoutWorkspace) !int {
	if !v.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	if !ws.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized layout workspace')
	}
	viewport.validate()!
	n := v.nodes.len
	if n > ws.max_nodes_cap {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'view node count exceeds layout workspace capacity')
	}
	ws.node_len = 0
	ws.cmd_len = 0
	if n == 0 {
		ws.last_revision = v.rev
		ws.last_viewport = viewport
		return 0
	}
	compute_layout_core(v, viewport, mut ws.rects, mut ws.first_child, mut ws.last_child, mut
		ws.next_sibling)!
	ws.node_len = n
	ws.last_revision = v.rev
	ws.last_viewport = viewport
	return n
}

// render_into performs O(N) layout and emits a borrowed RenderFrameView backed by ws and v
// with zero steady-state heap allocations. Returned text views borrow directly from v's nodes
// and remain valid only until v is mutated/destroyed or ws is reused/destroyed.
pub fn (v &View) render_into(viewport Rect, mut ws LayoutWorkspace) !RenderFrameView {
	n := v.compute_layout_into(viewport, mut ws)!
	mut cursor := 0
	for i := 0; i < n; i++ {
		node := v.nodes[i]
		r := ws.rects.at(i)!
		ws.cmds.set(cursor, DrawCmdView{
			kind:    .fill_rect
			node_id: node.id
			rect:    r
			role:    node.a11y_role
			style:   node.style
		})!
		cursor++
		ws.cmds.set(cursor, DrawCmdView{
			kind:    .draw_border
			node_id: node.id
			rect:    r
			role:    node.a11y_role
			style:   node.style
		})!
		cursor++
		if node.text != '' {
			ws.cmds.set(cursor, DrawCmdView{
				kind:    .draw_text
				node_id: node.id
				rect:    r
				role:    node.a11y_role
				text:    node.text
				style:   node.style
			})!
			cursor++
		}
	}
	ws.cmd_len = cursor
	cmds_view := ws.cmds.view(0, cursor) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'failed to slice workspace command view')
	}
	return RenderFrameView{
		revision: v.rev
		viewport: viewport
		cmds:     cmds_view
		valid:    true
	}
}

fn copy_rects_to_entries(v &View, rects &memory.Buffer[Rect], mut entries []LayoutEntry) ! {
	n := v.nodes.len
	for i := 0; i < n; i++ {
		r := rects.at(i)!
		entries << LayoutEntry{
			node_id: v.nodes[i].id
			rect:    r
		}
	}
}

// compute_layout deterministically computes O(N) layout Rects for all nodes in v within viewport.
pub fn (v &View) compute_layout(viewport Rect) !LayoutResult {
	if !v.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	viewport.validate()!
	n := v.nodes.len
	mut entries := []LayoutEntry{cap: n}
	unsafe { entries.flags.set(.noslices) }
	if n == 0 {
		return LayoutResult{
			viewport:    viewport
			revision:    v.rev
			entries:     entries
			initialized: true
		}
	}

	mut rects := memory.buffer[Rect](n) or {
		errors.destroy_error(err)
		unsafe { entries.free() }
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout rects allocation failed')
	}
	mut first_child := memory.buffer[i32](n) or {
		errors.destroy_error(err)
		rects.destroy()
		unsafe { entries.free() }
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout first_child allocation failed')
	}
	mut last_child := memory.buffer[i32](n) or {
		errors.destroy_error(err)
		first_child.destroy()
		rects.destroy()
		unsafe { entries.free() }
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout last_child allocation failed')
	}
	mut next_sibling := memory.buffer[i32](n) or {
		errors.destroy_error(err)
		last_child.destroy()
		first_child.destroy()
		rects.destroy()
		unsafe { entries.free() }
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'layout next_sibling allocation failed')
	}

	compute_layout_core(v, viewport, mut rects, mut first_child, mut last_child, mut next_sibling) or {
		next_sibling.destroy()
		last_child.destroy()
		first_child.destroy()
		rects.destroy()
		unsafe { entries.free() }
		return err
	}

	copy_rects_to_entries(v, &rects, mut entries) or {
		next_sibling.destroy()
		last_child.destroy()
		first_child.destroy()
		rects.destroy()
		unsafe { entries.free() }
		return err
	}
	next_sibling.destroy()
	last_child.destroy()
	first_child.destroy()
	rects.destroy()
	return LayoutResult{
		viewport:    viewport
		revision:    v.rev
		entries:     entries
		initialized: true
	}
}

// render produces a deterministic RenderList for viewport, reusing retained cache when enabled and unchanged.
pub fn (mut v View) render(viewport Rect) !RenderList {
	if !v.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	viewport.validate()!
	if v.cfg.render_mode == .retained && v.has_cache && v.cached_rev == v.rev
		&& v.cached_viewport == viewport {
		v.retained_hit_cnt++
		cloned := clone_draw_cmds(v.cached_cmds)
		return RenderList{
			revision:      v.rev
			viewport:      viewport
			from_retained: true
			cmds:          cloned
			initialized:   true
		}
	}

	mut layout := v.compute_layout(viewport)!
	defer {
		layout.destroy()
	}
	mut cmds := []DrawCmd{cap: v.nodes.len * 3}
	unsafe { cmds.flags.set(.noslices) }
	for i := 0; i < v.nodes.len; i++ {
		n := v.nodes[i]
		r := layout.entries[i].rect
		cmds << DrawCmd{
			kind:    .fill_rect
			node_id: n.id
			rect:    r
			role:    n.a11y_role
			style:   n.style
		}
		cmds << DrawCmd{
			kind:    .draw_border
			node_id: n.id
			rect:    r
			role:    n.a11y_role
			style:   n.style
		}
		if n.text != '' {
			cmds << DrawCmd{
				kind:     .draw_text
				node_id:  n.id
				rect:     r
				role:     n.a11y_role
				style:    n.style
				text_val: n.text.clone()
			}
		}
	}
	if v.cfg.render_mode == .retained {
		free_draw_cmds(mut v.cached_cmds)
		v.cached_cmds = clone_draw_cmds(cmds)
		v.cached_rev = v.rev
		v.cached_viewport = viewport
		v.has_cache = true
	}
	return RenderList{
		revision:      v.rev
		viewport:      viewport
		from_retained: false
		cmds:          cmds
		initialized:   true
	}
}

// destroy frees all nodes and cached draw commands idempotently under -gc none.
pub fn (mut v View) destroy() {
	if !v.initialized {
		return
	}
	v.initialized = false
	for i := 0; i < v.nodes.len; i++ {
		if v.nodes[i].text.len > 0 {
			unsafe { v.nodes[i].text.free() }
		}
		if v.nodes[i].label.len > 0 {
			unsafe { v.nodes[i].label.free() }
		}
	}
	if v.nodes.cap > 0 {
		unsafe { v.nodes.free() }
	}
	for i := 0; i < v.cached_cmds.len; i++ {
		if v.cached_cmds[i].text_val.len > 0 {
			unsafe { v.cached_cmds[i].text_val.free() }
		}
	}
	if v.cached_cmds.cap > 0 {
		unsafe { v.cached_cmds.free() }
	}
	v = View{}
}

struct FocusNodeMeta {
	id         u32
	parent_idx i32
	role       A11yRole
}

// ModalFocusTrap records one active A11yRole.dialog focus trap and the focus state to restore on pop.
pub struct ModalFocusTrap {
pub:
	dialog_node_id     u32
	previous_focus_id  u32
	had_previous_focus bool
}

// FocusManager tracks deterministic keyboard focus traversal across enabled focusable nodes of a View,
// with hierarchical ModalFocusTrap support for nested A11yRole.dialog subtrees.
// Single owner; call destroy() idempotently under -gc none.
pub struct FocusManager {
mut:
	nodes           []FocusNodeMeta
	order           []u32
	order_node_idx  []i32
	traps           []ModalFocusTrap
	trap_dialog_idx []i32
	trap_len        int
	cur_index       int
	has_focus       bool
	initialized     bool
}

// new_focus_manager builds a sorted hierarchical keyboard focus order from enabled focusable nodes in v.
pub fn new_focus_manager(v &View) !FocusManager {
	if !v.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	node_cnt := v.nodes.len
	mut nodes := []FocusNodeMeta{cap: node_cnt}
	unsafe { nodes.flags.set(.noslices) }
	mut ok := false
	defer {
		if !ok && nodes.cap > 0 {
			unsafe { nodes.free() }
		}
	}
	for i := 0; i < node_cnt; i++ {
		n := v.nodes[i]
		nodes << FocusNodeMeta{
			id:         n.id
			parent_idx: i32(n.parent_idx)
			role:       n.a11y_role
		}
	}

	mut idxs := []int{cap: node_cnt}
	unsafe { idxs.flags.set(.noslices) }
	defer {
		unsafe { idxs.free() }
	}
	for i := 0; i < node_cnt; i++ {
		n := v.nodes[i]
		if n.focusable && !n.disabled {
			idxs << i
		}
	}
	// Stable insertion sort by (tab_index, insertion_order).
	for i := 1; i < idxs.len; i++ {
		key := idxs[i]
		key_tab := v.nodes[key].tab_index
		mut j := i - 1
		for j >= 0 {
			cur := idxs[j]
			cur_tab := v.nodes[cur].tab_index
			if cur_tab > key_tab || (cur_tab == key_tab && cur > key) {
				idxs[j + 1] = cur
				j--
			} else {
				break
			}
		}
		idxs[j + 1] = key
	}
	mut order := []u32{cap: idxs.len}
	unsafe { order.flags.set(.noslices) }
	defer {
		if !ok && order.cap > 0 {
			unsafe { order.free() }
		}
	}
	mut order_node_idx := []i32{cap: idxs.len}
	unsafe { order_node_idx.flags.set(.noslices) }
	defer {
		if !ok && order_node_idx.cap > 0 {
			unsafe { order_node_idx.free() }
		}
	}
	for idx in idxs {
		order << v.nodes[idx].id
		order_node_idx << i32(idx)
	}
	mut traps := []ModalFocusTrap{len: node_cnt}
	unsafe { traps.flags.set(.noslices) }
	defer {
		if !ok && traps.cap > 0 {
			unsafe { traps.free() }
		}
	}
	mut trap_dialog_idx := []i32{len: node_cnt}
	unsafe { trap_dialog_idx.flags.set(.noslices) }
	defer {
		if !ok && trap_dialog_idx.cap > 0 {
			unsafe { trap_dialog_idx.free() }
		}
	}
	ok = true
	return FocusManager{
		nodes:           nodes
		order:           order
		order_node_idx:  order_node_idx
		traps:           traps
		trap_dialog_idx: trap_dialog_idx
		trap_len:        0
		cur_index:       -1
		has_focus:       false
		initialized:     true
	}
}

fn (fm &FocusManager) is_in_subtree(node_idx i32, root_idx i32) bool {
	mut cur := node_idx
	for steps := 0; cur >= 0 && steps <= fm.nodes.len; steps++ {
		if cur == root_idx {
			return true
		}
		cur = fm.nodes[int(cur)].parent_idx
	}
	return false
}

fn (fm &FocusManager) is_order_slot_active(slot int) bool {
	if slot < 0 || slot >= fm.order.len {
		return false
	}
	if fm.trap_len == 0 {
		return true
	}
	top_dialog_idx := fm.trap_dialog_idx[fm.trap_len - 1]
	return fm.is_in_subtree(fm.order_node_idx[slot], top_dialog_idx)
}

fn (fm &FocusManager) first_active_slot() int {
	for i := 0; i < fm.order.len; i++ {
		if fm.is_order_slot_active(i) {
			return i
		}
	}
	return -1
}

fn (fm &FocusManager) last_active_slot() int {
	for i := fm.order.len - 1; i >= 0; i-- {
		if fm.is_order_slot_active(i) {
			return i
		}
	}
	return -1
}

// is_valid reports whether fm is initialized.
pub fn (fm &FocusManager) is_valid() bool {
	return fm.initialized
}

// modal_trap_depth returns the number of active stacked modal focus traps.
pub fn (fm &FocusManager) modal_trap_depth() int {
	if !fm.initialized {
		return 0
	}
	return fm.trap_len
}

// active_modal_trap returns the top active ModalFocusTrap, or none if no trap is active.
pub fn (fm &FocusManager) active_modal_trap() ?ModalFocusTrap {
	if !fm.initialized || fm.trap_len == 0 {
		return none
	}
	return fm.traps[fm.trap_len - 1]
}

// focusable_count returns the number of enabled focusable nodes in the active traversal scope.
pub fn (fm &FocusManager) focusable_count() int {
	if !fm.initialized {
		return 0
	}
	if fm.trap_len == 0 {
		return fm.order.len
	}
	mut cnt := 0
	for i := 0; i < fm.order.len; i++ {
		if fm.is_order_slot_active(i) {
			cnt++
		}
	}
	return cnt
}

// focused_id returns the currently focused node ID, or none when no node is focused.
pub fn (fm &FocusManager) focused_id() ?u32 {
	if !fm.initialized || !fm.has_focus || fm.cur_index < 0 || fm.cur_index >= fm.order.len {
		return none
	}
	return fm.order[fm.cur_index]
}

// focus_next advances focus to the next enabled focusable node in the active scope (wrapping around).
pub fn (mut fm FocusManager) focus_next() ?u32 {
	if !fm.initialized || fm.order.len == 0 {
		return none
	}
	if !fm.has_focus || !fm.is_order_slot_active(fm.cur_index) {
		first := fm.first_active_slot()
		if first < 0 {
			fm.cur_index = -1
			fm.has_focus = false
			return none
		}
		fm.cur_index = first
		fm.has_focus = true
		return fm.order[fm.cur_index]
	}
	n := fm.order.len
	for step := 1; step <= n; step++ {
		cand := (fm.cur_index + step) % n
		if fm.is_order_slot_active(cand) {
			fm.cur_index = cand
			fm.has_focus = true
			return fm.order[fm.cur_index]
		}
	}
	return none
}

// focus_prev moves focus to the previous enabled focusable node in the active scope (wrapping around).
pub fn (mut fm FocusManager) focus_prev() ?u32 {
	if !fm.initialized || fm.order.len == 0 {
		return none
	}
	if !fm.has_focus || !fm.is_order_slot_active(fm.cur_index) {
		last := fm.last_active_slot()
		if last < 0 {
			fm.cur_index = -1
			fm.has_focus = false
			return none
		}
		fm.cur_index = last
		fm.has_focus = true
		return fm.order[fm.cur_index]
	}
	n := fm.order.len
	for step := 1; step <= n; step++ {
		cand := (fm.cur_index - step + n) % n
		if fm.is_order_slot_active(cand) {
			fm.cur_index = cand
			fm.has_focus = true
			return fm.order[fm.cur_index]
		}
	}
	return none
}

// set_focus explicitly focuses node_id, failing closed with err_not_found if absent, disabled,
// or outside the active modal focus trap subtree.
pub fn (mut fm FocusManager) set_focus(node_id u32) ! {
	if !fm.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized focus manager')
	}
	for i, id in fm.order {
		if id == node_id {
			if !fm.is_order_slot_active(i) {
				return errors.new_literal(err_not_found, .not_found, 'node is outside active modal focus trap')
			}
			fm.cur_index = i
			fm.has_focus = true
			return
		}
	}
	return errors.new_literal(err_not_found, .not_found, 'focusable node not found')
}

// push_modal_trap restricts keyboard focus traversal to the subtree rooted at dialog_node_id,
// which must exist and have A11yRole.dialog. Supports nested dialogs and remembers previous focus.
pub fn (mut fm FocusManager) push_modal_trap(dialog_node_id u32) ! {
	if !fm.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized focus manager')
	}
	mut dialog_idx := -1
	for i := 0; i < fm.nodes.len; i++ {
		if fm.nodes[i].id == dialog_node_id {
			dialog_idx = i
			break
		}
	}
	if dialog_idx < 0 {
		return errors.new_literal(err_not_found, .not_found, 'dialog node not found')
	}
	if fm.nodes[dialog_idx].role != .dialog {
		return errors.new_literal(err_accessibility_invalid, .invalid_input, 'modal focus trap requires A11yRole.dialog node')
	}
	for i := 0; i < fm.trap_len; i++ {
		if fm.traps[i].dialog_node_id == dialog_node_id {
			return errors.new_literal(err_duplicate_node, .conflict, 'dialog node already has an active modal focus trap')
		}
	}
	if fm.trap_len >= fm.traps.len {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'modal focus trap stack full')
	}
	prev_id := if fm.has_focus && fm.cur_index >= 0 && fm.cur_index < fm.order.len {
		fm.order[fm.cur_index]
	} else {
		u32(0)
	}
	had_prev := fm.has_focus && fm.cur_index >= 0 && fm.cur_index < fm.order.len
	fm.traps[fm.trap_len] = ModalFocusTrap{
		dialog_node_id:     dialog_node_id
		previous_focus_id:  prev_id
		had_previous_focus: had_prev
	}
	fm.trap_dialog_idx[fm.trap_len] = i32(dialog_idx)
	fm.trap_len++

	first := fm.first_active_slot()
	if first >= 0 {
		fm.cur_index = first
		fm.has_focus = true
	} else {
		fm.cur_index = -1
		fm.has_focus = false
	}
}

// pop_modal_trap exits the topmost modal dialog trap and restores the previously focused node.
// Fails closed with err_not_found if no modal trap is active.
pub fn (mut fm FocusManager) pop_modal_trap() ! {
	if !fm.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized focus manager')
	}
	if fm.trap_len == 0 {
		return errors.new_literal(err_not_found, .not_found, 'no active modal focus trap to pop')
	}
	fm.trap_len--
	trap := fm.traps[fm.trap_len]
	fm.traps[fm.trap_len] = ModalFocusTrap{}
	fm.trap_dialog_idx[fm.trap_len] = -1

	if trap.had_previous_focus {
		for i, id in fm.order {
			if id == trap.previous_focus_id && fm.is_order_slot_active(i) {
				fm.cur_index = i
				fm.has_focus = true
				return
			}
		}
	}
	fm.cur_index = -1
	fm.has_focus = false
}

// destroy releases traversal and modal trap storage idempotently under -gc none.
pub fn (mut fm FocusManager) destroy() {
	if !fm.initialized {
		return
	}
	fm.initialized = false
	if fm.nodes.cap > 0 {
		unsafe { fm.nodes.free() }
	}
	if fm.order.cap > 0 {
		unsafe { fm.order.free() }
	}
	if fm.order_node_idx.cap > 0 {
		unsafe { fm.order_node_idx.free() }
	}
	if fm.traps.cap > 0 {
		unsafe { fm.traps.free() }
	}
	if fm.trap_dialog_idx.cap > 0 {
		unsafe { fm.trap_dialog_idx.free() }
	}
	fm = FocusManager{}
}

// WindowPollFn polls one pending UI event from an external windowing backend into out_event.
pub type WindowPollFn = fn (self voidptr, mut ctx bctx.Context, mut out_event UiEvent) !bool

// WindowPresentFn presents a RenderList to an external native or headless rendering backend.
pub type WindowPresentFn = fn (self voidptr, frame &RenderList) !

// WindowPresentDamagedFn presents a borrowed RenderFrameView with explicit disjoint dirty rects.
// When full_redraw is true, the backend must redraw the full viewport regardless of dirty.
pub type WindowPresentDamagedFn = fn (self voidptr, frame &RenderFrameView, dirty []Rect, full_redraw bool) !

// WindowThreadIdFn returns the caller thread's stable non-zero identifier for UI thread affinity enforcement.
pub type WindowThreadIdFn = fn (self voidptr) u64

// WindowCloseFn closes the external windowing backend resource.
pub type WindowCloseFn = fn (self voidptr) !

// WindowAdapterRef is a borrowed vtable bridging app.ui to a native backend (e.g. vlang/gui, gg, app.raster, or headless test harness).
// present_damaged_fn is optional; when nil, Window.present_damaged transparently falls back to present_fn.
pub struct WindowAdapterRef {
pub:
	self               voidptr
	name               string
	poll_fn            WindowPollFn           = unsafe { nil }
	present_fn         WindowPresentFn        = unsafe { nil }
	present_damaged_fn WindowPresentDamagedFn = unsafe { nil }
	thread_id_fn       WindowThreadIdFn       = unsafe { nil }
	close_fn           WindowCloseFn          = unsafe { nil }
}

// validate rejects empty name or missing mandatory callbacks with err_adapter_unavailable.
pub fn (a WindowAdapterRef) validate() ! {
	if a.name.len == 0 || a.poll_fn == unsafe { nil } || a.present_fn == unsafe { nil }
		|| a.thread_id_fn == unsafe { nil } || a.close_fn == unsafe { nil } {
		return errors.new_literal(err_adapter_unavailable, .unavailable, 'missing or incomplete window adapter')
	}
}

// WindowConfig configures a thread-affine Window host.
// Zero value fails closed on validate().
pub struct WindowConfig {
pub:
	title      string
	viewport   Rect
	max_events int
}

// validate checks non-empty valid UTF-8 title, valid positive viewport, and positive max_events.
pub fn (c WindowConfig) validate() ! {
	if c.title.len == 0 || c.max_events <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid window config')
	}
	_ = text.view(c.title) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid utf-8 window title')
	}
	c.viewport.validate()!
	if c.viewport.width == 0 || c.viewport.height == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'window viewport must be non-empty')
	}
}

// Window manages a thread-affine UI adapter session and exposes app.HealthStatus.
// Single owner on the UI thread; call destroy() idempotently under -gc none.
pub struct Window {
mut:
	mtx         &sync.Mutex = unsafe { nil }
	scratch_ev  &UiEvent    = unsafe { nil }
	title       string
	viewport    Rect
	adapter     WindowAdapterRef
	owner_tid   u64
	closed      bool
	closing     bool
	initialized bool
}

fn check_window_affinity(w &Window) ! {
	if !w.initialized || w.mtx == unsafe { nil } || w.scratch_ev == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized window')
	}
	tid := w.adapter.thread_id_fn(w.adapter.self)
	if tid != w.owner_tid {
		return errors.new_literal(err_thread_affinity, .conflict, 'window called from wrong ui thread')
	}
}

// open_window opens a Window bound to the current UI thread ID reported by adapter.thread_id_fn.
pub fn open_window(cfg WindowConfig, adapter WindowAdapterRef) !Window {
	ensure_ui_event_instantiated()
	cfg.validate()!
	adapter.validate()!
	tid := adapter.thread_id_fn(adapter.self)
	if tid == 0 {
		return errors.new_literal(err_adapter_unavailable, .unavailable, 'window adapter returned zero thread id')
	}
	mut mtx := &sync.Mutex{}
	mtx.init()
	scratch_ev := &UiEvent{}
	return Window{
		mtx:         mtx
		scratch_ev:  scratch_ev
		title:       cfg.title.clone()
		viewport:    cfg.viewport
		adapter:     adapter
		owner_tid:   tid
		closed:      false
		closing:     false
		initialized: true
	}
}

// is_valid reports whether w is initialized and open.
pub fn (w &Window) is_valid() bool {
	if !w.initialized || w.mtx == unsafe { nil } {
		return false
	}
	mut m := w.mtx
	m.lock()
	ok := !w.closed && !w.closing
	m.unlock()
	return ok
}

// has_builtin_native_backend reports whether app.ui bundles an OS windowing backend (always false).
pub fn (w &Window) has_builtin_native_backend() bool {
	_ = w
	return false
}

// ui_thread_id returns the UI thread ID captured at Window creation.
pub fn (w &Window) ui_thread_id() u64 {
	return w.owner_tid
}

// health_status reports app.HealthStatus.healthy while open, or .unhealthy when closed/uninitialized.
pub fn (w &Window) health_status() app.HealthStatus {
	if w.is_valid() {
		return .healthy
	}
	return .unhealthy
}

// supports_damaged_present reports whether the bound adapter implements present_damaged_fn.
pub fn (w &Window) supports_damaged_present() bool {
	if !w.initialized {
		return false
	}
	return w.adapter.present_damaged_fn != unsafe { nil }
}

// poll_event_into polls one event directly into out_ev with zero heap allocation
// after verifying UI thread affinity and ctx. Leaves out_ev untouched on false or error.
pub fn (mut w Window) poll_event_into(mut ctx bctx.Context, mut out_ev UiEvent) !bool {
	check_window_affinity(&w)!
	mut m := w.mtx
	m.lock()
	is_closed := w.closed || w.closing
	m.unlock()
	if is_closed {
		return errors.new_literal(err_closed, .closed, 'window is closed')
	}
	if !ctx.is_initialized() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized context')
	}
	ctx.check() or {
		errors.destroy_error(err)
		return errors.new_literal(err_canceled, .canceled, 'context canceled')
	}
	unsafe {
		*w.scratch_ev = UiEvent{}
	}
	has_ev := w.adapter.poll_fn(w.adapter.self, mut ctx, mut *w.scratch_ev)!
	if !has_ev {
		return false
	}
	w.scratch_ev.validate()!
	out_ev = unsafe { *w.scratch_ev }
	return true
}

// poll_event polls one event from the backend after verifying UI thread affinity and ctx.
// Prefer poll_event_into for zero-allocation steady-state event loops.
pub fn (mut w Window) poll_event(mut ctx bctx.Context) !(UiEvent, bool) {
	mut ev := UiEvent{}
	has_ev := w.poll_event_into(mut ctx, mut ev)!
	return ev, has_ev
}

// present submits a validated RenderList to the backend after verifying UI thread affinity.
pub fn (mut w Window) present(frame &RenderList) ! {
	check_window_affinity(&w)!
	mut m := w.mtx
	m.lock()
	is_closed := w.closed || w.closing
	m.unlock()
	if is_closed {
		return errors.new_literal(err_closed, .closed, 'window is closed')
	}
	if !frame.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'uninitialized render list')
	}
	w.adapter.present_fn(w.adapter.self, frame)!
}

// present_damaged submits a borrowed RenderFrameView with explicit dirty rectangles.
// If the adapter leaves present_damaged_fn nil, transparently falls back to present_fn.
pub fn (mut w Window) present_damaged(frame &RenderFrameView, dirty []Rect, full_redraw bool) ! {
	check_window_affinity(&w)!
	mut m := w.mtx
	m.lock()
	is_closed := w.closed || w.closing
	m.unlock()
	if is_closed {
		return errors.new_literal(err_closed, .closed, 'window is closed')
	}
	if !frame.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'uninitialized render frame view')
	}
	for r in dirty {
		r.validate()!
	}
	if w.adapter.present_damaged_fn != unsafe { nil } {
		w.adapter.present_damaged_fn(w.adapter.self, frame, dirty, full_redraw)!
		return
	}
	// Transparent fallback to owning RenderList when adapter does not expose present_damaged_fn.
	cnt := frame.len()
	mut rl := RenderList{
		revision:      frame.revision
		viewport:      frame.viewport
		from_retained: false
		cmds:          []DrawCmd{cap: cnt}
		initialized:   true
	}
	unsafe { rl.cmds.flags.set(.noslices) }
	defer {
		rl.destroy()
	}
	for i := 0; i < cnt; i++ {
		c := frame.at(i)!
		rl.cmds << DrawCmd{
			kind:     c.kind
			node_id:  c.node_id
			rect:     c.rect
			role:     c.role
			style:    c.style
			text_val: if c.text == '' { '' } else { c.text.clone() }
		}
	}
	w.adapter.present_fn(w.adapter.self, &rl)!
}

// close shuts down the backend window after verifying UI thread affinity.
pub fn (mut w Window) close() ! {
	check_window_affinity(&w)!
	mut m := w.mtx
	m.lock()
	if w.closed || w.closing {
		m.unlock()
		return errors.new_literal(err_closed, .closed, 'window is closed')
	}
	w.closing = true
	m.unlock()
	w.adapter.close_fn(w.adapter.self) or {
		m.lock()
		w.closing = false
		m.unlock()
		return err
	}
	m.lock()
	w.closed = true
	w.closing = false
	m.unlock()
}

// destroy releases owned resources idempotently under -gc none.
pub fn (mut w Window) destroy() {
	if !w.initialized {
		return
	}
	w.initialized = false
	if w.title.len > 0 {
		unsafe { w.title.free() }
	}
	if w.scratch_ev != unsafe { nil } {
		unsafe { free(w.scratch_ev) }
		w.scratch_ev = unsafe { nil }
	}
	if w.mtx != unsafe { nil } {
		w.mtx.destroy()
		unsafe { free(w.mtx) }
		w.mtx = unsafe { nil }
	}
	w = Window{}
}

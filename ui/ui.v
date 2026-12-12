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
}

// validate enforces positive id, valid layout/size/a11y policies, non-negative spacing, and valid UTF-8 text.
pub fn (n NodeSpec) validate() ! {
	if n.id == 0 || n.id == n.parent_id || n.direction == .unset || n.align == .unset
		|| n.padding < 0 || n.gap < 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid ui node spec')
	}
	n.width.validate()!
	n.height.validate()!
	n.a11y.validate()!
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
mut:
	text_val string
}

// DrawCmdView is a 0-heap borrowed view of one render primitive inside a RenderList.
// Valid only until the originating RenderList.destroy() is called; never free its text string.
pub struct DrawCmdView {
pub:
	kind    DrawCmdKind
	node_id u32
	rect    Rect
	role    A11yRole
	text    string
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
		text:       text_copy
		label:      label_copy
	}
	v.rev++
	v.has_cache = false
}

// compute_layout deterministically computes layout Rects for all nodes in v within viewport.
pub fn (v &View) compute_layout(viewport Rect) !LayoutResult {
	if !v.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	viewport.validate()!
	n := v.nodes.len
	mut entries := []LayoutEntry{cap: n}
	unsafe { entries.flags.set(.noslices) }
	mut ok := false
	defer {
		if !ok && entries.cap > 0 {
			unsafe { entries.free() }
		}
	}
	if n == 0 {
		ok = true
		return LayoutResult{
			viewport:    viewport
			revision:    v.rev
			entries:     entries
			initialized: true
		}
	}

	mut rects := []Rect{len: n}
	unsafe { rects.flags.set(.noslices) }
	defer {
		unsafe { rects.free() }
	}

	rw := measure_node_axis(v.nodes[0], true, viewport.width, v.cfg.glyph_cell_width,
		v.cfg.glyph_cell_height)!
	rh := measure_node_axis(v.nodes[0], false, viewport.height, v.cfg.glyph_cell_width,
		v.cfg.glyph_cell_height)!
	rects[0] = Rect{
		x:      viewport.x
		y:      viewport.y
		width:  rw
		height: rh
	}
	rects[0].validate()!

	mut children := []int{cap: n}
	unsafe { children.flags.set(.noslices) }
	defer {
		unsafe { children.free() }
	}

	for p_idx := 0; p_idx < n; p_idx++ {
		children.clear()
		for c_idx := p_idx + 1; c_idx < n; c_idx++ {
			if v.nodes[c_idx].parent_idx == p_idx {
				children << c_idx
			}
		}
		if children.len == 0 {
			continue
		}
		p_rect := rects[p_idx]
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
		total_gap := i64(p_node.gap) * i64(children.len - 1)

		mut used_main := i64(0)
		mut fill_cnt := 0
		for c_idx in children {
			c_node := v.nodes[c_idx]
			main_c := if is_row { c_node.width } else { c_node.height }
			if main_c.mode == .fill {
				fill_cnt++
			} else {
				sz := measure_node_axis(c_node, is_row, main_avail, v.cfg.glyph_cell_width,
					v.cfg.glyph_cell_height)!
				used_main += i64(sz)
			}
		}
		rem_main := i64(main_avail) - used_main - total_gap
		rem_pos := if rem_main > 0 { rem_main } else { i64(0) }
		fill_share := if fill_cnt > 0 { i32(rem_pos / i64(fill_cnt)) } else { i32(0) }
		fill_rem := if fill_cnt > 0 { i32(rem_pos % i64(fill_cnt)) } else { i32(0) }

		mut cursor := i64(if is_row { inner_x } else { inner_y })
		mut fill_seen := 0
		for c_idx in children {
			c_node := v.nodes[c_idx]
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
			rects[c_idx] = cr
			cursor += i64(main_sz) + i64(p_node.gap)
		}
	}

	for i := 0; i < n; i++ {
		entries << LayoutEntry{
			node_id: v.nodes[i].id
			rect:    rects[i]
		}
	}
	ok = true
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
		}
		cmds << DrawCmd{
			kind:    .draw_border
			node_id: n.id
			rect:    r
			role:    n.a11y_role
		}
		if n.text != '' {
			cmds << DrawCmd{
				kind:     .draw_text
				node_id:  n.id
				rect:     r
				role:     n.a11y_role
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

// FocusManager tracks deterministic keyboard focus traversal across enabled focusable nodes of a View.
// Single owner; call destroy() idempotently under -gc none.
pub struct FocusManager {
mut:
	order       []u32
	cur_index   int
	has_focus   bool
	initialized bool
}

// new_focus_manager builds a sorted keyboard focus order from enabled focusable nodes in v.
pub fn new_focus_manager(v &View) !FocusManager {
	if !v.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	mut idxs := []int{cap: v.nodes.len}
	unsafe { idxs.flags.set(.noslices) }
	defer {
		unsafe { idxs.free() }
	}
	for i := 0; i < v.nodes.len; i++ {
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
	for idx in idxs {
		order << v.nodes[idx].id
	}
	return FocusManager{
		order:       order
		cur_index:   -1
		has_focus:   false
		initialized: true
	}
}

// is_valid reports whether fm is initialized.
pub fn (fm &FocusManager) is_valid() bool {
	return fm.initialized
}

// focusable_count returns the number of enabled focusable nodes in traversal order.
pub fn (fm &FocusManager) focusable_count() int {
	return fm.order.len
}

// focused_id returns the currently focused node ID, or none when no node is focused.
pub fn (fm &FocusManager) focused_id() ?u32 {
	if !fm.initialized || !fm.has_focus || fm.cur_index < 0 || fm.cur_index >= fm.order.len {
		return none
	}
	return fm.order[fm.cur_index]
}

// focus_next advances focus to the next enabled focusable node (wrapping around), or returns none if empty.
pub fn (mut fm FocusManager) focus_next() ?u32 {
	if !fm.initialized || fm.order.len == 0 {
		return none
	}
	if !fm.has_focus {
		fm.cur_index = 0
		fm.has_focus = true
	} else {
		fm.cur_index = (fm.cur_index + 1) % fm.order.len
	}
	return fm.order[fm.cur_index]
}

// focus_prev moves focus to the previous enabled focusable node (wrapping around), or returns none if empty.
pub fn (mut fm FocusManager) focus_prev() ?u32 {
	if !fm.initialized || fm.order.len == 0 {
		return none
	}
	if !fm.has_focus {
		fm.cur_index = fm.order.len - 1
		fm.has_focus = true
	} else {
		fm.cur_index = (fm.cur_index - 1 + fm.order.len) % fm.order.len
	}
	return fm.order[fm.cur_index]
}

// set_focus explicitly focuses node_id, failing closed with err_not_found if absent or disabled.
pub fn (mut fm FocusManager) set_focus(node_id u32) ! {
	if !fm.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized focus manager')
	}
	for i, id in fm.order {
		if id == node_id {
			fm.cur_index = i
			fm.has_focus = true
			return
		}
	}
	return errors.new_literal(err_not_found, .not_found, 'focusable node not found')
}

// destroy releases the traversal slice idempotently under -gc none.
pub fn (mut fm FocusManager) destroy() {
	if !fm.initialized {
		return
	}
	fm.initialized = false
	if fm.order.cap > 0 {
		unsafe { fm.order.free() }
	}
	fm = FocusManager{}
}

// WindowPollFn polls one pending UI event from an external windowing backend into out_event.
pub type WindowPollFn = fn (self voidptr, mut ctx bctx.Context, mut out_event UiEvent) !bool

// WindowPresentFn presents a RenderList to an external native or headless rendering backend.
pub type WindowPresentFn = fn (self voidptr, frame &RenderList) !

// WindowThreadIdFn returns the caller thread's stable non-zero identifier for UI thread affinity enforcement.
pub type WindowThreadIdFn = fn (self voidptr) u64

// WindowCloseFn closes the external windowing backend resource.
pub type WindowCloseFn = fn (self voidptr) !

// WindowAdapterRef is a borrowed vtable bridging app.ui to a native backend (e.g. vlang/gui, gg, or headless test harness).
pub struct WindowAdapterRef {
pub:
	self         voidptr
	name         string
	poll_fn      WindowPollFn     = unsafe { nil }
	present_fn   WindowPresentFn  = unsafe { nil }
	thread_id_fn WindowThreadIdFn = unsafe { nil }
	close_fn     WindowCloseFn    = unsafe { nil }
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
	title       string
	viewport    Rect
	adapter     WindowAdapterRef
	owner_tid   u64
	closed      bool
	closing     bool
	initialized bool
}

fn check_window_affinity(w &Window) ! {
	if !w.initialized || w.mtx == unsafe { nil } {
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
	return Window{
		mtx:         mtx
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

// poll_event polls one event from the backend after verifying UI thread affinity and ctx.
pub fn (mut w Window) poll_event(mut ctx bctx.Context) !(UiEvent, bool) {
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
	mut ev := &UiEvent{}
	defer {
		unsafe { free(ev) }
	}
	has_ev := w.adapter.poll_fn(w.adapter.self, mut ctx, mut *ev)!
	if has_ev {
		ev.validate()!
	}
	return *ev, has_ev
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
	if w.mtx != unsafe { nil } {
		w.mtx.destroy()
		unsafe { free(w.mtx) }
		w.mtx = unsafe { nil }
	}
	w = Window{}
}

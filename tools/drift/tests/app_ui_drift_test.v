module main

import app
import app.ui
import base.context as bctx
import base.errors
import drift_v
import state
import x.json2

struct UiDriftModel {
	count int
}

fn ui_drift_reducer(cur &UiDriftModel, ev &state.Event[ui.UiEvent], mut fx state.EffectCollector, user_data voidptr) !UiDriftModel {
	_ = user_data
	if ev.payload.kind == .key_down {
		fx.emit(state.EffectSpec{
			kind:            .command
			target:          'save_settings'
			idempotency_key: 'k1'
		})!
		return UiDriftModel{
			count: cur.count + int(ev.payload.key_code)
		}
	}
	return *cur
}

fn ui_drift_invariant(m &UiDriftModel, user_data voidptr) ! {
	_ = user_data
	if m.count < 0 {
		return errors.new_literal(ui.err_invalid_input, .invalid_input, 'negative count')
	}
}

struct UiDriftWin {
mut:
	tid u64 = 101
}

fn ui_drift_poll(self voidptr, mut ctx bctx.Context, mut out_event ui.UiEvent) !bool {
	_ = self
	_ = ctx
	_ = out_event
	return false
}

fn ui_drift_present(self voidptr, frame &ui.RenderList) ! {
	_ = self
	_ = frame
}

fn ui_drift_tid(self voidptr) u64 {
	return unsafe { &UiDriftWin(self) }.tid
}

fn ui_drift_close(self voidptr) ! {
	_ = self
}

fn health_str(h app.HealthStatus) string {
	return match h {
		.healthy { 'healthy' }
		.unhealthy { 'unhealthy' }
		else { 'other' }
	}
}

fn run_app_ui_case(mut ctx drift_v.DriftContext, case_id string) ! {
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

	match op {
		'ui_zero_config' {
			if _ := ui.new_view(ui.ViewConfig{}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ui_missing_a11y_label' {
			mut v := ui.new_view(ui.ViewConfig{
				max_nodes:         8
				render_mode:       .immediate
				glyph_cell_width:  8
				glyph_cell_height: 16
				max_text_bytes:    128
			})!
			defer {
				v.destroy()
			}
			if _ := v.add_node(ui.NodeSpec{
				id:        1
				direction: .row
				align:     .start
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fill }
				a11y:      ui.A11yProps{ role: .button, focusable: true }
			}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ui_duplicate_node' {
			mut v := ui.new_view(ui.ViewConfig{
				max_nodes:         8
				render_mode:       .immediate
				glyph_cell_width:  8
				glyph_cell_height: 16
				max_text_bytes:    128
			})!
			defer {
				v.destroy()
			}
			v.add_node(ui.NodeSpec{
				id:        1
				direction: .column
				align:     .stretch
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fill }
				a11y:      ui.A11yProps{ role: .window, label: 'w' }
			})!
			if _ := v.add_node(ui.NodeSpec{
				id:        1
				direction: .row
				align:     .start
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fixed, value: 20 }
				a11y:      ui.A11yProps{ role: .container }
			}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(v.node_count())
		}
		'ui_column_layout' {
			mut v := ui.new_view(ui.ViewConfig{
				max_nodes:         8
				render_mode:       .immediate
				glyph_cell_width:  8
				glyph_cell_height: 16
				max_text_bytes:    128
			})!
			defer {
				v.destroy()
			}
			v.add_node(ui.NodeSpec{
				id:        1
				direction: .column
				align:     .stretch
				padding:   10
				gap:       8
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fill }
				a11y:      ui.A11yProps{ role: .window, label: 'w' }
			})!
			v.add_node(ui.NodeSpec{
				id:        2
				parent_id: 1
				direction: .row
				align:     .start
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fixed, value: 30 }
				a11y:      ui.A11yProps{ role: .button, label: 'b1' }
			})!
			v.add_node(ui.NodeSpec{
				id:        3
				parent_id: 1
				direction: .row
				align:     .start
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fixed, value: 30 }
				a11y:      ui.A11yProps{ role: .button, label: 'b2' }
			})!
			mut lr := v.compute_layout(ui.Rect{ x: 0, y: 0, width: 200, height: 100 })!
			defer {
				lr.destroy()
			}
			p := lr.rect_of(1) or { ui.Rect{} }
			r2 := lr.rect_of(2) or { ui.Rect{} }
			r3 := lr.rect_of(3) or { ui.Rect{} }
			bool_out = p.contains_rect(r2) && p.contains_rect(r3)
			text_out = '${r2.x},${r2.y},${r2.width},${r2.height};${r3.x},${r3.y},${r3.width},${r3.height}'
		}
		'ui_grapheme_content_size' {
			mut v := ui.new_view(ui.ViewConfig{
				max_nodes:         4
				render_mode:       .immediate
				glyph_cell_width:  8
				glyph_cell_height: 16
				max_text_bytes:    64
			})!
			defer {
				v.destroy()
			}
			v.add_node(ui.NodeSpec{
				id:        1
				direction: .row
				align:     .start
				width:     ui.SizeConstraint{ mode: .content }
				height:    ui.SizeConstraint{ mode: .content }
				text:      'é😊ab'
				a11y:      ui.A11yProps{ role: .text }
			})!
			mut lr := v.compute_layout(ui.Rect{ x: 0, y: 0, width: 400, height: 200 })!
			defer {
				lr.destroy()
			}
			r := lr.rect_of(1) or { ui.Rect{} }
			int_out = i64(r.width)
			int_sec = i64(r.height)
		}
		'ui_retained_cache' {
			mut v := ui.new_view(ui.ViewConfig{
				max_nodes:         4
				render_mode:       .retained
				glyph_cell_width:  8
				glyph_cell_height: 16
				max_text_bytes:    64
			})!
			defer {
				v.destroy()
			}
			v.add_node(ui.NodeSpec{
				id:        1
				direction: .column
				align:     .stretch
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fill }
				a11y:      ui.A11yProps{ role: .window, label: 'w' }
			})!
			vp := ui.Rect{ x: 0, y: 0, width: 100, height: 100 }
			mut rl1 := v.render(vp)!
			defer {
				rl1.destroy()
			}
			mut rl2 := v.render(vp)!
			defer {
				rl2.destroy()
			}
			bool_out = rl2.from_retained && !rl1.from_retained
			int_out = i64(v.retained_hits())
		}
		'ui_focus_traversal' {
			mut v := ui.new_view(ui.ViewConfig{
				max_nodes:         8
				render_mode:       .immediate
				glyph_cell_width:  8
				glyph_cell_height: 16
				max_text_bytes:    64
			})!
			defer {
				v.destroy()
			}
			v.add_node(ui.NodeSpec{
				id:        1
				direction: .column
				align:     .stretch
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fill }
				a11y:      ui.A11yProps{ role: .window, label: 'w' }
			})!
			v.add_node(ui.NodeSpec{
				id:        2
				parent_id: 1
				direction: .row
				align:     .start
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fixed, value: 20 }
				a11y:      ui.A11yProps{ role: .button, label: 'b2', focusable: true, tab_index: 2 }
			})!
			v.add_node(ui.NodeSpec{
				id:        3
				parent_id: 1
				direction: .row
				align:     .start
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fixed, value: 20 }
				a11y:      ui.A11yProps{ role: .button, label: 'b3', focusable: true, tab_index: 1 }
			})!
			v.add_node(ui.NodeSpec{
				id:        4
				parent_id: 1
				direction: .row
				align:     .start
				width:     ui.SizeConstraint{ mode: .fill }
				height:    ui.SizeConstraint{ mode: .fixed, value: 20 }
				a11y:      ui.A11yProps{
					role:      .button
					label:     'dis'
					focusable: true
					disabled:  true
					tab_index: 0
				}
			})!
			mut fm := ui.new_focus_manager(&v)!
			defer {
				fm.destroy()
			}
			f1 := fm.focus_next() or { u32(0) }
			f2 := fm.focus_next() or { u32(0) }
			f3 := fm.focus_next() or { u32(0) }
			f4 := fm.focus_prev() or { u32(0) }
			text_out = '${f1},${f2},${f3},${f4}'
		}
		'ui_pure_model_update' {
			cfg := state.TransitionConfig{
				schema_version:             1
				invariant_policy:           .required
				max_effects_per_transition: 4
				max_id_bytes:               64
				max_effect_payload_bytes:   128
			}
			ev := state.Event[ui.UiEvent]{
				meta:    state.EventMeta{
					seq:            1
					schema_version: 1
					event_id:       'e1'
				}
				payload: ui.UiEvent{
					kind:     .key_down
					key_code: 40
				}
			}
			mut tr := ui.apply_model_update[UiDriftModel](UiDriftModel{ count: 2 },
				state.new_revision(1), ev, cfg, ui_drift_reducer, ui_drift_invariant,
				unsafe { nil })!
			defer {
				tr.destroy()
			}
			int_out = i64(tr.state.count)
			int_sec = i64(tr.effect_count())
			bool_out = tr.applied
			fx0 := tr.effect_at(0)!
			text_out = fx0.target.clone()
		}
		'ui_missing_adapter' {
			if _ := ui.open_window(ui.WindowConfig{
				title:      'w'
				viewport:   ui.Rect{ width: 100, height: 100 }
				max_events: 8
			}, ui.WindowAdapterRef{}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ui_thread_affinity_violation' {
			mut wd := UiDriftWin{
				tid: 101
			}
			mut w := ui.open_window(ui.WindowConfig{
				title:      'w'
				viewport:   ui.Rect{ width: 100, height: 100 }
				max_events: 8
			}, ui.WindowAdapterRef{
				self:         &wd
				name:         'fake'
				poll_fn:      ui_drift_poll
				present_fn:   ui_drift_present
				thread_id_fn: ui_drift_tid
				close_fn:     ui_drift_close
			})!
			defer {
				w.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			wd.tid = 202
			if _, _ := w.poll_event(mut bctx_val) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ui_window_epistemic_health' {
			mut wd := UiDriftWin{
				tid: 101
			}
			mut w := ui.open_window(ui.WindowConfig{
				title:      'w'
				viewport:   ui.Rect{ width: 100, height: 100 }
				max_events: 8
			}, ui.WindowAdapterRef{
				self:         &wd
				name:         'fake'
				poll_fn:      ui_drift_poll
				present_fn:   ui_drift_present
				thread_id_fn: ui_drift_tid
				close_fn:     ui_drift_close
			})!
			defer {
				w.destroy()
			}
			bool_out = w.has_builtin_native_backend()
			h1 := w.health_status()
			w.close()!
			h2 := w.health_status()
			status = '${health_str(h1)}->${health_str(h2)}'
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

fn test_app_ui_contract() ! {
	cases := [
		'zero-view-config-fails-closed',
		'interactive-button-without-accessible-label-rejected',
		'duplicate-node-id-rejected-atomically',
		'deterministic-column-layout-and-parent-containment',
		'grapheme-content-sizing-measures-multibyte-text',
		'retained-render-reuses-cache-until-tree-mutates',
		'focus-manager-orders-by-tab-index-and-skips-disabled',
		'pure-model-update-forwards-required-invariant-and-emits-effects',
		'missing-window-adapter-fails-closed',
		'cross-thread-window-call-fails-thread-affinity',
		'window-reports-honest-no-builtin-backend-and-health',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'app-ui'
		test:     'tools.drift.tests.app_ui_drift_test#test_app_ui_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_app_ui_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}

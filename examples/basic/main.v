module main

import app
import app.documents
import app.ecs
import app.media
import app.plugins
import app.terminal
import app.ui
import base.clock
import base.context as bctx
import base.resources
import codec.interop
import collections.slots
import flow
import inspect
import observe
import security.capabilities
import security.sandbox
import security.updates

struct ExampleService {
mut:
	running bool
}

fn ex_start(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	mut s := unsafe { &ExampleService(self) }
	s.running = true
}

fn ex_stop(self voidptr, mut ctx bctx.Context) ! {
	_ = ctx
	mut s := unsafe { &ExampleService(self) }
	s.running = false
}

fn ex_health(self voidptr, mut ctx bctx.Context, kind app.ProbeKind) !app.HealthStatus {
	_ = ctx
	_ = kind
	s := unsafe { &ExampleService(self) }
	return if s.running { app.HealthStatus.healthy } else { app.HealthStatus.unhealthy }
}

fn ex_sb_supports(self voidptr, policy sandbox.EffectiveSandboxPolicy) bool {
	_ = self
	_ = policy
	return true
}

fn ex_sb_run(self voidptr, mut ctx bctx.Context, manifest sandbox.PluginManifest, artifact_bytes []u8, policy sandbox.EffectiveSandboxPolicy, input []u8, mut dst []u8) !sandbox.ProviderRunResult {
	_ = self
	_ = ctx
	_ = manifest
	_ = artifact_bytes
	_ = policy
	mut n := input.len
	if n > dst.len {
		n = dst.len
	}
	for i := 0; i < n; i++ {
		dst[i] = input[i]
	}
	return sandbox.ProviderRunResult{
		outcome:    .exited_ok
		exit_code:  0
		output_len: n
	}
}

fn run() ! {
	wall := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	mut mc := clock.new_manual_clock(wall, 1_000)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!

	// 1. app: explicit composition root + health probes
	mut svc := ExampleService{}
	mut root := app.new_app(app.AppConfig{
		max_services:        4
		shutdown_timeout_ms: 1_000
		shutdown_policy:     .best_effort_all
		clock:               clk
	})!
	defer {
		root.destroy()
	}
	root.register(app.ServiceRef{
		self:      &svc
		name:      'core'
		start_fn:  ex_start
		stop_fn:   ex_stop
		health_fn: ex_health
	})!
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	root.start(mut ctx)!
	mut hr := root.check_health(mut ctx, .readiness)!
	defer {
		hr.destroy()
	}
	_ = root.stop(mut ctx)!

	// 2. app.ui: deterministic layout + WCAG accessibility
	mut view := ui.new_view(ui.ViewConfig{
		max_nodes:         8
		render_mode:       .retained
		glyph_cell_width:  8
		glyph_cell_height: 16
		max_text_bytes:    256
	})!
	defer {
		view.destroy()
	}
	view.add_node(ui.NodeSpec{
		id:        1
		parent_id: 0
		direction: .column
		align:     .stretch
		width:     ui.SizeConstraint{
			mode:  .fixed
			value: 200
		}
		height:    ui.SizeConstraint{
			mode:  .fixed
			value: 100
		}
		padding:   8
		gap:       4
		a11y:      ui.A11yProps{
			role:  .window
			label: 'Main'
		}
	})!
	mut rl := view.render(ui.Rect{
		x:      0
		y:      0
		width:  200
		height: 100
	})!
	defer {
		rl.destroy()
	}

	// 3. app.terminal: Unicode display width + health formatting
	w := terminal.display_width('ok 日本')!
	mut out_buf := []u8{len: 512, cap: 512}
	defer {
		unsafe { out_buf.free() }
	}
	_ = terminal.format_health_report_into(&hr, mut out_buf, .json_machine)!

	// 4. app.media: Frame + FramePipe (safe defer destroy on caller frame)
	fspec := media.FrameSpec{
		width:           2
		height:          2
		format:          .rgba32
		color_space:     .linear_srgb
		stride_bytes:    8
		time_base:       media.TimeBase{
			num: 1
			den: 60
		}
		max_frame_bytes: 1024
	}
	raw := []u8{len: 16, cap: 16}
	defer {
		unsafe { raw.free() }
	}
	mut pipe := media.new_frame_pipe(media.PipelineConfig{
		capacity:     4
		backpressure: flow.BackpressurePolicy.drop_oldest
	})!
	defer {
		pipe.destroy()
	}
	mut fr := media.new_frame(fspec, 1, 1, raw)!
	defer {
		fr.destroy()
	}
	_ = pipe.send(mut ctx, mut fr)!
	mut got_f, _ := pipe.recv(mut ctx)!
	defer {
		got_f.destroy()
	}

	// 5. app.ecs: generational entity + SoA archetype
	mut world := ecs.new_world(ecs.WorldConfig{
		max_entities:   16
		max_components: 8
		max_archetypes: 8
		wrap_policy:    slots.WrapPolicy.retire_slot
	})!
	defer {
		world.destroy()
	}
	pos_id := world.register_component(ecs.ComponentDesc{
		name:        'position'
		size_bytes:  8
		align_bytes: 4
	})!
	ent := world.spawn()!
	pos_bytes := [u8(1), 0, 0, 0, 2, 0, 0, 0]
	defer {
		unsafe { pos_bytes.free() }
	}
	world.set_component(ent, pos_id, pos_bytes)!

	// 6. app.documents: bounded parsing + chunking
	doc_bytes := 'hello world'.bytes()
	defer {
		unsafe { doc_bytes.free() }
	}
	mut doc := documents.parse_bytes(doc_bytes, documents.OpenConfig{
		format:             .plain_text
		max_input_bytes:    1024
		max_pages:          4
		max_spans_per_page: 16
		default_coords:     documents.CoordSpace{
			origin:      .line_column
			unit:        .char_cells
			page_width:  80.0
			page_height: 60.0
		}
	})!
	defer {
		doc.destroy()
	}
	mut chunker := documents.new_chunker(documents.ChunkerConfig{
		mode:            .grapheme_window
		window_size:     5
		overlap:         2
		max_chunks:      16
		max_input_bytes: 1024
	})!
	defer {
		chunker.destroy()
	}
	mut chunks := chunker.split_document(&doc)!
	defer {
		chunks.destroy()
	}

	// 7. app.plugins: fail-closed plugin host with explicit .test_mock_only demo provider
	// (never claim OS-enforced isolation for an in-process mock echo callback).
	allowed_hc := ['clock_now']
	defer {
		unsafe { (&array(&allowed_hc)).free() }
	}
	entry_rules := [
		plugins.EntryRule{
			entry:          'echo'
			required_right: capabilities.right_exec
			scope_prefix:   '/plugin/demo'
		},
	]
	defer {
		unsafe { entry_rules.free() }
	}
	mut host := plugins.new_host(plugins.HostConfig{
		host_abi:             interop.new_abi_version(1, 0, 0, 42)!
		min_plugin_version:   updates.SemVer{
			major: 1
			minor: 0
			patch: 0
		}
		max_plugins:          4
		max_output_bytes:     256
		allow_trusted_native: false
		sandbox_cfg:          sandbox.SandboxConfig{
			backend:          .wasi_runtime
			limits:           sandbox.SandboxLimits{
				memory_bytes:     resources.finite_limit(16 * 1024 * 1024)
				cpu_ms:           resources.finite_limit(500)
				fuel:             resources.finite_limit(100_000)
				wall_timeout_ms:  500
				max_output_bytes: 256
				max_open_fds:     4
			}
			egress:           sandbox.EgressPolicy{
				mode: .deny_all
			}
			hostcalls:        sandbox.HostCallPolicy{
				allowed_calls: allowed_hc
			}
			tcb_boundary:     'test-mock-echo-not-os-isolated'
			enforcement_mode: .test_mock_only
		}
		capability_cfg:       capabilities.RegistryConfig{
			max_capabilities:     8
			max_delegation_depth: 2
			clock:                clk
		}
		entry_rules:          entry_rules
		clock:                clk
	}, sandbox.IsolationProviderRef{
		name:                  'demo-mock-provider'
		backend:               .wasi_runtime
		enforces_os_isolation: false
		supports_policy_fn:    ex_sb_supports
		run_fn:                ex_sb_run
	})!
	defer {
		host.destroy()
	}
	art := [u8(0x00), 0x61, 0x73, 0x6d]
	defer {
		unsafe { art.free() }
	}
	ph := host.load_sandboxed(mut ctx, plugins.Manifest{
		id:                  'demo.echo'
		version:             updates.SemVer{
			major: 1
			minor: 0
			patch: 0
		}
		abi:                 interop.new_abi_version(1, 0, 0, 42)!
		trust:               .untrusted_sandboxed
		artifact_digest:     inspect.sha256_bytes(art)
		required_backend:    .wasi_runtime
		requested_hostcalls: allowed_hc
		required_rights:     capabilities.right_exec
	}, art, capabilities.CapabilitySpec{
		scope:           '/plugin/demo'
		tenant_id:       'acme'
		rights:          capabilities.right_exec
		expires_at_unix: 1_700_003_600
	})!
	in_msg := [u8(`o`), `k`]
	defer {
		unsafe { in_msg.free() }
	}
	mut cres := host.call(mut ctx, ph, 'echo', '/plugin/demo', in_msg)!
	defer {
		cres.destroy()
	}
	mut urep := host.unload(ph)!
	defer {
		urep.destroy()
	}

	w_s := w.str()
	e_s := world.entity_count().str()
	c_s := chunks.len().str()
	p_s := cres.output.len.str()
	defer {
		unsafe {
			w_s.free()
			e_s.free()
			c_s.free()
			p_s.free()
		}
	}
	print('app=')
	print(app.version)
	print(' width=')
	print(w_s)
	print(' entities=')
	print(e_s)
	print(' chunks=')
	print(c_s)
	print(' plugin_out=')
	println(p_s)
}

fn main() {
	run() or { panic(err) }
}

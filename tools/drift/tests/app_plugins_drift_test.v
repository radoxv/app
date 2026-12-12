module main

import app.plugins
import base.context as bctx
import base.errors
import base.resources
import codec.interop
import drift_v
import inspect
import observe
import security.capabilities
import security.sandbox
import security.updates
import x.json2

struct PlugDriftProvState {
mut:
	called bool
}

fn plug_drift_supports(self voidptr, policy sandbox.EffectiveSandboxPolicy) bool {
	_ = self
	_ = policy
	return true
}

fn plug_drift_run(self voidptr, mut ctx bctx.Context, manifest sandbox.PluginManifest, artifact_bytes []u8, policy sandbox.EffectiveSandboxPolicy, input []u8, mut dst []u8) !sandbox.ProviderRunResult {
	_ = ctx
	_ = manifest
	_ = artifact_bytes
	_ = policy
	_ = input
	_ = dst
	mut st := unsafe { &PlugDriftProvState(self) }
	st.called = true
	return sandbox.ProviderRunResult{
		outcome:    .exited_ok
		exit_code:  0
		output_len: 0
	}
}

fn plug_drift_native_invoke(self voidptr, mut ctx bctx.Context, entry string, input []u8, mut dst []u8) !int {
	_ = self
	_ = ctx
	_ = entry
	_ = input
	_ = dst
	return 0
}

fn plug_drift_native_unload(self voidptr) ! {
	_ = self
}

fn plug_drift_host_cfg(clk observe.ClockRef, mode sandbox.EnforcementMode) plugins.HostConfig {
	return plugins.HostConfig{
		host_abi:             interop.AbiVersion{
			major:       1
			minor:       0
			patch:       0
			layout_hash: 0x1234
		}
		min_plugin_version:   updates.SemVer{
			major: 1
			minor: 0
			patch: 0
		}
		max_plugins:          4
		max_output_bytes:     1024
		allow_trusted_native: true
		sandbox_cfg:          sandbox.SandboxConfig{
			backend:          .os_process_cgroups
			limits:           sandbox.SandboxLimits{
				memory_bytes:     resources.finite_limit(32 * 1024 * 1024)
				cpu_ms:           resources.finite_limit(1000)
				fuel:             resources.finite_limit(100000)
				wall_timeout_ms:  1000
				max_output_bytes: 1024
				max_open_fds:     8
			}
			egress:           sandbox.EgressPolicy{
				mode: .deny_all
			}
			hostcalls:        sandbox.HostCallPolicy{
				allowed_calls: ['log']
			}
			tcb_boundary:     'test-mock-sandbox'
			enforcement_mode: mode
		}
		capability_cfg:       capabilities.RegistryConfig{
			max_capabilities:     16
			max_delegation_depth: 2
			clock:                clk
		}
		entry_rules:          [
			plugins.EntryRule{
				entry:          'run'
				required_right: capabilities.right_exec
				scope_prefix:   '/app/work'
			},
			plugins.EntryRule{
				entry:          'read_meta'
				required_right: capabilities.right_read
				scope_prefix:   '/app'
			},
		]
		clock:                clk
	}
}

fn plug_drift_provider(st &PlugDriftProvState) sandbox.IsolationProviderRef {
	return sandbox.IsolationProviderRef{
		self:                  unsafe { voidptr(st) }
		name:                  'plug-drift-mock'
		backend:               .os_process_cgroups
		enforces_os_isolation: false
		supports_policy_fn:    plug_drift_supports
		run_fn:                plug_drift_run
	}
}

fn plug_drift_manifest(art []u8) plugins.Manifest {
	return plugins.Manifest{
		id:                  'plug-drift'
		version:             updates.SemVer{
			major: 1
			minor: 0
			patch: 0
		}
		abi:                 interop.AbiVersion{
			major:       1
			minor:       0
			patch:       0
			layout_hash: 0x1234
		}
		trust:               .untrusted_sandboxed
		artifact_digest:     inspect.sha256_bytes(art)
		required_backend:    .os_process_cgroups
		requested_hostcalls: ['log']
		required_rights:     capabilities.right_exec
	}
}

fn run_plugins_case(mut ctx drift_v.DriftContext, case_id string) ! {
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

	clk := observe.system_clock_ref(.system_utc)!
	art := [u8(1), 2, 3, 4]
	defer {
		unsafe { art.free() }
	}
	cap_spec := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 4102444800
	}

	match op {
		'plug_unset_trust' {
			if _ := (plugins.Manifest{}).validate() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'plug_json_duplicate_key' {
			hex := inspect.sha256_bytes(art).hex()!
			defer {
				unsafe { hex.free() }
			}
			js := '{"id":"p1","id":"p2","version":{"major":1,"minor":0,"patch":0},"abi":{"major":1,"minor":0,"patch":0,"layout_hash":4660},"trust":"untrusted_sandboxed","artifact_sha256":"${hex}","required_backend":"os_process_cgroups","required_rights":4}'
			raw := js.bytes()
			defer {
				unsafe {
					raw.free()
					js.free()
				}
			}
			if _ := plugins.parse_manifest(raw, 4096) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'plug_missing_sandbox_provider' {
			if _ := plugins.new_host(plug_drift_host_cfg(clk, .os_enforced_required), sandbox.IsolationProviderRef{}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'plug_abi_incompatible' {
			mut st := PlugDriftProvState{}
			mut h := plugins.new_host(plug_drift_host_cfg(clk, .test_mock_only), plug_drift_provider(&st))!
			defer {
				h.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			m := plugins.Manifest{
				...plug_drift_manifest(art)
				abi: interop.AbiVersion{
					major:       2
					minor:       0
					patch:       0
					layout_hash: 0x1234
				}
			}
			if _ := h.load_sandboxed(mut bctx_val, m, art, cap_spec) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'plug_version_too_old' {
			mut st := PlugDriftProvState{}
			mut h := plugins.new_host(plug_drift_host_cfg(clk, .test_mock_only), plug_drift_provider(&st))!
			defer {
				h.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			m := plugins.Manifest{
				...plug_drift_manifest(art)
				version: updates.SemVer{
					major: 0
					minor: 9
					patch: 0
				}
			}
			if _ := h.load_sandboxed(mut bctx_val, m, art, cap_spec) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'plug_digest_mismatch' {
			mut st := PlugDriftProvState{}
			mut h := plugins.new_host(plug_drift_host_cfg(clk, .test_mock_only), plug_drift_provider(&st))!
			defer {
				h.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			bad_art := [u8(1), 2, 3, 5]
			defer {
				unsafe { bad_art.free() }
			}
			if _ := h.load_sandboxed(mut bctx_val, plug_drift_manifest(art), bad_art, cap_spec) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'plug_untrusted_native_denied' {
			mut st := PlugDriftProvState{}
			mut h := plugins.new_host(plug_drift_host_cfg(clk, .test_mock_only), plug_drift_provider(&st))!
			defer {
				h.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			ack := plugins.NativeTrustAck{
				acknowledged_no_sandbox: true
				operator_note:           'drift-test'
			}
			nref := plugins.NativePluginRef{
				name:      'nat'
				invoke_fn: plug_drift_native_invoke
				unload_fn: plug_drift_native_unload
			}
			if _ := h.load_trusted_native(mut bctx_val, plug_drift_manifest(art), art,
				ack, nref, cap_spec) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'plug_sandboxed_call_ok' {
			mut st := PlugDriftProvState{}
			mut h := plugins.new_host(plug_drift_host_cfg(clk, .test_mock_only), plug_drift_provider(&st))!
			defer {
				h.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			handle := h.load_sandboxed(mut bctx_val, plug_drift_manifest(art), art, cap_spec)!
			mut res := h.call(mut bctx_val, handle, 'run', '/app/work/job', []u8{})!
			bool_out = res.enforced_by_os
			text_out = if res.tcb_boundary == '' { '' } else { res.tcb_boundary.clone() }
			res.destroy()

			if _ := plugins.new_host(plug_drift_host_cfg(clk, .os_enforced_required),
				plug_drift_provider(&st)) {
				bool_sec = false
			} else {
				bool_sec = errors.code_of(err) == plugins.err_sandbox_required
				errors.destroy_error(err)
			}
		}
		'plug_entry_denied' {
			mut st := PlugDriftProvState{}
			mut h := plugins.new_host(plug_drift_host_cfg(clk, .test_mock_only), plug_drift_provider(&st))!
			defer {
				h.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			handle := h.load_sandboxed(mut bctx_val, plug_drift_manifest(art), art, cap_spec)!
			if _ := h.call(mut bctx_val, handle, 'forbidden_entry', '/app/work/job', []u8{}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = st.called
		}
		'plug_capability_denied' {
			mut st := PlugDriftProvState{}
			mut h := plugins.new_host(plug_drift_host_cfg(clk, .test_mock_only), plug_drift_provider(&st))!
			defer {
				h.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			handle := h.load_sandboxed(mut bctx_val, plug_drift_manifest(art), art, cap_spec)!
			if _ := h.call(mut bctx_val, handle, 'run', '/app/other/job', []u8{}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = st.called
		}
		'plug_unload_revokes_and_blocks' {
			mut st := PlugDriftProvState{}
			mut h := plugins.new_host(plug_drift_host_cfg(clk, .test_mock_only), plug_drift_provider(&st))!
			defer {
				h.destroy()
			}
			mut bctx_val := bctx.background()
			defer {
				bctx_val.destroy()
			}
			handle := h.load_sandboxed(mut bctx_val, plug_drift_manifest(art), art, cap_spec)!
			mut rep := h.unload(handle)!
			int_out = i64(rep.revoked_capabilities)
			int_sec = i64(rep.orphan_callbacks)
			rep.destroy()
			if _ := h.call(mut bctx_val, handle, 'run', '/app/work/job', []u8{}) {
				status = 'unexpected_ok'
			} else {
				status = '${errors.code_of(err)}'
				errors.destroy_error(err)
			}
		}
		else {
			return error('unknown operation: ${op}')
		}
	}

	defer {
		if text_out != '' {
			unsafe { text_out.free() }
		}
		if err_code != '' {
			unsafe { err_code.free() }
		}
		if status != '' {
			unsafe { status.free() }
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
		unsafe { obs.free() }
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_app_plugins_contract() ! {
	cases := [
		'zero-manifest-and-unset-trust-fail-closed',
		'manifest-json-rejects-duplicate-keys',
		'missing-sandbox-provider-fails-closed-no-dlopen-fallback',
		'incompatible-abi-version-rejected-at-load',
		'plugin-below-min-semver-rejected-at-load',
		'artifact-digest-mismatch-rejected-with-corrupt-code',
		'untrusted-manifest-denied-native-load',
		'sandboxed-plugin-runs-mock-honestly-and-os-required-rejects-mock',
		'disallowed-entry-rejected-before-provider-invocation',
		'capability-scope-or-right-violation-denied-before-provider-invocation',
		'unload-revokes-capabilities-cleans-up-and-blocks-subsequent-calls',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'app-plugins'
		test:     'tools.drift.tests.app_plugins_drift_test#test_app_plugins_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_plugins_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}

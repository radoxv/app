module plugins

import base.context as bctx
import base.errors
import base.resources
import codec.interop
import inspect
import observe
import security.capabilities
import security.sandbox
import security.updates

struct LawPrng {
mut:
	state u64
}

fn (mut r LawPrng) next_u64() u64 {
	mut x := r.state
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.state = x
	return x
}

fn (mut r LawPrng) next_bounded(n int) int {
	if n <= 1 {
		return 0
	}
	return int(r.next_u64() % u64(n))
}

struct LawProvState {
mut:
	calls int
}

fn law_prov_supports(self voidptr, policy sandbox.EffectiveSandboxPolicy) bool {
	_ = self
	_ = policy
	return true
}

fn law_prov_run(self voidptr, mut ctx bctx.Context, manifest sandbox.PluginManifest, artifact_bytes []u8, policy sandbox.EffectiveSandboxPolicy, input []u8, mut dst []u8) !sandbox.ProviderRunResult {
	_ = ctx
	_ = manifest
	_ = artifact_bytes
	_ = policy
	_ = input
	_ = dst
	mut st := unsafe { &LawProvState(self) }
	st.calls++
	return sandbox.ProviderRunResult{
		outcome:    .exited_ok
		exit_code:  0
		output_len: 0
	}
}

fn law_native_invoke(self voidptr, mut ctx bctx.Context, entry string, input []u8, mut dst []u8) !int {
	_ = self
	_ = ctx
	_ = entry
	_ = input
	_ = dst
	return 0
}

fn law_native_unload(self voidptr) ! {
	_ = self
}

fn law_host_cfg(clk observe.ClockRef, mode sandbox.EnforcementMode, allow_native bool, allowed_hc []string, rules []EntryRule) HostConfig {
	return HostConfig{
		host_abi:             interop.AbiVersion{
			major:       2
			minor:       1
			patch:       0
			layout_hash: 0xabcd
		}
		min_plugin_version:   updates.SemVer{
			major: 1
			minor: 2
			patch: 0
		}
		max_plugins:          8
		max_output_bytes:     256
		allow_trusted_native: allow_native
		sandbox_cfg:          sandbox.SandboxConfig{
			backend:          .os_process_cgroups
			limits:           sandbox.SandboxLimits{
				memory_bytes:     resources.finite_limit(16 * 1024 * 1024)
				cpu_ms:           resources.finite_limit(500)
				fuel:             resources.finite_limit(50000)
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
			tcb_boundary:     'law-mock-sandbox'
			enforcement_mode: mode
		}
		capability_cfg:       capabilities.RegistryConfig{
			max_capabilities:     64
			max_delegation_depth: 2
			clock:                clk
		}
		entry_rules:          rules
		clock:                clk
	}
}

fn law_trial_id(idx int) string {
	return match idx % 10 {
		0 { 'law-0' }
		1 { 'law-1' }
		2 { 'law-2' }
		3 { 'law-3' }
		4 { 'law-4' }
		5 { 'law-5' }
		6 { 'law-6' }
		7 { 'law-7' }
		8 { 'law-8' }
		else { 'law-9' }
	}
}

fn law_model_id(idx int) string {
	return match idx % 10 {
		0 { 'p-0' }
		1 { 'p-1' }
		2 { 'p-2' }
		3 { 'p-3' }
		4 { 'p-4' }
		5 { 'p-5' }
		6 { 'p-6' }
		7 { 'p-7' }
		8 { 'p-8' }
		else { 'p-9' }
	}
}

fn test_law_untrusted_isolation_and_digest_abi_version_binding() ! {
	clk := observe.system_clock_ref(.system_utc)!
	mut st := &LawProvState{}
	defer {
		unsafe { free(st) }
	}
	allowed_hc := ['log']
	rules := [
		EntryRule{
			entry:          'exec_op'
			required_right: capabilities.right_exec
			scope_prefix:   '/tenant/a'
		},
		EntryRule{
			entry:          'read_op'
			required_right: capabilities.right_read
			scope_prefix:   '/tenant'
		},
	]
	defer {
		unsafe {
			(&array(&allowed_hc)).free()
			rules.free()
		}
	}
	mock_prov := sandbox.IsolationProviderRef{
		self:                  st
		name:                  'law-mock'
		backend:               .os_process_cgroups
		enforces_os_isolation: false
		supports_policy_fn:    law_prov_supports
		run_fn:                law_prov_run
	}

	// Law 1: .os_enforced_required rejects enforces_os_isolation: false.
	if _ := new_host(law_host_cfg(clk, .os_enforced_required, true, allowed_hc, rules), mock_prov) {
		assert false
	} else {
		assert errors.code_of(err) == err_sandbox_required
		errors.destroy_error(err)
	}

	mut h := new_host(law_host_cfg(clk, .test_mock_only, true, allowed_hc, rules), mock_prov)!
	defer {
		h.destroy()
	}
	assert !h.uses_dlopen_as_sandbox()

	mut prng := LawPrng{
		state: 0x51a9c3d7e204b81f
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	ack := NativeTrustAck{
		acknowledged_no_sandbox: true
		operator_note:           'law-test'
	}
	nref := NativePluginRef{
		name:      'law-nat'
		invoke_fn: law_native_invoke
		unload_fn: law_native_unload
	}
	cap_spec := capabilities.CapabilitySpec{
		scope:           '/tenant/a'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 4102444800
	}

	for trial := 0; trial < 20; trial++ {
		mut art := []u8{len: 16, cap: 16}
		unsafe { art.flags.set(.noslices) }
		for i := 0; i < 16; i++ {
			art[i] = u8(prng.next_u64() & 0xff)
		}
		m := Manifest{
			id:                  law_trial_id(trial)
			version:             updates.SemVer{
				major: 1
				minor: 2
				patch: u32(trial)
			}
			abi:                 interop.AbiVersion{
				major:       2
				minor:       1
				patch:       0
				layout_hash: 0xabcd
			}
			trust:               .untrusted_sandboxed
			artifact_digest:     inspect.sha256_bytes(art)
			required_backend:    .os_process_cgroups
			requested_hostcalls: allowed_hc
			required_rights:     capabilities.right_exec
		}

		// Untrusted manifest in load_trusted_native always fails closed.
		if _ := h.load_trusted_native(mut ctx, m, art, ack, nref, cap_spec) {
			assert false
		} else {
			assert errors.code_of(err) == err_untrusted_native_denied
			errors.destroy_error(err)
		}

		// Single-bit mutation always fails with err_digest_mismatch (.corrupt).
		mut tampered := clone_bytes(art)
		byte_idx := prng.next_bounded(16)
		bit_idx := prng.next_bounded(8)
		tampered[byte_idx] ^= u8(1) << u8(bit_idx)
		if _ := h.load_sandboxed(mut ctx, m, tampered, cap_spec) {
			assert false
		} else {
			assert errors.code_of(err) == err_digest_mismatch
			assert errors.category_of(err) == .corrupt
			errors.destroy_error(err)
		}

		// Incompatible ABI (major mismatch, minor downgrade, or layout_hash mismatch).
		bad_abi := match trial % 3 {
			0 {
				interop.AbiVersion{
					major:       3
					minor:       1
					patch:       0
					layout_hash: 0xabcd
				}
			}
			1 {
				interop.AbiVersion{
					major:       2
					minor:       0
					patch:       0
					layout_hash: 0xabcd
				}
			}
			else {
				interop.AbiVersion{
					major:       2
					minor:       1
					patch:       0
					layout_hash: 0xdead
				}
			}
		}
		m_bad_abi := Manifest{
			...m
			abi: bad_abi
		}
		if _ := h.load_sandboxed(mut ctx, m_bad_abi, art, cap_spec) {
			assert false
		} else {
			assert errors.code_of(err) == err_abi_incompatible
			errors.destroy_error(err)
		}

		// Version below min_plugin_version (1.2.0) always fails.
		m_bad_ver := Manifest{
			...m
			version: updates.SemVer{
				major: 1
				minor: 1
				patch: 99
			}
		}
		if _ := h.load_sandboxed(mut ctx, m_bad_ver, art, cap_spec) {
			assert false
		} else {
			assert errors.code_of(err) == err_version_incompatible
			errors.destroy_error(err)
		}

		unsafe {
			tampered.free()
			art.free()
		}
	}
	assert h.loaded_count() == 0
}

struct OracleSlot {
mut:
	handle   PluginHandle
	id       string
	rights   u32
	scope    string
	unloaded bool
}

fn oracle_scope_contains(cap_scope string, target string) bool {
	if cap_scope == target {
		return true
	}
	if target.len > cap_scope.len && target.starts_with(cap_scope) {
		return cap_scope == '/' || target[cap_scope.len] == `/`
	}
	return false
}

fn test_law_model_equivalence_and_cascading_unload() ! {
	clk := observe.system_clock_ref(.system_utc)!
	mut st := &LawProvState{}
	defer {
		unsafe { free(st) }
	}
	allowed_hc := ['log']
	rules := [
		EntryRule{
			entry:          'exec_op'
			required_right: capabilities.right_exec
			scope_prefix:   '/tenant/a'
		},
		EntryRule{
			entry:          'read_op'
			required_right: capabilities.right_read
			scope_prefix:   '/tenant'
		},
	]
	defer {
		unsafe {
			(&array(&allowed_hc)).free()
			rules.free()
		}
	}
	mock_prov := sandbox.IsolationProviderRef{
		self:                  st
		name:                  'law-model-prov'
		backend:               .os_process_cgroups
		enforces_os_isolation: false
		supports_policy_fn:    law_prov_supports
		run_fn:                law_prov_run
	}
	hv := new_host(law_host_cfg(clk, .test_mock_only, false, allowed_hc, rules), mock_prov)!
	mut h := &Host{}
	unsafe {
		*h = hv
	}
	defer {
		h.destroy()
		unsafe { free(h) }
	}

	mut prng := LawPrng{
		state: 0x9e3779b97f4a7c15
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}

	mut oracle := []OracleSlot{cap: 32}
	unsafe { oracle.flags.set(.noslices) }
	defer {
		for i := 0; i < oracle.len; i++ {
			if oracle[i].id.len > 0 {
				unsafe { oracle[i].id.free() }
			}
		}
		if oracle.cap > 0 {
			unsafe { oracle.free() }
		}
	}

	art := [u8(1), 3, 5, 7]
	inp := [u8(9)]
	defer {
		unsafe {
			art.free()
			inp.free()
		}
	}
	dig := inspect.sha256_bytes(art)

	for step := 0; step < 60; step++ {
		action := prng.next_bounded(3)
		if action == 0 || oracle.len == 0 {
			// Attempt load_sandboxed.
			pid := law_model_id(step)
			rights := if (step & 1) == 0 {
				capabilities.right_exec
			} else {
				capabilities.right_exec | capabilities.right_read
			}
			scope := if (step % 3) == 0 { '/tenant/a' } else { '/tenant/b' }
			m := Manifest{
				id:                  pid
				version:             updates.SemVer{
					major: 1
					minor: 2
					patch: 0
				}
				abi:                 interop.AbiVersion{
					major:       2
					minor:       1
					patch:       0
					layout_hash: 0xabcd
				}
				trust:               .untrusted_sandboxed
				artifact_digest:     dig
				required_backend:    .os_process_cgroups
				requested_hostcalls: allowed_hc
				required_rights:     capabilities.right_exec
			}
			cap_spec := capabilities.CapabilitySpec{
				scope:           scope
				tenant_id:       't1'
				rights:          rights
				expires_at_unix: 4102444800
			}
			mut dup := false
			mut active_cnt := 0
			for o in oracle {
				if !o.unloaded {
					active_cnt++
					if o.id == pid {
						dup = true
					}
				}
			}
			if handle := h.load_sandboxed(mut ctx, m, art, cap_spec) {
				assert !dup && active_cnt < 8
				oracle << OracleSlot{
					handle:   handle
					id:       pid.clone()
					rights:   rights
					scope:    scope
					unloaded: false
				}
			} else {
				code := errors.code_of(err)
				errors.destroy_error(err)
				if dup {
					assert code == err_duplicate_plugin
				} else {
					assert active_cnt >= 8 && code == err_limit_exceeded
				}
			}
		} else if action == 1 {
			// Call a random handle from oracle.
			idx := prng.next_bounded(oracle.len)
			o := oracle[idx]
			entry_pick := prng.next_bounded(3)
			entry := match entry_pick {
				0 { 'exec_op' }
				1 { 'read_op' }
				else { 'bad_op' }
			}
			target := match prng.next_bounded(3) {
				0 { '/tenant/a/item' }
				1 { '/tenant/b/item' }
				else { '/tenant/ab' }
			}
			prev_prov_calls := st.calls
			if mut res := h.call(mut ctx, o.handle, entry, target, inp) {
				res.destroy()
				assert !o.unloaded
				assert entry != 'bad_op'
				req_r := if entry == 'exec_op' {
					capabilities.right_exec
				} else {
					capabilities.right_read
				}
				req_p := if entry == 'exec_op' { '/tenant/a' } else { '/tenant' }
				assert oracle_scope_contains(req_p, target)
				assert (o.rights & req_r) == req_r
				assert oracle_scope_contains(o.scope, target)
				assert st.calls == prev_prov_calls + 1
			} else {
				code := errors.code_of(err)
				errors.destroy_error(err)
				assert st.calls == prev_prov_calls
				if o.unloaded {
					assert code == err_plugin_unloaded || code == err_plugin_not_found
				} else if entry == 'bad_op' {
					assert code == err_entry_denied
				} else {
					assert code == err_capability_denied
				}
			}
		} else {
			// Unload a random handle from oracle.
			idx := prng.next_bounded(oracle.len)
			o := oracle[idx]
			if mut rep := h.unload(o.handle) {
				assert !o.unloaded
				assert rep.orphan_callbacks == 0
				assert rep.revoked_capabilities == 1
				rep.destroy()
				oracle[idx].unloaded = true
				assert h.plugin_state(o.handle) == .unloaded
			} else {
				code := errors.code_of(err)
				errors.destroy_error(err)
				assert o.unloaded && (code == err_plugin_unloaded || code == err_plugin_not_found)
			}
		}

		// Verify loaded_count matches oracle active count after every step.
		mut expected_active := 0
		for o in oracle {
			if !o.unloaded {
				expected_active++
			}
		}
		assert h.loaded_count() == expected_active
	}
}

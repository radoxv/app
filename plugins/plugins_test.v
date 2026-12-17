module plugins

import base.clock as bclock
import base.context as bctx
import base.errors
import base.resources
import codec.interop
import inspect
import observe
import os
import security.capabilities
import security.sandbox
import security.updates
import sync

struct TestProviderState {
mut:
	mtx           &sync.Mutex = unsafe { nil }
	call_count    int
	last_framed   []u8
	return_bytes  []u8
	return_exit   int
	block_on_call bool
	call_started  bool
	allow_finish  bool
}

fn (mut s TestProviderState) destroy() {
	if s.last_framed.cap > 0 {
		unsafe { s.last_framed.free() }
	}
	if s.return_bytes.cap > 0 {
		unsafe { s.return_bytes.free() }
	}
	if s.mtx != unsafe { nil } {
		s.mtx.destroy()
		unsafe { free(s.mtx) }
		s.mtx = unsafe { nil }
	}
}

fn mock_prov_supports(self voidptr, policy sandbox.EffectiveSandboxPolicy) bool {
	_ = self
	_ = policy
	return true
}

fn mock_prov_run(self voidptr, mut ctx bctx.Context, manifest sandbox.PluginManifest, artifact_bytes []u8, policy sandbox.EffectiveSandboxPolicy, input []u8, mut dst []u8) !sandbox.ProviderRunResult {
	_ = ctx
	_ = manifest
	_ = artifact_bytes
	_ = policy
	mut st := unsafe { &TestProviderState(self) }
	if st.mtx != unsafe { nil } {
		st.mtx.lock()
		st.call_count++
		if st.last_framed.cap > 0 {
			unsafe { st.last_framed.free() }
		}
		st.last_framed = clone_bytes(input)
		out_len := if st.return_bytes.len <= dst.len { st.return_bytes.len } else { dst.len }
		for i := 0; i < out_len; i++ {
			dst[i] = st.return_bytes[i]
		}
		ec := st.return_exit
		st.mtx.unlock()
		return sandbox.ProviderRunResult{
			outcome:    .exited_ok
			exit_code:  ec
			output_len: out_len
		}
	}
	st.call_count++
	if st.last_framed.cap > 0 {
		unsafe { st.last_framed.free() }
	}
	st.last_framed = clone_bytes(input)
	out_len := if st.return_bytes.len <= dst.len { st.return_bytes.len } else { dst.len }
	for i := 0; i < out_len; i++ {
		dst[i] = st.return_bytes[i]
	}
	return sandbox.ProviderRunResult{
		outcome:    .exited_ok
		exit_code:  st.return_exit
		output_len: out_len
	}
}

struct BlockingNativeState {
mut:
	mtx          &sync.Mutex = unsafe { nil }
	in_call      bool
	release_call bool
	fail_unload  bool
	unload_calls int
}

fn (mut b BlockingNativeState) destroy() {
	if b.mtx != unsafe { nil } {
		b.mtx.destroy()
		unsafe { free(b.mtx) }
		b.mtx = unsafe { nil }
	}
}

fn blocking_native_invoke(self voidptr, mut ctx bctx.Context, entry string, input []u8, mut dst []u8) !int {
	_ = ctx
	_ = entry
	mut st := unsafe { &BlockingNativeState(self) }
	if st.mtx != unsafe { nil } {
		st.mtx.lock()
		st.in_call = true
		st.mtx.unlock()
		for {
			st.mtx.lock()
			rel := st.release_call
			st.mtx.unlock()
			if rel {
				break
			}
		}
	}
	n := if input.len <= dst.len { input.len } else { dst.len }
	for i := 0; i < n; i++ {
		dst[i] = input[i]
	}
	return n
}

fn blocking_native_unload(self voidptr) ! {
	mut st := unsafe { &BlockingNativeState(self) }
	if st.mtx != unsafe { nil } {
		st.mtx.lock()
		st.unload_calls++
		should_fail := st.fail_unload
		st.mtx.unlock()
		if should_fail {
			return errors.new_literal(err_unload_failed, .unavailable, 'simulated native unload failure')
		}
		return
	}
	st.unload_calls++
	if st.fail_unload {
		return errors.new_literal(err_unload_failed, .unavailable, 'simulated native unload failure')
	}
}

fn make_test_limits() sandbox.SandboxLimits {
	return sandbox.SandboxLimits{
		memory_bytes:     resources.finite_limit(32 * 1024 * 1024)
		cpu_ms:           resources.finite_limit(1000)
		fuel:             resources.finite_limit(100000)
		wall_timeout_ms:  1000
		max_output_bytes: 1024
		max_open_fds:     8
	}
}

fn make_test_host_cfg(clk observe.ClockRef, mode sandbox.EnforcementMode, allow_native bool, allowed_hc []string, rules []EntryRule) HostConfig {
	return HostConfig{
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
		allow_trusted_native: allow_native
		sandbox_cfg:          sandbox.SandboxConfig{
			backend:          .os_process_cgroups
			limits:           make_test_limits()
			egress:           sandbox.EgressPolicy{
				mode: .deny_all
			}
			hostcalls:        sandbox.HostCallPolicy{
				allowed_calls: allowed_hc
			}
			tcb_boundary:     'test-mock-sandbox'
			enforcement_mode: mode
		}
		capability_cfg:       capabilities.RegistryConfig{
			max_capabilities:     16
			max_delegation_depth: 2
			clock:                clk
		}
		entry_rules:          rules
		clock:                clk
	}
}

fn make_mock_provider(st &TestProviderState, os_enforced bool) sandbox.IsolationProviderRef {
	return sandbox.IsolationProviderRef{
		self:                  unsafe { voidptr(st) }
		name:                  'test-mock-prov'
		backend:               .os_process_cgroups
		enforces_os_isolation: os_enforced
		supports_policy_fn:    mock_prov_supports
		run_fn:                mock_prov_run
	}
}

fn make_untrusted_manifest(id string, art []u8, hostcalls []string) Manifest {
	return Manifest{
		id:                  id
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
		requested_hostcalls: hostcalls
		required_rights:     capabilities.right_exec
	}
}

fn test_manifest_validate_clone_and_parse() ! {
	art := [u8(10), 20, 30, 40]
	defer {
		unsafe { art.free() }
	}
	dig := inspect.sha256_bytes(art)
	hex := dig.hex()!
	defer {
		unsafe { hex.free() }
	}
	js := '{"id":"plug.alpha_1","version":{"major":1,"minor":2,"patch":3},"abi":{"major":1,"minor":0,"patch":0,"layout_hash":4660},"trust":"untrusted_sandboxed","artifact_sha256":"${hex}","required_backend":"os_process_cgroups","requested_hostcalls":["log"],"needs_network":false,"required_rights":4}'
	raw := js.bytes()
	defer {
		unsafe { raw.free() }
		unsafe { js.free() }
	}
	mut m := parse_manifest(raw, 4096)!
	defer {
		m.destroy()
	}
	assert m.id == 'plug.alpha_1'
	assert m.version.major == 1 && m.version.minor == 2 && m.version.patch == 3
	assert m.abi.layout_hash == 4660
	assert m.trust == .untrusted_sandboxed
	assert m.required_backend == .os_process_cgroups
	assert m.requested_hostcalls.len == 1 && m.requested_hostcalls[0] == 'log'
	assert m.required_rights == 4

	mut cloned := m.clone()!
	assert cloned.id == m.id
	cloned.destroy()
	cloned.destroy()

	// Duplicate key must fail with err_invalid_manifest.
	dup_js := '{"id":"a","id":"b","version":{"major":1,"minor":0,"patch":0},"abi":{"major":1,"minor":0,"patch":0,"layout_hash":1},"trust":"untrusted_sandboxed","artifact_sha256":"${hex}","required_backend":"os_process_cgroups","required_rights":4}'
	dup_raw := dup_js.bytes()
	defer {
		unsafe { dup_raw.free() }
		unsafe { dup_js.free() }
	}
	if _ := parse_manifest(dup_raw, 4096) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_manifest
		errors.destroy_error(err)
	}

	// Oversized JSON fails with err_limit_exceeded.
	if _ := parse_manifest(raw, 8) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Zero manifest fails closed.
	if _ := (Manifest{}).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_manifest
		errors.destroy_error(err)
	}
}

fn test_read_manifest_streaming_and_bounds() ! {
	art := [u8(1), 2, 3]
	defer {
		unsafe { art.free() }
	}
	hex := inspect.sha256_bytes(art).hex()!
	defer {
		unsafe { hex.free() }
	}
	js := '{"id":"file-plug","version":{"major":1,"minor":0,"patch":0},"abi":{"major":1,"minor":0,"patch":0,"layout_hash":4660},"trust":"untrusted_sandboxed","artifact_sha256":"${hex}","required_backend":"wasi_runtime","required_rights":1}'
	defer {
		unsafe { js.free() }
	}
	td := os.temp_dir()
	pid_s := os.getpid().str()
	tmp_path := '${td}/radoxv_plug_manifest_${pid_s}.json'
	defer {
		unsafe {
			td.free()
			pid_s.free()
			tmp_path.free()
		}
	}
	os.write_file(tmp_path, js)!
	defer {
		os.rm(tmp_path) or {}
	}
	mut m := read_manifest(tmp_path, u64(js.len))!
	assert m.id == 'file-plug'
	assert m.required_backend == .wasi_runtime
	m.destroy()

	if _ := read_manifest(tmp_path, u64(js.len - 1)) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	if _ := read_manifest('/nonexistent/path/manifest.json', 4096) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
}

fn test_host_sandbox_enforcement_and_load_rejections() ! {
	clk := observe.system_clock_ref(.system_utc)!
	mut st := &TestProviderState{}
	defer {
		st.destroy()
		unsafe { free(st) }
	}
	allowed_hc := ['log']
	rules := [
		EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   '/app/work'
		},
		EntryRule{
			entry:          'read_meta'
			required_right: capabilities.right_read
			scope_prefix:   '/app'
		},
	]
	defer {
		unsafe {
			(&array(&allowed_hc)).free()
			rules.free()
		}
	}

	// Missing provider fails closed with err_sandbox_required.
	cfg_os := make_test_host_cfg(clk, .os_enforced_required, false, allowed_hc, rules)
	if _ := new_host(cfg_os, sandbox.IsolationProviderRef{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_sandbox_required
		errors.destroy_error(err)
	}

	// .os_enforced_required rejects mock provider with enforces_os_isolation: false.
	if _ := new_host(cfg_os, make_mock_provider(st, false)) {
		assert false
	} else {
		assert errors.code_of(err) == err_sandbox_required
		errors.destroy_error(err)
	}

	cfg_mock := make_test_host_cfg(clk, .test_mock_only, false, allowed_hc, rules)
	mut h := new_host(cfg_mock, make_mock_provider(st, false))!
	defer {
		h.destroy()
	}
	assert !h.uses_dlopen_as_sandbox()

	art := [u8(5), 6, 7, 8]
	defer {
		unsafe { art.free() }
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	cap_spec := capabilities.CapabilitySpec{
		scope:           '/app/work/job1'
		tenant_id:       't1'
		rights:          capabilities.right_exec | capabilities.right_read
		expires_at_unix: 4102444800
	}

	// ABI mismatch.
	mut bad_abi := make_untrusted_manifest('p-abi', art, allowed_hc)
	bad_abi = Manifest{
		...bad_abi
		abi: interop.AbiVersion{
			major:       2
			minor:       0
			patch:       0
			layout_hash: 0x1234
		}
	}
	if _ := h.load_sandboxed(mut ctx, bad_abi, art, cap_spec) {
		assert false
	} else {
		assert errors.code_of(err) == err_abi_incompatible
		errors.destroy_error(err)
	}

	// SemVer too old.
	mut bad_ver := make_untrusted_manifest('p-ver', art, allowed_hc)
	bad_ver = Manifest{
		...bad_ver
		version: updates.SemVer{
			major: 0
			minor: 9
			patch: 9
		}
	}
	if _ := h.load_sandboxed(mut ctx, bad_ver, art, cap_spec) {
		assert false
	} else {
		assert errors.code_of(err) == err_version_incompatible
		errors.destroy_error(err)
	}

	// Digest mismatch (1-bit tamper).
	tampered := [u8(5), 6, 7, 9]
	defer {
		unsafe { tampered.free() }
	}
	good_m := make_untrusted_manifest('p-good', art, allowed_hc)
	if _ := h.load_sandboxed(mut ctx, good_m, tampered, cap_spec) {
		assert false
	} else {
		assert errors.code_of(err) == err_digest_mismatch
		assert errors.category_of(err) == .corrupt
		errors.destroy_error(err)
	}

	// Untrusted manifest denied in load_trusted_native.
	ack := NativeTrustAck{
		acknowledged_no_sandbox: true
		operator_note:           'approved'
	}
	nref := NativePluginRef{
		name:      'nat'
		invoke_fn: blocking_native_invoke
		unload_fn: blocking_native_unload
	}
	if _ := h.load_trusted_native(mut ctx, good_m, art, ack, nref, cap_spec) {
		assert false
	} else {
		assert errors.code_of(err) == err_untrusted_native_denied
		errors.destroy_error(err)
	}
	assert h.loaded_count() == 0
}

fn test_sandboxed_call_entry_capability_and_unload() ! {
	clk := observe.system_clock_ref(.system_utc)!
	mut st := &TestProviderState{
		return_bytes: [u8(`o`), `k`]
		return_exit:  0
	}
	defer {
		st.destroy()
		unsafe { free(st) }
	}
	allowed_hc := ['log']
	rules := [
		EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   '/app/work'
		},
		EntryRule{
			entry:          'read_meta'
			required_right: capabilities.right_read
			scope_prefix:   '/app'
		},
	]
	defer {
		unsafe {
			(&array(&allowed_hc)).free()
			rules.free()
		}
	}
	cfg := make_test_host_cfg(clk, .test_mock_only, false, allowed_hc, rules)
	mut h := new_host(cfg, make_mock_provider(st, false))!
	defer {
		h.destroy()
	}
	art := [u8(1), 2, 3, 4]
	defer {
		unsafe { art.free() }
	}
	m := make_untrusted_manifest('plug1', art, allowed_hc)
	cap_spec := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 4102444800
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	handle := h.load_sandboxed(mut ctx, m, art, cap_spec)!
	assert h.loaded_count() == 1
	assert h.plugin_state(handle) == .loaded

	// Valid call.
	inp := [u8(`h`), `i`]
	defer {
		unsafe { inp.free() }
	}
	mut res := h.call(mut ctx, handle, 'run', '/app/work/task1', inp)!
	assert res.is_valid()
	assert !res.enforced_by_os
	assert res.tcb_boundary == 'test-mock-sandbox'
	assert res.output.len == 2 && res.output[0] == `o` && res.output[1] == `k`
	// Verify framing: u32_be(3) || "run" || "hi"
	assert st.last_framed.len == 4 + 3 + 2
	assert st.last_framed[3] == 3 && st.last_framed[4] == `r` && st.last_framed[7] == `h`
	res.destroy()

	prev_calls := st.call_count

	// Disallowed entry: 0 provider calls.
	if _ := h.call(mut ctx, handle, 'unknown_entry', '/app/work/task1', inp) {
		assert false
	} else {
		assert errors.code_of(err) == err_entry_denied
		errors.destroy_error(err)
	}
	assert st.call_count == prev_calls

	// Scope prefix boundary violation (/app/worker != /app/work/*): 0 provider calls.
	if _ := h.call(mut ctx, handle, 'run', '/app/worker', inp) {
		assert false
	} else {
		assert errors.code_of(err) == err_capability_denied
		errors.destroy_error(err)
	}
	assert st.call_count == prev_calls

	// Missing right (read_meta requires right_read, token only has right_exec): 0 provider calls.
	if _ := h.call(mut ctx, handle, 'read_meta', '/app/work/task1', inp) {
		assert false
	} else {
		assert errors.code_of(err) == err_capability_denied
		errors.destroy_error(err)
	}
	assert st.call_count == prev_calls

	// Unload revokes capabilities and blocks subsequent calls.
	mut rep := h.unload(handle)!
	assert rep.is_valid()
	assert rep.plugin_id == 'plug1'
	assert rep.revoked_capabilities == 1
	assert rep.orphan_callbacks == 0
	rep.destroy()
	assert h.loaded_count() == 0
	assert h.plugin_state(handle) == .unloaded

	if _ := h.call(mut ctx, handle, 'run', '/app/work/task1', inp) {
		assert false
	} else {
		assert errors.code_of(err) == err_plugin_unloaded
		errors.destroy_error(err)
	}
}

struct ActiveCallWorkerArgs {
mut:
	host   &Host
	handle PluginHandle
	err_c  int
}

fn active_call_worker(args &ActiveCallWorkerArgs) {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	inp := [u8(9), 8]
	defer {
		unsafe { inp.free() }
	}
	mut a := unsafe { args }
	mut res := a.host.call(mut ctx, a.handle, 'run', '/app/work/1', inp) or {
		a.err_c = errors.code_of(err)
		errors.destroy_error(err)
		return
	}
	res.destroy()
}

fn test_active_call_blocks_unload_and_native_unload_failure_is_terminal() ! {
	clk := observe.system_clock_ref(.system_utc)!
	mut st := &TestProviderState{}
	defer {
		st.destroy()
		unsafe { free(st) }
	}
	allowed_hc := ['log']
	rules := [
		EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   '/app/work'
		},
		EntryRule{
			entry:          'read_meta'
			required_right: capabilities.right_read
			scope_prefix:   '/app'
		},
	]
	defer {
		unsafe {
			(&array(&allowed_hc)).free()
			rules.free()
		}
	}
	cfg := make_test_host_cfg(clk, .test_mock_only, true, allowed_hc, rules)
	hv := new_host(cfg, make_mock_provider(st, false))!
	mut h := &Host{}
	unsafe {
		*h = hv
	}
	defer {
		h.destroy()
		unsafe { free(h) }
	}

	mut nat_mtx := &sync.Mutex{}
	nat_mtx.init()
	mut nat_st := &BlockingNativeState{
		mtx: nat_mtx
	}
	defer {
		nat_st.destroy()
		unsafe { free(nat_st) }
	}

	art := [u8(1), 2, 3]
	defer {
		unsafe { art.free() }
	}
	nat_m := Manifest{
		id:              'nat-plug'
		version:         updates.SemVer{
			major: 1
			minor: 0
			patch: 0
		}
		abi:             interop.AbiVersion{
			major:       1
			minor:       0
			patch:       0
			layout_hash: 0x1234
		}
		trust:           .trusted_native_explicit
		artifact_digest: inspect.sha256_bytes(art)
		required_rights: capabilities.right_exec
	}
	ack := NativeTrustAck{
		acknowledged_no_sandbox: true
		operator_note:           'explicitly trusted for test'
	}
	nref := NativePluginRef{
		self:      nat_st
		name:      'blocking-native'
		invoke_fn: blocking_native_invoke
		unload_fn: blocking_native_unload
	}
	cap_spec := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 4102444800
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	handle := h.load_trusted_native(mut ctx, nat_m, art, ack, nref, cap_spec)!

	mut wargs := &ActiveCallWorkerArgs{
		host:   h
		handle: handle
	}
	defer {
		unsafe { free(wargs) }
	}
	th := spawn active_call_worker(wargs)

	// Wait until worker is inside blocking_native_invoke.
	for {
		nat_mtx.lock()
		started := nat_st.in_call
		nat_mtx.unlock()
		if started {
			break
		}
	}

	// Unload while active call is in-flight must fail with err_active_calls_pending.
	if _ := h.unload(handle) {
		assert false
	} else {
		assert errors.code_of(err) == err_active_calls_pending
		errors.destroy_error(err)
	}
	assert h.plugin_state(handle) == .loaded

	// Configure unload_fn to fail, then release active call and join worker.
	nat_mtx.lock()
	nat_st.fail_unload = true
	nat_st.release_call = true
	nat_mtx.unlock()
	th.wait()
	assert wargs.err_c == 0

	// Now unload runs, returns err_unload_failed, AND handle is terminally .unloaded.
	if _ := h.unload(handle) {
		assert false
	} else {
		assert errors.code_of(err) == err_unload_failed
		errors.destroy_error(err)
	}
	assert h.plugin_state(handle) == .unloaded
	assert h.loaded_count() == 0
	if _ := h.call(mut ctx, handle, 'run', '/app/work/1', art) {
		assert false
	} else {
		assert errors.code_of(err) == err_plugin_unloaded
		errors.destroy_error(err)
	}
}

struct ConcurrentCallWorkerArgs {
mut:
	host   &Host
	handle PluginHandle
	iters  int
	failed bool
}

fn concurrent_call_worker(args &ConcurrentCallWorkerArgs) {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	inp := [u8(1), 2]
	defer {
		unsafe { inp.free() }
	}
	mut a := unsafe { args }
	for i := 0; i < a.iters; i++ {
		_ = a.host.loaded_count()
		st := a.host.plugin_state(a.handle)
		if st != .loaded {
			a.failed = true
			return
		}
		mut res := a.host.call(mut ctx, a.handle, 'run', '/app/work/item', inp) or {
			errors.destroy_error(err)
			a.failed = true
			return
		}
		res.destroy()
	}
}

fn test_concurrent_calls_and_queries_tsan_clean() ! {
	clk := observe.system_clock_ref(.system_utc)!
	mut pmtx := &sync.Mutex{}
	pmtx.init()
	mut st := &TestProviderState{
		mtx:          pmtx
		return_bytes: [u8(42)]
	}
	defer {
		st.destroy()
		unsafe { free(st) }
	}
	allowed_hc := ['log']
	rules := [
		EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   '/app/work'
		},
		EntryRule{
			entry:          'read_meta'
			required_right: capabilities.right_read
			scope_prefix:   '/app'
		},
	]
	defer {
		unsafe {
			(&array(&allowed_hc)).free()
			rules.free()
		}
	}
	cfg := make_test_host_cfg(clk, .test_mock_only, false, allowed_hc, rules)
	hv := new_host(cfg, make_mock_provider(st, false))!
	mut h := &Host{}
	unsafe {
		*h = hv
	}
	defer {
		h.destroy()
		unsafe { free(h) }
	}
	art := [u8(7), 8, 9]
	defer {
		unsafe { art.free() }
	}
	m := make_untrusted_manifest('conc-plug', art, allowed_hc)
	cap_spec := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 4102444800
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	handle := h.load_sandboxed(mut ctx, m, art, cap_spec)!

	mut w0 := &ConcurrentCallWorkerArgs{
		host:   h
		handle: handle
		iters:  25
	}
	mut w1 := &ConcurrentCallWorkerArgs{
		host:   h
		handle: handle
		iters:  25
	}
	mut w2 := &ConcurrentCallWorkerArgs{
		host:   h
		handle: handle
		iters:  25
	}
	defer {
		unsafe {
			free(w0)
			free(w1)
			free(w2)
		}
	}
	t0 := spawn concurrent_call_worker(w0)
	t1 := spawn concurrent_call_worker(w1)
	t2 := spawn concurrent_call_worker(w2)
	t0.wait()
	t1.wait()
	t2.wait()

	assert !w0.failed && !w1.failed && !w2.failed
	assert st.call_count == 75
	mut rep := h.unload(handle)!
	rep.destroy()
}

struct ReentrantClockState {
mut:
	host         &Host = unsafe { nil }
	saw_count    int
	callback_hit bool
}

fn reentrant_clock_wall(data voidptr) !bclock.Timestamp {
	mut st := unsafe { &ReentrantClockState(data) }
	if st != unsafe { nil } && st.host != unsafe { nil } && st.host.is_valid() {
		st.saw_count = st.host.loaded_count()
		st.callback_hit = true
	}
	return bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)
}

fn test_custom_clock_reentrant_loaded_count_no_deadlock() ! {
	mut clk_st := &ReentrantClockState{}
	defer {
		unsafe { free(clk_st) }
	}
	clk := observe.custom_clock_ref(reentrant_clock_wall, clk_st, bctx.system_monotonic_source())!
	mut st := &TestProviderState{
		return_bytes: [u8(99)]
	}
	defer {
		st.destroy()
		unsafe { free(st) }
	}
	allowed_hc := ['log']
	rules := [
		EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   '/app/work'
		},
	]
	defer {
		unsafe {
			(&array(&allowed_hc)).free()
			rules.free()
		}
	}
	cfg := make_test_host_cfg(clk, .test_mock_only, false, allowed_hc, rules)
	hv := new_host(cfg, make_mock_provider(st, false))!
	mut h := &Host{}
	unsafe {
		*h = hv
	}
	defer {
		h.destroy()
		unsafe { free(h) }
	}
	clk_st.host = h

	art := [u8(1), 2, 3]
	defer {
		unsafe { art.free() }
	}
	m := make_untrusted_manifest('reentrant-plug', art, allowed_hc)
	cap_spec := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 4102444800
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	handle := h.load_sandboxed(mut ctx, m, art, cap_spec)!
	inp := [u8(5)]
	defer {
		unsafe { inp.free() }
	}
	mut res := h.call(mut ctx, handle, 'run', '/app/work/1', inp)!
	defer {
		res.destroy()
	}
	assert clk_st.callback_hit
	assert clk_st.saw_count == 1
	assert res.output.len == 1 && res.output[0] == 99
}

struct OutcomeProvState {
mut:
	outcome sandbox.ExitOutcome
}

fn outcome_prov_run(self voidptr, mut ctx bctx.Context, manifest sandbox.PluginManifest, artifact_bytes []u8, policy sandbox.EffectiveSandboxPolicy, input []u8, mut dst []u8) !sandbox.ProviderRunResult {
	_ = ctx
	_ = manifest
	_ = artifact_bytes
	_ = policy
	_ = input
	_ = dst
	st := unsafe { &OutcomeProvState(self) }
	return sandbox.ProviderRunResult{
		outcome:    st.outcome
		exit_code:  1
		output_len: 0
	}
}

fn mutating_native_invoke(self voidptr, mut ctx bctx.Context, entry string, input []u8, mut dst []u8) !int {
	_ = self
	_ = ctx
	_ = entry
	_ = input
	// Attempt to shrink dst and claim more bytes than max_output_bytes.
	dst = unsafe { dst[..2] }
	return 10000
}

fn noop_native_unload(self voidptr) ! {
	_ = self
}

fn test_phase4_fixes_rights_outcomes_prefix_and_native_scratch() ! {
	// 1. EntryRule rejects trailing-slash non-root scope_prefix.
	bad_rule := EntryRule{
		entry:          'run'
		required_right: capabilities.right_exec
		scope_prefix:   '/app/work/'
	}
	if _ := bad_rule.validate() {
		assert false, 'trailing slash non-root scope_prefix must fail'
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	root_rule := EntryRule{
		entry:          'run'
		required_right: capabilities.right_exec
		scope_prefix:   '/'
	}
	root_rule.validate()!

	// 2. Sandbox ExitOutcome mapping and required_rights enforcement at load.
	clk := observe.system_clock_ref(.system_utc)!
	mut ost := &OutcomeProvState{
		outcome: .killed_timeout
	}
	defer {
		unsafe { free(ost) }
	}
	prov := sandbox.IsolationProviderRef{
		self:                  ost
		name:                  'outcome-mock'
		backend:               .os_process_cgroups
		enforces_os_isolation: false
		supports_policy_fn:    mock_prov_supports
		run_fn:                outcome_prov_run
	}
	allowed_hc := ['log']
	rules := [
		EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   '/app/work'
		},
	]
	defer {
		unsafe {
			(&array(&allowed_hc)).free()
			rules.free()
		}
	}
	cfg := make_test_host_cfg(clk, .test_mock_only, true, allowed_hc, rules)
	mut h := new_host(cfg, prov)!
	defer {
		h.destroy()
	}
	art := [u8(4), 5, 6]
	defer {
		unsafe { art.free() }
	}
	m := make_untrusted_manifest('outcome-plug', art, allowed_hc)
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}

	// Missing manifest.required_rights (needs right_exec, given right_read) fails closed.
	weak_cap := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_read
		expires_at_unix: 4102444800
	}
	if _ := h.load_sandboxed(mut ctx, m, art, weak_cap) {
		assert false, 'weak cap_spec must fail load_sandboxed'
	} else {
		assert errors.code_of(err) == err_capability_denied
		errors.destroy_error(err)
	}

	good_cap := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 4102444800
	}
	handle := h.load_sandboxed(mut ctx, m, art, good_cap)!
	inp := [u8(1)]
	defer {
		unsafe { inp.free() }
	}

	ost.outcome = .killed_timeout
	if _ := h.call(mut ctx, handle, 'run', '/app/work/1', inp) {
		assert false
	} else {
		assert errors.code_of(err) == err_timeout
		errors.destroy_error(err)
	}

	ost.outcome = .killed_oom
	if _ := h.call(mut ctx, handle, 'run', '/app/work/1', inp) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	ost.outcome = .provider_fault
	if _ := h.call(mut ctx, handle, 'run', '/app/work/1', inp) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}

	// 3. Trusted native required_rights check and scratch_view limit check.
	nat_m := Manifest{
		id:              'nat-mut'
		version:         updates.SemVer{
			major: 1
			minor: 0
			patch: 0
		}
		abi:             interop.AbiVersion{
			major:       1
			minor:       0
			patch:       0
			layout_hash: 0x1234
		}
		trust:           .trusted_native_explicit
		artifact_digest: inspect.sha256_bytes(art)
		required_rights: capabilities.right_exec
	}
	ack := NativeTrustAck{
		acknowledged_no_sandbox: true
		operator_note:           'test'
	}
	nref := NativePluginRef{
		self:      unsafe { nil }
		name:      'mut-native'
		invoke_fn: mutating_native_invoke
		unload_fn: noop_native_unload
	}
	if _ := h.load_trusted_native(mut ctx, nat_m, art, ack, nref, weak_cap) {
		assert false, 'weak cap_spec must fail load_trusted_native'
	} else {
		assert errors.code_of(err) == err_capability_denied
		errors.destroy_error(err)
	}
	nh := h.load_trusted_native(mut ctx, nat_m, art, ack, nref, good_cap)!
	if _ := h.call(mut ctx, nh, 'run', '/app/work/1', inp) {
		assert false, 'oversized native return must fail'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
}

fn test_parse_manifest_requested_mounts_valid_and_rejected() ! {
	art := [u8(11), 22, 33, 44]
	defer {
		unsafe { art.free() }
	}
	dig := inspect.sha256_bytes(art)
	hex := dig.hex()!
	defer {
		unsafe { hex.free() }
	}

	valid_js := '{"id":"plug.mounts","version":{"major":1,"minor":0,"patch":0},"abi":{"major":1,"minor":0,"patch":0,"layout_hash":4660},"trust":"untrusted_sandboxed","artifact_sha256":"${hex}","required_backend":"os_process_cgroups","requested_hostcalls":["log"],"requested_mounts":[{"host_path":"/srv/data","guest_path":"/mnt/data","mode":"read_only"}],"needs_network":false,"required_rights":4}'
	valid_raw := valid_js.bytes()
	defer {
		unsafe {
			valid_raw.free()
			valid_js.free()
		}
	}
	mut m := parse_manifest(valid_raw, 4096)!
	defer {
		m.destroy()
	}
	assert m.requested_mounts.len == 1
	assert m.requested_mounts[0].host_path == '/srv/data'
	assert m.requested_mounts[0].guest_path == '/mnt/data'
	assert m.requested_mounts[0].mode == .read_only

	mut cloned := m.clone()!
	defer {
		cloned.destroy()
	}
	assert cloned.requested_mounts.len == 1
	assert cloned.requested_mounts[0].host_path == '/srv/data'

	bad_mode_js := '{"id":"plug.badmount","version":{"major":1,"minor":0,"patch":0},"abi":{"major":1,"minor":0,"patch":0,"layout_hash":4660},"trust":"untrusted_sandboxed","artifact_sha256":"${hex}","required_backend":"os_process_cgroups","requested_mounts":[{"host_path":"/srv/data","guest_path":"/mnt/data","mode":"invalid_mode"}],"required_rights":4}'
	bad_mode_raw := bad_mode_js.bytes()
	defer {
		unsafe {
			bad_mode_raw.free()
			bad_mode_js.free()
		}
	}
	if _ := parse_manifest(bad_mode_raw, 4096) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_manifest
		errors.destroy_error(err)
	}

	bad_path_js := '{"id":"plug.badpath","version":{"major":1,"minor":0,"patch":0},"abi":{"major":1,"minor":0,"patch":0,"layout_hash":4660},"trust":"untrusted_sandboxed","artifact_sha256":"${hex}","required_backend":"os_process_cgroups","requested_mounts":[{"host_path":"/srv/../etc","guest_path":"/mnt/data","mode":"read_only"}],"required_rights":4}'
	bad_path_raw := bad_path_js.bytes()
	defer {
		unsafe {
			bad_path_raw.free()
			bad_path_js.free()
		}
	}
	if _ := parse_manifest(bad_path_raw, 4096) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_manifest
		errors.destroy_error(err)
	}
}

fn test_entry_rule_rejects_non_canonical_scope_prefix() {
	bad_prefixes := [
		'/app/../admin',
		'/app/./work',
		'/app//work',
		'/app/a\x00b',
		'/app/a\\b',
		'/app/a\nb',
		'/..',
		'/.',
	]
	defer {
		unsafe { (&array(&bad_prefixes)).free() }
	}
	for p in bad_prefixes {
		if _ := (EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   p
		}).validate()
		{
			assert false, 'non-canonical scope_prefix must be rejected'
		} else {
			assert errors.code_of(err) == err_invalid_config
			errors.destroy_error(err)
		}
	}
}

fn test_rejected_loads_do_not_exhaust_capability_registry() ! {
	wall := bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	mut mc := bclock.new_manual_clock(wall, 1000)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut prov_st := TestProviderState{}
	defer {
		prov_st.destroy()
	}
	hc := ['log']
	rules := [
		EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   '/app/work'
		},
	]
	defer {
		unsafe {
			(&array(&hc)).free()
			(&array(&rules)).free()
		}
	}
	mut cfg := make_test_host_cfg(clk, .test_mock_only, false, hc, rules)
	cfg = HostConfig{
		...cfg
		max_plugins:    2
		capability_cfg: capabilities.RegistryConfig{
			max_capabilities:     2
			max_delegation_depth: 1
			clock:                clk
		}
	}
	mut h := new_host(cfg, make_mock_provider(&prov_st, false))!
	defer {
		h.destroy()
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	art := [u8(1), 2, 3, 4]
	defer {
		unsafe { art.free() }
	}
	cap := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 1_800_000_000
	}
	m1 := make_untrusted_manifest('plug.one', art, hc)
	_ = h.load_sandboxed(mut ctx, m1, art, cap)!

	// Repeated duplicate loads must fail with err_duplicate_plugin and never burn capability slots.
	for _ in 0 .. 4 {
		if _ := h.load_sandboxed(mut ctx, m1, art, cap) {
			assert false, 'duplicate plugin load must fail'
		} else {
			assert errors.code_of(err) == err_duplicate_plugin
			errors.destroy_error(err)
		}
	}

	// Second distinct plugin must still succeed using the remaining capability slot.
	m2 := make_untrusted_manifest('plug.two', art, hc)
	_ = h.load_sandboxed(mut ctx, m2, art, cap)!

	// Third distinct plugin must fail with err_limit_exceeded (not err_capability_denied).
	m3 := make_untrusted_manifest('plug.three', art, hc)
	if _ := h.load_sandboxed(mut ctx, m3, art, cap) {
		assert false, 'load beyond max_plugins must fail'
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
}

struct BarrierUnloadState {
mut:
	mtx          &sync.Mutex = unsafe { nil }
	entered      bool
	done         bool
	timed_out    bool
	allow_finish bool
	unload_calls int
}

fn barrier_native_invoke(self voidptr, mut ctx bctx.Context, entry string, input []u8, mut dst []u8) !int {
	_ = self
	_ = ctx
	_ = entry
	_ = input
	_ = dst
	return 0
}

fn barrier_native_unload(self voidptr) ! {
	mut st := unsafe { &BarrierUnloadState(self) }
	st.mtx.lock()
	st.entered = true
	st.unload_calls++
	mut released := false
	for _ in 0 .. 50_000_000 {
		if st.allow_finish {
			released = true
			break
		}
		st.mtx.unlock()
		st.mtx.lock()
	}
	if !released {
		st.timed_out = true
	}
	st.mtx.unlock()
}

struct UnloadWorkerArgs {
mut:
	host   &Host               = unsafe { nil }
	state  &BarrierUnloadState = unsafe { nil }
	handle PluginHandle
	ok     bool
}

fn unload_worker_fn(mut args UnloadWorkerArgs) {
	if mut rep := args.host.unload(args.handle) {
		rep.destroy()
		args.ok = true
	} else {
		errors.destroy_error(err)
		args.ok = false
	}
	args.state.mtx.lock()
	args.state.done = true
	args.state.mtx.unlock()
}

fn test_concurrent_load_during_unload_respects_max_plugins() ! {
	wall := bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	mut mc := bclock.new_manual_clock(wall, 1000)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut prov_st := TestProviderState{}
	defer {
		prov_st.destroy()
	}
	hc := ['log']
	rules := [
		EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   '/app/work'
		},
	]
	defer {
		unsafe {
			(&array(&hc)).free()
			(&array(&rules)).free()
		}
	}
	mut cfg := make_test_host_cfg(clk, .test_mock_only, true, hc, rules)
	cfg = HostConfig{
		...cfg
		max_plugins: 1
	}
	mut b_mtx := &sync.Mutex{}
	b_mtx.init()
	mut bst := &BarrierUnloadState{
		mtx: b_mtx
	}
	defer {
		b_mtx.destroy()
		unsafe {
			free(b_mtx)
			free(bst)
		}
	}
	mut h := &Host{}
	h_val := new_host(cfg, make_mock_provider(&prov_st, false))!
	unsafe {
		*h = h_val
	}
	defer {
		h.destroy()
		unsafe { free(h) }
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	art := [u8(9), 8, 7, 6]
	defer {
		unsafe { art.free() }
	}
	cap := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 1_800_000_000
	}
	ack := NativeTrustAck{
		acknowledged_no_sandbox: true
		operator_note:           'approved for concurrency test'
	}
	nref := NativePluginRef{
		self:      voidptr(bst)
		name:      'nat-barrier'
		invoke_fn: barrier_native_invoke
		unload_fn: barrier_native_unload
	}
	m1 := Manifest{
		id:              'nat.one'
		version:         updates.SemVer{ major: 1, minor: 0, patch: 0 }
		abi:             interop.AbiVersion{ major: 1, minor: 0, patch: 0, layout_hash: 0x1234 }
		trust:           .trusted_native_explicit
		artifact_digest: inspect.sha256_bytes(art)
		required_rights: capabilities.right_exec
	}
	h1 := h.load_trusted_native(mut ctx, m1, art, ack, nref, cap)!

	mut wargs := &UnloadWorkerArgs{
		host:   h
		state:  bst
		handle: h1
	}
	defer {
		unsafe { free(wargs) }
	}
	t := spawn unload_worker_fn(mut wargs)
	mut entered := false
	mut premature_done := false
	for _ in 0 .. 10_000_000 {
		b_mtx.lock()
		entered = bst.entered
		premature_done = bst.done
		b_mtx.unlock()
		if entered || premature_done {
			break
		}
	}

	// Capture state and concurrent load outcome before asserting so worker is always released and joined.
	mid_state := h.plugin_state(h1)
	m2 := Manifest{
		...m1
		id: 'nat.two'
	}
	mut load_succeeded := false
	mut load_err_code := 0
	if entered && !premature_done {
		if _ := h.load_trusted_native(mut ctx, m2, art, ack, nref, cap) {
			load_succeeded = true
		} else {
			load_err_code = errors.code_of(err)
			errors.destroy_error(err)
		}
	}

	b_mtx.lock()
	bst.allow_finish = true
	b_mtx.unlock()
	t.wait()

	assert entered && !premature_done
	assert !bst.timed_out
	assert mid_state == .unloading
	assert !load_succeeded
	assert load_err_code == err_limit_exceeded
	assert wargs.ok
	assert bst.unload_calls == 1

	// Once unload completes, slot 0 is reclaimed and loading m2 succeeds without growing h.plugins.
	h2 := h.load_trusted_native(mut ctx, m2, art, ack, nref, cap)!
	assert h2.slot_id() == 0
}

fn test_failed_admission_on_reused_slot_preserves_unloaded_handle_state() ! {
	wall := bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	mut mc := bclock.new_manual_clock(wall, 1000)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut prov_st := TestProviderState{}
	defer {
		prov_st.destroy()
	}
	hc := ['log']
	rules := [
		EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   '/app/work'
		},
	]
	defer {
		unsafe {
			(&array(&hc)).free()
			(&array(&rules)).free()
		}
	}
	mut cfg := make_test_host_cfg(clk, .test_mock_only, false, hc, rules)
	cfg = HostConfig{
		...cfg
		max_plugins:    1
		capability_cfg: capabilities.RegistryConfig{
			max_capabilities:     1
			max_delegation_depth: 1
			clock:                clk
		}
	}
	mut h := new_host(cfg, make_mock_provider(&prov_st, false))!
	defer {
		h.destroy()
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	art := [u8(1), 2, 3]
	defer {
		unsafe { art.free() }
	}
	cap := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 1_800_000_000
	}
	m1 := make_untrusted_manifest('plug.first', art, hc)
	h1 := h.load_sandboxed(mut ctx, m1, art, cap)!
	mut urep := h.unload(h1)!
	urep.destroy()
	assert h.plugin_state(h1) == .unloaded

	// Registry has max_capabilities=1 (exhausted); loading plug.second fails during issue_root
	// and must roll back slot 0 without clobbering h1's unloaded generation/state.
	m2 := make_untrusted_manifest('plug.second', art, hc)
	if _ := h.load_sandboxed(mut ctx, m2, art, cap) {
		assert false, 'exhausted capability registry must reject load'
	} else {
		assert errors.code_of(err) == err_capability_denied
		errors.destroy_error(err)
	}
	assert h.plugin_state(h1) == .unloaded
	inp := [u8(5)]
	defer {
		unsafe { inp.free() }
	}
	if mut cr := h.call(mut ctx, h1, 'run', '/app/work/1', inp) {
		cr.destroy()
		assert false, 'unloaded handle must remain unloaded after failed reuse'
	} else {
		assert errors.code_of(err) == err_plugin_unloaded
		errors.destroy_error(err)
	}
}

struct ConcurrentReentrantClockState {
mut:
	mtx   &sync.Mutex = unsafe { nil }
	host  &Host       = unsafe { nil }
	hits  int
	ready bool
}

fn concurrent_reentrant_clock_wall(data voidptr) !bclock.Timestamp {
	mut st := unsafe { &ConcurrentReentrantClockState(data) }
	st.mtx.lock()
	h := st.host
	ready := st.ready
	st.mtx.unlock()
	if ready && h != unsafe { nil } && h.is_valid() {
		_ = h.loaded_count()
		st.mtx.lock()
		st.hits++
		st.mtx.unlock()
	}
	return bclock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)
}

struct ReentrantCallWorkerArgs {
mut:
	host   &Host = unsafe { nil }
	handle PluginHandle
	ok     bool
}

fn reentrant_call_worker(mut args ReentrantCallWorkerArgs) {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	inp := [u8(7)]
	defer {
		unsafe { inp.free() }
	}
	for _ in 0 .. 24 {
		mut res := args.host.call(mut ctx, args.handle, 'run', '/app/work/1', inp) or {
			errors.destroy_error(err)
			args.ok = false
			return
		}
		res.destroy()
	}
	args.ok = true
}

fn test_reentrant_clock_concurrent_call_and_load_no_deadlock_tsan() ! {
	mut clk_mtx := &sync.Mutex{}
	clk_mtx.init()
	mut clk_st := &ConcurrentReentrantClockState{
		mtx: clk_mtx
	}
	defer {
		clk_mtx.destroy()
		unsafe {
			free(clk_mtx)
			free(clk_st)
		}
	}
	clk := observe.custom_clock_ref(concurrent_reentrant_clock_wall, clk_st, bctx.system_monotonic_source())!
	mut prov_mtx := &sync.Mutex{}
	prov_mtx.init()
	mut st := &TestProviderState{
		mtx:          prov_mtx
		return_bytes: [u8(42)]
	}
	defer {
		st.destroy()
		unsafe { free(st) }
	}
	hc := ['log']
	rules := [
		EntryRule{
			entry:          'run'
			required_right: capabilities.right_exec
			scope_prefix:   '/app/work'
		},
	]
	defer {
		unsafe {
			(&array(&hc)).free()
			(&array(&rules)).free()
		}
	}
	mut cfg := make_test_host_cfg(clk, .test_mock_only, false, hc, rules)
	cfg = HostConfig{
		...cfg
		max_plugins:    4
		capability_cfg: capabilities.RegistryConfig{
			max_capabilities:     64
			max_delegation_depth: 1
			clock:                clk
		}
	}
	mut h := &Host{}
	h_val := new_host(cfg, make_mock_provider(st, false))!
	unsafe {
		*h = h_val
	}
	defer {
		clk_mtx.lock()
		clk_st.ready = false
		clk_st.host = unsafe { nil }
		clk_mtx.unlock()
		h.destroy()
		unsafe { free(h) }
	}
	clk_mtx.lock()
	clk_st.host = h
	clk_st.ready = true
	clk_mtx.unlock()

	art := [u8(3), 4, 5]
	defer {
		unsafe { art.free() }
	}
	cap := capabilities.CapabilitySpec{
		scope:           '/app/work'
		tenant_id:       't1'
		rights:          capabilities.right_exec
		expires_at_unix: 4_102_444_800
	}
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	m1 := make_untrusted_manifest('plug.caller', art, hc)
	h1 := h.load_sandboxed(mut ctx, m1, art, cap)!

	// Concurrently execute call() (caps.mtx -> clock -> h.loaded_count() -> h.mtx)
	// alongside load_sandboxed()/unload() (two-phase reservation: never holds h.mtx over caps.mtx).
	mut cargs := &ReentrantCallWorkerArgs{
		host:   h
		handle: h1
	}
	defer {
		unsafe { free(cargs) }
	}
	t := spawn reentrant_call_worker(mut cargs)
	m2 := make_untrusted_manifest('plug.loader', art, hc)
	mut loop_err := 0
	for _ in 0 .. 16 {
		h2 := h.load_sandboxed(mut ctx, m2, art, cap) or {
			loop_err = errors.code_of(err)
			errors.destroy_error(err)
			break
		}
		mut urep := h.unload(h2) or {
			loop_err = errors.code_of(err)
			errors.destroy_error(err)
			break
		}
		urep.destroy()
	}
	t.wait()
	assert loop_err == 0
	assert cargs.ok
	clk_mtx.lock()
	hits := clk_st.hits
	clk_mtx.unlock()
	assert hits >= 24
}

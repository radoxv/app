// Module plugins provides a fail-closed versioned plugin host enforcing SemVer
// and codec.interop.AbiVersion compatibility, SHA-256 artifact integrity,
// mandatory security.sandbox.Sandbox isolation for untrusted code, explicit
// opt-in acknowledgment for trusted native plugins, per-call
// security.capabilities authorization, and cascading unload revocation.
module plugins

import base.context as bctx
import base.errors
import codec.interop
import codec.json
import inspect
import observe
import os
import security.capabilities
import security.sandbox
import security.updates
import sync

// Local stable error codes for module app.plugins (160600..160699).
pub const err_invalid_config = 160601
pub const err_uninitialized = 160602
pub const err_invalid_manifest = 160603
pub const err_abi_incompatible = 160604
pub const err_version_incompatible = 160605
pub const err_untrusted_native_denied = 160606
pub const err_sandbox_required = 160607
pub const err_capability_denied = 160608
pub const err_entry_denied = 160609
pub const err_plugin_not_found = 160610
pub const err_duplicate_plugin = 160611
pub const err_plugin_unloaded = 160612
pub const err_limit_exceeded = 160613
pub const err_canceled = 160614
pub const err_timeout = 160615
pub const err_io_failed = 160616
pub const err_active_calls_pending = 160617
pub const err_digest_mismatch = 160618
pub const err_unload_failed = 160619

// TrustClass separates mandatory sandboxed untrusted plugins from explicit trusted native plugins.
// Zero value .unset fails closed.
pub enum TrustClass {
	unset
	untrusted_sandboxed
	trusted_native_explicit
}

// PluginState tracks the lifecycle of a registered plugin in Host. Zero value .unset fails closed.
pub enum PluginState {
	unset
	loaded
	unloading
	unloaded
}

// Manifest describes a versioned plugin's identity, SemVer, ABI version, trust class, digest, and requested privileges.
// Single owner when returned by parse_manifest/read_manifest/clone; call destroy() idempotently under -gc none.
pub struct Manifest {
pub:
	id                  string
	version             updates.SemVer
	abi                 interop.AbiVersion
	trust               TrustClass
	artifact_digest     inspect.Digest
	required_backend    sandbox.IsolationBackendKind
	requested_hostcalls []string
	requested_mounts    []sandbox.MountRule
	needs_network       bool
	required_rights     u32
mut:
	owned bool
}

// validate fails closed on empty/unsafe id, invalid SemVer, zero ABI major, .unset trust, invalid digest,
// missing OS/WASI backend for untrusted plugins, or invalid hostcalls/mounts/rights.
pub fn (m Manifest) validate() ! {
	if m.id.len == 0 || !observe.is_valid_utf8(m.id) || m.trust == .unset
		|| m.abi.major == 0 || !m.artifact_digest.is_valid() {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid plugin manifest fields')
	}
	for i := 0; i < m.id.len; i++ {
		b := m.id[i]
		is_ok := (b >= `a` && b <= `z`) || (b >= `0` && b <= `9`) || b == `-` || b == `_`
			|| b == `.`
		if !is_ok {
			return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid character in plugin id')
		}
	}
	m.version.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid plugin semver')
	}
	if m.trust == .untrusted_sandboxed && m.required_backend == .unset {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'untrusted plugin requires explicit isolation backend')
	}
	if m.required_rights == 0 || (m.required_rights & ~capabilities.right_all_valid) != 0 {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid plugin required_rights bitmask')
	}
	for hc in m.requested_hostcalls {
		if hc.len == 0 || !observe.is_valid_utf8(hc) {
			return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid hostcall in manifest')
		}
		for i := 0; i < hc.len; i++ {
			b := hc[i]
			if b <= 0x20 || b >= 0x7f {
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'control byte in manifest hostcall')
			}
		}
	}
	for mr in m.requested_mounts {
		mr.validate() or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid mount rule in manifest')
		}
	}
}

// clone creates an independent heap-owned Manifest copy.
pub fn (m Manifest) clone() !Manifest {
	m.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'plugins.Manifest.clone not implemented in phase 3 interface')
}

// destroy frees owned strings and slices idempotently under -gc none (no-op on borrowed literal structs).
pub fn (mut m Manifest) destroy() {
	if !m.owned {
		return
	}
	m.owned = false
	if m.id.len > 0 {
		unsafe { m.id.free() }
	}
	if m.requested_hostcalls.cap > 0 {
		unsafe { m.requested_hostcalls.free() }
	}
	for i := 0; i < m.requested_mounts.len; i++ {
		if m.requested_mounts[i].host_path.len > 0 {
			unsafe { m.requested_mounts[i].host_path.free() }
		}
		if m.requested_mounts[i].guest_path.len > 0 {
			unsafe { m.requested_mounts[i].guest_path.free() }
		}
	}
	if m.requested_mounts.cap > 0 {
		unsafe { m.requested_mounts.free() }
	}
	m = Manifest{}
}

// parse_manifest parses and validates a bounded RFC 8259 JSON plugin manifest (rejecting duplicate keys).
pub fn parse_manifest(json_bytes []u8, max_bytes u64) !Manifest {
	_ = json_bytes
	_ = max_bytes
	_ = json.DuplicateKeyPolicy.reject
	return errors.new_literal(err_uninitialized, .unavailable, 'plugins.parse_manifest not implemented in phase 3 interface')
}

// read_manifest reads up to max_bytes from path via streaming os.open/read (zero os.stat) and parses the Manifest.
pub fn read_manifest(path string, max_bytes u64) !Manifest {
	if path == '' || max_bytes == 0 {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest path or max_bytes')
	}
	_ = os.max_path_len
	return errors.new_literal(err_uninitialized, .unavailable, 'plugins.read_manifest not implemented in phase 3 interface')
}

// NativeInvokeFn invokes an explicitly trusted in-process native plugin entry point, writing output into dst.
pub type NativeInvokeFn = fn (self voidptr, mut ctx bctx.Context, entry string, input []u8, mut dst []u8) !int

// NativeUnloadFn releases resources owned by an explicitly trusted native plugin on Host.unload.
pub type NativeUnloadFn = fn (self voidptr) !

// NativePluginRef is a borrowed vtable for an explicitly trusted in-process native plugin (never for untrusted code).
pub struct NativePluginRef {
pub:
	self      voidptr
	name      string
	invoke_fn NativeInvokeFn = unsafe { nil }
	unload_fn NativeUnloadFn = unsafe { nil }
}

// validate rejects empty name or nil callbacks.
pub fn (n NativePluginRef) validate() ! {
	if n.name.len == 0 || n.invoke_fn == unsafe { nil } || n.unload_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'incomplete native plugin ref')
	}
}

// NativeTrustAck records explicit operator acknowledgment that a trusted native plugin runs without OS/WASI isolation.
pub struct NativeTrustAck {
pub:
	acknowledged_no_sandbox bool
	operator_note           string
}

// validate fails closed unless acknowledged_no_sandbox is true and operator_note is non-empty valid UTF-8.
pub fn (a NativeTrustAck) validate() ! {
	if !a.acknowledged_no_sandbox || a.operator_note.len == 0
		|| !observe.is_valid_utf8(a.operator_note) {
		return errors.new_literal(err_untrusted_native_denied, .conflict, 'explicit native trust acknowledgment required')
	}
}

fn is_safe_ident(s string) bool {
	if s == '' || !observe.is_valid_utf8(s) {
		return false
	}
	for i := 0; i < s.len; i++ {
		b := s[i]
		if b <= 0x20 || b >= 0x7f {
			return false
		}
	}
	return true
}

// EntryRule binds one allowed host-to-plugin entry name to the mandatory capability right and canonical scope prefix
// enforced by Host.call before dispatching to the sandbox provider or trusted native callback.
pub struct EntryRule {
pub:
	entry          string
	required_right u32
	scope_prefix   string
}

// validate enforces safe entry name, non-zero valid capability right bitmask, and non-empty canonical scope_prefix.
pub fn (r EntryRule) validate() ! {
	if !is_safe_ident(r.entry) || r.required_right == 0
		|| (r.required_right & ~capabilities.right_all_valid) != 0 || r.scope_prefix.len == 0
		|| r.scope_prefix[0] != `/` || !observe.is_valid_utf8(r.scope_prefix) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid plugin entry rule')
	}
}

// HostConfig configures a versioned, capability-gated, sandbox-backed plugin Host.
// Zero value fails closed on validate(). allow_trusted_native defaults to false.
// Plugin-to-host hostcall policy is governed solely by sandbox_cfg.hostcalls; host-to-plugin
// dispatch authorization is governed by entry_rules.
pub struct HostConfig {
pub:
	host_abi             interop.AbiVersion
	min_plugin_version   updates.SemVer
	max_plugins          int
	max_output_bytes     int
	allow_trusted_native bool
	sandbox_cfg          sandbox.SandboxConfig
	capability_cfg       capabilities.RegistryConfig
	entry_rules          []EntryRule
	clock                observe.ClockRef
}

// validate checks ABI, min_plugin_version, bounds, SandboxConfig, CapabilityRegistry config, unique entry_rules, and clock.
pub fn (c HostConfig) validate() ! {
	if c.host_abi.major == 0 || c.max_plugins <= 0 || c.max_output_bytes <= 0
		|| c.entry_rules.len == 0 || !c.clock.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid plugin host config')
	}
	c.min_plugin_version.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid min_plugin_version')
	}
	c.sandbox_cfg.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid host sandbox_cfg')
	}
	c.capability_cfg.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid host capability_cfg')
	}
	for i := 0; i < c.entry_rules.len; i++ {
		c.entry_rules[i].validate()!
		for j := i + 1; j < c.entry_rules.len; j++ {
			if c.entry_rules[i].entry == c.entry_rules[j].entry {
				return errors.new_literal(err_invalid_config, .invalid_input, 'duplicate entry name in host entry_rules')
			}
		}
	}
}

// PluginHandle is a 0-heap opaque handle identifying a loaded plugin inside a specific Host instance.
// Zero value PluginHandle{} is invalid (is_valid() == false).
pub struct PluginHandle {
	host_id  u64
	slot_idx u32
	gen      u32
}

// is_valid reports whether h carries a non-zero host_id and generation.
pub fn (h PluginHandle) is_valid() bool {
	return h.host_id != 0 && h.gen != 0
}

// host_id returns the owning Host instance identity.
pub fn (h PluginHandle) host_id() u64 {
	return h.host_id
}

// slot_id returns the slot index within the owning Host.
pub fn (h PluginHandle) slot_id() u32 {
	return h.slot_idx
}

// equals reports whether h and other reference the exact same plugin instance.
pub fn (h PluginHandle) equals(other PluginHandle) bool {
	return h.host_id == other.host_id && h.slot_idx == other.slot_idx && h.gen == other.gen
}

// CallResult owns the bounded output bytes and TCB boundary disclosure of one Host.call invocation.
// Single owner; call destroy() idempotently under -gc none.
pub struct CallResult {
pub:
	output         []u8
	exit_code      int
	enforced_by_os bool
	tcb_boundary   string
mut:
	initialized bool
}

// is_valid reports whether r is initialized.
pub fn (r &CallResult) is_valid() bool {
	return r.initialized
}

// destroy releases output bytes and tcb_boundary idempotently under -gc none.
pub fn (mut r CallResult) destroy() {
	if !r.initialized {
		return
	}
	r.initialized = false
	if r.output.cap > 0 {
		unsafe { r.output.free() }
	}
	if r.tcb_boundary.len > 0 {
		unsafe { r.tcb_boundary.free() }
	}
	r = CallResult{}
}

// UnloadReport confirms clean teardown, revoked capability count, and zero orphan callbacks after Host.unload.
// Single owner; call destroy() idempotently under -gc none.
pub struct UnloadReport {
pub:
	plugin_id            string
	revoked_capabilities int
	orphan_callbacks     int
mut:
	initialized bool
}

// is_valid reports whether u is initialized.
pub fn (u &UnloadReport) is_valid() bool {
	return u.initialized
}

// destroy frees plugin_id idempotently under -gc none.
pub fn (mut u UnloadReport) destroy() {
	if !u.initialized {
		return
	}
	u.initialized = false
	if u.plugin_id.len > 0 {
		unsafe { u.plugin_id.free() }
	}
	u = UnloadReport{}
}

struct LoadedPlugin {
mut:
	gen          u32
	state        PluginState
	manifest     Manifest
	artifact     []u8
	cap_token    capabilities.CapabilityToken
	native_ref   NativePluginRef
	active_calls int
}

// Host manages versioned, capability-gated sandboxed and explicitly trusted native plugins.
// Mutex-synchronized while alive; single owner calls destroy() idempotently under -gc none.
pub struct Host {
mut:
	mtx         &sync.Mutex = unsafe { nil }
	id          u64
	cfg         HostConfig
	entry_rules []EntryRule
	sb          sandbox.Sandbox
	caps        capabilities.CapabilityRegistry
	plugins     []LoadedPlugin
	next_gen    u32
	initialized bool
}

// new_host constructs a validated plugin Host backed by security.sandbox.Sandbox and security.capabilities.CapabilityRegistry.
pub fn new_host(cfg HostConfig, sandbox_provider sandbox.IsolationProviderRef) !Host {
	cfg.validate()!
	sandbox_provider.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_sandbox_required, .unavailable, 'missing or invalid sandbox isolation provider')
	}
	return errors.new_literal(err_uninitialized, .unavailable, 'plugins.new_host not implemented in phase 3 interface')
}

// is_valid reports whether h is initialized.
pub fn (h &Host) is_valid() bool {
	return h.initialized && h.mtx != unsafe { nil }
}

// uses_dlopen_as_sandbox reports whether Host treats dlopen as an isolation boundary (always false).
pub fn (h &Host) uses_dlopen_as_sandbox() bool {
	_ = h
	return false
}

// loaded_count returns the number of currently loaded plugins, synchronized under h.mtx.
pub fn (h &Host) loaded_count() int {
	if !h.is_valid() {
		return 0
	}
	mut m := h.mtx
	m.lock()
	mut n := 0
	for p in h.plugins {
		if p.state == .loaded {
			n++
		}
	}
	m.unlock()
	return n
}

// plugin_state returns the current PluginState for handle (or .unset if unknown/cross-host), synchronized under h.mtx.
pub fn (h &Host) plugin_state(handle PluginHandle) PluginState {
	if !h.is_valid() || !handle.is_valid() || handle.host_id != h.id {
		return .unset
	}
	mut m := h.mtx
	m.lock()
	idx := int(handle.slot_idx)
	mut st := PluginState.unset
	if idx >= 0 && idx < h.plugins.len && h.plugins[idx].gen == handle.gen {
		st = h.plugins[idx].state
	}
	m.unlock()
	return st
}

// load_sandboxed validates manifest, SemVer, AbiVersion, SHA-256 digest (err_digest_mismatch on tamper),
// and sandbox hostcall allowlist, then issues a dedicated capability token.
pub fn (mut h Host) load_sandboxed(mut ctx bctx.Context, manifest Manifest, artifact_bytes []u8, cap_spec capabilities.CapabilitySpec) !PluginHandle {
	_ = h
	_ = ctx
	manifest.validate()!
	_ = artifact_bytes
	_ = cap_spec
	return errors.new_literal(err_uninitialized, .unavailable, 'plugins.load_sandboxed not implemented in phase 3 interface')
}

// load_trusted_native loads an explicitly trusted native plugin ONLY when HostConfig.allow_trusted_native,
// manifest.trust == .trusted_native_explicit, and NativeTrustAck are all explicitly satisfied.
pub fn (mut h Host) load_trusted_native(mut ctx bctx.Context, manifest Manifest, artifact_bytes []u8, ack NativeTrustAck, native_ref NativePluginRef, cap_spec capabilities.CapabilitySpec) !PluginHandle {
	_ = h
	_ = ctx
	manifest.validate()!
	ack.validate()!
	native_ref.validate()!
	_ = artifact_bytes
	_ = cap_spec
	return errors.new_literal(err_uninitialized, .unavailable, 'plugins.load_trusted_native not implemented in phase 3 interface')
}

// call looks up entry in HostConfig.entry_rules, enforces the rule's required_right and scope_prefix
// against the plugin's live CapabilityToken in CapabilityRegistry, and dispatches execution:
// for .untrusted_sandboxed plugins, frames `u32_be(entry.len) || entry || input` into security.sandbox.Sandbox.run
// (plugin-to-host hostcalls are enforced by Sandbox's EffectiveSandboxPolicy.hostcalls and provider).
pub fn (mut h Host) call(mut ctx bctx.Context, handle PluginHandle, entry string, target_scope string, input []u8) !CallResult {
	_ = h
	_ = ctx
	_ = handle
	_ = entry
	_ = target_scope
	_ = input
	return errors.new_literal(err_uninitialized, .unavailable, 'plugins.Host.call not implemented in phase 3 interface')
}

// unload enforces pre-revocation checks atomically (rejecting active calls with err_active_calls_pending).
// Past pre-checks, unload permanently revokes the plugin's capability token (cascading), releases artifact bytes,
// transitions the handle terminally to .unloaded (non-callable even if native unload_fn returns an error), and
// returns err_unload_failed if native unload_fn errored.
pub fn (mut h Host) unload(handle PluginHandle) !UnloadReport {
	_ = h
	_ = handle
	return errors.new_literal(err_uninitialized, .unavailable, 'plugins.Host.unload not implemented in phase 3 interface')
}

// destroy revokes and frees all loaded plugins, CapabilityRegistry, Sandbox, and mutex idempotently under -gc none.
pub fn (mut h Host) destroy() {
	if !h.initialized {
		return
	}
	h.initialized = false
	for i := 0; i < h.plugins.len; i++ {
		if h.plugins[i].state == .loaded && h.plugins[i].manifest.trust == .trusted_native_explicit
			&& h.plugins[i].native_ref.unload_fn != unsafe { nil } {
			h.plugins[i].native_ref.unload_fn(h.plugins[i].native_ref.self) or {
				errors.destroy_error(err)
			}
		}
		h.plugins[i].manifest.destroy()
		if h.plugins[i].artifact.cap > 0 {
			unsafe { h.plugins[i].artifact.free() }
		}
	}
	if h.plugins.cap > 0 {
		unsafe { h.plugins.free() }
	}
	for i := 0; i < h.entry_rules.len; i++ {
		if h.entry_rules[i].entry.len > 0 {
			unsafe { h.entry_rules[i].entry.free() }
		}
		if h.entry_rules[i].scope_prefix.len > 0 {
			unsafe { h.entry_rules[i].scope_prefix.free() }
		}
	}
	if h.entry_rules.cap > 0 {
		unsafe { h.entry_rules.free() }
	}
	h.caps.destroy()
	h.sb.destroy()
	if h.mtx != unsafe { nil } {
		h.mtx.destroy()
		unsafe { free(h.mtx) }
		h.mtx = unsafe { nil }
	}
	h = Host{}
}

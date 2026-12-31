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

fn clone_str(s string) string {
	return if s == '' { '' } else { s.clone() }
}

fn clone_bytes(src []u8) []u8 {
	if src.len == 0 {
		return []u8{}
	}
	mut out := []u8{len: src.len, cap: src.len}
	unsafe { out.flags.set(.noslices) }
	for i := 0; i < src.len; i++ {
		out[i] = src[i]
	}
	return out
}

// clone creates an independent heap-owned Manifest copy.
pub fn (m Manifest) clone() !Manifest {
	m.validate()!
	mut hostcalls := []string{cap: m.requested_hostcalls.len}
	unsafe { hostcalls.flags.set(.noslices) }
	for hc in m.requested_hostcalls {
		hostcalls << clone_str(hc)
	}
	mut mounts := []sandbox.MountRule{cap: m.requested_mounts.len}
	unsafe { mounts.flags.set(.noslices) }
	for mr in m.requested_mounts {
		mounts << sandbox.MountRule{
			host_path:  clone_str(mr.host_path)
			guest_path: clone_str(mr.guest_path)
			mode:       mr.mode
		}
	}
	return Manifest{
		id:                  clone_str(m.id)
		version:             m.version
		abi:                 m.abi
		trust:               m.trust
		artifact_digest:     m.artifact_digest
		required_backend:    m.required_backend
		requested_hostcalls: hostcalls
		requested_mounts:    mounts
		needs_network:       m.needs_network
		required_rights:     m.required_rights
		owned:               true
	}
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

fn json_get_u64(obj json.JsonView, key string) !u64 {
	v := obj.get(key) or {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'missing manifest integer field')
	}
	return v.as_u64() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest integer field')
	}
}

fn json_get_u32(obj json.JsonView, key string) !u32 {
	val := json_get_u64(obj, key)!
	if val > u64(max_u32) {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'manifest u32 field overflow')
	}
	return u32(val)
}

fn json_get_u16(obj json.JsonView, key string) !u16 {
	val := json_get_u64(obj, key)!
	if val > u64(max_u16) {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'manifest u16 field overflow')
	}
	return u16(val)
}

fn parse_backend_kind(s string) !sandbox.IsolationBackendKind {
	return match s {
		'os_process_cgroups' { sandbox.IsolationBackendKind.os_process_cgroups }
		'os_job_object' { sandbox.IsolationBackendKind.os_job_object }
		'wasi_runtime' { sandbox.IsolationBackendKind.wasi_runtime }
		'microvm' { sandbox.IsolationBackendKind.microvm }
		else {
			errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest required_backend')
		}
	}
}

fn parse_mount_mode(s string) !sandbox.MountMode {
	return match s {
		'read_only' { sandbox.MountMode.read_only }
		'read_write' { sandbox.MountMode.read_write }
		else {
			errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest mount mode')
		}
	}
}

fn free_str(s string) {
	if s != '' {
		unsafe { s.free() }
	}
}

fn free_manifest_parts(id_str string, mut hostcalls []string, mut mounts []sandbox.MountRule) {
	free_str(id_str)
	for i := 0; i < hostcalls.len; i++ {
		free_str(hostcalls[i])
	}
	if hostcalls.cap > 0 {
		unsafe { (&array(&hostcalls)).free() }
	}
	for i := 0; i < mounts.len; i++ {
		if mounts[i].host_path.len > 0 {
			unsafe { mounts[i].host_path.free() }
		}
		if mounts[i].guest_path.len > 0 {
			unsafe { mounts[i].guest_path.free() }
		}
	}
	if mounts.cap > 0 {
		unsafe { mounts.free() }
	}
}

// The output owns the variable-length lists decoded from the manifest.
fn decode_owned_manifest(root json.JsonView, mut out Manifest) ! {
	if root.kind() != .object_val {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'manifest json root must be object')
	}
	id_view := root.get('id') or {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'missing manifest id')
	}
	id_str := id_view.as_string() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest id')
	}
	mut hostcalls := []string{}
	mut mounts := []sandbox.MountRule{}

	ver_view := root.get('version') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'missing manifest version')
	}
	if ver_view.kind() != .object_val {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'manifest version must be object')
	}
	v_maj := json_get_u32(ver_view, 'major') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return err
	}
	v_min := json_get_u32(ver_view, 'minor') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return err
	}
	v_pat := json_get_u32(ver_view, 'patch') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return err
	}
	ver := updates.SemVer{
		major: v_maj
		minor: v_min
		patch: v_pat
	}

	abi_view := root.get('abi') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'missing manifest abi')
	}
	if abi_view.kind() != .object_val {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'manifest abi must be object')
	}
	a_maj := json_get_u16(abi_view, 'major') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return err
	}
	a_min := json_get_u16(abi_view, 'minor') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return err
	}
	a_pat := json_get_u16(abi_view, 'patch') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return err
	}
	a_hash := json_get_u64(abi_view, 'layout_hash') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return err
	}
	abi := interop.AbiVersion{
		major:       a_maj
		minor:       a_min
		patch:       a_pat
		layout_hash: a_hash
	}

	trust_view := root.get('trust') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'missing manifest trust')
	}
	trust_str := trust_view.as_string() or {
		errors.destroy_error(err)
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest trust')
	}
	trust := match trust_str {
		'untrusted_sandboxed' { TrustClass.untrusted_sandboxed }
		'trusted_native_explicit' { TrustClass.trusted_native_explicit }
		else { TrustClass.unset }
	}
	free_str(trust_str)
	if trust == .unset {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'unknown manifest trust class')
	}

	sha_view := root.get('artifact_sha256') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'missing manifest artifact_sha256')
	}
	sha_str := sha_view.as_string() or {
		errors.destroy_error(err)
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest artifact_sha256')
	}
	digest := inspect.digest_from_hex(sha_str) or {
		errors.destroy_error(err)
		free_str(sha_str)
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest artifact_sha256 hex')
	}
	free_str(sha_str)

	mut backend := sandbox.IsolationBackendKind.unset
	if bk_view := root.get('required_backend') {
		bk_str := bk_view.as_string() or {
			errors.destroy_error(err)
			free_manifest_parts(id_str, mut hostcalls, mut mounts)
			return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest required_backend')
		}
		backend = parse_backend_kind(bk_str) or {
			free_str(bk_str)
			free_manifest_parts(id_str, mut hostcalls, mut mounts)
			return err
		}
		free_str(bk_str)
	}

	if hc_view := root.get('requested_hostcalls') {
		if hc_view.kind() != .array_val {
			free_manifest_parts(id_str, mut hostcalls, mut mounts)
			return errors.new_literal(err_invalid_manifest, .invalid_input, 'requested_hostcalls must be array')
		}
		hc_len := hc_view.len()
		hostcalls = []string{cap: hc_len}
		unsafe { hostcalls.flags.set(.noslices) }
		for i := 0; i < hc_len; i++ {
			elem := hc_view.at(i) or {
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid hostcall element')
			}
			hc_s := elem.as_string() or {
				errors.destroy_error(err)
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'hostcall must be string')
			}
			hostcalls << hc_s
		}
	}

	if mt_view := root.get('requested_mounts') {
		if mt_view.kind() != .array_val {
			free_manifest_parts(id_str, mut hostcalls, mut mounts)
			return errors.new_literal(err_invalid_manifest, .invalid_input, 'requested_mounts must be array')
		}
		mt_len := mt_view.len()
		mounts = []sandbox.MountRule{cap: mt_len}
		unsafe { mounts.flags.set(.noslices) }
		for i := 0; i < mt_len; i++ {
			elem := mt_view.at(i) or {
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid mount element')
			}
			if elem.kind() != .object_val {
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'mount element must be object')
			}
			hp_view := elem.get('host_path') or {
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'missing mount host_path')
			}
			gp_view := elem.get('guest_path') or {
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'missing mount guest_path')
			}
			md_view := elem.get('mode') or {
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'missing mount mode')
			}
			md_str := md_view.as_string() or {
				errors.destroy_error(err)
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid mount mode')
			}
			mode := parse_mount_mode(md_str) or {
				free_str(md_str)
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return err
			}
			free_str(md_str)
			hp := hp_view.as_string() or {
				errors.destroy_error(err)
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid mount host_path')
			}
			gp := gp_view.as_string() or {
				errors.destroy_error(err)
				free_str(hp)
				free_manifest_parts(id_str, mut hostcalls, mut mounts)
				return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid mount guest_path')
			}
			mounts << sandbox.MountRule{
				host_path:  hp
				guest_path: gp
				mode:       mode
			}
		}
	}

	mut needs_net := false
	if net_view := root.get('needs_network') {
		needs_net = net_view.as_bool() or {
			errors.destroy_error(err)
			free_manifest_parts(id_str, mut hostcalls, mut mounts)
			return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid needs_network bool')
		}
	}

	req_rights_u64 := json_get_u64(root, 'required_rights') or {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return err
	}
	if req_rights_u64 > u64(max_u32) {
		free_manifest_parts(id_str, mut hostcalls, mut mounts)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'manifest required_rights overflow')
	}
	req_rights := u32(req_rights_u64)

	out = Manifest{
		id:                  id_str
		version:             ver
		abi:                 abi
		trust:               trust
		artifact_digest:     digest
		required_backend:    backend
		requested_hostcalls: hostcalls
		requested_mounts:    mounts
		needs_network:       needs_net
		required_rights:     req_rights
		owned:               true
	}
	out.validate() or {
		out.destroy()
		return err
	}
}

fn parse_manifest_into(json_bytes []u8, max_bytes u64, mut out Manifest) ! {
	if max_bytes == 0 || json_bytes.len == 0 {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'empty manifest json or zero max_bytes')
	}
	if u64(json_bytes.len) > max_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'manifest json exceeds max_bytes')
	}
	limits := json.JsonLimits{
		max_bytes:        max_bytes
		max_depth:        16
		max_tokens:       4096
		max_string_bytes: max_bytes
		max_members:      256
	}
	mut doc := json.parse(json_bytes, limits, .reject) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest json')
	}
	defer {
		doc.destroy()
	}
	root := doc.root() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'missing manifest json root')
	}
	decode_owned_manifest(root, mut out)!
}

// parse_manifest parses and validates a bounded RFC 8259 JSON plugin manifest (rejecting duplicate keys).
pub fn parse_manifest(json_bytes []u8, max_bytes u64) !Manifest {
	mut out := Manifest{}
	parse_manifest_into(json_bytes, max_bytes, mut out)!
	return out
}

fn read_manifest_loop(mut f os.File, max_bytes u64, mut buf []u8, mut scratch []u8) ! {
	mut total_read := u64(0)
	for {
		n := f.read(mut scratch) or {
			if err is os.Eof {
				errors.destroy_error(err)
				break
			}
			emsg := err.msg()
			unsafe { err.free() }
			free_str(emsg)
			return errors.new_literal(err_io_failed, .unavailable, 'failed to read manifest file')
		}
		if n <= 0 {
			break
		}
		if u64(n) > max_bytes - total_read {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'manifest file exceeds max_bytes')
		}
		total_read += u64(n)
		for i := 0; i < n; i++ {
			buf << scratch[i]
		}
	}
}

// read_manifest reads up to max_bytes from path via streaming os.open/read (zero os.stat) and parses the Manifest.
pub fn read_manifest(path string, max_bytes u64) !Manifest {
	if path == '' || max_bytes == 0 || path.len > os.max_path_len {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'invalid manifest path or max_bytes')
	}
	mut f := os.open(path) or {
		emsg := err.msg()
		unsafe { err.free() }
		free_str(emsg)
		return errors.new_literal(err_io_failed, .unavailable, 'failed to open manifest file')
	}
	defer {
		f.close()
	}
	init_cap := if max_bytes < u64(65536) { int(max_bytes) + 1 } else { 65536 }
	mut buf := []u8{cap: init_cap}
	mut scratch := []u8{len: 4096}
	unsafe { buf.flags.set(.noslices) }
	defer {
		if buf.cap > 0 {
			unsafe { buf.free() }
		}
		if scratch.cap > 0 {
			unsafe { scratch.free() }
		}
	}
	read_manifest_loop(mut f, max_bytes, mut buf, mut scratch)!
	return parse_manifest(buf, max_bytes)!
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

fn is_canonical_scope_prefix(path string) bool {
	if path == '' || path[0] != `/` || !observe.is_valid_utf8(path) {
		return false
	}
	if path.len > 1 && path[path.len - 1] == `/` {
		return false
	}
	mut seg_start := 1
	for i := 1; i <= path.len; i++ {
		if i < path.len {
			b := path[i]
			if b < 0x20 || b == 0x7f || b == `\\` {
				return false
			}
		}
		if i == path.len || path[i] == `/` {
			seg_len := i - seg_start
			if seg_len == 0 && path.len > 1 {
				return false
			}
			if seg_len == 1 && path[seg_start] == `.` {
				return false
			}
			if seg_len == 2 && path[seg_start] == `.` && path[seg_start + 1] == `.` {
				return false
			}
			seg_start = i + 1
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
		|| (r.required_right & ~capabilities.right_all_valid) != 0
		|| !is_canonical_scope_prefix(r.scope_prefix) {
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
	prev_gen     u32
	state        PluginState
	reserved     bool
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
	mtx               &sync.Mutex = unsafe { nil }
	id                u64
	cfg               HostConfig
	entry_rules       []EntryRule
	allowed_hostcalls []string
	sb                sandbox.Sandbox
	caps              capabilities.CapabilityRegistry
	plugins           []LoadedPlugin
	next_gen          u32
	initialized       bool
}

// new_host constructs a validated plugin Host backed by security.sandbox.Sandbox and security.capabilities.CapabilityRegistry.
pub fn new_host(cfg HostConfig, sandbox_provider sandbox.IsolationProviderRef) !Host {
	cfg.validate()!
	mut sb := sandbox.new_sandbox(cfg.sandbox_cfg, sandbox_provider) or {
		errors.destroy_error(err)
		return errors.new_literal(err_sandbox_required, .unavailable, 'missing or incapable sandbox isolation provider')
	}
	mut ok := false
	defer {
		if !ok {
			sb.destroy()
		}
	}
	mut caps := capabilities.new_registry(cfg.capability_cfg) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to initialize host capability registry')
	}
	defer {
		if !ok {
			caps.destroy()
		}
	}
	mut rules := []EntryRule{cap: cfg.entry_rules.len}
	unsafe { rules.flags.set(.noslices) }
	for r in cfg.entry_rules {
		rules << EntryRule{
			entry:          clone_str(r.entry)
			required_right: r.required_right
			scope_prefix:   clone_str(r.scope_prefix)
		}
	}
	mut hostcalls := []string{cap: cfg.sandbox_cfg.hostcalls.allowed_calls.len}
	unsafe { hostcalls.flags.set(.noslices) }
	for hc in cfg.sandbox_cfg.hostcalls.allowed_calls {
		hostcalls << clone_str(hc)
	}
	mut plugs := []LoadedPlugin{cap: cfg.max_plugins}
	unsafe { plugs.flags.set(.noslices) }
	mut mtx := &sync.Mutex{}
	mtx.init()
	mono := cfg.clock.now_mono_ns() or {
		errors.destroy_error(err)
		u64(0)
	}
	mut hid := u64(voidptr(mtx)) ^ (mono * u64(0x9e3779b97f4a7c15))
	if hid == 0 {
		hid = 1
	}
	ok = true
	return Host{
		mtx:               mtx
		id:                hid
		cfg:               cfg
		entry_rules:       rules
		allowed_hostcalls: hostcalls
		sb:                sb
		caps:              caps
		plugins:           plugs
		next_gen:          1
		initialized:       true
	}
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
	if idx >= 0 && idx < h.plugins.len {
		if h.plugins[idx].reserved {
			if h.plugins[idx].prev_gen != 0 && h.plugins[idx].prev_gen == handle.gen {
				st = .unloaded
			}
		} else if h.plugins[idx].gen == handle.gen {
			st = h.plugins[idx].state
		}
	}
	m.unlock()
	return st
}

fn check_ctx_mapped(ctx &bctx.Context) ! {
	ctx.check() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == bctx.err_deadline_exceeded {
			return errors.new_literal(err_timeout, .timeout, 'plugin operation deadline exceeded')
		}
		return errors.new_literal(err_canceled, .canceled, 'plugin operation canceled')
	}
}

fn scope_has_prefix(target_scope string, prefix string) bool {
	if target_scope == prefix {
		return true
	}
	if target_scope.len > prefix.len && target_scope.starts_with(prefix) {
		return prefix == '/' || target_scope[prefix.len] == `/`
	}
	return false
}

fn (mut h Host) reserve_plugin_slot_locked(manifest Manifest, artifact_bytes []u8, native_ref NativePluginRef) !(int, u32) {
	mut active := 0
	mut free_slot := -1
	for i := 0; i < h.plugins.len; i++ {
		if h.plugins[i].state == .loaded || h.plugins[i].state == .unloading || h.plugins[i].reserved {
			active++
			if h.plugins[i].manifest.id == manifest.id {
				return errors.new_literal(err_duplicate_plugin, .conflict, 'plugin id already loaded')
			}
		} else if h.plugins[i].state == .unloaded && h.plugins[i].active_calls == 0 && free_slot < 0 {
			free_slot = i
		}
	}
	if active >= h.cfg.max_plugins {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'host max_plugins capacity reached')
	}
	mut ok := false
	mut cloned := manifest.clone()!
	defer {
		if !ok {
			cloned.destroy()
		}
	}
	art_copy := clone_bytes(artifact_bytes)
	gen := h.next_gen
	h.next_gen++
	if h.next_gen == 0 {
		h.next_gen = 1
	}
	prev_gen := if free_slot >= 0 { h.plugins[free_slot].gen } else { u32(0) }
	entry := LoadedPlugin{
		gen:          gen
		prev_gen:     prev_gen
		state:        .unloaded
		reserved:     true
		manifest:     cloned
		artifact:     art_copy
		cap_token:    capabilities.CapabilityToken{}
		native_ref:   native_ref
		active_calls: 0
	}
	mut slot_idx := free_slot
	if slot_idx >= 0 {
		h.plugins[slot_idx] = entry
	} else {
		slot_idx = h.plugins.len
		h.plugins << entry
	}
	ok = true
	return slot_idx, gen
}

// Two-phase admission avoids holding h.mtx across h.caps.issue_root (eliminating lock-order
// inversion with CapabilityRegistry callbacks that inspect Host) while still preventing
// rejected duplicate/capacity loads from consuming capability registry slots.
fn (mut h Host) register_plugin(manifest Manifest, artifact_bytes []u8, cap_spec capabilities.CapabilitySpec, native_ref NativePluginRef) !PluginHandle {
	mut m := h.mtx
	m.lock()
	slot_idx, gen := h.reserve_plugin_slot_locked(manifest, artifact_bytes, native_ref) or {
		m.unlock()
		return err
	}
	m.unlock()

	tok := h.caps.issue_root(cap_spec) or {
		errors.destroy_error(err)
		m.lock()
		h.plugins[slot_idx].manifest.destroy()
		if h.plugins[slot_idx].artifact.cap > 0 {
			unsafe { h.plugins[slot_idx].artifact.free() }
		}
		h.plugins[slot_idx].artifact = []u8{}
		h.plugins[slot_idx].native_ref = NativePluginRef{}
		h.plugins[slot_idx].state = .unloaded
		h.plugins[slot_idx].reserved = false
		h.plugins[slot_idx].gen = h.plugins[slot_idx].prev_gen
		h.plugins[slot_idx].prev_gen = 0
		m.unlock()
		return errors.new_literal(err_capability_denied, .conflict, 'failed to issue plugin capability token')
	}

	m.lock()
	h.plugins[slot_idx].cap_token = tok
	h.plugins[slot_idx].prev_gen = 0
	h.plugins[slot_idx].reserved = false
	h.plugins[slot_idx].state = .loaded
	m.unlock()
	return PluginHandle{
		host_id:  h.id
		slot_idx: u32(slot_idx)
		gen:      gen
	}
}

// load_sandboxed validates manifest, SemVer, AbiVersion, SHA-256 digest (err_digest_mismatch on tamper),
// and sandbox hostcall allowlist, then issues a dedicated capability token.
pub fn (mut h Host) load_sandboxed(mut ctx bctx.Context, manifest Manifest, artifact_bytes []u8, cap_spec capabilities.CapabilitySpec) !PluginHandle {
	if !h.is_valid() || !ctx.is_initialized() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized plugin host or context')
	}
	check_ctx_mapped(&ctx)!
	manifest.validate()!
	if manifest.trust != .untrusted_sandboxed {
		return errors.new_literal(err_invalid_manifest, .invalid_input, 'load_sandboxed requires untrusted_sandboxed manifest')
	}
	manifest.abi.check_compatible(h.cfg.host_abi) or {
		errors.destroy_error(err)
		return errors.new_literal(err_abi_incompatible, .conflict, 'plugin abi incompatible with host')
	}
	if manifest.version.compare(h.cfg.min_plugin_version) < 0 {
		return errors.new_literal(err_version_incompatible, .conflict, 'plugin version below host min_plugin_version')
	}
	if artifact_bytes.len == 0
		|| !inspect.sha256_bytes(artifact_bytes).equal(manifest.artifact_digest) {
		return errors.new_literal(err_digest_mismatch, .corrupt, 'plugin artifact digest mismatch')
	}
	if manifest.required_backend != h.cfg.sandbox_cfg.backend {
		return errors.new_literal(err_sandbox_required, .unavailable, 'plugin required_backend does not match host sandbox')
	}
	for hc in manifest.requested_hostcalls {
		if hc !in h.allowed_hostcalls {
			return errors.new_literal(err_invalid_manifest, .invalid_input, 'plugin requested disallowed hostcall')
		}
	}
	if (cap_spec.rights & manifest.required_rights) != manifest.required_rights {
		return errors.new_literal(err_capability_denied, .conflict, 'capability spec lacks manifest required_rights')
	}
	cap_spec.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_capability_denied, .conflict, 'invalid plugin capability spec')
	}
	return h.register_plugin(manifest, artifact_bytes, cap_spec, NativePluginRef{})
}

// load_trusted_native loads an explicitly trusted native plugin ONLY when HostConfig.allow_trusted_native,
// manifest.trust == .trusted_native_explicit, and NativeTrustAck are all explicitly satisfied.
pub fn (mut h Host) load_trusted_native(mut ctx bctx.Context, manifest Manifest, artifact_bytes []u8, ack NativeTrustAck, native_ref NativePluginRef, cap_spec capabilities.CapabilitySpec) !PluginHandle {
	if !h.is_valid() || !ctx.is_initialized() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized plugin host or context')
	}
	check_ctx_mapped(&ctx)!
	if !h.cfg.allow_trusted_native || manifest.trust != .trusted_native_explicit {
		return errors.new_literal(err_untrusted_native_denied, .conflict, 'trusted native plugins disabled or manifest not trusted_native_explicit')
	}
	ack.validate()!
	native_ref.validate()!
	manifest.validate()!
	manifest.abi.check_compatible(h.cfg.host_abi) or {
		errors.destroy_error(err)
		return errors.new_literal(err_abi_incompatible, .conflict, 'native plugin abi incompatible with host')
	}
	if manifest.version.compare(h.cfg.min_plugin_version) < 0 {
		return errors.new_literal(err_version_incompatible, .conflict, 'native plugin version below host min_plugin_version')
	}
	if artifact_bytes.len == 0
		|| !inspect.sha256_bytes(artifact_bytes).equal(manifest.artifact_digest) {
		return errors.new_literal(err_digest_mismatch, .corrupt, 'native plugin artifact digest mismatch')
	}
	if (cap_spec.rights & manifest.required_rights) != manifest.required_rights {
		return errors.new_literal(err_capability_denied, .conflict, 'capability spec lacks manifest required_rights')
	}
	cap_spec.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_capability_denied, .conflict, 'invalid plugin capability spec')
	}
	return h.register_plugin(manifest, artifact_bytes, cap_spec, native_ref)
}

fn map_sandbox_err(err IError) IError {
	code := errors.code_of(err)
	errors.destroy_error(err)
	return match code {
		sandbox.err_timeout {
			errors.new_literal(err_timeout, .timeout, 'sandbox plugin call timed out')
		}
		sandbox.err_canceled {
			errors.new_literal(err_canceled, .canceled, 'sandbox plugin call canceled')
		}
		sandbox.err_limit_exceeded {
			errors.new_literal(err_limit_exceeded, .limit_exceeded, 'sandbox plugin output limit exceeded')
		}
		sandbox.err_provider_unavailable, sandbox.err_provider_incapable {
			errors.new_literal(err_sandbox_required, .unavailable, 'sandbox provider unavailable or incapable')
		}
		else {
			errors.new_literal(err_io_failed, .unavailable, 'sandbox plugin execution failed')
		}
	}
}

// call looks up entry in HostConfig.entry_rules, enforces the rule's required_right and scope_prefix
// against the plugin's live CapabilityToken in CapabilityRegistry, and dispatches execution:
// for .untrusted_sandboxed plugins, frames `u32_be(entry.len) || entry || input` into security.sandbox.Sandbox.run
// (plugin-to-host hostcalls are enforced by Sandbox's EffectiveSandboxPolicy.hostcalls and provider).
pub fn (mut h Host) call(mut ctx bctx.Context, handle PluginHandle, entry string, target_scope string, input []u8) !CallResult {
	if !h.is_valid() || !ctx.is_initialized() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized plugin host or context')
	}
	check_ctx_mapped(&ctx)!
	if !handle.is_valid() || handle.host_id != h.id {
		return errors.new_literal(err_plugin_not_found, .not_found, 'unknown or cross-host plugin handle')
	}
	mut m := h.mtx
	m.lock()
	idx := int(handle.slot_idx)
	if idx < 0 || idx >= h.plugins.len {
		m.unlock()
		return errors.new_literal(err_plugin_not_found, .not_found, 'plugin handle not found')
	}
	if h.plugins[idx].reserved {
		if h.plugins[idx].prev_gen != 0 && h.plugins[idx].prev_gen == handle.gen {
			m.unlock()
			return errors.new_literal(err_plugin_unloaded, .closed, 'plugin handle has been unloaded')
		}
		m.unlock()
		return errors.new_literal(err_plugin_not_found, .not_found, 'plugin handle not found')
	}
	if h.plugins[idx].gen != handle.gen {
		m.unlock()
		return errors.new_literal(err_plugin_not_found, .not_found, 'plugin handle not found')
	}
	if h.plugins[idx].state == .unloaded || h.plugins[idx].state == .unloading {
		m.unlock()
		return errors.new_literal(err_plugin_unloaded, .closed, 'plugin handle has been unloaded')
	}
	mut found_rule := false
	mut rule := EntryRule{}
	for r in h.entry_rules {
		if r.entry == entry {
			found_rule = true
			rule = r
			break
		}
	}
	if !found_rule {
		m.unlock()
		return errors.new_literal(err_entry_denied, .conflict, 'plugin entry not in host entry_rules')
	}
	if !scope_has_prefix(target_scope, rule.scope_prefix) {
		m.unlock()
		return errors.new_literal(err_capability_denied, .conflict, 'target_scope violates entry rule scope_prefix')
	}
	cap_token := h.plugins[idx].cap_token
	h.plugins[idx].active_calls++
	is_native := h.plugins[idx].manifest.trust == .trusted_native_explicit
	native_ref := h.plugins[idx].native_ref
	mut sb_manifest := sandbox.PluginManifest{}
	mut artifact_copy := []u8{}
	if !is_native {
		sb_manifest = sandbox.PluginManifest{
			name:                h.plugins[idx].manifest.id
			abi_version:         u32(h.plugins[idx].manifest.abi.major)
			artifact_digest:     h.plugins[idx].manifest.artifact_digest
			required_backend:    h.plugins[idx].manifest.required_backend
			requested_hostcalls: h.plugins[idx].manifest.requested_hostcalls
			requested_mounts:    h.plugins[idx].manifest.requested_mounts
			needs_network:       h.plugins[idx].manifest.needs_network
		}
		artifact_copy = h.plugins[idx].artifact
	}
	m.unlock()
	defer {
		m.lock()
		h.plugins[idx].active_calls--
		m.unlock()
	}
	h.caps.check(cap_token, rule.required_right, target_scope) or {
		errors.destroy_error(err)
		return errors.new_literal(err_capability_denied, .conflict, 'plugin capability check denied')
	}

	if !is_native {
		frame_len := 4 + entry.len + input.len
		mut framed := []u8{len: frame_len, cap: frame_len}
		unsafe { framed.flags.set(.noslices) }
		defer {
			if framed.cap > 0 {
				unsafe { framed.free() }
			}
		}
		elen := u32(entry.len)
		framed[0] = u8((elen >> 24) & u32(0xff))
		framed[1] = u8((elen >> 16) & u32(0xff))
		framed[2] = u8((elen >> 8) & u32(0xff))
		framed[3] = u8(elen & u32(0xff))
		for i := 0; i < entry.len; i++ {
			framed[4 + i] = entry[i]
		}
		for i := 0; i < input.len; i++ {
			framed[4 + entry.len + i] = input[i]
		}
		mut rep := h.sb.run(mut ctx, sb_manifest, artifact_copy, framed) or {
			return map_sandbox_err(err)
		}
		defer {
			rep.destroy()
		}
		match rep.outcome {
			.exited_ok, .exited_error {}
			.killed_timeout {
				return errors.new_literal(err_timeout, .timeout, 'sandbox plugin killed by timeout')
			}
			.canceled {
				return errors.new_literal(err_canceled, .canceled, 'sandbox plugin canceled')
			}
			.killed_oom, .killed_fuel {
				return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'sandbox plugin killed by resource limit')
			}
			.provider_fault, .unset {
				return errors.new_literal(err_io_failed, .unavailable, 'sandbox provider fault')
			}
		}
		if rep.output.len > h.cfg.max_output_bytes {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'sandbox call output exceeds host max_output_bytes')
		}
		out := clone_bytes(rep.output)
		return CallResult{
			output:         out
			exit_code:      rep.exit_code
			enforced_by_os: rep.enforced_by_os
			tcb_boundary:   clone_str(rep.tcb_boundary)
			initialized:    true
		}
	}

	max_out := h.cfg.max_output_bytes
	mut scratch := []u8{len: max_out, cap: max_out}
	unsafe { scratch.flags.set(.noslices) }
	defer {
		if scratch.cap > 0 {
			unsafe { scratch.free() }
		}
	}
	mut scratch_view := unsafe { scratch[..max_out] }
	out_len := native_ref.invoke_fn(native_ref.self, mut ctx, entry, input, mut scratch_view) or {
		errors.destroy_error(err)
		check_ctx_mapped(&ctx)!
		return errors.new_literal(err_io_failed, .unavailable, 'native plugin invoke_fn failed')
	}
	check_ctx_mapped(&ctx)!
	if out_len < 0 || out_len > max_out || out_len > scratch_view.len {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'native plugin output exceeds max_output_bytes')
	}
	mut out := []u8{len: out_len, cap: out_len}
	unsafe { out.flags.set(.noslices) }
	for i := 0; i < out_len; i++ {
		out[i] = scratch_view[i]
	}
	return CallResult{
		output:         out
		exit_code:      0
		enforced_by_os: false
		tcb_boundary:   'trusted-native-in-process'.clone()
		initialized:    true
	}
}

// unload enforces pre-revocation checks atomically (rejecting active calls with err_active_calls_pending).
// Past pre-checks, unload permanently revokes the plugin's capability token (cascading), releases artifact bytes,
// transitions the handle terminally to .unloaded (non-callable even if native unload_fn returns an error), and
// returns err_unload_failed if native unload_fn errored.
pub fn (mut h Host) unload(handle PluginHandle) !UnloadReport {
	if !h.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized plugin host')
	}
	if !handle.is_valid() || handle.host_id != h.id {
		return errors.new_literal(err_plugin_not_found, .not_found, 'unknown or cross-host plugin handle')
	}
	mut m := h.mtx
	m.lock()
	idx := int(handle.slot_idx)
	if idx < 0 || idx >= h.plugins.len {
		m.unlock()
		return errors.new_literal(err_plugin_not_found, .not_found, 'plugin handle not found')
	}
	if h.plugins[idx].reserved {
		if h.plugins[idx].prev_gen != 0 && h.plugins[idx].prev_gen == handle.gen {
			m.unlock()
			return errors.new_literal(err_plugin_unloaded, .closed, 'plugin already unloaded')
		}
		m.unlock()
		return errors.new_literal(err_plugin_not_found, .not_found, 'plugin handle not found')
	}
	if h.plugins[idx].gen != handle.gen {
		m.unlock()
		return errors.new_literal(err_plugin_not_found, .not_found, 'plugin handle not found')
	}
	if h.plugins[idx].state == .unloaded || h.plugins[idx].state == .unloading {
		m.unlock()
		return errors.new_literal(err_plugin_unloaded, .closed, 'plugin already unloaded')
	}
	if h.plugins[idx].active_calls > 0 {
		m.unlock()
		return errors.new_literal(err_active_calls_pending, .conflict, 'cannot unload plugin while active calls are pending')
	}
	h.plugins[idx].state = .unloading
	cap_token := h.plugins[idx].cap_token
	plugin_id := clone_str(h.plugins[idx].manifest.id)
	native_ref := h.plugins[idx].native_ref
	is_native := h.plugins[idx].manifest.trust == .trusted_native_explicit
	m.unlock()

	revoked := h.caps.revoke(cap_token) or {
		errors.destroy_error(err)
		0
	}
	mut unload_failed := false
	if is_native && native_ref.unload_fn != unsafe { nil } {
		native_ref.unload_fn(native_ref.self) or {
			errors.destroy_error(err)
			unload_failed = true
		}
	}

	m.lock()
	h.plugins[idx].manifest.destroy()
	if h.plugins[idx].artifact.cap > 0 {
		unsafe { h.plugins[idx].artifact.free() }
	}
	h.plugins[idx].artifact = []u8{}
	h.plugins[idx].state = .unloaded
	m.unlock()

	if unload_failed {
		if plugin_id.len > 0 {
			unsafe { plugin_id.free() }
		}
		return errors.new_literal(err_unload_failed, .unavailable, 'native plugin unload_fn failed')
	}
	return UnloadReport{
		plugin_id:            plugin_id
		revoked_capabilities: revoked
		orphan_callbacks:     0
		initialized:          true
	}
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
	if h.allowed_hostcalls.cap > 0 {
		unsafe { h.allowed_hostcalls.free() }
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

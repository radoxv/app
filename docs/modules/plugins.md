# Module `app.plugins` — Fail-Closed Versioned & Sandboxed Plugin Host

- **V6 Surface:** `plugins` (P2)
- **Error Code Range:** `160600..160699`
- **DRIFT Contract:** [`.drift/contracts/app-plugins.toml`](../../.drift/contracts/app-plugins.toml)
- **Runtime Imports:** `base.context as bctx`, `base.errors`, `codec.interop`, `codec.json`, `inspect`, `observe`, `os`, `security.capabilities`, `security.sandbox`, `security.updates`, `sync`

## Purpose

Manages versioned plugin manifests, strict SemVer and `codec.interop.AbiVersion`
compatibility, SHA-256 artifact integrity, mandatory `security.sandbox.Sandbox`
isolation for untrusted plugins, explicit operator-acknowledged opt-in for
trusted native plugins, per-call `EntryRule` capability authorization via
`security.capabilities.CapabilityRegistry`, and clean terminal teardown with
cascading capability revocation and zero orphan callbacks.

## Security Policy & Non-Negotiable Invariants

- **Default fail closed:** `.unset` `TrustClass`, zero `AbiVersion.major`,
  invalid `SemVer`, invalid `artifact_digest`, duplicate JSON manifest keys, or
  missing isolation provider all reject immediately.
- **Never use `dlopen` as a sandbox (`uses_dlopen_as_sandbox() == false`):**
  untrusted plugins (`.untrusted_sandboxed`) MUST execute exclusively through
  `security.sandbox.Sandbox` backed by a capable OS/WASI/VM
  `sandbox.IsolationProviderRef`. Attempting to pass an untrusted manifest to
  `load_trusted_native()` fails closed with `err_untrusted_native_denied`.
  In-process mock providers MUST use `EnforcementMode.test_mock_only` and
  `enforces_os_isolation: false`.
- **Trusted native plugins require double opt-in:** `HostConfig.allow_trusted_native == true`,
  `manifest.trust == .trusted_native_explicit`, AND a valid
  `NativeTrustAck{ acknowledged_no_sandbox: true, operator_note: '...' }`.
- **Clear separation of host-to-plugin entries vs plugin-to-host hostcalls:**
  - Host-to-plugin calls (`Host.call(mut ctx, handle, entry, target_scope, input)`)
    are authorized against `HostConfig.entry_rules` (`EntryRule` binding `entry`
    to `required_right` and `scope_prefix`), checked live in `CapabilityRegistry`,
    and framed as `u32_be(entry.len) || entry || input` into `Sandbox.run`.
    Denials never invoke the sandbox provider or native callback.
  - Plugin-to-host hostcalls are governed strictly by `sandbox_cfg.hostcalls`
    and enforced by `security.sandbox.Sandbox` + the isolation provider.
- **Sound `unload()` contract:** pre-revocation rejections (`err_uninitialized`,
  `err_plugin_not_found`, `err_plugin_unloaded`, `err_active_calls_pending`)
  leave state completely unchanged. Once past pre-checks, `unload` permanently
  revokes the plugin's `CapabilityToken` (cascading to all descendants),
  releases artifact bytes, and terminally marks the handle `.unloaded`
  (non-callable even if a native `unload_fn` fails and returns
  `err_unload_failed`).

## Error Codes

| Constant | Code | Category | Meaning |
| --- | --- | --- | --- |
| `err_invalid_config` | `160601` | `invalid_input` | Invalid `HostConfig`, `EntryRule`, or `NativePluginRef` |
| `err_uninitialized` | `160602` | `invalid_input` | Zero-value or destroyed `Host` or uninitialized `bctx.Context` |
| `err_invalid_manifest` | `160603` | `invalid_input` | Malformed manifest JSON, duplicate key, `.unset` trust, or invalid field |
| `err_abi_incompatible` | `160604` | `conflict` | Plugin `AbiVersion` incompatible with `HostConfig.host_abi` |
| `err_version_incompatible` | `160605` | `conflict` | Plugin `SemVer` below `HostConfig.min_plugin_version` |
| `err_untrusted_native_denied` | `160606` | `conflict` | Untrusted manifest or missing `NativeTrustAck` / `allow_trusted_native` |
| `err_sandbox_required` | `160607` | `unavailable` | Missing or incapable `sandbox.IsolationProviderRef` |
| `err_capability_denied` | `160608` | `conflict` | Live `CapabilityRegistry.check` or `scope_prefix` check failed |
| `err_entry_denied` | `160609` | `conflict` | Requested `entry` not declared in `HostConfig.entry_rules` |
| `err_plugin_not_found` | `160610` | `not_found` | Unknown or cross-host `PluginHandle` |
| `err_duplicate_plugin` | `160611` | `conflict` | Plugin `manifest.id` already loaded |
| `err_plugin_unloaded` | `160612` | `closed` | `PluginHandle` has already been unloaded |
| `err_limit_exceeded` | `160613` | `limit_exceeded` | Plugin count, manifest size, or output exceeds ceiling |
| `err_canceled` | `160614` | `canceled` | Context canceled |
| `err_timeout` | `160615` | `timeout` | Context deadline exceeded |
| `err_io_failed` | `160616` | `unavailable` | File read error during `read_manifest` |
| `err_active_calls_pending` | `160617` | `conflict` | `unload()` rejected while active calls are still executing |
| `err_digest_mismatch` | `160618` | `corrupt` | SHA-256 of `artifact_bytes` does not match `manifest.artifact_digest` |
| `err_unload_failed` | `160619` | `unavailable` | Native `unload_fn` returned an error after terminal revocation/unload |

## Public API Summary

- Enums (`.unset` first): `TrustClass`, `PluginState`
- Manifest: `Manifest` (`validate() !`, `clone() !Manifest`, `destroy()`), `parse_manifest(json_bytes []u8, max_bytes u64) !Manifest`, `read_manifest(path string, max_bytes u64) !Manifest`
- Native opt-in & entry policy: `NativeInvokeFn`, `NativeUnloadFn`, `NativePluginRef` (`validate() !`), `NativeTrustAck` (`validate() !`), `EntryRule` (`validate() !`)
- Host & handles:
  - `HostConfig` (`validate() !`), `PluginHandle` (`is_valid`, `slot_id`, `host_id`, `equals`)
  - `CallResult` (`output []u8`, `exit_code int`, `enforced_by_os bool`, `tcb_boundary string`, `destroy()`), `UnloadReport` (`plugin_id`, `revoked_capabilities int`, `orphan_callbacks int`, `destroy()`)
  - `Host`: `new_host(cfg HostConfig, sandbox_provider sandbox.IsolationProviderRef) !Host`, `is_valid`, `uses_dlopen_as_sandbox() bool` (always `false`), `loaded_count`, `plugin_state`, `load_sandboxed`, `load_trusted_native`, `call(mut ctx, handle, entry, target_scope, input) !CallResult`, `unload`, `destroy`

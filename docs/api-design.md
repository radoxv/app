# API Design Standard — `radoxv/app`

`radoxv/app` adheres strictly to **V6 Design Standard 0.2**:

## 1. Core Conventions

- **Native first:** uses V `[]T`, `string`, `?T`, `!T`, `IError`, and lower-layer
  V6 types directly without creating wrapper frameworks or duplicating
  handles, sandboxes, analyzers, JSON encoders, or state machines.
- **Canonical naming:** English `snake_case` functions/fields, `PascalCase`
  types, `new_<type>` / `open_<kind>` constructors, `destroy()` for idempotent
  `-gc none` teardown, `validate() !` on every `*Config`, `*Policy`, `*Spec`,
  `*Props`, and `*Manifest` struct, `is_valid() bool` for diagnostic-free
  checks.
- **No `pub: valid` / `pub: initialized` input fields:** callers never supply
  validity booleans; every input is checked via `validate() !` or
  `is_valid() bool`.
- **Fail-closed enums:** every policy, mode, kind, role, format, license class,
  trust class, and status enum puts `.unset` first (`0`) so zero values fail
  closed. Only explicit bitmasks (`capabilities.right_*`, terminal cell attrs)
  use `0` as no-flags and validate explicitly where required.
- **`*_into` convention:** caller-provided destination buffers use canonical
  name `mut dst []u8` in `(inputs..., mut dst, policy/limits...)` order (with
  `mut dst` directly after the receiver on `copy_into`) and verify `dst.len`
  before mutating any byte (error atomicity).
- **Context alias:** `import base.context as bctx`; cancellable or deadline-aware
  operations take `mut ctx bctx.Context` as the first parameter after receiver.
  Pure layout, chunking, width calculation, and resampling operations do not
  take a context.
- **Callback vtables (`*Ref`):** adapter vtables (`ServiceRef`,
  `WindowAdapterRef`, `DecoderAdapterRef`, `EncoderAdapterRef`,
  `FormatAdapterRef`, `NativePluginRef`) place `self voidptr` first; user
  callbacks (`AppWorkFn`, `ModelUpdateFn`, `CommandHandlerFn`, `SystemFn`)
  place `user_data voidptr` last.
- **Disjoint error code block (`160000..164999`):** each of the 7 modules owns
  an exclusive 100-code sub-block (`160000..160699` allocated in `0.1.0`),
  constructed with `base.errors.new_literal(code, category, '...')`. Callers
  dispatch on numeric codes or `base.errors.category_of(err)`, never message
  strings.

## 2. Public API Review Checklist

- [ ] Every `pub struct`, `pub enum`, `pub type`, `pub const`, and `pub fn` has a concise docstring.
- [ ] Every `*Config`, `*Policy`, `*Spec`, and `*Manifest` exposes `validate() !` and fails closed on zero values / `.unset`.
- [ ] No input struct exposes `pub: valid` or `pub: initialized` bool fields.
- [ ] All `*_into` APIs use canonical `mut dst` and leave `dst` unchanged on error.
- [ ] Ownership, borrowing, invalidation, and concurrency are documented per module.
- [ ] Zero `vlib` submodule shadowing (`terminal` does not shadow `vlib/term`).
- [ ] Honest epistemic predicates declare external boundaries (`uses_global_registry`, `has_builtin_native_backend`, `has_builtin_ffmpeg`, `has_builtin_pdf_parser`, `uses_dlopen_as_sandbox`).
- [ ] Behavioural changes are captured in `.drift/contracts/app-*.toml` and approved by the owner.

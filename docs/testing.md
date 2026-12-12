# Verification & Testing Strategy — `radoxv/app`

Every module carries three complementary verification layers using native V
`assert` (zero test-DSL runtime dependencies):

1. **Unit, negative, and boundary suites (`*_test.v`):** cover every public
   constructor, `.validate()` failure path, `.unset`/zero-value rejection,
   error code, error atomicity, and `destroy()` idempotency.
2. **Law and model-based suites (`*_laws_test.v`):** run pinned deterministic
   seeds against independent reference oracles covering all laws listed in
   [`docs/laws.md`](laws.md).
3. **DRIFT bridge & contract-mutant suites (`tools/drift/tests/*_drift_test.v`):**
   bind all 77 cases across `.drift/contracts/app-*.toml` through the vendored
   `drift_v` bridge (`PROVENANCE.sha256` verified) under `-W -gc none`.

## Gate Stages

| Target | Checks | Claim Boundary |
| --- | --- | --- |
| `make check-imports` | Strict Phase-07 DAG & vlib allow-list audit (`tools/check_imports.py`) | Direct local import scan, not full VPM resolver |
| `make check-docs` | Version parity, module spec links, link integrity, Quick Start `-W -gc none -check` | Compile check of README snippet + doc hygiene |
| `make ext-probe` | External `VMODULES` consumer importing `vlib/term` + all 7 `app` modules (GC + `-gc none` ASan/LSan/UBSan) | Proves zero shadowing and clean transitive generic codegen |
| `make fmt` / `make vet` | `v fmt -verify` and `v vet` across all `.v` files including `*_test.v` | Zero formatting or vet diagnostics |
| `make test` | Native unit, law tests, and runnable `examples/*/main.v` | Default GC correctness on host OS |
| `make lsan` | Every `*_test.v` and `examples/*/main.v` under `-gc none` + Linux GCC ASan/LSan/UBSan | 0 leaks and 0 UB on exercised paths |
| `make lint` | `vlint` (`vlint.toml` v2, `--fail-on-warn --check-suppressions`) | 0 static memory/FFI/build diagnostics |
| `make drift-check` / `make drift-gate` | Schema check, contract verification, and contract-mutant killing | Scoped contract proof; owner approval required for release |

Cross-platform check: `v -os windows -check` locally and native Windows runner
in `.github/workflows/ci.yml`. See [`api-design.md`](api-design.md) and
[`ownership-lifetime.md`](ownership-lifetime.md).

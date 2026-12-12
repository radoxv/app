# Release Checklist — `radoxv/app`

1. Verify all pins align: `v.mod` version == `app.v` `pub const version`,
   `.v-version` == `vlint.toml` `v_version`, `tools/v-commit`, and pinned
   `v_deps` + immutable 40-char workflow SHA in `.github/workflows/ci.yml` and
   `.github/workflows/release.yml`.
2. Run the full local pre-flight gate with zero warnings, zero leaks, and zero
   lint diagnostics: `V_C_ERROR_BUG_REPORT_DISABLED=1 make check`, plus
   `v -os windows -check` and `drift sweep .drift/contracts --root . --json`.
3. Perform independent and adversarial code review plus a
   [Countergreen](https://github.com/rad-ox/countergreen) test-adequacy pass
   before pushing.
4. Obtain explicit owner approval (`drift approve`) on `.drift/config.toml` and
   all 7 `.drift/contracts/app-*.toml` contracts.
5. Verify green GitHub Actions CI on Linux and Windows (`ci / ci-gate`), then
   harden repository settings and branch/tag rulesets with
   `tools/harden-github-repo.sh --repo radoxv/app --ci-check "ci / ci-gate" --topics "vlang,library,gc-none,app,ui,terminal,ecs,plugins" --discussions`.
6. Build reproducible source archive and verify inner and outer `SHA256SUMS`
   with `make package`.
7. Run an [Assertide](https://github.com/rad-ox/assertide) evidence-bound check
   over HEAD CI, DRIFT (`--phase release`), and Countergreen receipts, then
   push the annotated tag `vX.Y.Z` so `.github/workflows/release.yml` publishes
   the GitHub Release and SLSA build provenance attestation automatically.
   Note: `v-library-release.yml` verifies archive checksums and SLSA provenance
   on the tagged commit; CI and DRIFT release-gate qualification MUST be
   verified by the owner before creating the tag.

Never claim hard real-time, functional safety, OS-native windowing, built-in
FFmpeg/PDF decoding, or `dlopen` sandboxing from library tests. See
[`governance.md`](governance.md) and [`evidence.md`](evidence.md).

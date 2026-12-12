# Evidence & Reproducibility — `radoxv/app`

`tools/drift/run-drift.sh` allocates a fresh `.drift-work/run.<timestamp>.<pid>`
directory per invocation retaining resolved contract views, event shards,
mutant plans, mutation event shards, compiler/commit metadata, runner log, and
exit code. Never mix evidence shards across runs or commits.

- **Authenticated CLI pin:** record the independently verified DRIFT executable
  SHA-256 in `tools/drift/cli.sha256` (owner-controlled, platform-specific).
  `tools/verify_drift.py` verifies both the executable digest and
  `tools/drift/cli-version`.
- **Bridge provenance:** `make bridge-provenance` checks
  `tools/drift/bridges/drift_v/PROVENANCE.sha256` before every DRIFT gate run.
- **Pilot vs release phase:** `bash tools/drift/run-drift.sh pilot` runs the
  local gate; `bash tools/drift/run-drift.sh release` passes `--phase release`.
  Missing evidence is a hard blocker, never a waiver.
- **Release claims:** verify HEAD CI, DRIFT, and Countergreen receipts with
  [Assertide](https://github.com/rad-ox/assertide) before tagging a release.

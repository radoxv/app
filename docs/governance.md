# DRIFT Governance — `radoxv/app`

Pinned DRIFT revision lives in [`tools/drift/revision`](../tools/drift/revision)
and CLI version in [`tools/drift/cli-version`](../tools/drift/cli-version)
(schema `0.3`, `core@1` policy pack, owner `Lukasz Radkiewicz`).

1. **Contract approval boundary:** only the repository owner runs
   `drift approve` over `.drift/config.toml` and `.drift/contracts/app-*.toml`.
   Agents may draft contracts, run `drift check` / `drift sweep` / `drift gate`,
   and present review packets, but never self-approve.
2. **Bridge provenance:** `tools/drift/bridges/drift_v/PROVENANCE.sha256` pins
   every vendored bridge file and is checked on every `make bridge-provenance`
   and CI run.
3. **Trusted verification perimeter:** protect `tools/drift/cli.sha256`,
   `tools/drift/cli-version`, `tools/drift/revision`, `tools/v-commit`,
   `tools/verify_drift.py`, `tools/test.py`, and `.github/workflows/*.yml`
   under branch rulesets (`tools/harden-github-repo.sh`). Never execute PR code
   under `pull_request_target` with secrets.
4. **Adversarial regressions:** never weaken assertions, drop negative cases,
   bypass `security.sandbox.Sandbox`, or reuse stale evidence shards across
   commits.

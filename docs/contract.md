# Behaviour Contracts & DRIFT Assurance — `radoxv/app`

DRIFT schema `0.3` (`.drift/contracts/app-*.toml`, profile `app-api@1`) is the
sole authoritative behavioural contract for `radoxv/app`. `README.md` and
`docs/modules/*.md` explain the API and never override approved contracts.

## Contract Inventory (8 Contracts / 101 Cases)

| Contract | Module | Scope | Cases |
| --- | --- | --- | --- |
| `.drift/contracts/app-core.toml` | `app` | `app.v` | 11 |
| `.drift/contracts/app-ui.toml` | `app.ui` | `ui/*.v` | 18 |
| `.drift/contracts/app-terminal.toml` | `app.terminal` | `terminal/*.v` | 12 |
| `.drift/contracts/app-media.toml` | `app.media` | `media/*.v` | 11 |
| `.drift/contracts/app-ecs.toml` | `app.ecs` | `ecs/*.v` | 11 |
| `.drift/contracts/app-documents.toml` | `app.documents` | `documents/*.v` | 15 |
| `.drift/contracts/app-plugins.toml` | `app.plugins` | `plugins/*.v` | 11 |
| `.drift/contracts/app-raster.toml` | `app.raster` | `raster/*.v` | 12 |

## Claim Limits

- `verified` establishes that bound tests produced matching fresh observations
  for the declared cases under the `app-api@1` profile; it is scoped evidence,
  not universal formal verification.
- `killed` measures sensitivity of the bridge suite to DRIFT contract mutants,
  not full implementation mutation coverage.
- `scope.indirect = "none"` declares that each contract's unit cases execute on
  fresh local fixtures with zero declared external side effects.
- Owner review and `drift approve` are mandatory before release qualification;
  agents never approve contracts on the owner's behalf.

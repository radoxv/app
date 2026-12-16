# Module `app.ecs` — Generational SoA Archetype ECS & System Scheduler

- **V6 Surface:** `ecs` (P2)
- **Error Code Range:** `160400..160499`
- **DRIFT Contract:** [`.drift/contracts/app-ecs.toml`](../../.drift/contracts/app-ecs.toml)
- **Runtime Imports:** `base.context as bctx`, `base.errors`, `collections.bitset`, `collections.slots`, `memory`, `memory.layout`

## Purpose

Implements an explicit-policy Entity Component System backed by generational
`collections.slots.SlotMap` handles, contiguous Structure-of-Arrays (SoA)
archetype byte columns indexed by `collections.bitset.BitSet` signatures and
`memory.layout.Layout` strides, structural-epoch `QueryCursor` invalidation on
mutation, and a cycle-checked, read/write-conflict-aware deterministic system
`Schedule`.

## Error Codes

| Constant | Code | Category | Meaning |
| --- | --- | --- | --- |
| `err_invalid_config` | `160401` | `invalid_input` | Invalid `WorldConfig`, `ComponentDesc`, `SystemSpec`, or `ScheduleConfig` |
| `err_uninitialized` | `160402` | `invalid_input` | Zero-value or destroyed `World`, `QueryCursor`, `Schedule`, or `SchedulePlan` |
| `err_invalid_input` | `160403` | `invalid_input` | Invalid query spec or out-of-bounds stage index |
| `err_unknown_component` | `160404` | `invalid_input` | Unregistered or invalid `ComponentId` |
| `err_duplicate_component` | `160405` | `conflict` | Duplicate component or system name |
| `err_stale_entity` | `160406` | `conflict` | Despawned or retired generational `Entity` |
| `err_store_mismatch` | `160407` | `conflict` | Cross-world `Entity` or cross-world `ComponentId` |
| `err_query_invalidated` | `160408` | `conflict` | `World` mutated structurally while `QueryCursor` was open |
| `err_access_conflict` | `160409` | `conflict` | Overlapping read/write or undeclared write conflict under `.reject_undeclared_conflict` |
| `err_cycle_detected` | `160410` | `conflict` | Dependency cycle in `Schedule` |
| `err_limit_exceeded` | `160411` | `limit_exceeded` | Entity, component, archetype, stride (`> u32`), or system ceiling exceeded |
| `err_size_mismatch` | `160412` | `invalid_input` | Component payload byte length does not equal `ComponentDesc.size_bytes` |
| `err_canceled` | `160413` | `canceled` | Context canceled during `Schedule.run` |
| `err_not_found` | `160414` | `not_found` | Referenced `after` system name not found in `Schedule` |

## Public API Summary

- Handles & components:
  - `Entity` (`is_valid`, `index`, `generation`, `world_id`, `equals`)
  - `ComponentId` (`is_valid`, `raw`, `world_id` — bound to its originating `World`)
  - `ComponentDesc` (`name`, `size_bytes`, `align_bytes`, `validate() !`)
- World & SoA Archetype Storage:
  - `WorldConfig` (`max_entities`, `max_components`, `max_archetypes`, `wrap_policy slots.WrapPolicy`, `validate() !`)
  - `World`: `new_world`, `is_valid`, `entity_count`, `component_count`, `archetype_count`, `structural_epoch`, `register_component`, `spawn`, `despawn`, `is_alive`, `set_component`, `get_component_bytes`, `get_component_into(entity, comp, mut dst []u8) !bool`, `remove_component`, `has_component`, `query`, `destroy`
- Mutation-Invalidated Query & Compatible Archetype Cache (`ecs/ecs.v`, `ecs/query_cache.v`):
  - `QuerySpec` (`with_components`, `without_components`, `validate() !`)
  - `QueryCursor` (`next() !(Entity, bool)`, `is_valid`, `destroy`)
  - `CachedQuery` (`new_cached_query(w &World, spec QuerySpec) !CachedQuery`, `World.prepare_query(spec QuerySpec) !CachedQuery`, `is_valid`, `world_id`, `matched_archetype_count`, `cached_epoch`, `refresh(w &World) !int`, `open(w &World) !QueryCursor`, `begin(w &World) !`, `is_iter_valid(w &World) bool`, `next(w &World) !(Entity, bool)`, `destroy`)
- System Dependency Scheduler:
  - `ConflictPolicy` (`.unset`, `.serialize_deterministic`, `.reject_undeclared_conflict`)
  - `SystemFn` (`fn (mut ctx bctx.Context, mut w World, user_data voidptr) !`), `SystemSpec` (`name`, `reads`, `writes`, `after`, `run_fn`, `user_data`, `validate() !`)
  - `ScheduleConfig` (`validate() !`), `Schedule` (`new_schedule`, `add_system`, `compile() !SchedulePlan`, `run(mut ctx bctx.Context, mut w World) !RunStats`, `destroy`)
  - `SchedulePlan` (`stage_count`, `stage_len`, `stage_system_at`, `destroy`), `RunStats`

## Ownership, Concurrency & Honest Boundaries

- Components are stored as raw value byte slices of exact `desc.size_bytes`
  (POD / explicitly serialized values); `World` does not invoke arbitrary V
  destructors on component bytes.
- `World` is single-owner / externally synchronized; `Schedule.run` executes
  compiled conflict-free stages deterministically in topological order.
- Any structural mutation (`spawn`, `despawn`, archetype migration in
  `set_component`, `remove_component`) increments `structural_epoch` and
  invalidates open `QueryCursor`s and active `CachedQuery` iterations
  fail-closed (`err_query_invalidated`).
- `CachedQuery` is caller-owned, never mutates `&World` (safe for concurrent
  readers sharing an immutable `&World` under TSan), caches structurally
  compatible archetypes including currently empty ones (preserving parity when
  an empty archetype refills without changing `archetype_count()`), and
  `CachedQuery.open(w)` returns an independently owned `QueryCursor` with zero
  shared cache ownership.

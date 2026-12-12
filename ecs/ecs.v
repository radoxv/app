// Module ecs provides an explicit-policy Entity Component System backed by
// generational collections.slots.SlotMap handles, SoA archetype byte columns
// keyed by collections.bitset.BitSet and memory.layout.Layout, structural-epoch
// QueryCursor invalidation, and cycle-checked conflict-aware system scheduling.
module ecs

import base.context as bctx
import base.errors
import collections.bitset
import collections.slots
import memory
import memory.layout

// Local stable error codes for module app.ecs (160400..160499).
pub const err_invalid_config = 160401
pub const err_uninitialized = 160402
pub const err_invalid_input = 160403
pub const err_unknown_component = 160404
pub const err_duplicate_component = 160405
pub const err_stale_entity = 160406
pub const err_store_mismatch = 160407
pub const err_query_invalidated = 160408
pub const err_access_conflict = 160409
pub const err_cycle_detected = 160410
pub const err_limit_exceeded = 160411
pub const err_size_mismatch = 160412
pub const err_canceled = 160413
pub const err_not_found = 160414

// ConflictPolicy controls how Schedule.compile handles unordered systems with conflicting component writes.
// Zero value .unset fails closed.
pub enum ConflictPolicy {
	unset
	serialize_deterministic
	reject_undeclared_conflict
}

// Entity is an opaque generational handle bound to its originating World via collections.slots.Handle.
// Zero value Entity{} is invalid (is_valid() == false).
pub struct Entity {
	handle slots.Handle
}

// is_valid reports whether e carries a valid non-zero handle.
pub fn (e Entity) is_valid() bool {
	return e.handle.is_valid()
}

// index returns the underlying slot index of e.
pub fn (e Entity) index() u32 {
	return e.handle.index()
}

// generation returns the ABA-protecting generation counter of e.
pub fn (e Entity) generation() u32 {
	return e.handle.generation()
}

// world_id returns the originating World's store identity.
pub fn (e Entity) world_id() u64 {
	return e.handle.store_id()
}

// equals reports whether e and other denote the exact same entity handle.
pub fn (e Entity) equals(other Entity) bool {
	return e.handle.equals(other.handle)
}

// ComponentId identifies a registered component type bound to its originating World.
// Zero value ComponentId{} is invalid (is_valid() == false).
pub struct ComponentId {
	wid   u64
	id    u16
	valid bool
}

// is_valid reports whether c denotes a registered component.
pub fn (c ComponentId) is_valid() bool {
	return c.valid && c.wid != 0
}

// raw returns the numeric component index.
pub fn (c ComponentId) raw() u16 {
	return c.id
}

// world_id returns the originating World's store identity.
pub fn (c ComponentId) world_id() u64 {
	return c.wid
}

// ComponentDesc declares the name, byte size, and alignment of a POD/value component column.
// Zero value fails closed on validate().
pub struct ComponentDesc {
pub:
	name        string
	size_bytes  u32
	align_bytes u32
}

// validate checks non-empty safe name, positive size, power-of-two alignment via memory.layout,
// and u32-representable padded stride.
pub fn (d ComponentDesc) validate() ! {
	if d.name.len == 0 || d.size_bytes == 0 || d.align_bytes == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid component descriptor')
	}
	for i := 0; i < d.name.len; i++ {
		b := d.name[i]
		if b <= 0x20 || b >= 0x7f {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid character in component name')
		}
	}
	mut lay := layout.from_size_align(u64(d.size_bytes), u64(d.align_bytes)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid component size or alignment')
	}
	stride := lay.stride_bytes()
	lay.destroy()
	if stride > u64(max_u32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'component padded stride exceeds u32')
	}
}

// WorldConfig configures bounded entity, component, and archetype capacities plus WrapPolicy.
// Zero value fails closed on validate().
pub struct WorldConfig {
pub:
	max_entities   int
	max_components int
	max_archetypes int
	wrap_policy    slots.WrapPolicy
}

// validate enforces positive ceilings (max_components <= 256) and non-unset WrapPolicy.
pub fn (c WorldConfig) validate() ! {
	if c.max_entities <= 0 || c.max_components <= 0 || c.max_components > 256
		|| c.max_archetypes <= 0 || c.wrap_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid ecs world config')
	}
}

struct RegisteredComp {
	id     ComponentId
	name   string
	size   u32
	align  u32
	stride u32
}

struct EntityLoc {
	archetype_idx int
	row_idx       int
}

struct SoaColumn {
	comp_id u16
	stride  u32
mut:
	data []u8
}

struct Archetype {
mut:
	mask     bitset.BitSet
	entities []Entity
	columns  []SoaColumn
}

// World owns generational entities, component registry, and SoA archetype tables.
// Single owner; call destroy() idempotently under -gc none.
pub struct World {
mut:
	cfg         WorldConfig
	records     slots.SlotMap[EntityLoc]
	components  []RegisteredComp
	archetypes  []Archetype
	epoch       u64
	initialized bool
}

// new_world creates an initialized ECS World with bounded SlotMap and archetype capacity.
pub fn new_world(cfg WorldConfig) !World {
	cfg.validate()!
	_ = memory.err_overflow
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.new_world not implemented in phase 3 interface')
}

// is_valid reports whether w is initialized.
pub fn (w &World) is_valid() bool {
	return w.initialized
}

// entity_count returns the current number of live entities.
pub fn (w &World) entity_count() int {
	if !w.initialized {
		return 0
	}
	return w.records.len()
}

// component_count returns the number of registered component types.
pub fn (w &World) component_count() int {
	return w.components.len
}

// archetype_count returns the number of allocated archetype tables.
pub fn (w &World) archetype_count() int {
	return w.archetypes.len
}

// structural_epoch returns the monotonic structural mutation counter used to invalidate open queries.
pub fn (w &World) structural_epoch() u64 {
	return w.epoch
}

// register_component validates and registers a new component column descriptor (error-atomic).
pub fn (mut w World) register_component(desc ComponentDesc) !ComponentId {
	_ = w
	desc.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.register_component not implemented in phase 3 interface')
}

// spawn allocates a new generational Entity in the empty archetype and increments structural_epoch.
pub fn (mut w World) spawn() !Entity {
	_ = w
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.spawn not implemented in phase 3 interface')
}

// despawn removes e from its archetype using O(1) swap-remove, retires its handle, and increments structural_epoch.
pub fn (mut w World) despawn(e Entity) ! {
	_ = w
	_ = e
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.despawn not implemented in phase 3 interface')
}

// is_alive reports whether e is a live entity belonging to w.
pub fn (w &World) is_alive(e Entity) bool {
	if !w.initialized || !e.is_valid() {
		return false
	}
	return w.records.contains(e.handle)
}

// set_component writes exact-size component bytes for e, migrating e to the target SoA archetype if newly added.
pub fn (mut w World) set_component(e Entity, comp ComponentId, data []u8) ! {
	_ = w
	_ = e
	_ = comp
	_ = data
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.set_component not implemented in phase 3 interface')
}

// has_component reports whether live entity e currently holds component comp.
pub fn (w &World) has_component(e Entity, comp ComponentId) bool {
	_ = w
	_ = e
	_ = comp
	return false
}

// get_component_bytes returns a borrowed read-only byte slice of comp on e, or none if e is stale or lacks comp.
pub fn (w &World) get_component_bytes(e Entity, comp ComponentId) ?[]u8 {
	_ = w
	_ = e
	_ = comp
	return none
}

// get_component_into copies comp bytes for live entity e into dst (returns false if entity lacks comp; fails on stale/cross-world/small dst).
pub fn (w &World) get_component_into(e Entity, comp ComponentId, mut dst []u8) !bool {
	_ = w
	_ = e
	_ = comp
	_ = dst
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.get_component_into not implemented in phase 3 interface')
}

// remove_component removes comp from e (migrating archetypes and incrementing structural_epoch), returning false if absent.
pub fn (mut w World) remove_component(e Entity, comp ComponentId) !bool {
	_ = w
	_ = e
	_ = comp
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.remove_component not implemented in phase 3 interface')
}

// QuerySpec declares required (with_components) and excluded (without_components) component filters.
pub struct QuerySpec {
pub:
	with_components    []ComponentId
	without_components []ComponentId
}

// validate rejects empty with_components, invalid ComponentIds, or overlap between with and without sets.
pub fn (q QuerySpec) validate() ! {
	if q.with_components.len == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'query requires at least one with_component')
	}
	for c in q.with_components {
		if !c.is_valid() {
			return errors.new_literal(err_unknown_component, .invalid_input, 'invalid component id in with_components')
		}
		if c.wid != q.with_components[0].wid {
			return errors.new_literal(err_store_mismatch, .conflict, 'mixed world component ids in query')
		}
	}
	for c in q.without_components {
		if !c.is_valid() {
			return errors.new_literal(err_unknown_component, .invalid_input, 'invalid component id in without_components')
		}
		if c.wid != q.with_components[0].wid {
			return errors.new_literal(err_store_mismatch, .conflict, 'mixed world component ids in query')
		}
		for wc in q.with_components {
			if wc.id == c.id {
				return errors.new_literal(err_invalid_input, .invalid_input, 'component cannot appear in both with and without')
			}
		}
	}
}

// QueryCursor iterates matching entities across archetypes and fails closed on any structural world mutation.
// Borrows &World; single owner calls destroy() idempotently under -gc none.
pub struct QueryCursor {
	world          &World = unsafe { nil }
	captured_epoch u64
mut:
	arch_indices []int
	arch_pos     int
	row_pos      int
	initialized  bool
}

// query opens a QueryCursor matching spec at w's current structural_epoch.
pub fn (w &World) query(spec QuerySpec) !QueryCursor {
	_ = w
	spec.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.World.query not implemented in phase 3 interface')
}

// is_valid reports whether q is initialized and matches its world's current structural_epoch.
pub fn (q &QueryCursor) is_valid() bool {
	return q.initialized && q.world != unsafe { nil } && q.world.is_valid()
		&& q.world.structural_epoch() == q.captured_epoch
}

// next advances to the next matching Entity, returning (Entity{}, false) at end or err_query_invalidated if world mutated.
pub fn (mut q QueryCursor) next() !(Entity, bool) {
	_ = q
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.QueryCursor.next not implemented in phase 3 interface')
}

// destroy frees internal matching archetype indices idempotently under -gc none.
pub fn (mut q QueryCursor) destroy() {
	if !q.initialized {
		return
	}
	q.initialized = false
	if q.arch_indices.cap > 0 {
		unsafe { q.arch_indices.free() }
	}
	q = QueryCursor{}
}

// destroy frees all SoA columns, archetype masks, component names, and SlotMap idempotently under -gc none.
pub fn (mut w World) destroy() {
	if !w.initialized {
		return
	}
	w.initialized = false
	for i := 0; i < w.components.len; i++ {
		if w.components[i].name.len > 0 {
			unsafe { w.components[i].name.free() }
		}
	}
	if w.components.cap > 0 {
		unsafe { w.components.free() }
	}
	for i := 0; i < w.archetypes.len; i++ {
		w.archetypes[i].mask.destroy()
		if w.archetypes[i].entities.cap > 0 {
			unsafe { w.archetypes[i].entities.free() }
		}
		for c := 0; c < w.archetypes[i].columns.len; c++ {
			if w.archetypes[i].columns[c].data.cap > 0 {
				unsafe { w.archetypes[i].columns[c].data.free() }
			}
		}
		if w.archetypes[i].columns.cap > 0 {
			unsafe { w.archetypes[i].columns.free() }
		}
	}
	if w.archetypes.cap > 0 {
		unsafe { w.archetypes.free() }
	}
	w.records.destroy()
	w = World{}
}

// SystemFn is a scheduled ECS system callback receiving Context first, then mutable World and caller user_data.
pub type SystemFn = fn (mut ctx bctx.Context, mut w World, user_data voidptr) !

// SystemSpec declares a named system, its explicit component read/write accesses, ordering deps, and callback.
pub struct SystemSpec {
pub:
	name      string
	reads     []ComponentId
	writes    []ComponentId
	after     []string
	run_fn    SystemFn = unsafe { nil }
	user_data voidptr
}

// validate enforces safe name, non-nil run_fn, valid ComponentIds, and no read+write overlap on the same component.
pub fn (s SystemSpec) validate() ! {
	if s.name.len == 0 || s.run_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid system spec')
	}
	for i := 0; i < s.name.len; i++ {
		b := s.name[i]
		if b <= 0x20 || b >= 0x7f {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid character in system name')
		}
	}
	mut seen_wid := u64(0)
	for r in s.reads {
		if !r.is_valid() {
			return errors.new_literal(err_unknown_component, .invalid_input, 'invalid read component id')
		}
		if seen_wid == 0 {
			seen_wid = r.wid
		} else if r.wid != seen_wid {
			return errors.new_literal(err_store_mismatch, .conflict, 'mixed world component ids in system spec')
		}
	}
	for w in s.writes {
		if !w.is_valid() {
			return errors.new_literal(err_unknown_component, .invalid_input, 'invalid write component id')
		}
		if seen_wid == 0 {
			seen_wid = w.wid
		} else if w.wid != seen_wid {
			return errors.new_literal(err_store_mismatch, .conflict, 'mixed world component ids in system spec')
		}
		for r in s.reads {
			if r.id == w.id {
				return errors.new_literal(err_access_conflict, .conflict, 'component cannot be in both reads and writes')
			}
		}
	}
	for dep in s.after {
		if dep.len == 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'empty after dependency name')
		}
		if dep == s.name {
			return errors.new_literal(err_cycle_detected, .conflict, 'self-referential after dependency')
		}
	}
}

// ScheduleConfig configures a bounded ECS system Schedule. Zero value fails closed on validate().
pub struct ScheduleConfig {
pub:
	max_systems     int
	conflict_policy ConflictPolicy
}

// validate checks positive max_systems and non-unset ConflictPolicy.
pub fn (c ScheduleConfig) validate() ! {
	if c.max_systems <= 0 || c.conflict_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid schedule config')
	}
}

struct StoredSystem {
	name      string
	reads     []ComponentId
	writes    []ComponentId
	after     []string
	run_fn    SystemFn = unsafe { nil }
	user_data voidptr
}

// SchedulePlan holds the compiled topological stages of a Schedule.
// Single owner; call destroy() idempotently under -gc none.
pub struct SchedulePlan {
mut:
	stages      [][]string
	initialized bool
}

// is_valid reports whether p is initialized.
pub fn (p &SchedulePlan) is_valid() bool {
	return p.initialized
}

// stage_count returns the number of sequential execution stages.
pub fn (p &SchedulePlan) stage_count() int {
	return p.stages.len
}

// stage_len returns the number of systems in stage index.
pub fn (p &SchedulePlan) stage_len(stage int) !int {
	if !p.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized schedule plan')
	}
	if stage < 0 || stage >= p.stages.len {
		return errors.new_literal(err_invalid_input, .invalid_input, 'stage index out of bounds')
	}
	return p.stages[stage].len
}

// stage_system_at returns a borrowed view of system name at (stage, index).
pub fn (p &SchedulePlan) stage_system_at(stage int, index int) !string {
	if !p.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized schedule plan')
	}
	if stage < 0 || stage >= p.stages.len || index < 0 || index >= p.stages[stage].len {
		return errors.new_literal(err_invalid_input, .invalid_input, 'stage system index out of bounds')
	}
	return p.stages[stage][index]
}

// destroy frees all stage slices idempotently under -gc none.
pub fn (mut p SchedulePlan) destroy() {
	if !p.initialized {
		return
	}
	p.initialized = false
	for i := 0; i < p.stages.len; i++ {
		if p.stages[i].cap > 0 {
			unsafe { p.stages[i].free() }
		}
	}
	if p.stages.cap > 0 {
		unsafe { p.stages.free() }
	}
	p = SchedulePlan{}
}

// RunStats summarizes one Schedule.run execution.
pub struct RunStats {
pub:
	stages_executed  int
	systems_executed int
}

// Schedule compiles and runs systems in deterministic topological, conflict-free stages.
// Single owner; call destroy() idempotently under -gc none.
pub struct Schedule {
mut:
	cfg         ScheduleConfig
	systems     []StoredSystem
	initialized bool
}

// new_schedule creates an empty bounded Schedule from validated ScheduleConfig.
pub fn new_schedule(cfg ScheduleConfig) !Schedule {
	cfg.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.new_schedule not implemented in phase 3 interface')
}

// is_valid reports whether s is initialized.
pub fn (s &Schedule) is_valid() bool {
	return s.initialized
}

// add_system registers a validated SystemSpec (error-atomic on duplicate name or capacity exceeded).
pub fn (mut s Schedule) add_system(spec SystemSpec) ! {
	_ = s
	spec.validate()!
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.add_system not implemented in phase 3 interface')
}

// compile validates dependencies, rejects cycles, separates write conflicts, and returns a SchedulePlan.
pub fn (s &Schedule) compile() !SchedulePlan {
	_ = s
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.Schedule.compile not implemented in phase 3 interface')
}

// run validates all component world bindings, compiles, and executes all stages deterministically against w.
pub fn (s &Schedule) run(mut ctx bctx.Context, mut w World) !RunStats {
	_ = s
	_ = ctx
	_ = w
	return errors.new_literal(err_uninitialized, .unavailable, 'ecs.Schedule.run not implemented in phase 3 interface')
}

// destroy frees all stored systems idempotently under -gc none.
pub fn (mut s Schedule) destroy() {
	if !s.initialized {
		return
	}
	s.initialized = false
	for i := 0; i < s.systems.len; i++ {
		if s.systems[i].name.len > 0 {
			unsafe { s.systems[i].name.free() }
		}
		if s.systems[i].reads.cap > 0 {
			unsafe { s.systems[i].reads.free() }
		}
		if s.systems[i].writes.cap > 0 {
			unsafe { s.systems[i].writes.free() }
		}
		if s.systems[i].after.cap > 0 {
			unsafe { s.systems[i].after.free() }
		}
	}
	if s.systems.cap > 0 {
		unsafe { s.systems.free() }
	}
	s = Schedule{}
}

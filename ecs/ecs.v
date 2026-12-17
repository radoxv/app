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
	if stride > u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'component padded stride exceeds i32')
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

// validate enforces positive ceilings (max_components <= 256), representable archetype storage bytes,
// and non-unset WrapPolicy.
pub fn (c WorldConfig) validate() ! {
	if c.max_entities <= 0 || c.max_components <= 0 || c.max_components > 256
		|| c.max_archetypes <= 0 || c.wrap_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid ecs world config')
	}
	arch_bytes := memory.checked_mul_u64(u64(c.max_archetypes), u64(sizeof(Archetype))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'world archetype capacity byte overflow')
	}
	if arch_bytes > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'world archetype capacity exceeds addressable memory')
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

struct Mask256 {
mut:
	w0 u64
	w1 u64
	w2 u64
	w3 u64
}

fn (mut m Mask256) set(bit int) {
	if bit < 0 || bit >= 256 {
		return
	}
	b := u64(1) << u64(bit & 63)
	match bit >> 6 {
		0 { m.w0 |= b }
		1 { m.w1 |= b }
		2 { m.w2 |= b }
		else { m.w3 |= b }
	}
}

fn (mut m Mask256) clear(bit int) {
	if bit < 0 || bit >= 256 {
		return
	}
	b := ~(u64(1) << u64(bit & 63))
	match bit >> 6 {
		0 { m.w0 &= b }
		1 { m.w1 &= b }
		2 { m.w2 &= b }
		else { m.w3 &= b }
	}
}

fn (m Mask256) equals(o Mask256) bool {
	return m.w0 == o.w0 && m.w1 == o.w1 && m.w2 == o.w2 && m.w3 == o.w3
}

fn (m Mask256) matches(with_m Mask256, without_m Mask256) bool {
	return (m.w0 & with_m.w0) == with_m.w0 && (m.w1 & with_m.w1) == with_m.w1
		&& (m.w2 & with_m.w2) == with_m.w2 && (m.w3 & with_m.w3) == with_m.w3
		&& (m.w0 & without_m.w0) == 0 && (m.w1 & without_m.w1) == 0
		&& (m.w2 & without_m.w2) == 0 && (m.w3 & without_m.w3) == 0
}

struct Archetype {
mut:
	mask      bitset.BitSet
	fast_mask Mask256
	entities  []Entity
	columns   []SoaColumn
}

// World owns generational entities, component registry, and SoA archetype tables.
// Single owner; call destroy() idempotently under -gc none.
pub struct World {
mut:
	cfg         WorldConfig
	records     slots.SlotMap[EntityLoc]
	world_uid   u64
	components  []RegisteredComp
	archetypes  []Archetype
	epoch       u64
	initialized bool
}

// new_world creates an initialized ECS World with bounded SlotMap and archetype capacity.
pub fn new_world(cfg WorldConfig) !World {
	cfg.validate()!
	mut records := slots.new_slot_map[EntityLoc](slots.SlotMapConfig{
		capacity:       cfg.max_entities
		max_generation: max_u32
		wrap_policy:    cfg.wrap_policy
		zero_on_remove: false
	}) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == slots.err_overflow {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'world entity capacity overflow')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid world slot map config')
	}
	mut ok := false
	defer {
		if !ok {
			records.destroy()
		}
	}
	mut mask0 := bitset.new_bit_set(cfg.max_components) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to allocate archetype bitset')
	}
	defer {
		if !ok {
			mask0.destroy()
		}
	}
	mut components := []RegisteredComp{cap: cfg.max_components}
	mut archetypes := []Archetype{cap: cfg.max_archetypes}
	archetypes << Archetype{
		mask:     mask0
		entities: []Entity{}
		columns:  []SoaColumn{}
	}
	ok = true
	return World{
		cfg:         cfg
		records:     records
		world_uid:   records.store_id()
		components:  components
		archetypes:  archetypes
		epoch:       0
		initialized: true
	}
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

fn (w &World) validate_entity(e Entity) !EntityLoc {
	if !w.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized world')
	}
	if !e.is_valid() {
		return errors.new_literal(err_stale_entity, .conflict, 'invalid entity handle')
	}
	loc := w.records.get_checked(e.handle) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == slots.err_store_mismatch {
			return errors.new_literal(err_store_mismatch, .conflict, 'entity belongs to a different world')
		}
		return errors.new_literal(err_stale_entity, .conflict, 'stale or despawned entity')
	}
	return loc
}

fn (w &World) validate_component(comp ComponentId) !RegisteredComp {
	if !w.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized world')
	}
	if !comp.is_valid() {
		return errors.new_literal(err_unknown_component, .invalid_input, 'invalid component id')
	}
	if comp.wid != w.records.store_id() {
		return errors.new_literal(err_store_mismatch, .conflict, 'component id belongs to a different world')
	}
	if int(comp.id) >= w.components.len {
		return errors.new_literal(err_unknown_component, .invalid_input, 'unknown component id')
	}
	return w.components[int(comp.id)]
}

fn (mut w World) swap_remove_from_archetype(arch_idx int, row_idx int) ! {
	mut arch := &w.archetypes[arch_idx]
	last := arch.entities.len - 1
	if row_idx != last {
		moved_ent := arch.entities[last]
		arch.entities[row_idx] = moved_ent
		w.records.replace(moved_ent.handle, EntityLoc{
			archetype_idx: arch_idx
			row_idx:       row_idx
		})!
		for c := 0; c < arch.columns.len; c++ {
			stride := int(arch.columns[c].stride)
			dst_off := row_idx * stride
			src_off := last * stride
			unsafe { vmemcpy(&arch.columns[c].data[dst_off], &arch.columns[c].data[src_off], stride) }
		}
	}
	arch.entities.delete_last()
	for c := 0; c < arch.columns.len; c++ {
		stride := int(arch.columns[c].stride)
		new_len := arch.entities.len * stride
		arch.columns[c].data.trim(new_len)
	}
}

fn (w &World) find_archetype_delta(src_idx int, toggle_comp int, add bool) !int {
	mut want := w.archetypes[src_idx].fast_mask
	if add {
		want.set(toggle_comp)
	} else {
		want.clear(toggle_comp)
	}
	for i := 0; i < w.archetypes.len; i++ {
		if w.archetypes[i].fast_mask.equals(want) {
			return i
		}
	}
	return -1
}

fn (w &World) preflight_archetype_delta(src_idx int, toggle_comp int, add bool) ! {
	existing_idx := w.find_archetype_delta(src_idx, toggle_comp, add)!
	if existing_idx < 0 {
		if w.archetypes.len >= w.cfg.max_archetypes {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'archetype capacity exceeded')
		}
		return
	}
	target_rows := u64(w.archetypes[existing_idx].entities.len) + 1
	for col in w.archetypes[existing_idx].columns {
		needed := memory.checked_mul_u64(target_rows, u64(col.stride)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'component column byte size overflow')
		}
		if needed > u64(max_i32) {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'component column byte size exceeds i32')
		}
	}
}

fn (mut w World) find_or_create_archetype_delta(src_idx int, toggle_comp int, add bool) !int {
	existing_idx := w.find_archetype_delta(src_idx, toggle_comp, add)!
	if existing_idx >= 0 {
		return existing_idx
	}
	if w.archetypes.len >= w.cfg.max_archetypes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'archetype capacity exceeded')
	}
	mut want_bits := [256]bool{}
	mut col_count := 0
	for b := 0; b < w.components.len; b++ {
		want := if b == toggle_comp {
			add
		} else {
			w.archetypes[src_idx].mask.test(b)!
		}
		want_bits[b] = want
		if want {
			col_count++
		}
	}
	w.archetypes << Archetype{
		mask:     bitset.new_bit_set(w.cfg.max_components) or {
			errors.destroy_error(err)
			return errors.new_literal(err_invalid_config, .invalid_input, 'failed to allocate archetype mask')
		}
		entities: []Entity{}
		columns:  []SoaColumn{cap: col_count}
	}
	arch_idx := w.archetypes.len - 1
	for bit_idx := 0; bit_idx < w.components.len; bit_idx++ {
		if want_bits[bit_idx] {
			w.archetypes[arch_idx].mask.set(bit_idx)!
			w.archetypes[arch_idx].fast_mask.set(bit_idx)
			w.archetypes[arch_idx].columns << SoaColumn{
				comp_id: u16(bit_idx)
				stride:  w.components[bit_idx].stride
				data:    []u8{}
			}
		}
	}
	return arch_idx
}

fn (mut w World) append_entity(arch_idx int, ent Entity) {
	mut arch := &w.archetypes[arch_idx]
	if arch.entities.len >= arch.entities.cap {
		next_cap := if arch.entities.cap == 0 { 4 } else { arch.entities.cap * 2 }
		mut next_arr := []Entity{len: arch.entities.len, cap: next_cap}
		if arch.entities.len > 0 {
			unsafe { vmemcpy(next_arr.data, arch.entities.data, arch.entities.len * int(sizeof(Entity))) }
		}
		if arch.entities.cap > 0 {
			unsafe { arch.entities.free() }
		}
		arch.entities = next_arr
	}
	arch.entities << ent
}

fn (mut w World) append_zeroed_slot(arch_idx int, col_idx int, stride int) !int {
	old_len := w.archetypes[arch_idx].columns[col_idx].data.len
	new_len_u64 := memory.checked_add_u64(u64(old_len), u64(stride)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'component column byte size overflow')
	}
	if new_len_u64 > u64(max_i32) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'component column byte size exceeds i32')
	}
	if w.archetypes[arch_idx].columns[col_idx].data.cap < int(new_len_u64) {
		cur_cap := w.archetypes[arch_idx].columns[col_idx].data.cap
		mut next_cap := if cur_cap == 0 { stride * 4 } else { cur_cap * 2 }
		if next_cap < int(new_len_u64) {
			next_cap = int(new_len_u64)
		}
		mut next_buf := []u8{len: old_len, cap: next_cap}
		if old_len > 0 {
			unsafe { vmemcpy(next_buf.data, w.archetypes[arch_idx].columns[col_idx].data.data, old_len) }
		}
		if cur_cap > 0 {
			unsafe { w.archetypes[arch_idx].columns[col_idx].data.free() }
		}
		w.archetypes[arch_idx].columns[col_idx].data = next_buf
	}
	unsafe { w.archetypes[arch_idx].columns[col_idx].data.grow_len(stride) }
	unsafe { vmemset(&w.archetypes[arch_idx].columns[col_idx].data[old_len], 0, stride) }
	return old_len
}

// register_component validates and registers a new component column descriptor (error-atomic).
pub fn (mut w World) register_component(desc ComponentDesc) !ComponentId {
	if !w.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized world')
	}
	desc.validate()!
	if w.components.len >= w.cfg.max_components {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'component capacity exceeded')
	}
	for c in w.components {
		if c.name == desc.name {
			return errors.new_literal(err_duplicate_component, .conflict, 'duplicate component name')
		}
	}
	mut lay := layout.from_size_align(u64(desc.size_bytes), u64(desc.align_bytes))!
	stride := u32(lay.stride_bytes())
	lay.destroy()
	idx := w.components.len
	cid := ComponentId{
		wid:   w.records.store_id()
		id:    u16(idx)
		valid: true
	}
	w.components << RegisteredComp{
		id:     cid
		name:   desc.name.clone()
		size:   desc.size_bytes
		align:  desc.align_bytes
		stride: stride
	}
	return cid
}

// spawn allocates a new generational Entity in the empty archetype and increments structural_epoch.
pub fn (mut w World) spawn() !Entity {
	if !w.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized world')
	}
	if w.records.len() >= w.cfg.max_entities {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'entity capacity exceeded')
	}
	row_idx := w.archetypes[0].entities.len
	h := w.records.insert(EntityLoc{
		archetype_idx: 0
		row_idx:       row_idx
	}) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == slots.err_exhausted {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'entity capacity exceeded')
		}
		return errors.new_literal(err_invalid_input, .invalid_input, 'entity insert failed')
	}
	ent := Entity{
		handle: h
	}
	w.append_entity(0, ent)
	w.epoch++
	return ent
}

// despawn removes e from its archetype using O(1) swap-remove, retires its handle, and increments structural_epoch.
pub fn (mut w World) despawn(e Entity) ! {
	loc := w.validate_entity(e)!
	w.swap_remove_from_archetype(loc.archetype_idx, loc.row_idx)!
	_ := w.records.remove(e.handle)!
	w.epoch++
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
	loc := w.validate_entity(e)!
	rc := w.validate_component(comp)!
	if data.len != int(rc.size) {
		return errors.new_literal(err_size_mismatch, .invalid_input, 'component payload size mismatch')
	}
	mut staged := []u8{len: data.len, cap: data.len}
	unsafe { staged.flags.set(.noslices) }
	defer {
		unsafe { staged.free() }
	}
	if data.len > 0 {
		unsafe { vmemcpy(staged.data, data.data, data.len) }
	}
	has := w.archetypes[loc.archetype_idx].mask.test(int(comp.id))!
	if has {
		mut arch := &w.archetypes[loc.archetype_idx]
		for c := 0; c < arch.columns.len; c++ {
			if arch.columns[c].comp_id == comp.id {
				off := loc.row_idx * int(arch.columns[c].stride)
				unsafe { vmemcpy(&arch.columns[c].data[off], staged.data, staged.len) }
				return
			}
		}
		return errors.new_literal(err_unknown_component, .internal, 'missing column in archetype')
	}
	w.preflight_archetype_delta(loc.archetype_idx, int(comp.id), true)!
	target_idx := w.find_or_create_archetype_delta(loc.archetype_idx, int(comp.id), true)!
	new_row := w.archetypes[target_idx].entities.len
	w.append_entity(target_idx, e)
	for c := 0; c < w.archetypes[target_idx].columns.len; c++ {
		stride := int(w.archetypes[target_idx].columns[c].stride)
		cid := w.archetypes[target_idx].columns[c].comp_id
		dst_off := w.append_zeroed_slot(target_idx, c, stride)!
		if cid == comp.id {
			unsafe { vmemcpy(&w.archetypes[target_idx].columns[c].data[dst_off], staged.data, staged.len) }
		} else {
			for sc in w.archetypes[loc.archetype_idx].columns {
				if sc.comp_id == cid {
					src_off := loc.row_idx * stride
					unsafe {
						vmemcpy(&w.archetypes[target_idx].columns[c].data[dst_off], &sc.data[src_off],
							stride)
					}
					break
				}
			}
		}
	}
	w.records.replace(e.handle, EntityLoc{
		archetype_idx: target_idx
		row_idx:       new_row
	})!
	w.swap_remove_from_archetype(loc.archetype_idx, loc.row_idx)!
	w.epoch++
}

// has_component reports whether live entity e currently holds component comp.
pub fn (w &World) has_component(e Entity, comp ComponentId) bool {
	if !w.initialized || !e.is_valid() || !comp.is_valid()
		|| comp.wid != w.records.store_id() || int(comp.id) >= w.components.len {
		return false
	}
	loc := w.records.get(e.handle) or { return false }
	has := w.archetypes[loc.archetype_idx].mask.test(int(comp.id)) or {
		errors.destroy_error(err)
		return false
	}
	return has
}

// get_component_bytes returns a borrowed read-only byte slice of comp on e, or none if e is stale or lacks comp.
pub fn (w &World) get_component_bytes(e Entity, comp ComponentId) ?[]u8 {
	if !w.initialized || !e.is_valid() || !comp.is_valid()
		|| comp.wid != w.records.store_id() || int(comp.id) >= w.components.len {
		return none
	}
	loc := w.records.get(e.handle) or { return none }
	arch := &w.archetypes[loc.archetype_idx]
	has := arch.mask.test(int(comp.id)) or {
		errors.destroy_error(err)
		return none
	}
	if !has {
		return none
	}
	rc := w.components[int(comp.id)]
	for c := 0; c < arch.columns.len; c++ {
		if arch.columns[c].comp_id == comp.id {
			off := loc.row_idx * int(arch.columns[c].stride)
			return arch.columns[c].data[off..off + int(rc.size)]
		}
	}
	return none
}

// get_component_into copies comp bytes for live entity e into dst (returns false if entity lacks comp; fails on stale/cross-world/small dst).
pub fn (w &World) get_component_into(e Entity, comp ComponentId, mut dst []u8) !bool {
	loc := w.validate_entity(e)!
	rc := w.validate_component(comp)!
	arch := &w.archetypes[loc.archetype_idx]
	has := arch.mask.test(int(comp.id))!
	if !has {
		return false
	}
	if dst.len < int(rc.size) {
		return errors.new_literal(err_size_mismatch, .limit_exceeded, 'destination buffer smaller than component size')
	}
	for c := 0; c < arch.columns.len; c++ {
		if arch.columns[c].comp_id == comp.id {
			off := loc.row_idx * int(arch.columns[c].stride)
			unsafe { vmemcpy(dst.data, &arch.columns[c].data[off], int(rc.size)) }
			return true
		}
	}
	return false
}

// remove_component removes comp from e (migrating archetypes and incrementing structural_epoch), returning false if absent.
pub fn (mut w World) remove_component(e Entity, comp ComponentId) !bool {
	loc := w.validate_entity(e)!
	_ = w.validate_component(comp)!
	has := w.archetypes[loc.archetype_idx].mask.test(int(comp.id))!
	if !has {
		return false
	}
	w.preflight_archetype_delta(loc.archetype_idx, int(comp.id), false)!
	target_idx := w.find_or_create_archetype_delta(loc.archetype_idx, int(comp.id), false)!
	new_row := w.archetypes[target_idx].entities.len
	w.append_entity(target_idx, e)
	for c := 0; c < w.archetypes[target_idx].columns.len; c++ {
		stride := int(w.archetypes[target_idx].columns[c].stride)
		cid := w.archetypes[target_idx].columns[c].comp_id
		dst_off := w.append_zeroed_slot(target_idx, c, stride)!
		for sc in w.archetypes[loc.archetype_idx].columns {
			if sc.comp_id == cid {
				src_off := loc.row_idx * stride
				unsafe {
					vmemcpy(&w.archetypes[target_idx].columns[c].data[dst_off], &sc.data[src_off],
						stride)
				}
				break
			}
		}
	}
	w.records.replace(e.handle, EntityLoc{
		archetype_idx: target_idx
		row_idx:       new_row
	})!
	w.swap_remove_from_archetype(loc.archetype_idx, loc.row_idx)!
	w.epoch++
	return true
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
	if !w.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized world')
	}
	spec.validate()!
	mut with_m := Mask256{}
	mut without_m := Mask256{}
	for c in spec.with_components {
		_ = w.validate_component(c)!
		with_m.set(int(c.id))
	}
	for c in spec.without_components {
		_ = w.validate_component(c)!
		without_m.set(int(c.id))
	}
	mut arch_indices := []int{cap: w.archetypes.len}
	for i := 0; i < w.archetypes.len; i++ {
		if w.archetypes[i].entities.len == 0 {
			continue
		}
		if w.archetypes[i].fast_mask.matches(with_m, without_m) {
			arch_indices << i
		}
	}
	return QueryCursor{
		world:          unsafe { w }
		captured_epoch: w.epoch
		arch_indices:   arch_indices
		arch_pos:       0
		row_pos:        0
		initialized:    true
	}
}

// is_valid reports whether q is initialized and matches its world's current structural_epoch.
pub fn (q &QueryCursor) is_valid() bool {
	return q.initialized && q.world != unsafe { nil } && q.world.is_valid()
		&& q.world.structural_epoch() == q.captured_epoch
}

// next advances to the next matching Entity, returning (Entity{}, false) at end or err_query_invalidated if world mutated.
pub fn (mut q QueryCursor) next() !(Entity, bool) {
	if !q.initialized || q.world == unsafe { nil } || !q.world.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized query cursor')
	}
	if q.world.structural_epoch() != q.captured_epoch {
		return errors.new_literal(err_query_invalidated, .conflict, 'query invalidated by structural world mutation')
	}
	for q.arch_pos < q.arch_indices.len {
		aidx := q.arch_indices[q.arch_pos]
		arch := &q.world.archetypes[aidx]
		if q.row_pos < arch.entities.len {
			ent := arch.entities[q.row_pos]
			q.row_pos++
			return ent, true
		}
		q.arch_pos++
		q.row_pos = 0
	}
	return Entity{}, false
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

fn systems_conflict(a &StoredSystem, b &StoredSystem) bool {
	for wa in a.writes {
		for wb in b.writes {
			if wa.wid == wb.wid && wa.id == wb.id {
				return true
			}
		}
		for rb in b.reads {
			if wa.wid == rb.wid && wa.id == rb.id {
				return true
			}
		}
	}
	for wb in b.writes {
		for ra in a.reads {
			if wb.wid == ra.wid && wb.id == ra.id {
				return true
			}
		}
	}
	return false
}

// new_schedule creates an empty bounded Schedule from validated ScheduleConfig.
pub fn new_schedule(cfg ScheduleConfig) !Schedule {
	cfg.validate()!
	systems := []StoredSystem{cap: cfg.max_systems}
	return Schedule{
		cfg:         cfg
		systems:     systems
		initialized: true
	}
}

// is_valid reports whether s is initialized.
pub fn (s &Schedule) is_valid() bool {
	return s.initialized
}

// add_system registers a validated SystemSpec (error-atomic on duplicate name or capacity exceeded).
pub fn (mut s Schedule) add_system(spec SystemSpec) ! {
	if !s.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized schedule')
	}
	spec.validate()!
	if s.systems.len >= s.cfg.max_systems {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'schedule system capacity exceeded')
	}
	for sys in s.systems {
		if sys.name == spec.name {
			return errors.new_literal(err_duplicate_component, .conflict, 'duplicate system name')
		}
	}
	mut reads := []ComponentId{len: spec.reads.len, cap: spec.reads.len}
	for i := 0; i < spec.reads.len; i++ {
		reads[i] = spec.reads[i]
	}
	mut writes := []ComponentId{len: spec.writes.len, cap: spec.writes.len}
	for i := 0; i < spec.writes.len; i++ {
		writes[i] = spec.writes[i]
	}
	mut after := []string{len: spec.after.len, cap: spec.after.len}
	for i := 0; i < spec.after.len; i++ {
		a_name := spec.after[i]
		after[i] = if a_name == '' { '' } else { a_name.clone() }
	}
	s.systems << StoredSystem{
		name:      spec.name.clone()
		reads:     reads
		writes:    writes
		after:     after
		run_fn:    spec.run_fn
		user_data: spec.user_data
	}
}

// compile validates dependencies, rejects cycles, separates write conflicts, and returns a SchedulePlan.
pub fn (s &Schedule) compile() !SchedulePlan {
	if !s.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized schedule')
	}
	n := s.systems.len
	if n == 0 {
		return SchedulePlan{
			stages:      [][]string{}
			initialized: true
		}
	}
	mut succs := [][]int{len: n, cap: n}
	for i := 0; i < n; i++ {
		unsafe { succs[i].flags.set(.noslices) }
	}
	mut indeg := []int{len: n, cap: n}
	mut done := []bool{len: n, cap: n}
	mut level := []int{cap: n}
	mut topo := []int{cap: n}
	mut stages := [][]string{cap: n}
	mut ok := false
	defer {
		for i := 0; i < succs.len; i++ {
			if succs[i].cap > 0 {
				unsafe { succs[i].free() }
			}
		}
		succs.clear()
		unsafe {
			succs.free()
			indeg.free()
			done.free()
			level.free()
			topo.free()
		}
		if !ok {
			for i := 0; i < stages.len; i++ {
				if stages[i].cap > 0 {
					unsafe { stages[i].free() }
				}
			}
			stages.clear()
			unsafe { stages.free() }
		}
	}
	for i := 0; i < n; i++ {
		for dep_name in s.systems[i].after {
			mut dep_idx := -1
			for j := 0; j < n; j++ {
				if s.systems[j].name == dep_name {
					dep_idx = j
					break
				}
			}
			if dep_idx < 0 {
				return errors.new_literal(err_not_found, .not_found, 'after dependency system not found')
			}
			mut already := false
			for existing in succs[dep_idx] {
				if existing == i {
					already = true
					break
				}
			}
			if !already {
				succs[dep_idx] << i
				indeg[i]++
			}
		}
	}
	mut visited := 0
	for {
		level.clear()
		for i := 0; i < n; i++ {
			if !done[i] && indeg[i] == 0 {
				level << i
			}
		}
		if level.len == 0 {
			break
		}
		for u in level {
			done[u] = true
			topo << u
			visited++
			for v in succs[u] {
				indeg[v]--
			}
		}
		if s.cfg.conflict_policy == .reject_undeclared_conflict {
			mut stage_names := []string{cap: level.len}
			for u in level {
				sname := s.systems[u].name
				stage_names << if sname == '' { '' } else { sname.clone() }
			}
			stages << stage_names
		} else {
			mut cur_indices := []int{cap: level.len}
			mut cur_names := []string{cap: level.len}
			for u in level {
				mut has_conflict := false
				for prev in cur_indices {
					if systems_conflict(&s.systems[prev], &s.systems[u]) {
						has_conflict = true
						break
					}
				}
				if has_conflict {
					stages << cur_names
					cur_indices.clear()
					cur_names = []string{cap: level.len}
				}
				cur_indices << u
				sname := s.systems[u].name
				cur_names << if sname == '' { '' } else { sname.clone() }
			}
			if cur_names.len > 0 {
				stages << cur_names
			} else if cur_names.cap > 0 {
				unsafe { (&array(&cur_names)).free() }
			}
			unsafe { cur_indices.free() }
		}
	}
	if visited < n {
		return errors.new_literal(err_cycle_detected, .conflict, 'dependency cycle detected in schedule')
	}
	if s.cfg.conflict_policy == .reject_undeclared_conflict {
		wpr := 1 + (n - 1) / 64
		words_u64 := memory.checked_mul_u64(u64(n), u64(wpr)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'schedule reachability bitset overflow')
		}
		bytes_u64 := memory.checked_mul_u64(words_u64, u64(sizeof(u64))) or {
			errors.destroy_error(err)
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'schedule reachability bitset byte overflow')
		}
		if words_u64 > u64(max_i32) || bytes_u64 > u64(max_i32) {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'schedule reachability bitset exceeds i32')
		}
		mut reach := []u64{len: int(words_u64), cap: int(words_u64)}
		defer {
			unsafe { reach.free() }
		}
		for ti := n - 1; ti >= 0; ti-- {
			u := topo[ti]
			u_base := u * wpr
			for v in succs[u] {
				reach[u_base + (v >> 6)] |= u64(1) << u64(v & 63)
				v_base := v * wpr
				for k := 0; k < wpr; k++ {
					reach[u_base + k] |= reach[v_base + k]
				}
			}
		}
		for i := 0; i < n; i++ {
			i_base := i * wpr
			for j := i + 1; j < n; j++ {
				i_to_j := (reach[i_base + (j >> 6)] & (u64(1) << u64(j & 63))) != 0
				j_to_i := (reach[j * wpr + (i >> 6)] & (u64(1) << u64(i & 63))) != 0
				if !i_to_j && !j_to_i && systems_conflict(&s.systems[i], &s.systems[j]) {
					return errors.new_literal(err_access_conflict, .conflict, 'undeclared component access conflict in schedule')
				}
			}
		}
	}
	ok = true
	return SchedulePlan{
		stages:      stages
		initialized: true
	}
}

// run validates all component world bindings, compiles, and executes all stages deterministically against w.
pub fn (s &Schedule) run(mut ctx bctx.Context, mut w World) !RunStats {
	if !s.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized schedule')
	}
	if !ctx.is_initialized() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'uninitialized context')
	}
	if !w.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized world')
	}
	for sys in s.systems {
		for r in sys.reads {
			_ = w.validate_component(r)!
		}
		for wr in sys.writes {
			_ = w.validate_component(wr)!
		}
	}
	mut plan := s.compile()!
	defer {
		plan.destroy()
	}
	mut sys_executed := 0
	for st_idx := 0; st_idx < plan.stages.len; st_idx++ {
		for i := 0; i < plan.stages[st_idx].len; i++ {
			ctx.check() or {
				errors.destroy_error(err)
				return errors.new_literal(err_canceled, .canceled, 'schedule run canceled')
			}
			sys_name := plan.stages[st_idx][i]
			for sys in s.systems {
				if sys.name == sys_name {
					sys.run_fn(mut ctx, mut w, sys.user_data)!
					sys_executed++
					break
				}
			}
		}
	}
	return RunStats{
		stages_executed:  plan.stages.len
		systems_executed: sys_executed
	}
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

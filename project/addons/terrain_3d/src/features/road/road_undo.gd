# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Undo/redo integration for the road feature.
#
# Roads live outside the scene tree, so Godot's automatic undo does not cover
# them. This class registers explicit undo actions on the editor's
# EditorUndoRedoManager, mirroring how Terrain3DEditor stores its own snapshots.
#
# A single action captures:
#   * the affected region maps (height + control), rect by rect
#   * the road set structure, as a deep copy
@tool
class_name Terrain3DRoadUndo
extends RefCounted

var _plugin: EditorPlugin


func _init(p_plugin: EditorPlugin) -> void:
	_plugin = p_plugin


## Captures the state of every region a road set touches.
##
## Both sources are needed. A road's baseline records the regions it captured before its
## first apply, but a road that was widened or moved since then now covers regions that
## were never captured. Snapshotting only the baseline leaves those regions unrestored on
## undo, so the road texture survives an undo that was supposed to remove it.
static func capture_regions(p_terrain: Terrain3D, p_set: Terrain3DRoadSet) -> Dictionary:
	var snapshot: Dictionary = {}
	if p_terrain == null or p_terrain.data == null or p_set == null:
		return snapshot

	var locations: Dictionary = {}
	for road: Terrain3DRoad in p_set.roads:
		if road == null:
			continue
		for loc: Variant in road.baseline:
			locations[loc] = true
		# Regions the road currently covers, which may exceed its captured baseline.
		for loc: Vector2i in _regions_covered_by(p_terrain, road):
			locations[loc] = true

	for loc: Variant in locations:
		var region: Terrain3DRegion = p_terrain.data.get_region(loc)
		if region == null:
			continue
		var height_map: Image = region.get_height_map()
		var control_map: Image = region.get_control_map()
		if height_map == null or control_map == null:
			continue
		snapshot[loc] = {
			"height": height_map.duplicate(),
			"control": control_map.duplicate(),
		}
	return snapshot


## Region locations the road's footprint currently overlaps.
static func _regions_covered_by(p_terrain: Terrain3D, p_road: Terrain3DRoad) -> Array[Vector2i]:
	var out: Array[Vector2i] = []
	if p_road.get_point_count() < 2:
		return out
	var prof: Terrain3DRoadProfile = p_road.get_profile()
	var padding: float = prof.get_outer_half_width()
	var first: Vector3 = p_road.points[0].position
	var box: AABB = AABB(first, Vector3.ZERO)
	for point: Terrain3DRoadPoint in p_road.points:
		if point != null:
			box = box.expand(point.position)
	box = box.grow(padding)

	var seen: Dictionary = {}
	var steps: int = 16
	for x: int in steps + 1:
		for z: int in steps + 1:
			var p: Vector3 = Vector3(
				lerpf(box.position.x, box.end.x, float(x) / float(steps)),
				0.0,
				lerpf(box.position.z, box.end.z, float(z) / float(steps)))
			var loc: Vector2i = p_terrain.data.get_region_location(p)
			if seen.has(loc):
				continue
			seen[loc] = true
			if p_terrain.data.has_region(loc):
				out.push_back(loc)
	return out


## Writes a captured region snapshot back into the terrain.
static func apply_regions(p_terrain: Terrain3D, p_snapshot: Dictionary) -> void:
	if p_terrain == null or p_terrain.data == null:
		return
	var touched: Dictionary = {}
	for loc: Variant in p_snapshot:
		var region: Terrain3DRegion = p_terrain.data.get_region(loc)
		if region == null:
			continue
		var entry: Dictionary = p_snapshot[loc]
		region.set_height_map(entry["height"].duplicate())
		region.set_control_map(entry["control"].duplicate())
		region.calc_height_range()
		region.set_modified(true)
		region.set_edited(true)
		touched[loc] = region

	if touched.is_empty():
		return
	p_terrain.data.update_maps(Terrain3DRegion.TYPE_HEIGHT, false, false)
	p_terrain.data.update_maps(Terrain3DRegion.TYPE_CONTROL, false, false)
	p_terrain.data.calc_height_range()
	for loc: Variant in touched:
		var region: Terrain3DRegion = touched[loc]
		if region != null:
			region.set_edited(false)
	if p_terrain.collision and p_terrain.collision.is_dynamic_mode():
		p_terrain.collision.update()


## Registers one undo action that restores both the road structure and the
## terrain pixels. p_before/p_after are produced by capture_state().
func push_action(p_terrain: Terrain3D, p_manager: Terrain3DRoadManager,
		p_before: Dictionary, p_after: Dictionary, p_action_name: String) -> void:
	if _plugin == null:
		return

	var ur: EditorUndoRedoManager = _plugin.get_undo_redo()
	ur.create_action(p_action_name, UndoRedo.MERGE_DISABLE, p_terrain)
	ur.add_undo_method(self, &"_restore_state", p_terrain, p_manager, p_before)
	ur.add_do_method(self, &"_restore_state", p_terrain, p_manager, p_after)
	ur.commit_action(false)


## Full snapshot: terrain pixels plus a deep copy of the road set.
static func capture_state(p_terrain: Terrain3D, p_manager: Terrain3DRoadManager) -> Dictionary:
	if p_manager == null or p_manager.road_set == null:
		return {}
	return {
		"regions": capture_regions(p_terrain, p_manager.road_set),
		"roads": p_manager.road_set.roads.duplicate(true),
		"selected_road": p_manager.selected_road,
		"selected_point": p_manager.selected_point,
	}


func _restore_state(p_terrain: Terrain3D, p_manager: Terrain3DRoadManager, p_state: Dictionary) -> void:
	if p_manager == null or p_state.is_empty():
		return

	var serialized: Array = p_state.get("roads", [])
	if p_manager.road_set != null:
		p_manager.road_set.roads.clear()
		for road: Variant in serialized:
			if road is Terrain3DRoad:
				p_manager.road_set.roads.push_back(road)

	p_manager.selected_road = p_state.get("selected_road", -1)
	p_manager.selected_point = p_state.get("selected_point", -1)

	apply_regions(p_terrain, p_state.get("regions", {}))
	p_manager.refresh_from_undo()
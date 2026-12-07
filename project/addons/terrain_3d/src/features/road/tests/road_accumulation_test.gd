# Detects accumulation across repeated apply/rebuild/delete cycles.
#
# A single apply+delete can pass while fifty cycles leave residue, because anything
# written outside the captured baseline rect is never restored and keeps compounding.
# This test runs many cycles and reports residue after each, so a leak is caught early.
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_accumulation_test.gd
extends SceneTree

const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")
const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")
const Rebuild: Script = preload("res://addons/terrain_3d/src/features/road/road_rebuild.gd")

const SIZE: int = 256
const ROAD_TEXTURE_ID: int = 3
const CYCLES: int = 12

var failures: int = 0
var terrain: Terrain3D


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== road accumulation test (%d cycles) ===" % CYCLES)
	await process_frame
	await process_frame
	_build_terrain()

	_test_repeated_apply_rebuild()
	_test_repeated_apply_delete()

	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(0 if failures == 0 else 1)


func _build_terrain() -> void:
	terrain = Terrain3D.new()
	terrain.region_size = Terrain3D.SIZE_256
	terrain.vertex_spacing = 1.0
	root.add_child(terrain)

	var region: Terrain3DRegion = Terrain3DRegion.new()
	region.set_region_size(SIZE)
	region.set_vertex_spacing(1.0)
	var height_map: Image = Image.create_empty(SIZE, SIZE, false, Image.FORMAT_RF)
	height_map.fill(Color(0, 0, 0, 1))
	region.set_height_map(height_map)
	var control_map: Image = Image.create_empty(SIZE, SIZE, false, Image.FORMAT_RF)
	control_map.fill(Color(0, 0, 0, 1))
	region.set_control_map(control_map)
	region.set_location(Vector2i(0, 0))
	terrain.data.add_region(region, true)


func _reset_terrain() -> void:
	var region: Terrain3DRegion = terrain.data.get_region(Vector2i(0, 0))
	var height_map: Image = Image.create_empty(SIZE, SIZE, false, Image.FORMAT_RF)
	height_map.fill(Color(0, 0, 0, 1))
	region.set_height_map(height_map)
	var control_map: Image = Image.create_empty(SIZE, SIZE, false, Image.FORMAT_RF)
	control_map.fill(Color(0, 0, 0, 1))
	region.set_control_map(control_map)
	terrain.data.update_maps(Terrain3DRegion.TYPE_MAX, true, false)


func _make_road() -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	road.profile = RoadProfile.new()
	road.profile.width = 10.0
	road.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road.profile.height_offset = 0.0
	road.profile.road_texture_id = ROAD_TEXTURE_ID
	# A curve, because caps and falloff are largest at the ends of a bent road.
	road.points.push_back(Terrain3DRoad.make_point(Vector3(50, 3, 50)))
	road.points.push_back(Terrain3DRoad.make_point(Vector3(90, 3, 90)))
	road.points.push_back(Terrain3DRoad.make_point(Vector3(130, 3, 70)))
	road.points.push_back(Terrain3DRoad.make_point(Vector3(170, 3, 110)))
	return road


func _count_texture_pixels() -> int:
	var n: int = 0
	for z: int in SIZE:
		for x: int in SIZE:
			var info: Vector3 = terrain.data.get_texture_id(Vector3(float(x) + 0.5, 0.0, float(z) + 0.5))
			if info.is_finite() and (int(info.x) == ROAD_TEXTURE_ID or int(info.y) == ROAD_TEXTURE_ID):
				n += 1
	return n


func _count_height_pixels() -> int:
	var n: int = 0
	for z: int in SIZE:
		for x: int in SIZE:
			var h: float = terrain.data.get_height(Vector3(float(x) + 0.5, 0.0, float(z) + 0.5))
			if absf(h) > 0.5:
				n += 1
	return n


## Applying the same road repeatedly must not leave extra texture or raise terrain.
func _test_repeated_apply_rebuild() -> void:
	print("[repeated apply + rebuild]")
	_reset_terrain()

	var road: Terrain3DRoad = _make_road()
	var set: Terrain3DRoadSet = RoadSet.new()
	set.add_road(road)
	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)

	# First application.
	rebuild.rebuild_all(set)
	var baseline_pixels: int = _count_texture_pixels()
	var baseline_height: int = _count_height_pixels()
	print("  after first apply: %d texture px, %d raised px" % [baseline_pixels, baseline_height])

	var worst_texture: int = baseline_pixels
	var worst_height: int = baseline_height
	for i: int in CYCLES:
		# Move the road slightly, as dragging a control point does, then rebuild.
		var shift: float = 1.0 if i % 2 == 0 else -1.0
		road.points[0].position = Vector3(50.0 + shift, 3.0, 50.0)
		rebuild.rebuild_all(set)
		worst_texture = maxi(worst_texture, _count_texture_pixels())
		worst_height = maxi(worst_height, _count_height_pixels())

	print("  worst after cycles: %d texture px, %d raised px" % [worst_texture, worst_height])
	# A 1 m wiggle cannot legitimately add more than a few percent of area.
	check(worst_texture <= int(float(baseline_pixels) * 1.15),
		"texture area does not grow across rebuilds (%d -> %d)" % [baseline_pixels, worst_texture])
	check(worst_height <= int(float(baseline_height) * 1.15),
		"raised area does not grow across rebuilds (%d -> %d)" % [baseline_height, worst_height])

	# Deleting after all those cycles must still restore the terrain.
	rebuild.rebuild_all(RoadSet.new(), [road])
	var residual_texture: int = _count_texture_pixels()
	var residual_height: int = _count_height_pixels()
	print("  after delete: %d texture px, %d raised px" % [residual_texture, residual_height])
	check(residual_texture == 0, "no texture after delete following cycles (%d)" % residual_texture)
	check(residual_height == 0, "no raised terrain after delete following cycles (%d)" % residual_height)


## Apply, rebuild, delete - many times over - must always return to a clean slate.
func _test_repeated_apply_delete() -> void:
	print("[repeated apply + delete]")
	_reset_terrain()

	var worst: int = 0
	for cycle: int in CYCLES:
		var road: Terrain3DRoad = _make_road()
		# Nudge each cycle so any residue would fall in slightly different places.
		var jitter: float = float(cycle) * 0.7
		for p: int in road.get_point_count():
			road.points[p].position = road.points[p].position + Vector3(jitter, 0.0, jitter * 0.5)

		var set: Terrain3DRoadSet = RoadSet.new()
		set.add_road(road)
		var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
		rebuild.rebuild_all(set)

		# Delete.
		rebuild.rebuild_all(RoadSet.new(), [road])

		var residual: int = _count_texture_pixels()
		worst = maxi(worst, residual)
		if residual > 0:
			print("  cycle %d: %d px residual" % [cycle, residual])

	check(worst == 0, "no residue across %d apply/delete cycles (worst %d px)" % [CYCLES, worst])
# Verifies that deleting a road clears the baked road texture from the terrain.
#
# Earlier delete tests only checked the resource files disappeared. The terrain
# pixels are a separate concern: a partial baseline restore leaves road texture on
# the ground with no path left to control it, which is the bug this covers.
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_scrub_test.gd
extends SceneTree

const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")
const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")
const Rebuild: Script = preload("res://addons/terrain_3d/src/features/road/road_rebuild.gd")

const SIZE: int = 256
const ROAD_TEXTURE_ID: int = 3

var failures: int = 0
var terrain: Terrain3D


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== road texture scrub on delete ===")
	await process_frame
	await process_frame
	_build_terrain()

	_test_delete_clears_texture()
	_test_missing_baseline_still_clears()
	_test_neighbour_with_other_texture_survives()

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


func _make_road(p_from: Vector3, p_to: Vector3, p_texture: int = ROAD_TEXTURE_ID) -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	road.profile = RoadProfile.new()
	road.profile.width = 10.0
	road.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road.profile.height_offset = 0.0
	road.profile.road_texture_id = p_texture
	road.points.push_back(Terrain3DRoad.make_point(p_from))
	road.points.push_back(Terrain3DRoad.make_point(p_to))
	return road


## Number of pixels inside the road footprint still carrying its texture.
func _count_residual(p_from: Vector3, p_to: Vector3, p_texture: int, p_radius: float = 20.0) -> int:
	var count: int = 0
	var min_x: int = int(floor(minf(p_from.x, p_to.x) - p_radius))
	var max_x: int = int(ceil(maxf(p_from.x, p_to.x) + p_radius))
	var min_z: int = int(floor(minf(p_from.z, p_to.z) - p_radius))
	var max_z: int = int(ceil(maxf(p_from.z, p_to.z) + p_radius))
	for z: int in range(maxi(min_z, 0), mini(max_z, SIZE)):
		for x: int in range(maxi(min_x, 0), mini(max_x, SIZE)):
			var world: Vector3 = Vector3(float(x) + 0.5, 0.0, float(z) + 0.5)
			var info: Vector3 = terrain.data.get_texture_id(world)
			if not info.is_finite():
				continue
			if int(info.x) == p_texture or int(info.y) == p_texture:
				count += 1
	return count


func _test_delete_clears_texture() -> void:
	print("[delete clears texture]")
	var from: Vector3 = Vector3(40, 0, 40)
	var to: Vector3 = Vector3(120, 0, 90)
	var road: Terrain3DRoad = _make_road(from, to)

	var writer: Terrain3DRoadWriter = Writer.new(terrain)
	writer.apply_road(road)
	var painted: int = _count_residual(from, to, ROAD_TEXTURE_ID)
	check(painted > 100, "road texture painted (%d pixels)" % painted)
	check(not road.baseline.is_empty(), "baseline captured")

	var set: Terrain3DRoadSet = RoadSet.new()
	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
	rebuild.rebuild_all(set, [road])

	var residual: int = _count_residual(from, to, ROAD_TEXTURE_ID)
	check(residual == 0, "no road texture left after delete (%d pixels)" % residual)

	var h: float = terrain.data.get_height(Vector3(80, 0, 65))
	check(absf(h) < 0.1, "height restored after delete (%.3f)" % h)


func _test_missing_baseline_still_clears() -> void:
	print("[delete works without a baseline]")
	# Simulates a road saved by an older build, or one whose baseline was lost.
	var from: Vector3 = Vector3(150, 0, 40)
	var to: Vector3 = Vector3(220, 0, 100)
	var road: Terrain3DRoad = _make_road(from, to)

	var writer: Terrain3DRoadWriter = Writer.new(terrain)
	writer.apply_road(road)
	var painted: int = _count_residual(from, to, ROAD_TEXTURE_ID)
	check(painted > 100, "road texture painted (%d pixels)" % painted)

	# Drop the baseline on purpose.
	road.baseline = {}

	var set: Terrain3DRoadSet = RoadSet.new()
	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
	rebuild.rebuild_all(set, [road])

	var residual: int = _count_residual(from, to, ROAD_TEXTURE_ID)
	check(residual == 0,
		"texture cleared even with no baseline (%d pixels left)" % residual)


func _test_neighbour_with_other_texture_survives() -> void:
	print("[neighbour preserved]")
	# A road painted with a different texture must not be scrubbed by its neighbour.
	var other_texture: int = 5
	# Keep the two roads far enough apart that their check windows do not overlap.
	# With a 10 m road and a 20 m probe radius, a 40 m gap is required.
	var a_from: Vector3 = Vector3(40, 0, 130)
	var a_to: Vector3 = Vector3(120, 0, 130)
	var b_from: Vector3 = Vector3(40, 0, 190)
	var b_to: Vector3 = Vector3(120, 0, 190)

	var road_a: Terrain3DRoad = _make_road(a_from, a_to, ROAD_TEXTURE_ID)
	var road_b: Terrain3DRoad = _make_road(b_from, b_to, other_texture)

	var set: Terrain3DRoadSet = RoadSet.new()
	set.add_road(road_a)
	set.add_road(road_b)

	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
	rebuild.rebuild_all(set)

	check(_count_residual(a_from, a_to, ROAD_TEXTURE_ID) > 100, "road A painted")
	check(_count_residual(b_from, b_to, other_texture) > 100, "road B painted")

	# Delete only road A.
	set.remove_road(0)
	rebuild.rebuild_all(set, [road_a])

	check(_count_residual(a_from, a_to, ROAD_TEXTURE_ID) == 0,
		"road A cleared (%d pixels)" % _count_residual(a_from, a_to, ROAD_TEXTURE_ID))
	check(_count_residual(b_from, b_to, other_texture) > 100,
		"road B untouched (%d pixels)" % _count_residual(b_from, b_to, other_texture))
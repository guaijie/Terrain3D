# End-to-end test: builds a Terrain3D with a real region, applies a road, and
# verifies the height/control maps actually changed in the expected way.
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_integration_test.gd
extends SceneTree

const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")
const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")
const Rebuild: Script = preload("res://addons/terrain_3d/src/features/road/road_rebuild.gd")

var failures: int = 0
var terrain: Terrain3D


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== Terrain3D Road integration test ===")
	# Terrain3D initializes its data/collision objects in NOTIFICATION_* hooks,
	# which do not run until the node is inside a live tree. Defer the actual
	# work to the first idle frame.
	await process_frame
	await process_frame
	_build_scene()
	if terrain == null or terrain.data == null:
		print("FATAL: could not build terrain")
		quit(1)
		return

	_test_height_write()
	_test_control_write()
	_test_baseline_and_rebuild()
	_test_two_roads_and_delete_middle()

	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(0 if failures == 0 else 1)


func _build_scene() -> void:
	terrain = Terrain3D.new()
	terrain.name = "Terrain"
	terrain.region_size = Terrain3D.SIZE_256
	terrain.vertex_spacing = 1.0
	root.add_child(terrain)

	# A flat 256x256 region at origin, height 0.
	var region: Terrain3DRegion = Terrain3DRegion.new()
	region.set_region_size(256)
	region.set_vertex_spacing(1.0)
	var height_map: Image = Image.create_empty(256, 256, false, Image.FORMAT_RF)
	height_map.fill(Color(0, 0, 0, 1))
	region.set_height_map(height_map)
	var control_map: Image = Image.create_empty(256, 256, false, Image.FORMAT_RF)
	control_map.fill(Color(0, 0, 0, 1))
	region.set_control_map(control_map)
	region.set_location(Vector2i(0, 0))
	terrain.data.add_region(region, true)


func _make_road(p_points: Array, p_width: float = 8.0) -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	road.profile = RoadProfile.new()
	road.profile.width = p_width
	road.profile.edge_falloff = 2.0
	road.profile.edge_margin = 0.5
	for p: Vector3 in p_points:
		var point: Terrain3DRoadPoint = Terrain3DRoadPoint.new()
		point.position = p
		road.points.push_back(point)
	return road


func _height_at(p_x: float, p_z: float) -> float:
	return terrain.data.get_height(Vector3(p_x, 0, p_z))


func _test_height_write() -> void:
	print("[height write]")
	# A straight road along +Z at x=100, raising the terrain to 5m.
	terrain.data.set_height(Vector3(100, 0, 20), 0.0)

	var road: Terrain3DRoad = _make_road([Vector3(100, 5, 20), Vector3(100, 5, 120)])
	road.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road.profile.height_offset = 0.0

	var writer: Terrain3DRoadWriter = Writer.new(terrain)
	var written: int = writer.apply_road(road)
	check(written > 0, "road wrote pixels (%d)" % written)

	# Centerline should now be at the curve height.
	var center: float = _height_at(100, 70)
	check(absf(center - 5.0) < 0.5, "centerline height is ~5m (got %.2f)" % center)

	# Outside the falloff the terrain must be untouched. Stay clear of the road's
# own Z extents so the probe is genuinely beyond the footprint.
	var outside: float = _height_at(100 + 30, 70)
	check(absf(outside) < 0.01, "far outside the road is untouched (got %.3f)" % outside)

	# Seam sanity: the two ends of the road must both reach the curve height.
	var near_a: float = _height_at(100, 21)
	var near_b: float = _height_at(100, 119)
	check(absf(near_a - 5.0) < 0.6, "start end reaches road height (got %.2f)" % near_a)
	check(absf(near_b - 5.0) < 0.6, "far end reaches road height (got %.2f)" % near_b)


func _test_control_write() -> void:
	print("[control write]")
	var road: Terrain3DRoad = _make_road([Vector3(20, 0, 20), Vector3(20, 0, 120)])
	road.profile.road_texture_id = 3
	road.profile.align_uv = true

	var writer: Terrain3DRoadWriter = Writer.new(terrain)
	writer.apply_road(road)

	var info: Vector3 = terrain.data.get_texture_id(Vector3(20, 0, 70))
	check(int(info.x) == 3, "road surface base texture id is 3 (got %d)" % int(info.x))
	check(is_equal_approx(info.z, 0.0), "road surface blend is 0 (got %.2f)" % info.z)

	# A straight +Z road must be rotated to a consistent bucket everywhere.
	var uv_a: float = terrain.data.get_control_angle(Vector3(20, 0, 40))
	var uv_b: float = terrain.data.get_control_angle(Vector3(20, 0, 100))
	check(is_equal_approx(uv_a, uv_b), "UV rotation is constant along a straight road (%.1f vs %.1f)" % [uv_a, uv_b])


func _test_baseline_and_rebuild() -> void:
	print("[baseline and rebuild]")
	var road: Terrain3DRoad = _make_road([Vector3(180, 8, 20), Vector3(180, 8, 120)])
	road.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road.profile.height_offset = 0.0

	var set: Terrain3DRoadSet = RoadSet.new()
	set.add_road(road)

	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
	rebuild.rebuild_all(set)
	check(not road.baseline.is_empty(), "baseline was captured on first apply")

	var raised: float = _height_at(180, 70)
	check(absf(raised - 8.0) < 0.5, "road applied at 8m (got %.2f)" % raised)

	# Move the curve and rebuild: the old pixels must be restored first, so a
	# rebuild over bare terrain must not accumulate.
	road.points[0].position = Vector3(180, 2, 20)
	road.points[1].position = Vector3(180, 2, 120)
	rebuild.rebuild_all(set)
	var lowered: float = _height_at(180, 70)
	check(absf(lowered - 2.0) < 0.5, "rebuild replaced the old height (got %.2f)" % lowered)


func _test_two_roads_and_delete_middle() -> void:
	print("[two overlapping roads]")
	terrain.data.set_height(Vector3(230, 0, 60), 0.0)

	var road_a: Terrain3DRoad = _make_road([Vector3(200, 3, 60), Vector3(255, 3, 60)], 10.0)
	road_a.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road_a.profile.height_offset = 0.0

	var road_b: Terrain3DRoad = _make_road([Vector3(200, 7, 60), Vector3(255, 7, 60)], 10.0)
	road_b.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road_b.profile.height_offset = 0.0

	var set: Terrain3DRoadSet = RoadSet.new()
	set.add_road(road_a)
	set.add_road(road_b)

	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
	rebuild.rebuild_all(set)
	var stacked: float = _height_at(230, 60)
	check(absf(stacked - 7.0) < 0.5, "later road wins in an overlap (got %.2f)" % stacked)

	# Removing the second road and rebuilding must leave the first road intact.
	set.remove_road(1)
	rebuild.rebuild_all(set)
	var survivor: float = _height_at(230, 60)
	check(absf(survivor - 3.0) < 0.5, "removing the last road reveals the first (got %.2f)" % survivor)

	# Removing the last remaining road must restore the terrain to the state that
# existed before ANY road was applied. remove_road() hands the road back so its
# baseline can be unwound by rebuild_all().
	var dropped: Terrain3DRoad = set.remove_road(0)
	rebuild.rebuild_all(set, [dropped] if dropped != null else [])
	var bare: float = _height_at(230, 60)
	check(absf(bare) < 0.05, "removing all roads restores bare terrain (got %.3f)" % bare)

	# Deleting only the middle road of a three-road stack must preserve the
	# neighbours. Rebuild the stack: A at 3m, B at 7m, C at 11m.
	var road_c: Terrain3DRoad = _make_road([Vector3(200, 11, 60), Vector3(255, 11, 60)], 10.0)
	road_c.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road_c.profile.height_offset = 0.0

	var stack: Terrain3DRoadSet = RoadSet.new()
	stack.add_road(road_a)
	stack.add_road(road_b)
	stack.add_road(road_c)
	rebuild.rebuild_all(stack)
	check(absf(_height_at(230, 60) - 11.0) < 0.5, "top road of a 3 stack wins (got %.2f)" % _height_at(230, 60))

	stack.remove_road(1)  # drop B, keep A and C
	rebuild.rebuild_all(stack)
	check(absf(_height_at(230, 60) - 11.0) < 0.5, "middle removal keeps the top road (got %.2f)" % _height_at(230, 60))
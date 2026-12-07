# Real-world verification: draws a road through the manager, saves it, then reloads
# from disk in a fresh process-like state and confirms the points are still there.
#
# This is the check that was missing for several rounds: every earlier test verified
# in-memory state, so a serialisation failure that emptied Array[RoadPoint] on load
# went unnoticed while the files on disk looked non-empty.
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/verify_road_roundtrip.gd
extends SceneTree

const RoadManager: Script = preload("res://addons/terrain_3d/src/features/road/road_manager.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")

const DIR: String = "res://configs/terrain"

var failures: int = 0


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== verify road round trip ===")
	await process_frame
	await process_frame

	_clear_roads()

	var terrain: Terrain3D = _build_terrain()
	var manager: Terrain3DRoadManager = RoadManager.new()
	root.add_child(manager)
	manager.initialize()
	manager.set_terrain(terrain)
	manager.activate_tool()

	# Draw a curved stroke.
	manager.start_stroke(Vector3(60, 0, 60))
	for i: int in range(1, 80):
		var t: float = float(i) / 79.0
		var x: float = 60.0 + t * 90.0
		var z: float = 60.0 + sin(t * 2.2) * 45.0
		manager.drag_stroke(Vector3(x, 0, z))
	manager.finish_stroke()

	var road: Terrain3DRoad = manager.get_selected_road()
	check(road != null, "road created")
	var live_points: int = road.get_point_count() if road != null else 0
	check(live_points >= 2, "road has points in memory (%d)" % live_points)

	var err: Error = manager.save_roads()
	check(err == OK, "save_roads ok (%d)" % err)

	# Report the file size, which previously looked plausible even when empty.
	var path: String = DIR.path_join("roads").path_join("road_001.res")
	var f: FileAccess = FileAccess.open(path, FileAccess.READ)
	if f != null:
		var size: int = f.get_length()
		f.close()
		print("  road_001.res size: %d bytes" % size)

	# Reload from disk, discarding the live objects.
	var reloaded: Terrain3DRoadSet = RoadSet.load_from(DIR)
	check(reloaded.get_count() >= 1, "index references %d road(s)" % reloaded.get_count())
	if reloaded.get_count() == 0:
		_finish()
		return

	var saved: Terrain3DRoad = reloaded.get_road(0)
	check(saved != null, "reloaded road exists")
	if saved == null:
		_finish()
		return

	var saved_points: int = saved.get_point_count()
	check(saved_points == live_points,
		"reloaded point count matches (%d vs %d)" % [saved_points, live_points])
	check(saved_points >= 2, "reloaded road still has points (%d)" % saved_points)

	if saved_points > 0:
		var first: Vector3 = saved.points[0].position
		var last: Vector3 = saved.points[saved_points - 1].position
		check(first.distance_to(Vector3(60, 0, 60)) < 4.0, "start point survived (%s)" % first)
		check(last.distance_to(first) > 40.0, "end point survived (%s)" % last)

	# The curve must be reconstructable, which is what the overlay draws.
	var curve: Curve3D = saved.build_curve()
	check(curve.point_count == saved_points, "curve rebuilds from saved points (%d)" % curve.point_count)
	check(curve.get_baked_length() > 40.0, "curve has usable length (%.1f m)" % curve.get_baked_length())

	_finish()


func _finish() -> void:
	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(0 if failures == 0 else 1)


func _clear_roads() -> void:
	var dir: String = DIR.path_join("roads")
	var da: DirAccess = DirAccess.open(dir)
	if da == null:
		return
	for f: String in da.get_files():
		da.remove(f)


func _build_terrain() -> Terrain3D:
	var terrain: Terrain3D = Terrain3D.new()
	terrain.region_size = Terrain3D.SIZE_256
	terrain.vertex_spacing = 1.0
	terrain.data_directory = DIR
	root.add_child(terrain)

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
	return terrain
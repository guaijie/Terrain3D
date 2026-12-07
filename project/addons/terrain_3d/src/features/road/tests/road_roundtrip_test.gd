# End-to-end verification that a drawn stroke survives a save/load round trip.
#
# Motivated by a real failure: 70 road files existed on disk but every one of them
# contained zero control points, so nothing was visible or editable. The road was
# created on mouse press and saved before any points were added.
#
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_roundtrip_test.gd
extends SceneTree

const RoadManager: Script = preload("res://addons/terrain_3d/src/features/road/road_manager.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")

const TEST_DIR: String = "res://configs/terrain_roundtrip_test"

var failures: int = 0
var terrain: Terrain3D
var manager: Terrain3DRoadManager


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== road save/load round trip ===")
	await process_frame
	await process_frame

	# Start from an empty directory so a road left by an earlier run cannot make the
	# counts in this test wrong.
	_wipe_test_dir()

	_build_terrain()

	manager = RoadManager.new()
	manager.name = "RoadManager"
	root.add_child(manager)
	manager.initialize()
	manager.set_terrain(terrain)
	manager.activate_tool()

	_test_click_without_drag_creates_nothing()
	_test_drawn_stroke_is_saved()
	_test_reload_finds_the_road()

	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(0 if failures == 0 else 1)


func _build_terrain() -> void:
	terrain = Terrain3D.new()
	terrain.name = "Terrain"
	terrain.region_size = Terrain3D.SIZE_256
	terrain.vertex_spacing = 1.0
	terrain.data_directory = TEST_DIR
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


## A stray click must leave nothing behind, either in memory or on disk.
func _test_click_without_drag_creates_nothing() -> void:
	print("[stray click]")
	var before: int = manager.road_set.get_count() if manager.road_set != null else 0

	manager.start_stroke(Vector3(80, 0, 80))
	manager.finish_stroke()

	var after: int = manager.road_set.get_count() if manager.road_set != null else 0
	check(after == before, "a single click does not create a road (%d -> %d)" % [before, after])

	var err: Error = manager.save_roads()
	check(err == OK, "saving with no roads is fine (error %d)" % err)

	# No road files must be produced.
	var road_count: int = _count_road_files()
	check(road_count == 0, "no road files written for a stray click (%d)" % road_count)


## A real stroke must produce a road with points, and they must reach disk.
func _test_drawn_stroke_is_saved() -> void:
	print("[drawn stroke]")
	manager.start_stroke(Vector3(60, 0, 60))
	for i: int in range(1, 60):
		manager.drag_stroke(Vector3(60.0 + float(i) * 1.2, 0.0, 60.0 + float(i) * 1.2))
	manager.finish_stroke()

	check(manager.road_set != null and manager.road_set.get_count() == 1,
		"a drawn stroke creates exactly one road")

	var road: Terrain3DRoad = manager.get_selected_road()
	check(road != null, "the drawn road is selected")
	if road == null:
		return
	check(road.get_point_count() >= 2, "road has control points (%d)" % road.get_point_count())

	var err: Error = manager.save_roads()
	check(err == OK, "save_roads succeeded (error %d)" % err)

	var files: int = _count_road_files()
	check(files >= 1, "at least one road file written (%d)" % files)

	# The file on disk must contain the points, not an empty shell.
	var reloaded: Terrain3DRoadSet = RoadSet.load_from(TEST_DIR)
	check(reloaded.get_count() >= 1, "index references the road after save (%d)" % reloaded.get_count())
	if reloaded.get_count() >= 1:
		var saved_road: Terrain3DRoad = reloaded.get_road(0)
		check(saved_road != null and saved_road.get_point_count() >= 2,
			"saved file contains control points (%d)"
			% (saved_road.get_point_count() if saved_road != null else -1))


## Loading from disk in a fresh set must find the measured road.
func _test_reload_finds_the_road() -> void:
	print("[reload]")
	var reloaded: Terrain3DRoadSet = RoadSet.load_from(TEST_DIR)
	check(reloaded.get_count() == 1, "one road after reload (%d)" % reloaded.get_count())
	if reloaded.get_count() == 0:
		return

	var road: Terrain3DRoad = reloaded.get_road(0)
	var first: Vector3 = road.points[0].position
	var last: Vector3 = road.points[road.get_point_count() - 1].position
	check(first.distance_to(Vector3(60, 0, 60)) < 3.0, "start point survived the round trip (%s)" % first)
	check(last.distance_to(Vector3(60, 0, 60)) > 30.0, "end point survived the round trip (%s)" % last)


## Removes every file from the test data directory.
func _wipe_test_dir() -> void:
	var dir: String = TEST_DIR.path_join("roads")
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	var da: DirAccess = DirAccess.open(dir)
	if da == null:
		return
	for f: String in da.get_files():
		da.remove(f)


func _count_road_files() -> int:
	var da: DirAccess = DirAccess.open(TEST_DIR.path_join("roads"))
	if da == null:
		return 0
	var n: int = 0
	for f: String in da.get_files():
		if f.begins_with("road_") and f.ends_with(".res") and f != "road_set.res":
			n += 1
	return n
# Reproduces the exact user sequence: draw a road, delete it, save, and confirm the
# file is gone - including through the C++ scene-save hook path.
#
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/verify_delete_cleanup.gd
extends SceneTree

const RoadManager: Script = preload("res://addons/terrain_3d/src/features/road/road_manager.gd")

const DIR: String = "res://configs/terrain"

var failures: int = 0


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== delete then save leaves no file ===")
	await process_frame
	await process_frame

	_wipe()
	print("  start files: %d" % _count())

	var terrain: Terrain3D = _build_terrain()
	var manager: Terrain3DRoadManager = RoadManager.new()
	root.add_child(manager)
	manager.initialize()
	manager.set_terrain(terrain)
	manager.activate_tool()

	# 1. Draw a road.
	manager.start_stroke(Vector3(60, 0, 60))
	for i: int in range(1, 50):
		manager.drag_stroke(Vector3(60.0 + float(i) * 1.5, 0.0, 60.0 + float(i) * 0.8))
	manager.finish_stroke()
	check(manager.road_set.get_count() == 1, "road drawn (%d)" % manager.road_set.get_count())

	# 2. Save it, as Ctrl+S does.
	var err: Error = manager.save_roads()
	check(err == OK, "first save ok (%d)" % err)
	check(_count() == 1, "one file written (%d)" % _count())

	# 3. Delete it the way a user does: select the road, press Delete.
	manager.select_road(0)
	manager.selected_point = -1
	manager.delete_selection()
	check(manager.road_set.get_count() == 0, "road deleted from memory (%d)" % manager.road_set.get_count())

	# 4. Save again, as the user does after deleting.
	err = manager.save_roads()
	check(err == OK, "second save ok (%d)" % err)

	print("  files after delete+save: %d" % _count())
	check(_count() == 0, "road file removed from disk (%d)" % _count())

	# 5. The loader must not bring it back.
	manager.load_roads()
	check(manager.road_set.get_count() == 0,
		"reload does not resurrect the road (%d)" % manager.road_set.get_count())

	_wipe()
	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(0 if failures == 0 else 1)


func _count() -> int:
	var da: DirAccess = DirAccess.open(DIR.path_join("roads"))
	if da == null:
		return 0
	var n: int = 0
	for f: String in da.get_files():
		if f.begins_with("road_") and f.ends_with(".res") and f != "road_set.res":
			n += 1
	return n


func _wipe() -> void:
	var dir: String = DIR.path_join("roads")
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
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
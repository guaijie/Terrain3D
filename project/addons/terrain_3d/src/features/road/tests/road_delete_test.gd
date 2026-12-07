# Verifies that deleting a road actually removes its file from disk.
#
# The failure this covers: deleting the last road left road_001.res behind, because
# save_roads() returned early when the set was empty and never pruned. The stale file
# was then picked back up by the loader on the next session, so the road reappeared.
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_delete_test.gd
extends SceneTree

const RoadManager: Script = preload("res://addons/terrain_3d/src/features/road/road_manager.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")

const DIR: String = "res://configs/terrain_roads_delete_test"

var failures: int = 0


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== road delete leaves no files ===")
	await process_frame
	await process_frame

	_wipe()

	var terrain: Terrain3D = _build_terrain()
	var manager: Terrain3DRoadManager = RoadManager.new()
	root.add_child(manager)
	manager.initialize()
	manager.set_terrain(terrain)
	manager.activate_tool()

	# Draw two roads.
	for n: int in 2:
		var base_z: float = 40.0 + float(n) * 60.0
		manager.start_stroke(Vector3(50, 0, base_z))
		for i: int in range(1, 40):
			manager.drag_stroke(Vector3(50.0 + float(i) * 2.0, 0.0, base_z + float(i) * 0.4))
		manager.finish_stroke()
		manager.clear_selection()

	check(manager.road_set.get_count() == 2, "two roads created (%d)" % manager.road_set.get_count())
	manager.save_roads()
	check(_count_files() == 2, "two files after save (%d)" % _count_files())

	# Delete one road; the other's file must survive.
	manager.select_road(0)
	manager.selected_point = -1
	manager.delete_selection()
	manager.save_roads()
	print("  after deleting one: %d file(s)" % _count_files())
	check(_count_files() == 1, "one file remains after deleting one road (%d)" % _count_files())
	check(manager.road_set.get_count() == 1, "one road remains (%d)" % manager.road_set.get_count())

	# Delete the last road; every road file must be gone.
	manager.select_road(0)
	manager.selected_point = -1
	manager.delete_selection()
	manager.save_roads()
	print("  after deleting all: %d file(s)" % _count_files())
	check(manager.road_set.get_count() == 0, "set is empty (%d)" % manager.road_set.get_count())
	check(_count_files() == 0, "no road files remain (%d)" % _count_files())

	# Reloading must not resurrect anything.
	var reloaded: Terrain3DRoadSet = RoadSet.load_from(DIR)
	check(reloaded.get_count() == 0, "reload finds no roads (%d)" % reloaded.get_count())

	_wipe()
	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(0 if failures == 0 else 1)


func _count_files() -> int:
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
	var da: DirAccess = DirAccess.open(dir)
	if da == null:
		DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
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
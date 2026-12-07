# One-shot cleanup for accumulated road files.
#
# Removes empty roads (fewer than two control points) from road_set.res, deletes
# the orphaned road_NNN.res files, and reports what was found.
#
#   godot --headless --script res://addons/terrain_3d/src/features/road/tools/cleanup_roads.gd -- <data_directory>
#
# Without an argument it uses the data directory of the first Terrain3D node in
# the currently open scene, falling back to res://configs/terrain.
extends SceneTree

const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")


func _init() -> void:
	await process_frame

	var data_dir: String = _resolve_data_directory()
	print("data directory: ", data_dir)
	if data_dir.is_empty():
		print("No data directory. Pass one as an argument.")
		quit(1)
		return

	var set: Terrain3DRoadSet = RoadSet.load_from(data_dir)
	print("loaded roads: ", set.get_count())

	var kept: int = 0
	var dropped: int = 0
	var kept_roads: Array[Terrain3DRoad] = []
	for road: Terrain3DRoad in set.roads:
		if road == null:
			dropped += 1
			continue
		if road.get_point_count() < 2:
			dropped += 1
			continue
		kept_roads.push_back(road)
		kept += 1

	set.roads = kept_roads
	print("kept: %d, dropped empty: %d" % [kept, dropped])

	var err: Error = set.save_to(data_dir)
	print("save_to: ", err)

	set.prune_orphans()
	print("orphans pruned")

	# Report what is left on disk.
	var dir: String = data_dir.path_join("roads")
	var da: DirAccess = DirAccess.open(dir)
	if da != null:
		var remaining: int = 0
		for file: String in da.get_files():
			if file.begins_with("road_") and file.ends_with(".res"):
				remaining += 1
		print("files remaining in %s: %d" % [dir, remaining])

	quit(0)


func _resolve_data_directory() -> String:
	for arg: String in OS.get_cmdline_user_args():
		if not arg.begins_with("--") and not arg.is_empty():
			return arg

	# Try the open scene.
	if Engine.is_editor_hint():
		var root_node: Node = EditorInterface.get_edited_scene_root()
		if root_node != null:
			for node: Node in root_node.find_children("", "Terrain3D", true, false):
				var terrain: Terrain3D = node as Terrain3D
				if terrain != null and not terrain.data_directory.is_empty():
					return terrain.data_directory

	return "res://configs/terrain"
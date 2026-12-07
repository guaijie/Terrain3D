# Verifies the Road tool's bottom-bar settings exist and are wired up.
extends SceneTree

var failures: int = 0


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== Road bottom bar settings check ===")
	var ToolSettings: Script = load("res://addons/terrain_3d/src/tool_settings.gd")

	# Read the script source and confirm each setting name is registered.
	var src: String = ToolSettings.source_code
	var names: Array = [
		"road_width", "road_tension", "road_simplify", "road_smooth",
		"road_max_curvature", "road_elevation_mode", "road_auto_apply",
	]
	for name: String in names:
		check(src.contains('"name":"%s"' % name) or src.contains("\"name\":\"%s\"" % name),
			"setting registered: %s" % name)

	# Confirm ui.gd shows them for the Road tool.
	var ui_src: String = FileAccess.get_file_as_string(
		"res://addons/terrain_3d/src/ui.gd")
	for name: String in names:
		check(ui_src.contains('to_show.push_back("%s")' % name),
			"ui.gd shows: %s" % name)

	# Confirm the ROAD constant is not referenced as an enum constant anywhere
	# that would break parsing against an older binary.
	var files: Array = [
		"res://addons/terrain_3d/src/toolbar.gd",
		"res://addons/terrain_3d/src/ui.gd",
		"res://addons/terrain_3d/src/editor_plugin.gd",
	]
	for path: String in files:
		var text: String = FileAccess.get_file_as_string(path)
		var has_enum: bool = text.contains("Terrain3DEditor.ROAD")
		check(not has_enum, "%s has no hard enum reference" % path.get_file())

	# Picking a texture must not steal the tool away from Road.
	var list_src: String = FileAccess.get_file_as_string(
		"res://addons/terrain_3d/src/asset_dock_list_container.gd")
	check(list_src.contains("RoadConst.TOOL_ROAD"),
		"texture selection preserves the Road tool")
	var dock_src: String = FileAccess.get_file_as_string(
		"res://addons/terrain_3d/src/asset_dock.gd")
	check(dock_src.contains("RoadConst.TOOL_ROAD"),
		"textures tab preserves the Road tool")

	print("")
	print("ALL TESTS PASSED" if failures == 0 else "FAILURES: %d" % failures)
	quit(0 if failures == 0 else 1)
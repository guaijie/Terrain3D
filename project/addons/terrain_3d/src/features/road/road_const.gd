# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Shared constants for the Road feature.
#
# The Road tool id is declared here as a plain integer instead of being read
# from Terrain3DEditor.ROAD. GDScript resolves enum constants at parse time, so
# if the loaded GDExtension binary is older than these scripts (easy to hit
# during a hot reload, or when a copied DLL is still locked by a running
# editor), every file mentioning Terrain3DEditor.ROAD would fail to compile and
# the whole plugin would appear broken.
#
# Using an integer keeps the scripts loadable regardless of the binary version:
#
#   * new binary: TOOL_MAX is 13, so 12 is a real tool and Terrain3DEditor
#     bails out of its brush loop immediately (see _operate_map).
#   * old binary: TOOL_MAX is 12, so 12 fails the `_tool < TOOL_MAX` check and
#     no brush work happens either.
#
# verify() confirms the value still matches the binary and warns if upstream
# ever inserts a tool before ROAD.
@tool
extends RefCounted

## Value of Terrain3DEditor.Tool.ROAD. Must stay right before TOOL_MAX.
const TOOL_ROAD: int = 12


## Logs a warning when the loaded binary disagrees with TOOL_ROAD. Called once
## when the editor plugin starts.
static func verify() -> void:
	if not ClassDB.class_has_integer_constant("Terrain3DEditor", "ROAD"):
		push_warning("Terrain3D Road: the loaded library has no Terrain3DEditor.ROAD constant. " \
			+ "Rebuild the GDExtension (scons platform=windows target=editor) and restart the editor. " \
			+ "The Road tool will not paint until then.")
		return
	var actual: int = ClassDB.class_get_integer_constant("Terrain3DEditor", "ROAD")
	if actual != TOOL_ROAD:
		push_warning("Terrain3D Road: TOOL_ROAD is %d but the library reports %d. " \
			% [TOOL_ROAD, actual] + "Update road_const.gd to match.")
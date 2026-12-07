# Verifies the road overlay actually paints.
#
# This is the test that was missing from earlier attempts: those only checked that
# data structures were built, never that anything reached the screen. GDScript
# cannot override Control.draw_line(), so Terrain3DRoadOverlay2D keeps a counter of
# emitted primitives; here we assert on it. A silent regression (wrong camera,
# empty road set, early return) makes the counters stay at zero and fails.
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_overlay_test.gd
extends SceneTree

const Overlay: Script = preload("res://addons/terrain_3d/src/features/road/road_overlay_2d.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")
const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")

var failures: int = 0
var canvas: Control
var camera: Camera3D


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== Road overlay paint test ===")
	await process_frame

	canvas = Control.new()
	canvas.size = Vector2(1024, 768)
	root.add_child(canvas)

	camera = Camera3D.new()
	root.add_child(camera)
	camera.global_position = Vector3(50, 120, 50)
	await process_frame
	camera.look_at(Vector3(50, 0, 50), Vector3.UP)
	camera.current = true
	await process_frame
	await process_frame

	var road_set: Terrain3DRoadSet = RoadSet.new()
	var road: Terrain3DRoad = RoadData.new()
	road.profile = RoadProfile.new()
	road.profile.width = 8.0
	for position: Vector3 in [Vector3(30, 0, 30), Vector3(50, 0, 50), Vector3(70, 0, 30)]:
		var point: Terrain3DRoadPoint = Terrain3DRoadPoint.new()
		point.position = position
		road.points.push_back(point)
	road_set.add_road(road)

	_test_idle_stroke(road_set)
	_test_finished_road(road_set)
	_test_gizmo(road_set)
	_test_null_safety()

	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(0 if failures == 0 else 1)


func _test_idle_stroke(p_set: Terrain3DRoadSet) -> void:
	print("[stroke line]")
	var counters: Dictionary = Overlay.begin_count()
	var raw: Array = [Vector3(10, 0, 10), Vector3(20, 0, 20), Vector3(30, 0, 15)]
	Overlay.draw(canvas, camera, p_set, -1, -1, raw, true)
	check(int(counters["lines"]) >= 2, "in-progress stroke draws line segments (%d)" % counters["lines"])
	check(int(counters["circles"]) == 0, "in-progress stroke draws no handles")


func _test_finished_road(p_set: Terrain3DRoadSet) -> void:
	print("[finished road]")
	var counters: Dictionary = Overlay.begin_count()
	Overlay.draw(canvas, camera, p_set, 0, -1, [], false)
	check(int(counters["lines"]) >= 2, "centreline drawn (%d segments)" % counters["lines"])

	# Three control points (2 circles each) plus two end handles (2 each).
	check(int(counters["circles"]) >= 10, "control points and end handles drawn (%d circles)" % counters["circles"])
	var radius: float = float(counters.get("radius", 0.0))
	check(radius > 0.0, "handles have a pixel radius (%.1f)" % radius)
	check(radius < 15.0, "handle radius stays small in pixels (%.1f)" % radius)


func _test_gizmo(p_set: Terrain3DRoadSet) -> void:
	print("[gizmo]")
	var counters: Dictionary = Overlay.begin_count()
	Overlay.draw(canvas, camera, p_set, 0, 1, [], false, 0, Vector3(50, 0, 50), true)
	check(int(counters["lines"]) >= 2, "gizmo adds axis lines (%d total)" % counters["lines"])
	# Looking straight down, the Y axis projection collapses and is skipped, so at
	# least the two horizontal axes must produce arrow heads.
	check(int(counters["polygons"]) >= 2, "gizmo draws arrow heads (%d)" % counters["polygons"])
	check(int(counters["rects"]) >= 1, "gizmo draws the centre square")


func _test_null_safety() -> void:
	print("[null safety]")
	var counters: Dictionary = Overlay.begin_count()
	Overlay.draw(canvas, camera, null, -1, -1, [], false)
	check(int(counters["lines"]) == 0, "null road set draws nothing and does not crash")

	counters = Overlay.begin_count()
	Overlay.draw(canvas, null, null, -1, -1, [], false)
	check(int(counters["lines"]) == 0, "null camera draws nothing and does not crash")
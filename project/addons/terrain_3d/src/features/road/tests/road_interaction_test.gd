# Verifies the full Road tool interaction chain without a GUI.
#
# Covers the exact cases that were broken in earlier iterations:
#   * the very first press must start a stroke and create a road
#   * a drag gathers points and dedupes them
#   * release runs simplify -> smooth and stores control points
#   * the resulting road has points AND a curve to sample
#
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_interaction_test.gd
extends SceneTree

const RoadManager: Script = preload("res://addons/terrain_3d/src/features/road/road_manager.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const Sampler: Script = preload("res://addons/terrain_3d/src/features/road/road_sampler.gd")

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
	print("=== Road interaction chain test ===")
	await process_frame
	await process_frame

	_build_terrain()

	manager = RoadManager.new()
	manager.name = "RoadManager"
	root.add_child(manager)
	manager.initialize()
	manager.set_terrain(terrain)
	manager.activate_tool()

	_test_tool_activation()
	_test_stroke_draws_line_while_dragging()
	_test_stroke_creates_road_with_points()
	_test_simplify_and_smooth()
	_test_apply_changes_terrain()
	_test_delete_restores_terrain()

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


## Simulates a drag along a straight line, the way a hand-drawn stroke arrives.
func _simulate_stroke(p_from: Vector3, p_to: Vector3, p_steps: int) -> void:
	manager.start_stroke(p_from)
	for i: int in range(1, p_steps + 1):
		var t: float = float(i) / float(p_steps)
		manager.drag_stroke(p_from.lerp(p_to, t))
	manager.finish_stroke()


func _test_tool_activation() -> void:
	print("[tool activation]")
	check(manager.is_drawing, "activate_tool() enables drawing")
	check(manager.road_set != null, "road set exists")
	check(manager.road_set.get_count() == 0, "road set starts empty")
	check(manager.is_drawing, "asset: tool is active")


func _test_stroke_creates_road_with_points() -> void:
	print("[stroke drawing]")
	var before_count: int = manager.road_set.get_count()
	# A hand-drawn stroke arrives as many closely spaced samples.
	_simulate_stroke(Vector3(60, 0, 40), Vector3(60, 0, 140), 120)

	check(manager.road_set.get_count() == before_count + 1,
		"one stroke creates exactly one road")
	var road: Terrain3DRoad = manager.get_selected_road()
	if road == null:
		check(false, "the new road is selected")
		return

	check(road.get_point_count() > 1, "road has control points (%d)" % road.get_point_count())
	# Simplify must have collapsed the 120 raw samples into far fewer points.
	check(road.get_point_count() < 40, "simplify reduced 120 samples to %d points" % road.get_point_count())

	# A straight stroke has to survive as a usable curve.
	var curve: Curve3D = road.build_curve()
	var length: float = curve.get_baked_length()
	check(absf(length - 100.0) < 6.0, "curve length matches the drawn distance (%.1f m)" % length)

	var frames: Array = Sampler.sample_curve(road, 1.0)
	check(frames.size() > 50, "curve samples into frames (%d)" % frames.size())

	# Endpoints must land where the stroke started and ended.
	check(road.points[0].position.distance_to(Vector3(60, 0, 40)) < 2.0, "start point preserved")
	var last: Vector3 = road.points[road.get_point_count() - 1].position
	check(last.distance_to(Vector3(60, 0, 140)) < 2.0, "end point preserved")

	# The overlay is drawn by the editor plugin; the test only checks the state it
	# reads, since headless cannot verify pixels.
	check(manager.road_set.get_count() > 0, "overlay has a road to draw")
	check(manager.get_raw_path().is_empty(), "no raw stroke remains after release")


func _test_simplify_and_smooth() -> void:
	print("[simplify and smooth algorithms]")
	# Douglas-Peucker must keep a corner that an arc-length filter would delete.
	var zigzag: Array[Vector3] = [
		Vector3(0, 0, 0), Vector3(0.1, 0, 10), Vector3(0.2, 0, 20),
		Vector3(20, 0, 20.1), Vector3(20, 0, 30),
	]
	var simplified: Array[Vector3] = Sampler.simplify_points(zigzag, 1.0)
	check(simplified.size() < zigzag.size(), "simplify removes redundant points (%d -> %d)"
		% [zigzag.size(), simplified.size()])
	check(simplified.has(Vector3(0.2, 0, 20)), "simplify keeps the corner point")

	# Smoothing must preserve the point count (Laplacian, not subdivision).
	var wiggly: Array[Vector3] = []
	for i: int in 11:
		wiggly.push_back(Vector3(float(i) * 5.0, 0, sin(float(i)) * 2.0))
	var smoothed: Array[Vector3] = Sampler.smooth_points(wiggly, 2)
	check(smoothed.size() == wiggly.size(), "smooth keeps the point count (%d)" % smoothed.size())
	check(smoothed[0].is_equal_approx(wiggly[0]), "smooth pins the start point")
	check(smoothed[smoothed.size() - 1].is_equal_approx(wiggly[wiggly.size() - 1]),
		"smooth pins the end point")


func _test_stroke_draws_line_while_dragging() -> void:
	print("[live stroke line]")
	# Regression: set_raw_path() used to only clear the layer, so nothing showed
	# until the stroke was released. The raw stroke must exist mid-drag.
	manager.create_road()
	manager.start_stroke(Vector3(10, 0, 10))

	check(manager.is_stroke_active(), "stroke begins at the first press")
	check(manager.get_raw_path().size() == 1, "one point recorded so far")

	manager.drag_stroke(Vector3(10, 0, 30))
	check(manager.is_stroke_active(), "stroke is active while dragging")
	check(manager.get_raw_path().size() >= 2,
		"raw path grows while dragging (%d points)" % manager.get_raw_path().size())

	manager.drag_stroke(Vector3(10, 0, 50))
	check(manager.get_raw_path().size() >= 3,
		"raw path keeps growing (%d points)" % manager.get_raw_path().size())

	manager.finish_stroke()
	check(not manager.is_stroke_active(), "stroke ends on release")
	check(manager.get_raw_path().is_empty(), "raw path cleared after release")

	# Clean up so later tests start from a known state.
	manager.select_road(manager.road_set.get_count() - 1)
	manager.selected_point = -1
	manager.delete_selection()


func _test_apply_changes_terrain() -> void:
	print("[apply]")
	var road: Terrain3DRoad = manager.get_selected_road()
	if road == null or road.get_point_count() < 2:
		check(false, "need a road with points to apply")
		return

	road.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road.profile.height_offset = 0.0
	for point: Terrain3DRoadPoint in road.points:
		point.position.y = 6.0

	var before: float = terrain.data.get_height(Vector3(60, 0, 90))
	manager.apply_selected()
	var after: float = terrain.data.get_height(Vector3(60, 0, 90))

	check(absf(before) < 0.01, "terrain was flat before apply (got %.2f)" % before)
	check(absf(after - 6.0) < 0.6, "terrain raised to the road height (got %.2f)" % after)
	check(not road.baseline.is_empty(), "baseline captured for non-destructive rebuild")


func _test_delete_restores_terrain() -> void:
	print("[delete]")
	# Delete every road, newest first, so each one's baseline is unwound.
	while manager.road_set.get_count() > 0:
		manager.select_road(manager.road_set.get_count() - 1)
		manager.selected_point = -1
		manager.delete_selection()

	check(manager.road_set.get_count() == 0, "deleting all roads empties the set")
	var restored: float = terrain.data.get_height(Vector3(60, 0, 90))
	check(absf(restored) < 0.6, "terrain restored after delete (got %.2f)" % restored)

# Regression tests for the "road is not centred on its own path" class of bugs.
#
# Each check pins an invariant that was violated before:
#   1. the drawn centreline is the baked centreline, not chords between control points
#   2. the curvature limiter never moves the path it is supposed to only re-aim
#   3. per-point width overrides take effect at the point's real arc-length position
#   4. the narrow-road warning fires when a road is thinner than two terrain cells
#
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_centring_test.gd
extends SceneTree

const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const Sampler: Script = preload("res://addons/terrain_3d/src/features/road/road_sampler.gd")
const Overlay: Script = preload("res://addons/terrain_3d/src/features/road/road_overlay_2d.gd")
const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")

const REGION: int = 256
const TEX: int = 3

var failures: int = 0


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== Road centring test ===")
	print("")

	# Terrain3D needs a settled frame before data is usable, matching the other road
	# tests. Only test 5 builds one; the rest are pure geometry or pure rules.
	await process_frame
	await process_frame

	_test_overlay_matches_baked_centreline()
	_test_curvature_limiter_keeps_positions()
	_test_width_override_at_real_position()
	_test_narrow_road_warning()
	_test_painted_band_centred_on_centreline()

	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(1 if failures > 0 else 0)


## The overlay used to draw straight chords between control points. Those chords diverge
## from the baked curve on a bend, so the visible path was not the road's centre.
func _test_overlay_matches_baked_centreline() -> void:
	print("[1] drawn centreline follows the baked curve")

	var road: Terrain3DRoad = _make_curved_road(6.0)
	var drawn: Array = Overlay.centreline_points(road, 0.5)
	check(drawn.size() > 8, "centreline has enough samples (%d)" % drawn.size())

	var frames: Array = Sampler.sample_curve(road, 0.25)

	# Every drawn point must lie on the baked curve.
	var worst_drawn: float = 0.0
	for p: Vector3 in drawn:
		var best: float = INF
		for frame: Variant in frames:
			best = minf(best, Vector2(p.x - frame.position.x, p.z - frame.position.z).length())
		worst_drawn = maxf(worst_drawn, best)
	check(worst_drawn < 0.05,
		"every drawn point lies on the baked curve (worst %.4f m)" % worst_drawn)

	# The old chord representation is measurably worse. Prove the fix is not vacuous.
	var worst_chord: float = 0.0
	for i: int in range(road.get_point_count() - 1):
		var a: Vector3 = road.points[i].position
		var b: Vector3 = road.points[i + 1].position
		for s: int in range(1, 8):
			var t: float = float(s) / 8.0
			var chord_point: Vector3 = a.lerp(b, t)
			var best: float = INF
			for frame: Variant in frames:
				best = minf(best, Vector2(chord_point.x - frame.position.x,
					chord_point.z - frame.position.z).length())
			worst_chord = maxf(worst_chord, best)
	check(worst_chord > worst_drawn * 3.0,
		"chords were measurably worse than the curve (%.3f m vs %.4f m)" % [
			worst_chord, worst_drawn])
	check(worst_chord > 0.1,
		"chord error is large enough to have been visible (%.3f m)" % worst_chord)


## The limiter rebuilt frame positions from a clamped heading, moving a hairpin's end by
## 19.9 m. That made the surface, the control points and the overlay disagree.
func _test_curvature_limiter_keeps_positions() -> void:
	print("[2] curvature limiter never moves the path")

	var road: Terrain3DRoad = RoadData.new()
	road.profile = RoadProfile.new()
	road.profile.width = 6.0
	for p: Vector3 in [
		Vector3(0, 0, 0), Vector3(0, 0, 10), Vector3(0.2, 0, 10.2), Vector3(0, 0, 0.4),
	]:
		road.points.push_back(Terrain3DRoad.make_point(p))

	var frames: Array = Sampler.sample_curve(road, 0.5)
	var before: Array[Vector3] = []
	for frame: Variant in frames:
		before.push_back(frame.position)

	Sampler.limit_curvature(frames, 0.05)

	var worst: float = 0.0
	for i: int in frames.size():
		worst = maxf(worst, before[i].distance_to(frames[i].position))
	check(worst < 1e-4, "no frame position moved (worst %.6f m)" % worst)

	# Endpoints specifically, since a rebuilt path drifts furthest at the far end.
	var end_before: Vector3 = before[before.size() - 1]
	var end_after: Vector3 = frames[frames.size() - 1].position
	check(end_before.distance_to(end_after) < 1e-4,
		"the road's end stays exactly where the user put it")

	# And the limiter still constrains the tangent field.
	var worst_turn: float = 0.0
	for i: int in range(1, frames.size()):
		var step: float = maxf(before[i - 1].distance_to(before[i]), 1e-4)
		var turn: float = absf((frames[i - 1].tangent as Vector3)
			.signed_angle_to(frames[i].tangent, Vector3.UP)) / step
		worst_turn = maxf(worst_turn, turn)
	check(worst_turn <= 0.05 + 1e-3,
		"heading change stays within the limit (%.4f)" % worst_turn)


## Width overrides used to be placed by t * (point_count - 1), assuming control points
## are equally spaced by arc length. The curve is not evenly spaced, so an override took
## effect at the wrong place and the band pinched.
func _test_width_override_at_real_position() -> void:
	print("[3] width override lands at its point's real position")

	# Deliberately uneven spacing: the middle point is very close to the second one, so
	# arc-length fractions and point indices disagree strongly.
	var road: Terrain3DRoad = RoadData.new()
	road.profile = RoadProfile.new()
	road.profile.width = 4.0
	for p: Vector3 in [
		Vector3(0, 0, 0), Vector3(80, 0, 0), Vector3(82, 0, 0), Vector3(84, 0, 40),
	]:
		road.points.push_back(Terrain3DRoad.make_point(p))
	road.points[1].width_override = 20.0

	var curve: Curve3D = road.build_curve()
	var length: float = curve.get_baked_length()
	var point1_offset: float = curve.get_closest_offset(road.points[1].position)

	var frames: Array = Sampler.sample_curve(road, 0.5)
	var widest_frame: Variant = frames[0]
	for frame: Variant in frames:
		if frame.width > widest_frame.width:
			widest_frame = frame

	check(is_equal_approx(widest_frame.width, 20.0) or absf(widest_frame.width - 20.0) < 0.1,
		"the override reaches its full width (%.2f m)" % widest_frame.width)
	var offset_error: float = absf(widest_frame.distance - point1_offset)
	check(offset_error < 2.0,
		"the widest sample is at the override's real offset (%.2f m off, curve %.1f m long)" % [
			offset_error, length])

	# The width must also interpolate smoothly, not step.
	var max_jump: float = 0.0
	for i: int in range(1, frames.size()):
		max_jump = maxf(max_jump, absf(frames[i].width - frames[i - 1].width))
	check(max_jump < 2.0, "width interpolates without a step (max jump %.2f m)" % max_jump)


## Roads narrower than two terrain cells cannot have a smooth edge, so the dock must warn
## instead of silently baking a wavy ribbon.
func _test_narrow_road_warning() -> void:
	print("[4] narrow roads are reported, not silently baked")

	# Pure rule test: no Terrain3D instance, so this cannot disturb the terrain that the
	# next test builds on the same frame.
	var set: Terrain3DRoadSet = Terrain3DRoadSet.new()
	var dock: Terrain3DRoadDock = load(
		"res://addons/terrain_3d/src/features/road/road_dock.gd").new()

	var narrow: Terrain3DRoad = _make_curved_road(0.5)
	set.roads = [narrow]
	var info: Dictionary = Terrain3DRoadDock.narrow_road_info(set, 1.0)
	check(not info.is_empty(), "0.5 m road on a 1 m grid warns")
	check(is_equal_approx(float(info.get("width", 0.0)), 0.5), "warning states the road width")
	check(is_equal_approx(float(info.get("spacing", 0.0)), 1.0), "warning states the grid size")
	check(is_equal_approx(float(info.get("minimum", 0.0)), 2.0), "warning states the minimum width")

	var wide: Terrain3DRoad = _make_curved_road(8.0)
	set.roads = [wide]
	check(Terrain3DRoadDock.narrow_road_info(set, 1.0).is_empty(), "8 m road does not warn")

	# The rule must scale with the grid, not be a fixed metre threshold.
	check(not Terrain3DRoadDock.narrow_road_info(set, 8.0).is_empty(),
		"8 m road warns when the grid is also coarse (8 m cells)")
	check(Terrain3DRoadDock.narrow_road_info(set, 0.25).is_empty(),
		"8 m road is fine on a fine 0.25 m grid")

	dock.free()


## The painted band must be centred on the centreline, not offset to one side.
func _test_painted_band_centred_on_centreline() -> void:
	print("[5] painted band is centred on the centreline")

	var terrain: Terrain3D = _build_terrain(1.0)
	var road: Terrain3DRoad = _make_straight_road(4.0)

	var writer: Terrain3DRoadWriter = Writer.new(terrain)
	var written: int = writer.apply_road(road)
	check(written > 0, "road baked (%d px)" % written)

	var control: Image = terrain.data.get_region(Vector2i(0, 0)).get_control_map()
	var sum_x: float = 0.0
	var count: int = 0
	for z: int in range(80, 160):
		for x: int in range(100, 160):
			var bits: int = Terrain3DUtil.as_uint(control.get_pixelv(Vector2i(x, z)).r)
			if Terrain3DUtil.get_base(bits) == TEX or Terrain3DUtil.get_overlay(bits) == TEX:
				sum_x += float(x) + 0.5
				count += 1
	check(count > 0, "band has pixels (%d)" % count)
	var centre: float = sum_x / float(maxi(count, 1))
	check(absf(centre - 128.5) <= 1.0,
		"band centre %.2f is within one texel of the centreline 128.50" % centre)

	# Leave the terrain attached: queue_free() defers the teardown to the end of the
	# frame, and this test has nothing left to do, so freeing here only risks freeing
	# during another test's setup.


func _make_curved_road(p_width: float) -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	road.name = "Curved"
	road.profile = RoadProfile.new()
	road.profile.width = p_width
	road.profile.tension = 0.3
	for p: Vector3 in [
		Vector3(0, 0, 0), Vector3(10, 0, 0), Vector3(20, 0, 10),
		Vector3(20, 0, 25), Vector3(10, 0, 30),
	]:
		road.points.push_back(Terrain3DRoad.make_point(p))
	return road


func _make_straight_road(p_width: float) -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	var prof: Terrain3DRoadProfile = RoadProfile.new()
	prof.width = p_width
	prof.shoulder_width = 0.0
	prof.edge_margin = 0.0
	prof.edge_falloff = 0.0
	prof.blend_jitter = 0.0
	prof.height_offset = 0.0
	prof.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	prof.road_texture_id = TEX
	prof.max_curvature = 0.0
	road.profile = prof
	road.points.push_back(Terrain3DRoad.make_point(Vector3(128.5, 0.0, 40.0)))
	road.points.push_back(Terrain3DRoad.make_point(Vector3(128.5, 0.0, 200.0)))
	return road


func _build_terrain(p_spacing: float) -> Terrain3D:
	var terrain: Terrain3D = Terrain3D.new()
	terrain.region_size = Terrain3D.SIZE_256
	terrain.vertex_spacing = p_spacing
	root.add_child(terrain)

	var region: Terrain3DRegion = Terrain3DRegion.new()
	region.set_region_size(REGION)
	region.set_vertex_spacing(p_spacing)
	region.set_location(Vector2i(0, 0))
	var h: Image = Image.create_empty(REGION, REGION, false, Image.FORMAT_RF)
	h.fill(Color(0, 0, 0, 1))
	region.set_height_map(h)
	var c: Image = Image.create_empty(REGION, REGION, false, Image.FORMAT_RF)
	c.fill(Color(Terrain3DUtil.as_float(0), 0.0, 0.0, 1.0))
	region.set_control_map(c)
	terrain.data.add_region(region, true)
	terrain.assets = Terrain3DAssets.new()
	return terrain
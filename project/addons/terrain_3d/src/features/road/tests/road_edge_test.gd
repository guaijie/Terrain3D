# Diagnostic: measures the baked road edge row by row.
#
# Prints the road extent for each scanline so a wavy edge can be seen and measured
# instead of guessed at. Also reports how much the width oscillates between
# neighbouring rows, which distinguishes "pixel staircase" from "width actually
# oscillates".
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_edge_test.gd
extends SceneTree

const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const Sampler: Script = preload("res://addons/terrain_3d/src/features/road/road_sampler.gd")
const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")

const ROAD_TEXTURE_ID: int = 3
const REGION: int = 256

var terrain: Terrain3D
var failures: int = 0


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== Road edge smoothness test ===")
	await process_frame
	await process_frame
	_build_terrain()

	_test_edge_is_smooth_on_a_curve()
	_test_frame_width_is_constant()

	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(0 if failures == 0 else 1)


func _build_terrain() -> void:
	terrain = Terrain3D.new()
	terrain.region_size = Terrain3D.SIZE_256
	terrain.vertex_spacing = 1.0
	root.add_child(terrain)

	var region: Terrain3DRegion = Terrain3DRegion.new()
	region.set_region_size(REGION)
	region.set_vertex_spacing(1.0)
	var height_map: Image = Image.create_empty(REGION, REGION, false, Image.FORMAT_RF)
	height_map.fill(Color(0, 0, 0, 1))
	region.set_height_map(height_map)
	var control_map: Image = Image.create_empty(REGION, REGION, false, Image.FORMAT_RF)
	control_map.fill(Color(0, 0, 0, 1))
	region.set_control_map(control_map)
	region.set_location(Vector2i(0, 0))
	terrain.data.add_region(region, true)


## An arc, so the edge is curved. Straight roads hide edge problems.
func _make_arc_road() -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	road.profile = RoadProfile.new()
	road.profile.width = 16.0
	road.profile.shoulder_width = 0.0
	road.profile.gutter = Vector2.ZERO
	road.profile.edge_margin = 0.5
	road.profile.edge_falloff = 2.0
	road.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road.profile.height_offset = 0.0
	road.profile.align_uv = true
	road.profile.road_texture_id = ROAD_TEXTURE_ID
	road.profile.max_curvature = 0.0

	# Quarter-ish arc through the region.
	var points: Array[Vector3] = [
		Vector3(60, 0, 50),
		Vector3(90, 0, 60),
		Vector3(110, 0, 90),
		Vector3(120, 0, 130),
		Vector3(115, 0, 170),
	]
	for position: Vector3 in points:
		var point: Terrain3DRoadPoint = RoadData.new().RoadPoint.new() if false else Terrain3DRoadPoint.new()
		point.position = position
		road.points.push_back(point)
	return road


## True when the pixel is solid road surface (road texture, no edge blend).
func _is_solid_road(p_x: int, p_z: int) -> bool:
	if p_x < 0 or p_x >= REGION or p_z < 0 or p_z >= REGION:
		return false
	var info: Vector3 = terrain.data.get_texture_id(Vector3(float(p_x) + 0.5, 0.0, float(p_z) + 0.5))
	if not info.is_finite():
		return false
	return int(info.x) == ROAD_TEXTURE_ID and info.z < 0.02


## Returns [min_x, max_x] of solid road on a scanline, or empty when none.
func _row_extent(p_z: int) -> Array:
	var first: int = -1
	var last: int = -1
	for x: int in REGION:
		if _is_solid_road(x, p_z):
			if first < 0:
				first = x
			last = x
	if first < 0:
		return []
	return [first, last]


func _test_edge_is_smooth_on_a_curve() -> void:
	print("[edge smoothness]")
	var road: Terrain3DRoad = _make_arc_road()
	var writer: Terrain3DRoadWriter = Writer.new(terrain)
	var written: int = writer.apply_road(road)
	check(written > 0, "road baked (%d pixels)" % written)

	# Measure the band width PERPENDICULAR to the road, not along a horizontal
	# scanline. A horizontal scanline across a diagonal road has a span that varies
	# with the heading by construction, so it cannot distinguish a wavy border from
	# a legitimate angle change. Sampling along the road normal does.
	var frames: Array = Sampler.sample_curve(road, 1.0)
	check(frames.size() > 20, "sampled %d frames" % frames.size())

	var widths: PackedFloat32Array = PackedFloat32Array()
	for i: int in frames.size():
		var heading: Vector3 = frames[i].tangent
		# Average the heading with its neighbours to reject lateral jitter.
		if i > 0:
			heading = (heading + frames[i - 1].tangent).normalized()
		if i + 1 < frames.size():
			heading = (heading + frames[i + 1].tangent).normalized()
		var w: float = _measure_band_width(frames[i].position, heading)
		if w > 1.0:
			widths.push_back(w)

	check(widths.size() > 20, "measured band width at %d positions" % widths.size())
	if widths.size() < 20:
		return

	var expected: float = road.profile.width
	var min_w: float = 1e9
	var max_w: float = -1e9
	var worst_step: float = 0.0
	for i: int in widths.size():
		min_w = minf(min_w, widths[i])
		max_w = maxf(max_w, widths[i])
		if i > 0:
			worst_step = maxf(worst_step, absf(widths[i] - widths[i - 1]))

	print("      measured width: min %.1f max %.1f (expected %.1f)" % [min_w, max_w, expected])
	print("      worst step between samples: %.2f m" % worst_step)

	# The band must keep the configured width. A wavy border shows up as width
	# wobble far larger than one terrain cell.
	check(absf(min_w - expected) <= 3.0, "minimum width near %.0f m (got %.1f)" % [expected, min_w])
	check(absf(max_w - expected) <= 3.0, "maximum width near %.0f m (got %.1f)" % [expected, max_w])
	check(worst_step <= 2.5, "width changes smoothly along the road (worst %.2f m)" % worst_step)


## Measures how wide the solid road band is across the road at p_center.
##
## Walks outward perpendicular to the local heading. Uses the road's own tangent
## derived from neighbouring samples rather than a frame's lateral axis, because a
## jittery lateral would make the probe drift off the road and report a false
## narrowing.
func _measure_band_width(p_center: Vector3, p_heading: Vector3) -> float:
	var lateral: Vector3 = Vector3(-p_heading.z, 0.0, p_heading.x).normalized()
	var limit: float = 30.0
	var step: float = 0.2

	var left: float = 0.0
	var d: float = step
	while d < limit:
		if not _is_solid_road_at(p_center - lateral * d):
			break
		left = d
		d += step

	var right: float = 0.0
	d = step
	while d < limit:
		if not _is_solid_road_at(p_center + lateral * d):
			break
		right = d
		d += step

	if left <= 0.0 and right <= 0.0:
		return 0.0
	return left + right


func _is_solid_road_at(p_position: Vector3) -> bool:
	var info: Vector3 = terrain.data.get_texture_id(p_position)
	if not info.is_finite():
		return false
	return int(info.x) == ROAD_TEXTURE_ID and info.z < 0.02


func _test_frame_width_is_constant() -> void:
	print("[frame width stability]")
	# If sampled frames disagree about width, the baked band wobbles even though the
	# pixel test is otherwise correct. This isolates that cause.
	var road: Terrain3DRoad = _make_arc_road()
	var frames: Array = Sampler.sample_curve(road, 1.0)
	check(frames.size() > 10, "sampled %d frames" % frames.size())

	var min_w: float = 1e9
	var max_w: float = -1e9
	for frame: Variant in frames:
		min_w = minf(min_w, frame.width)
		max_w = maxf(max_w, frame.width)
	print("      frame width range: %.3f .. %.3f" % [min_w, max_w])
	check(absf(max_w - min_w) < 0.01, "all frames report the same width (spread %.4f)" % (max_w - min_w))

	# Tangents must rotate monotonically along a bend. A wave shows as the turn
	# direction reversing repeatedly, which no amount of legitimate curvature does.
	var reversals: int = 0
	var prev_sign: int = 0
	for i: int in range(1, frames.size()):
		var a: Vector3 = frames[i - 1].tangent
		var b: Vector3 = frames[i].tangent
		var turn: float = a.signed_angle_to(b, Vector3.UP)
		if absf(turn) < 0.01:
			continue
		var s: int = int(signf(turn))
		if prev_sign != 0 and s != prev_sign:
			reversals += 1
		prev_sign = s
	print("      turn direction reversals: %d" % reversals)
	check(reversals == 0, "tangent never reverses direction (%d reversals)" % reversals)
# Verifies the road rasteriser fills every terrain pixel it covers.
#
# Regression: the earlier implementation sampled a point grid and floored each
# sample to a pixel, which left unfilled pixels ("holes" the size of a control
# point) on any diagonal path. This test walks a diagonal road and asserts the
# covered band is contiguous.
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_raster_test.gd
extends SceneTree

const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")

var failures: int = 0
var terrain: Terrain3D


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== Road raster continuity test ===")
	await process_frame
	await process_frame
	_build_terrain()

	_test_diagonal_has_no_holes()
	_test_old_algorithm_leaves_holes()
	_test_straight_writes_full_width()
	_test_uv_rotation_sane()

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


func _make_road(p_from: Vector3, p_to: Vector3, p_width: float = 8.0) -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	road.profile = RoadProfile.new()
	road.profile.width = p_width
	road.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road.profile.height_offset = 0.0
	road.profile.align_uv = true
	for position: Vector3 in [p_from, p_to]:
		var point: Terrain3DRoadPoint = Terrain3DRoadPoint.new()
		point.position = position
		road.points.push_back(point)
	return road


## True when the pixel at (x, z) was painted with the road texture.
##
## The road texture is 1, not 0: id 0 encodes "unpainted" in this format, so a road
## painted with 0 writes the same bits as empty terrain and is invisible.
func _is_road_pixel(p_x: int, p_z: int) -> bool:
	var info: Vector3 = terrain.data.get_texture_id(Vector3(float(p_x) + 0.5, 0.0, float(p_z) + 0.5))
	return int(info.x) == 1 and is_zero_approx(info.z) and info.x == info.x


func _test_diagonal_has_no_holes() -> void:
	print("[diagonal continuity]")
	# A 45 degree road: the worst case for a point-grid rasteriser, because both
	# x and z advance together and leave checkerboard gaps.
	var road: Terrain3DRoad = _make_road(Vector3(40, 0, 40), Vector3(140, 0, 140))
	var writer: Terrain3DRoadWriter = Writer.new(terrain)
	var written: int = writer.apply_road(road)
	check(written > 0, "road wrote pixels (%d)" % written)

	# Walk the centreline and require an unbroken run of road pixels along it.
	var holes: int = 0
	var samples: int = 0
	for i: int in range(45, 135):
		# Centreline of the diagonal passes through (i, i).
		var center_hit: bool = _is_road_pixel(i, i)
		samples += 1
		if not center_hit:
			holes += 1
	check(holes == 0, "centreline has no holes (%d/%d missing)" % [holes, samples])

	# Require the lateral extent to be continuous: no gaps across the width.
	#
	# Probes perpendicular to the road, not along a fixed diagonal step. The road runs
	# at 45 degrees, so stepping (+1,-1) walks exactly along its normal but with a
	# length of sqrt(2) per step; at the 8 m width boundary that overshoots by a pixel
	# and reports a false gap.
	var width_gaps: int = 0
	var probes: int = 0
	for i: int in range(60, 120, 5):
		var center: Vector2 = Vector2(float(i) + 0.5, float(i) + 0.5)
		# Unit normal of a 45 degree heading.
		var normal: Vector2 = Vector2(0.70710678, -0.70710678)
		var inside: int = 0
		var first_hit: int = -1
		var last_hit: int = -1
		for step: int in range(-8, 9):
			var world: Vector2 = center + normal * float(step) * 0.5
			var px: int = int(floor(world.x))
			var pz: int = int(floor(world.y))
			if _is_road_pixel(px, pz):
				inside += 1
				if first_hit < 0:
					first_hit = step
				last_hit = step
		probes += 1
		# Every sampled point between the first and last hit must be road.
		if first_hit >= 0:
			for step: int in range(first_hit, last_hit + 1):
				var world: Vector2 = center + normal * float(step) * 0.5
				var px: int = int(floor(world.x))
				var pz: int = int(floor(world.y))
				if not _is_road_pixel(px, pz):
					width_gaps += 1
					break
	check(width_gaps == 0, "lateral band is contiguous (%d/%d probes with gaps)" % [width_gaps, probes])


func _test_old_algorithm_leaves_holes() -> void:
	print("[old algorithm reproduces the bug]")
	# Prove the regression test is meaningful: replicate the old per-frame point
	# sampling across a *curved* path, where consecutive frames rotate their
	# lateral axis and a point grid fans out, leaving wedge-shaped gaps.
	var covered: Dictionary = {}
	var outer: float = 8.0

	# Quarter circle of radius 40 around (60, 60).
	var prev_point: Vector2 = Vector2.ZERO
	var step_deg: float = 2.0
	var deg: float = 0.0
	while deg <= 90.0:
		var angle: float = deg_to_rad(deg)
		var cx: float = 60.0 + 40.0 * cos(angle)
		var cz: float = 60.0 + 40.0 * sin(angle)
		var point: Vector2 = Vector2(cx, cz)
		# Lateral is perpendicular to the tangent; for this arc it points radially.
		var lat: Vector2 = Vector2(cos(angle), sin(angle))
		var offset: float = -outer
		while offset <= outer:
			var px: int = int(floor(cx + lat.x * offset))
			var pz: int = int(floor(cz + lat.y * offset))
			covered[Vector2i(px, pz)] = true
			offset += 1.0
		prev_point = point
		deg += step_deg

	# On the inner side of the arc the radius shrinks, so consecutive sampled
	# points converge; on the outer side they diverge. Count missing pixels along
	# the outer band.
	var holes: int = 0
	deg = 5.0
	while deg <= 85.0:
		var angle: float = deg_to_rad(deg)
		var cx: float = 60.0 + 46.0 * cos(angle)
		var cz: float = 60.0 + 46.0 * sin(angle)
		if not covered.has(Vector2i(int(floor(cx)), int(floor(cz)))):
			holes += 1
		deg += 2.0
	check(holes > 0, "old point-grid sampling leaves holes on a curve (%d)" % holes)


func _test_straight_writes_full_width() -> void:
	print("[straight width]")
	var road: Terrain3DRoad = _make_road(Vector3(20, 0, 180), Vector3(120, 0, 180), 10.0)
	var writer: Terrain3DRoadWriter = Writer.new(terrain)
	writer.apply_road(road)

	# Road is 10 m wide centred on z=180, so z 176..184 must all be road.
	var missing: int = 0
	for z: int in range(176, 185):
		if not _is_road_pixel(70, z):
			missing += 1
	check(missing == 0, "full width painted across the road (%d missing)" % missing)

	# Outside the falloff must stay untouched.
	var outside: Vector3 = terrain.data.get_texture_id(Vector3(70, 0, 195))
	check(is_zero_approx(outside.x), "outside the road is untouched")


func _test_uv_rotation_sane() -> void:
	print("[uv rotation]")
	# A diagonal road must produce a consistent, in-range rotation bucket.
	var angle_a: float = terrain.data.get_control_angle(Vector3(60.5, 0, 60.5))
	var angle_b: float = terrain.data.get_control_angle(Vector3(110.5, 0, 110.5))
	check(angle_a >= 0.0 and angle_a <= 337.5, "rotation in range (%.1f)" % angle_a)
	check(is_equal_approx(angle_a, angle_b),
		"rotation constant along a straight diagonal (%.1f vs %.1f)" % [angle_a, angle_b])
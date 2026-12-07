# Temporary smoke test for the Road feature. Run with:
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_smoke_test.gd
extends SceneTree

const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")
const Sampler: Script = preload("res://addons/terrain_3d/src/features/road/road_sampler.gd")
const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")

var failures: int = 0


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== Terrain3D Road smoke test ===")

	_test_curve_build()
	_test_sampling()
	_test_profile_evaluation()
	_test_control_encoding()
	_test_point_overrides()

	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(0 if failures == 0 else 1)


func _make_road() -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	road.profile = RoadProfile.new()
	for p: Vector3 in [Vector3(0, 0, 0), Vector3(0, 0, 20), Vector3(20, 0, 40), Vector3(20, 0, 60)]:
		var point: Terrain3DRoadPoint = Terrain3DRoadPoint.new()
		point.position = p
		road.points.push_back(point)
	return road


func _test_curve_build() -> void:
	print("[curve]")
	var road: Terrain3DRoad = _make_road()
	var curve: Curve3D = road.build_curve()
	check(curve.point_count == 4, "curve has 4 points")
	var length: float = curve.get_baked_length()
	check(length > 60.0 and length < 90.0, "baked length is plausible (%.2f m)" % length)

	# A straight corner should collapse handles.
	road.points[1].corner_mode = Terrain3DRoadPoint.CornerMode.STRAIGHT
	var sharp: Curve3D = road.build_curve()
	check(sharp.get_point_in(1).is_zero_approx(), "STRAIGHT point has zero in-handle")
	check(sharp.get_point_out(1).is_zero_approx(), "STRAIGHT point has zero out-handle")


func _test_sampling() -> void:
	print("[sampler]")
	var road: Terrain3DRoad = _make_road()
	var frames: Array = Sampler.sample_curve(road, 1.0)
	check(frames.size() >= 60, "sampled at least 60 frames (got %d)" % frames.size())

	var first: Variant = frames[0]
	var last: Variant = frames[frames.size() - 1]
	check(first.position.is_equal_approx(Vector3(0, 0, 0)), "first frame is at the start point")
	check(last.position.distance_to(Vector3(20, 0, 60)) < 0.01, "last frame is at the end point")

	var monotonic: bool = true
	for i: int in range(1, frames.size()):
		if frames[i].distance <= frames[i - 1].distance:
			monotonic = false
			break
	check(monotonic, "arc length is monotonically increasing")

	# Tangents must be horizontal.
	var all_horizontal: bool = true
	for frame: Variant in frames:
		if absf(frame.tangent.y) > 1e-5:
			all_horizontal = false
			break
	check(all_horizontal, "all tangents are horizontal")

	# Lateral must be perpendicular to tangent.
	var perpendicular: bool = true
	for frame: Variant in frames:
		if absf(frame.tangent.dot(frame.lateral)) > 1e-4:
			perpendicular = false
			break
	check(perpendicular, "lateral is perpendicular to tangent")


func _test_profile_evaluation() -> void:
	print("[profile]")
	var prof: Terrain3DRoadProfile = RoadProfile.new()
	prof.width = 8.0
	prof.shoulder_width = 1.0
	prof.gutter = Vector2(1.0, 0.5)
	prof.edge_margin = 1.0
	prof.edge_falloff = 2.0

	# Center of the road.
	var center: Dictionary = Writer.evaluate_profile(prof, 0.0, prof.width)
	check(center["is_road"], "center offset is road surface")
	check(center["road_weight"] == 1.0, "center road weight is 1")
	check(center["blend_weight"] == 0.0, "center blend weight is 0")
	check(center["apply_height"], "center applies height")

	# Lanes: everything inside width/2 minus the shoulder band.
	# width = 8, shoulder = 1, so lanes span 0..3 m and shoulder spans 3..4 m.
	var lane: Dictionary = Writer.evaluate_profile(prof, 2.9, prof.width)
	check(lane["is_road"], "2.9m offset is a paved lane")
	check(is_equal_approx(lane["height_delta"], 0.0), "lane has no shoulder drop")

	# Shoulder: still pavement, but dropped by the camber amount.
	var shoulder: Dictionary = Writer.evaluate_profile(prof, 3.5, prof.width)
	check(shoulder["is_road"], "3.5m offset is the shoulder, still pavement")
	check(shoulder["road_weight"] == 1.0, "shoulder still writes the road texture")

	# The pavement must actually end at width/2. This is the invariant that was broken:
	# shoulder_width used to be added on top of half-width, so an 8 m road baked 10 m.
	var past_edge: Dictionary = Writer.evaluate_profile(prof, 4.2, prof.width)
	check(not past_edge["is_road"],
		"4.2m offset is past width/2 - shoulder is inside width, not extra")

	# Gutter starts immediately after width/2.
	var gutter: Dictionary = Writer.evaluate_profile(prof, 4.5, prof.width)
	check(gutter["height_delta"] < 0.0, "gutter height delta is negative")

	# Falloff must fade toward the original terrain and eventually stop.
	# With falloff_ease = -1.5 (default) the curve starts fast, so most of the
	# drop happens early. Sample mid-way rather than assuming a linear ramp.
	var mid_falloff: float = prof.get_flat_half_width() + prof.edge_margin + prof.edge_falloff * 0.5
	var far: Dictionary = Writer.evaluate_profile(prof, mid_falloff, prof.width)
	check(not far["apply_control"], "far falloff does not touch control map")
	check(far["falloff_weight"] > 0.0 and far["falloff_weight"] < 1.0, "far falloff is partial")

	# Beyond the outer edge nothing happens.
	var outside: Dictionary = Writer.evaluate_profile(prof, 20.0, prof.width)
	check(not outside["apply_height"], "outside profile does not apply height")

	# falloff_weight blends toward the road height, so it must DECREASE outward
	# and hit zero at the outer edge.
	var prev: float = 2.0
	var monotonic: bool = true
	var offset: float = prof.get_flat_half_width() + prof.edge_margin + 0.01
	while offset < prof.get_outer_half_width():
		var sample: Dictionary = Writer.evaluate_profile(prof, offset, prof.width)
		if sample["falloff_weight"] > prev:
			monotonic = false
			break
		prev = sample["falloff_weight"]
		offset += 0.1
	check(monotonic, "falloff weight decreases monotonically outward")
	var last: Dictionary = Writer.evaluate_profile(prof, prof.get_outer_half_width() - 0.001, prof.width)
	check(last["falloff_weight"] > 0.0 and last["falloff_weight"] < 0.05, "falloff weight approaches zero at the outer edge")


func _test_control_encoding() -> void:
	print("[control encoding]")
	var bits: int = 0
	bits = Writer._set_base(bits, 5)
	bits = Writer._set_overlay(bits, 7)
	bits = Writer._set_blend(bits, 128)
	bits = Writer._set_uv_rotation(bits, 9)
	bits = Writer._set_uv_scale(bits, 0)

	check(Terrain3DUtil.get_base(Terrain3DUtil.as_uint(Terrain3DUtil.as_float(bits))) == 5, "base id round-trips")
	check(Terrain3DUtil.get_overlay(Terrain3DUtil.as_uint(Terrain3DUtil.as_float(bits))) == 7, "overlay id round-trips")
	check(Terrain3DUtil.get_blend(Terrain3DUtil.as_uint(Terrain3DUtil.as_float(bits))) == 128, "blend round-trips")
	check(Terrain3DUtil.get_uv_rotation(Terrain3DUtil.as_uint(Terrain3DUtil.as_float(bits))) == 9, "uv rotation round-trips")

	# Tangent to UV index matches Terrain3D's Paint tool convention:
	#   angle = Vector2(-tangent.x, tangent.z).angle()
	#   bucket = round(((deg + 450) mod 360) / 22.5)
	# Two tangents 90 degrees apart must land 4 buckets apart.
	var a: Vector3 = Vector3(1, 0, 0)
	var b: Vector3 = Vector3(0, 0, 1)
	var a_index: int = Writer._tangent_uv_index(a)
	var b_index: int = Writer._tangent_uv_index(b)
	var delta: int = (b_index - a_index + 16) % 16
	check(delta == 4 or delta == 12, "90 degree turn shifts the UV bucket by 4 (got %d)" % delta)

	# The bucket must always be in range even for degenerate input.
	check(Writer._tangent_uv_index(Vector3.ZERO) >= 0, "zero tangent yields a valid bucket")

	# The transition ring must fade from the terrain's own texture to the road
	# surface. It used to write road_texture_id into both base and overlay, which
	# made `blend` a no-op: mixing a texture with itself renders as that texture,
	# so the only visible edge was a one-texel step. That is the sawtooth reported
	# on a 1 m road, and why Spray (which leaves base alone) looked smooth.
	var writer: Terrain3DRoadWriter = Writer.new(null)
	var profile: Terrain3DRoadProfile = RoadProfile.new()
	profile.road_texture_id = 4
	var surface: Dictionary = {
		"road_weight": 1.0, "blend_weight": 0.0, "is_road": true,
	}
	var ring: Dictionary = {
		"road_weight": 0.0, "blend_weight": 0.5, "is_road": false,
	}
	var context: Dictionary = {"tangent": Vector3.FORWARD}

	# Terrain sitting at texture 2 (say, sand) before the road is applied.
	var terrain_bits: int = Terrain3DUtil.enc_base(2) | Terrain3DUtil.enc_overlay(2)

	var surface_bits: int = writer._encode_control(terrain_bits, context, surface, profile)
	var ring_bits: int = writer._encode_control(terrain_bits, context, ring, profile)

	check(Terrain3DUtil.get_base(surface_bits) == 4, "pavement uses the road texture")
	check(Terrain3DUtil.get_overlay(surface_bits) == 4,
		"pavement overlay is also the road texture")
	check(Terrain3DUtil.get_blend(surface_bits) == 0, "pavement clears the blend")

	# The ring keeps the terrain's texture in base and puts the road in overlay, so
	# main.glsl mixes two DIFFERENT textures. Writing the road id into both would
	# make the blend invisible.
	check(Terrain3DUtil.get_base(ring_bits) == 2,
		"edge ring keeps the terrain base (got %d, expected 2)" %
			Terrain3DUtil.get_base(ring_bits))
	check(Terrain3DUtil.get_overlay(ring_bits) == 4,
		"edge ring puts the road texture in overlay (got %d, expected 4)" %
			Terrain3DUtil.get_overlay(ring_bits))
	check(Terrain3DUtil.get_base(ring_bits) != Terrain3DUtil.get_overlay(ring_bits),
		"edge ring base and overlay differ, so blend is visible")
	check(Terrain3DUtil.get_blend(ring_bits) == 128,
		"edge ring carries the blend weight (got %d, expected 128)" %
			Terrain3DUtil.get_blend(ring_bits))

	# The autoshader bit must be cleared on ring pixels too. When set, auto_shader.glsl
	# throws away these ids entirely and substitutes its own textures, which is how a
	# dirt road ended up with a green halo.
	check(not Terrain3DUtil.is_auto(ring_bits),
		"edge ring clears the autoshader bit")
	check(not Terrain3DUtil.is_auto(surface_bits),
		"pavement clears the autoshader bit")

	# Edge texture id 0 is a real asset, not "unset". Treating it as unset silently
	# painted the wrong texture - the same bug class as the texture-id fallback that
	# made roads invisible.
	profile.road_texture_id = 0
	var zero_bits: int = writer._encode_control(terrain_bits, context, ring, profile)
	check(Terrain3DUtil.get_overlay(zero_bits) == 0, "road_texture_id 0 is honoured, not replaced")


func _test_point_overrides() -> void:
	print("[point overrides]")
	var road: Terrain3DRoad = _make_road()
	road.profile.width = 4.0
	road.points[1].width_override = 10.0

	check(is_equal_approx(road.get_width_at(0), 4.0), "point 0 inherits profile width")
	check(is_equal_approx(road.get_width_at(1), 10.0), "point 1 overrides width")

	# Sampled width must interpolate between the two points, not jump.
	var frames: Array = Sampler.sample_curve(road, 1.0)
	var widths_increase: bool = false
	for i: int in range(1, frames.size()):
		if frames[i].width > frames[i - 1].width + 1e-4:
			widths_increase = true
			break
	check(widths_increase, "width interpolates across the segment")

	# Curvature limiting must re-aim the tangent field without displacing the road.
	#
	# The limiter used to rebuild frame positions from a clamped heading, which moved a
	# hairpin's end by 19.9 m and desynchronised the baked surface from the control
	# points and the drawn path. The invariant that matters is that positions survive:
	# if they move, the road is no longer centred on the path the user drew.
	var hairpin: Terrain3DRoad = RoadData.new()
	hairpin.profile = RoadProfile.new()
	hairpin.profile.max_curvature = 0.05
	for p: Vector3 in [Vector3(0, 0, 0), Vector3(0, 0, 10), Vector3(0.2, 0, 10.2), Vector3(0, 0, 0.4)]:
		var point: Terrain3DRoadPoint = Terrain3DRoadPoint.new()
		point.position = p
		hairpin.points.push_back(point)

	var sharp_frames: Array = Sampler.sample_curve(hairpin, 1.0)
	var before_positions: Array[Vector3] = []
	for frame: Variant in sharp_frames:
		before_positions.push_back(frame.position)

	Sampler.limit_curvature(sharp_frames, hairpin.profile.max_curvature)

	var worst_shift: float = 0.0
	for i: int in sharp_frames.size():
		var moved: float = before_positions[i].distance_to(sharp_frames[i].position)
		worst_shift = maxf(worst_shift, moved)
	check(worst_shift < 1e-4,
		"curvature limiter never moves the path (worst shift %.4f m)" % worst_shift)

	# The limiter must still do its job: cap the heading change per step.
	var worst_turn: float = 0.0
	for i: int in range(1, sharp_frames.size()):
		var step_length: float = maxf(
			sharp_frames[i - 1].position.distance_to(sharp_frames[i].position), 1e-4)
		var turn: float = absf((sharp_frames[i - 1].tangent as Vector3)
			.signed_angle_to(sharp_frames[i].tangent, Vector3.UP)) / step_length
		worst_turn = maxf(worst_turn, turn)
	check(worst_turn <= hairpin.profile.max_curvature + 1e-3,
		"curvature limiter caps heading change (%.4f <= %.4f)" % [worst_turn, hairpin.profile.max_curvature])


func _max_curvature(p_frames: Array) -> float:
	var worst: float = 0.0
	for i: int in range(1, p_frames.size() - 1):
		var a: Vector3 = p_frames[i - 1].position
		var b: Vector3 = p_frames[i].position
		var c: Vector3 = p_frames[i + 1].position
		var ab: Vector3 = b - a
		var bc: Vector3 = c - b
		var len_ab: float = ab.length()
		var len_bc: float = bc.length()
		if len_ab < 1e-5 or len_bc < 1e-5:
			continue
		var angle: float = absf(ab.normalized().signed_angle_to(bc.normalized(), Vector3.UP))
		worst = maxf(worst, angle / ((len_ab + len_bc) * 0.5))
	return worst
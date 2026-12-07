# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Pure geometry helpers that turn a road's control points into road surface
# frames and footprints.
#
# Everything here is static and side-effect free so it can be unit tested
# without an editor or a Terrain3D instance.
@tool
class_name Terrain3DRoadSampler
extends RefCounted

## One sample along the road centerline.
class Frame extends RefCounted:
	## World position on the centerline.
	var position: Vector3 = Vector3.ZERO
	## Normalized horizontal tangent.
	var tangent: Vector3 = Vector3.FORWARD
	## Normalized horizontal lateral axis (tangent rotated -90 deg around Y).
	var lateral: Vector3 = Vector3.RIGHT
	## Distance along the curve in meters.
	var distance: float = 0.0
	## Normalized position along the curve, 0..1.
	var t: float = 0.0
	## Interpolated road width at this sample.
	var width: float = 4.0
	## Interpolated height offset at this sample.
	var height_offset: float = 0.0
	## Interpolated relief scale at this sample.
	var relief_scale: float = 1.0
	## Index of the control point segment this sample belongs to.
	var segment: int = 0
	## Position of the road surface centerline after elevation is resolved.
	var surface_height: float = 0.0


## Samples a road's curve into frames.
##
## p_step is the desired arc-length spacing in meters. Samples are always
## placed at both endpoints so adjacent roads share exact seam positions.
##
## Tangents are computed from neighbouring sample positions in a second pass, not
## from a fixed epsilon around each point. A fixed epsilon smaller than the sample
## spacing amplifies interpolation noise: with a 1 m step and a 0.12 m epsilon the
## tangent jumped by up to 16 degrees between neighbouring frames, which swung the
## lateral axis and made the baked road edge wobble.
static func sample_curve(p_road: Terrain3DRoad, p_step: float) -> Array[Frame]:
	var frames: Array[Frame] = []
	var curve: Curve3D = p_road.build_curve()
	var length: float = curve.get_baked_length()
	if length <= 0.0:
		return frames

	var prof: Terrain3DRoadProfile = p_road.get_profile()
	var step: float = maxf(p_step, 0.01)
	var count: int = maxi(2, ceili(length / step) + 1)
	var point_count: int = p_road.points.size()

	# Where each control point actually sits along the baked curve, in meters.
	#
	# Per-point width and height overrides used to be placed by t * (point_count - 1),
	# i.e. assuming control points are spread evenly by arc length. They are not: a
	# Catmull-Rom curve accelerates and decelerates between handles, so a point could
	# sit well away from its assumed fraction. A width override then took effect at the
	# wrong place and the band visibly pinched and swelled. Asking the curve for each
	# point's real offset removes the guess.
	var point_offsets: PackedFloat32Array = control_point_offsets(p_road, curve)

	# Pass 1: positions and per-frame values.
	for i: int in count:
		var t: float = float(i) / float(count - 1)
		var distance: float = length * t
		var pos: Vector3 = curve.sample_baked(distance, false)

		var frame: Frame = Frame.new()
		frame.position = pos
		frame.distance = distance
		frame.t = t
		frame.segment = segment_for_offset(point_offsets, distance)

		var seg_index: int = frame.segment
		var blend: float = 0.0
		var seg_start: float = point_offsets[seg_index]
		var seg_end: float = point_offsets[mini(seg_index + 1, point_count - 1)]
		var seg_length: float = seg_end - seg_start
		if seg_length > 1e-5:
			blend = clampf((distance - seg_start) / seg_length, 0.0, 1.0)

		frame.width = _lerp_point_value(p_road, seg_index, blend, "width", prof.width)
		frame.height_offset = _lerp_point_value(p_road, seg_index, blend, "height_offset", prof.height_offset)
		frame.relief_scale = _lerp_point_value(p_road, seg_index, blend, "relief_scale", 1.0)
		frames.push_back(frame)

	# Pass 2: tangents from the sample positions themselves, then smooth them.
	_derive_tangents(frames)
	return frames


## Arc-length offset of every control point along the baked curve.
##
## Points are clamped to their neighbours so rounding can never produce a decreasing
## sequence, which would make the blend factor negative or divide by zero.
## Fills in tangent and lateral for every frame using neighbouring positions.
##
## The raw central difference of sampled positions is already far smoother than a
## fixed-epsilon curve probe. One light smoothing pass removes the remaining
## per-sample jitter without rounding the real bend away.
static func _derive_tangents(p_frames: Array[Frame]) -> void:
	var count: int = p_frames.size()
	if count < 2:
		if count == 1:
			p_frames[0].tangent = Vector3.FORWARD
			p_frames[0].lateral = Vector3.RIGHT
		return

	var raw: Array[Vector3] = []
	raw.resize(count)
	for i: int in count:
		var before: Vector3 = p_frames[maxi(i - 1, 0)].position
		var after: Vector3 = p_frames[mini(i + 1, count - 1)].position
		var dir: Vector3 = after - before
		dir.y = 0.0
		if dir.length_squared() < 1e-8:
			# Degenerate step: inherit from the previous frame later.
			raw[i] = Vector3.ZERO
		else:
			raw[i] = dir.normalized()

	# Fill any degenerate entries from their neighbours.
	for i: int in count:
		if (raw[i] as Vector3).length_squared() > 1e-8:
			continue
		var fallback: Vector3 = Vector3.FORWARD
		if i > 0 and (raw[i - 1] as Vector3).length_squared() > 1e-8:
			fallback = raw[i - 1]
		elif i + 1 < count and (raw[i + 1] as Vector3).length_squared() > 1e-8:
			fallback = raw[i + 1]
		raw[i] = fallback

	# One Laplacian pass over the headings, endpoints pinned.
	var smoothed: Array[Vector3] = raw.duplicate()
	const WEIGHT: float = 0.5
	for i: int in range(1, count - 1):
		var blended: Vector3 = (raw[i] + (raw[i - 1] + raw[i + 1]) * 0.5) * 0.5
		blended.y = 0.0
		if blended.length_squared() > 1e-8:
			smoothed[i] = raw[i].lerp(blended.normalized(), WEIGHT).normalized()

	for i: int in count:
		var tangent: Vector3 = smoothed[i]
		tangent.y = 0.0
		if tangent.length_squared() < 1e-8:
			tangent = Vector3.FORWARD
		tangent = tangent.normalized()
		p_frames[i].tangent = tangent
		p_frames[i].lateral = Vector3(-tangent.z, 0.0, tangent.x).normalized()


## Arc-length offset of every control point along the baked curve.
##
## Public so the writer can place per-point height overrides with the exact same
## mapping sampling uses. Points are clamped to their neighbours so rounding can never
## produce a decreasing sequence, which would make the blend factor negative or divide
## by zero.
static func control_point_offsets(p_road: Terrain3DRoad, p_curve: Curve3D = null) -> PackedFloat32Array:
	var offsets: PackedFloat32Array = PackedFloat32Array()
	if p_road.points.is_empty():
		return offsets

	var curve: Curve3D = p_curve if p_curve != null else p_road.build_curve()
	var length: float = curve.get_baked_length()
	if length <= 0.0:
		return offsets

	offsets.resize(p_road.points.size())
	var previous: float = 0.0
	for i: int in p_road.points.size():
		var point: Terrain3DRoadPoint = p_road.points[i]
		if point == null:
			offsets[i] = previous
			continue
		var offset: float = curve.get_closest_offset(point.position)
		offset = clampf(offset, previous, length)
		offsets[i] = offset
		previous = offset

	# The last point must land exactly on the end of the curve, or the final segment
	# would be zero length and its overrides would never blend in.
	if offsets.size() > 0:
		offsets[offsets.size() - 1] = length
	return offsets


## Which control point segment an arc-length distance falls into.
##
## Uses the measured per-point offsets, not an even division of t, so a point that sits
## early or late along the curve still owns the samples on its own side.
static func segment_for_offset(p_offsets: PackedFloat32Array, p_distance: float) -> int:
	var count: int = p_offsets.size()
	if count < 2:
		return 0
	for i: int in range(count - 1):
		if p_distance <= p_offsets[i + 1]:
			return i
	return count - 2


## Interpolates a per-point value between the two points of a segment.
static func _lerp_point_value(p_road: Terrain3DRoad, p_segment: int, p_blend: float, p_field: String, p_default: float) -> float:
	var points: Array = p_road.points
	if points.is_empty():
		return p_default

	var index: int = clampi(p_segment, 0, points.size() - 1)
	var next_index: int = mini(index + 1, points.size() - 1)

	var current: Terrain3DRoadPoint = points[index]
	var next: Terrain3DRoadPoint = points[next_index]

	var a: float = _point_field(current, p_field, p_default)
	var b: float = _point_field(next, p_field, p_default)
	return lerpf(a, b, p_blend)


static func _point_field(p_point: Terrain3DRoadPoint, p_field: String, p_default: float) -> float:
	match p_field:
		"width":
			return p_point.width_override if p_point.width_override > 0.0 else p_default
		"height_offset":
			return p_point.height_offset_override if p_point.override_height_offset else p_default
		"relief_scale":
			return p_point.relief_scale_override if p_point.override_relief else 1.0
		_:
			return p_default


## Limits the turn rate between consecutive frames.
##
## Curvature is turn angle per meter.
##
## This does NOT move any frame's position. An earlier version walked the path forward
## and rebuilt every position from a clamped heading, which on a hairpin moved the end
## of the road by 19.9 m. That silently desynchronised three things that must agree:
## the control points the user placed and edits, the centreline the overlay draws, and
## the centreline the writer bakes. The result was a surface that was not centred on its
## own path, and widths that drifted because per-point overrides are interpolated by
## arc-length position, which the rebuild changed.
##
## Instead the limiting is applied where it is meaningful without displacing anything:
## the tangent field. A frame whose heading turns faster than the limit is re-aimed
## between its neighbours, the same way the tangent pass already smooths headings.
## Because positions stay put, the road keeps its exact extent and its control points
## keep their exact positions.
##
## p_max_curvature is in radians per meter. 0 means "dead straight".
##
## p_road is optional. When supplied, samples owned by a control point whose
## corner_mode is FREE are exempted: FREE is documented as "ignore the curvature
## limit", and without this check that mode was declaration-only.
static func limit_curvature(p_frames: Array[Frame], p_max_curvature: float,
		p_road: Terrain3DRoad = null) -> void:
	var count: int = p_frames.size()
	if count < 3:
		return

	if p_max_curvature <= 0.0:
		# Dead straight is the only case where changing geometry is the documented
		# intent: the caller explicitly asked for a straight line between the ends.
		_straighten(p_frames)
		return

	# Rewrite the tangent field so no step exceeds the limit, then rebuild lateral axes.
	# Positions are never touched.
	var max_turn_total: float = p_max_curvature * _polyline_length(p_frames)
	if max_turn_total >= PI:
		return # Constraint cannot bind.

	var free_segments: PackedByteArray = PackedByteArray()
	if p_road != null:
		free_segments = _free_segments(p_road, p_frames)

	var headings: Array[Vector3] = []
	headings.resize(count)
	for i: int in count:
		headings[i] = p_frames[i].tangent

	var prev: Vector3 = headings[0]
	for i: int in range(1, count):
		var step_length: float = maxf(
			p_frames[i - 1].position.distance_to(p_frames[i].position), 1e-4)
		var max_turn: float = p_max_curvature * step_length
		var turn: float = prev.signed_angle_to(headings[i], Vector3.UP)
		if not free_segments.is_empty():
			var seg: int = p_frames[i].segment
			if seg >= 0 and seg < free_segments.size() and free_segments[seg] == 1:
				# FREE corner: let the tangent follow the sampled curve exactly.
				prev = headings[i]
				continue
		var clamped: float = clampf(turn, -max_turn, max_turn)
		prev = prev.rotated(Vector3.UP, clamped).normalized()
		headings[i] = prev

	for i: int in count:
		p_frames[i].tangent = headings[i]
		p_frames[i].lateral = Vector3(-headings[i].z, 0.0, headings[i].x).normalized()


## One entry per control-point segment: 1 when that segment's corner is FREE.
static func _free_segments(p_road: Terrain3DRoad, p_frames: Array[Frame]) -> PackedByteArray:
	var out: PackedByteArray = PackedByteArray()
	var point_count: int = p_road.get_point_count()
	if point_count < 2:
		return out
	out.resize(point_count - 1)
	out.fill(0)
	for i: int in range(point_count - 1):
		var point: Terrain3DRoadPoint = p_road.points[i]
		if point != null and point.corner_mode == Terrain3DRoadPoint.CornerMode.FREE:
			out[i] = 1
	return out


static func _polyline_length(p_frames: Array[Frame]) -> float:
	var total: float = 0.0
	for i: int in range(1, p_frames.size()):
		total += p_frames[i - 1].position.distance_to(p_frames[i].position)
	return total


## Collapses the path to a straight line between its endpoints.
static func _straighten(p_frames: Array[Frame]) -> void:
	var count: int = p_frames.size()
	if count < 2:
		return
	var start: Vector3 = p_frames[0].position
	var end: Vector3 = p_frames[count - 1].position
	for i: int in count:
		p_frames[i].position = start.lerp(end, float(i) / float(count - 1))
	refresh_axes(p_frames)


## Recomputes tangent/lateral/distance/t from positions.
static func refresh_axes(p_frames: Array[Frame]) -> void:
	var count: int = p_frames.size()
	if count < 2:
		return
	var total: float = 0.0
	for i: int in count:
		if i > 0:
			total += p_frames[i - 1].position.distance_to(p_frames[i].position)
		p_frames[i].distance = total

	for i: int in count:
		var before: Vector3 = p_frames[maxi(i - 1, 0)].position
		var after: Vector3 = p_frames[mini(i + 1, count - 1)].position
		var tangent: Vector3 = after - before
		tangent.y = 0.0
		if tangent.length_squared() < 1e-8:
			tangent = Vector3.FORWARD
		tangent = tangent.normalized()
		p_frames[i].tangent = tangent
		p_frames[i].lateral = Vector3(-tangent.z, 0.0, tangent.x).normalized()
		p_frames[i].t = float(i) / float(maxi(count - 1, 1))


## Move each interior point toward the midpoint of its neighbors, keeping the
## point count constant.
##
## This is a Laplacian smoother, not a subdivision scheme. Chaikin (which the
## earlier version used) doubles the point count on every pass, so a 30 point
## stroke with `smooth = 3` became 240 points, which both defeats `simplify` and
## makes manual editing impossible.
##
## Endpoints are pinned so the road keeps its exact start and end.
##
## Why this matters for the road edge: after simplify() a hand stroke can be left
## with only a handful of widely spaced points. Catmull-Rom through sparse points
## bends between them, and the baked border then reads as a wave. Smoothing the
## points keeps the polyline itself gentle, so the curve has less to overshoot.
static func smooth_points(p_points: Array[Vector3], p_passes: int) -> Array[Vector3]:
	var current: Array[Vector3] = p_points.duplicate()
	if current.size() < 3 or p_passes <= 0:
		return current

	# 0.5 is the standard Laplacian weight: strong enough to remove hand jitter,
	# gentle enough that repeated passes converge instead of collapsing the path.
	const WEIGHT: float = 0.5
	for _pass: int in p_passes:
		var copy: Array[Vector3] = current.duplicate()
		for i: int in range(1, current.size() - 1):
			var midpoint: Vector3 = (copy[i - 1] + copy[i + 1]) * 0.5
			current[i] = copy[i].lerp(midpoint, WEIGHT)
	return current


## Douglas-Peucker simplification.
##
## Removes points that lie within p_tolerance meters of the line between their
## surviving neighbors. Shape features (corners, hairpins) are preserved far
## better than an arc-length filter, which tends to delete exactly the points
## that define a bend.
##
## The first and last points are always kept.
static func simplify_points(p_points: Array[Vector3], p_tolerance: float) -> Array[Vector3]:
	if p_tolerance <= 0.0 or p_points.size() < 3:
		return p_points.duplicate()

	var keep: PackedByteArray = PackedByteArray()
	keep.resize(p_points.size())
	keep.fill(0)
	keep[0] = 1
	keep[p_points.size() - 1] = 1

	_douglas_peucker(p_points, 0, p_points.size() - 1, p_tolerance, keep)

	var result: Array[Vector3] = []
	for i: int in p_points.size():
		if keep[i] == 1:
			result.push_back(p_points[i])
	return result


static func _douglas_peucker(p_points: Array[Vector3], p_first: int, p_last: int,
		p_tolerance: float, r_keep: PackedByteArray) -> void:
	if p_last <= p_first + 1:
		return

	var a: Vector3 = p_points[p_first]
	var b: Vector3 = p_points[p_last]
	var worst_index: int = -1
	var worst_distance: float = 0.0

	for i: int in range(p_first + 1, p_last):
		var distance: float = _point_segment_distance(p_points[i], a, b)
		if distance > worst_distance:
			worst_distance = distance
			worst_index = i

	if worst_index == -1 or worst_distance <= p_tolerance:
		return

	r_keep[worst_index] = 1
	_douglas_peucker(p_points, p_first, worst_index, p_tolerance, r_keep)
	_douglas_peucker(p_points, worst_index, p_last, p_tolerance, r_keep)


## Perpendicular distance from a point to the segment a-b.
static func _point_segment_distance(p_point: Vector3, p_a: Vector3, p_b: Vector3) -> float:
	var ab: Vector3 = p_b - p_a
	var length_sq: float = ab.length_squared()
	if length_sq < 1e-9:
		return p_point.distance_to(p_a)
	var t: float = clampf((p_point - p_a).dot(ab) / length_sq, 0.0, 1.0)
	return p_point.distance_to(p_a + ab * t)


## World-space axis aligned bounds of all frames, expanded by p_padding.
static func get_bounds(p_frames: Array[Frame], p_padding: float) -> AABB:
	if p_frames.is_empty():
		return AABB()
	var box: AABB = AABB(p_frames[0].position, Vector3.ZERO)
	for frame: Frame in p_frames:
		box = box.expand(frame.position)
	box = box.grow(p_padding)
	return box
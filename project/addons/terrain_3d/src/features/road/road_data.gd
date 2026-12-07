# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# A single road: control points plus the profile that describes its surface.
#
# Roads are stored one-per-file under `<data_directory>/roads/road_XXX.res` and
# saved with FLAG_COMPRESS, matching how Terrain3DRegion files are written.
#
# Control points use Terrain3DRoadPoint, a separate script. An inner class cannot be
# used here: `Array[InnerClass]` does not survive serialisation, and the array comes
# back empty on load.
@tool
class_name Terrain3DRoad
extends Resource

## Human readable name, shown in the dock.
@export var name: String = "Road"
## Surface definition. Shared between roads when desired.
@export var profile: Terrain3DRoadProfile
## Point overrides, in curve order.
@export var points: Array[Terrain3DRoadPoint] = []
## Original map pixels captured before the first apply, used to rebuild the
## terrain from scratch. Keys are region locations, values are Dictionaries of
## Image per map type. Kept in the .res file so edits survive an editor restart.
@export var baseline: Dictionary = {}
## Version of the road data format, for future migrations.
@export var version: int = 2


func get_point_count() -> int:
	return points.size()


func get_profile() -> Terrain3DRoadProfile:
	if profile == null:
		profile = Terrain3DRoadProfile.new()
	return profile


## Road width at the given point index, falling back to the profile width.
func get_width_at(p_index: int) -> float:
	var prof: Terrain3DRoadProfile = get_profile()
	if p_index < 0 or p_index >= points.size():
		return prof.width
	var point: Terrain3DRoadPoint = points[p_index]
	if point == null or point.width_override <= 0.0:
		return prof.width
	return point.width_override


## Creates a control point at p_position. Use this instead of constructing
## Terrain3DRoadPoint directly so the point type stays consistent.
static func make_point(p_position: Vector3) -> Terrain3DRoadPoint:
	var point: Terrain3DRoadPoint = Terrain3DRoadPoint.new()
	point.position = p_position
	return point


## Builds a Curve3D from the control points, honoring corner modes.
func build_curve() -> Curve3D:
	var curve: Curve3D = Curve3D.new()
	var count: int = points.size()
	if count == 0:
		return curve

	var prof: Terrain3DRoadProfile = get_profile()
	for i: int in count:
		var point: Terrain3DRoadPoint = points[i]
		if point == null:
			continue
		curve.add_point(point.position)

	if curve.point_count < 2:
		return curve

	if curve.point_count < 3:
		for i: int in curve.point_count:
			curve.set_point_in(i, Vector3.ZERO)
			curve.set_point_out(i, Vector3.ZERO)
		return curve

	# Catmull-Rom handles, normalised to the local segment length.
	#
	# The textbook handle is (next - prev) * tension / 6, which is only proportional
	# to the spacing when control points are evenly distributed. After simplify()
	# they are not: a short segment between two long neighbours gets a handle
	# several times its own length, the curve overshoots, and the baked border shows
	# as a repeating wave. Scaling the handle by the mean length of the two adjoining
	# segments bounds the overshoot to the local spacing.
	var tension: float = clampf(prof.tension, 0.0, 1.0)
	var valid: Array[Terrain3DRoadPoint] = []
	for point: Terrain3DRoadPoint in points:
		if point != null:
			valid.push_back(point)
	var valid_count: int = valid.size()

	for i: int in valid_count:
		var point: Terrain3DRoadPoint = valid[i]
		if point == null:
			continue

		# curve index follows insertion order, which matches `valid`.
		if point.corner_mode == Terrain3DRoadPoint.CornerMode.STRAIGHT:
			curve.set_point_in(i, Vector3.ZERO)
			curve.set_point_out(i, Vector3.ZERO)
			continue

		var here: Vector3 = point.position
		var prev: Vector3 = valid[maxi(i - 1, 0)].position
		var next: Vector3 = valid[mini(i + 1, valid_count - 1)].position

		var span: Vector3 = next - prev
		span.y = 0.0
		var span_length: float = span.length()

		var len_prev: float = here.distance_to(prev)
		var len_next: float = here.distance_to(next)
		var local_length: float = 0.0
		if len_prev > 1e-4 and len_next > 1e-4:
			local_length = (len_prev + len_next) * 0.5
		elif len_prev > 1e-4:
			local_length = len_prev
		elif len_next > 1e-4:
			local_length = len_next

		# Handle length is a third of the local spacing, scaled by tension. At
		# tension 0 the handles collapse to zero and the path becomes a polyline.
		var handle_length: float = local_length * (tension / 3.0)
		if span_length < 1e-5 or handle_length < 1e-5:
			curve.set_point_in(i, Vector3.ZERO)
			curve.set_point_out(i, Vector3.ZERO)
			continue

		var dir: Vector3 = span * (handle_length / span_length)
		curve.set_point_in(i, -dir)
		curve.set_point_out(i, dir)

	return curve
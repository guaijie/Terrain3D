# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Screen-space overlay for the road tool.
#
# The earlier implementation drew the path with MeshInstance3D nodes inside the
# edited scene. That depends on internal-node rendering, material depth settings
# and a surface lift all agreeing, and when any of them disagrees the overlay is
# simply invisible.
#
# This draws through EditorPlugin._forward_3d_draw_over_viewport instead. That is
# the editor's own overlay layer: it is always drawn on top of the 3D viewport,
# it cannot be occluded, and every size is in pixels so the path keeps a constant
# on-screen thickness and the handles keep a constant screen size.
@tool
class_name Terrain3DRoadOverlay2D
extends RefCounted

const Sampler: Script = preload("res://addons/terrain_3d/src/features/road/road_sampler.gd")

## Centreline thickness in pixels.
const PATH_WIDTH_PX: float = 2.5
## Arc-length spacing used when drawing the centreline, in meters.
##
## The overlay must show the same line the surface is baked from. Before this the
## overlay joined the control points with straight chords, while the writer sampled a
## Catmull-Rom curve through them: on a bend the two lines diverged by up to 0.42 m,
## which is wider than a narrow road's half-width. The painted surface then looked
## offset from the drawn path even though both were "correct". Drawing the sampled
## curve removes that class of mismatch entirely.
const PATH_SAMPLE_STEP: float = 1.0

const COLOR_PATH: Color = Color(1.0, 1.0, 1.0, 0.95)
const COLOR_PATH_DIM: Color = Color(1.0, 1.0, 1.0, 0.40)
const COLOR_PATH_SELECTED: Color = Color(1.0, 0.76, 0.31, 1.0)

## Control point radius in pixels. Constant on screen, which is what makes the
## path readable at any zoom level.
const POINT_RADIUS_PX: float = 4.5
const POINT_RADIUS_SELECTED_PX: float = 6.5
const COLOR_POINT: Color = Color(0.90, 0.90, 0.95, 1.0)
const COLOR_POINT_DIM: Color = Color(0.90, 0.90, 0.95, 0.45)
const COLOR_POINT_SELECTED: Color = Color(1.0, 0.76, 0.31, 1.0)

## End handle radius and distance from the end point, both in pixels.
const HANDLE_RADIUS_PX: float = 5.0
const HANDLE_DISTANCE_PX: float = 26.0
const COLOR_HANDLE: Color = Color(0.40, 0.85, 1.0, 1.0)

## Optional call counter used by tests.
##
## GDScript cannot override Control.draw_line() and friends, so tests cannot
## intercept real draw calls. Instead every painter increments a counter on this
## dictionary when one is supplied, which proves the drawing path ran and how many
## primitives it emitted.
static var _counter: Dictionary = {}


## Resets the shared counter and returns it. Tests hold onto the dictionary.
static func begin_count() -> Dictionary:
	_counter = {"lines": 0, "circles": 0, "rects": 0, "polygons": 0}
	return _counter


## Draws everything. Called from _forward_3d_draw_over_viewport.
##
## p_manager supplies the data; this class only knows how to paint it.
##
## p_surface_frames maps a road index to the frames the writer resolved for it. Those
## carry surface_height, which is where the road actually is. Without them the path is
## drawn at the authored control-point Y, which can sit metres off the surface and
## projects into a visible sideways shift.
static func draw(p_canvas: Control, p_camera: Camera3D,
		p_set: Terrain3DRoadSet, p_selected_road: int, p_selected_point: int,
		p_raw_path: Array, p_drawing: bool, p_hover_axis: int = 0,
		p_gizmo_position: Variant = null, p_gizmo_active: bool = false,
		p_surface_frames: Dictionary = {}) -> void:
	if p_canvas == null or p_camera == null:
		return

	# While a stroke is being drawn only the raw line is shown.
	if p_drawing and not p_raw_path.is_empty():
		_draw_polyline(p_canvas, p_camera, p_raw_path, COLOR_PATH, PATH_WIDTH_PX)
		return

	if p_set == null or p_set.roads.is_empty():
		return

	for i: int in p_set.roads.size():
		var road: Terrain3DRoad = p_set.roads[i]
		if road == null:
			continue
		var selected: bool = i == p_selected_road

		# Centreline, drawn from the same sampled curve the surface is baked from, so the
		# line the user sees is the line the road is centred on.
		var centreline: Array = centreline_points(road)
		# Lift onto the road surface where the writer's frames are available.
		var frames: Variant = p_surface_frames.get(i)
		if frames is Array and (frames as Array).size() >= 2:
			centreline = lift_to_surface(centreline, frames)
		var color: Color = COLOR_PATH_SELECTED if selected else COLOR_PATH_DIM
		var width: float = PATH_WIDTH_PX + (0.5 if selected else 0.0)
		_draw_polyline(p_canvas, p_camera, centreline, color, width)

		# Control points.
		_draw_points(p_canvas, p_camera, road, i, p_selected_road, p_selected_point)

		# End handles, selected road only.
		if selected and road.get_point_count() >= 2:
			_draw_end_handles(p_canvas, p_camera, road)

	if p_gizmo_active and p_gizmo_position != null:
		_draw_gizmo_axes(p_canvas, p_camera, p_gizmo_position, p_hover_axis)


## World-space points along the baked centreline.
##
## This is the single source of truth for "where the road actually is": the overlay
## draws it, and picking uses it so a click on the visible line always hits the road.
## It is the same Curve3D the writer samples, so the drawn path and the painted surface
## cannot drift apart.
##
## Heights come from the resolved surface, not from the authored control-point Y.
## Drawing at the authored Y put the line metres above or below the terrain whenever the
## elevation mode projects onto the terrain (the normal case): the surface sits at the
## sampled terrain height, while the control points keep whatever Y they were created
## with. Under a perspective camera that height gap projects into a sideways shift, so a
## correctly centred band looked off-centre. p_surface optionally supplies resolved
## heights; when omitted the curve is used unchanged.
static func centreline_points(p_road: Terrain3DRoad, p_step: float = PATH_SAMPLE_STEP) -> Array:
	var out: Array = []
	if p_road == null or p_road.get_point_count() < 2:
		return out

	var curve: Curve3D = p_road.build_curve()
	if curve == null or curve.point_count < 2:
		return out

	# Resample at a fixed spacing instead of using get_baked_points(): that call
	# allocates a dense array whose density is an implementation detail, and only the
	# arc length is actually needed here.
	var length: float = curve.get_baked_length()
	if length <= 0.0:
		return out
	var count: int = maxi(2, int(ceil(length / maxf(p_step, 0.05))) + 1)
	for i: int in count:
		var distance: float = length * float(i) / float(count - 1)
		out.push_back(curve.sample_baked(distance, false))
	return out


## Lifts polyline points onto a set of resolved frames, matching by arc length.
##
## Used by the overlay so the drawn path lies on the road surface instead of at the
## authored control-point height.
static func lift_to_surface(p_points: Array, p_frames: Array) -> Array:
	if p_points.is_empty() or p_frames.size() < 2:
		return p_points

	# Arc length of every frame, so a point can be matched by distance.
	var total: float = 0.0
	var cumulative: Array[float] = [0.0]
	for i: int in range(1, p_frames.size()):
		total += p_frames[i - 1].position.distance_to(p_frames[i].position)
		cumulative.push_back(total)

	var out: Array = []
	for i: int in p_points.size():
		var p: Vector3 = p_points[i]
		# Points here are evenly spaced along the curve, so index / (n-1) is the fraction
		# of arc length.
		var fraction: float = float(i) / float(maxi(p_points.size() - 1, 1))
		var target: float = total * fraction
		var lo: int = 0
		var hi: int = cumulative.size() - 1
		while lo < hi:
			var mid: int = (lo + hi) / 2
			if cumulative[mid] < target:
				lo = mid + 1
			else:
				hi = mid
		var idx: int = clampi(lo, 1, p_frames.size() - 1)
		var seg: float = cumulative[idx] - cumulative[idx - 1]
		var t: float = 0.0 if seg <= 1e-6 else clampf(
			(target - cumulative[idx - 1]) / seg, 0.0, 1.0)
		var y: float = lerpf(p_frames[idx - 1].surface_height, p_frames[idx].surface_height, t)
		out.push_back(Vector3(p.x, y, p.z))
	return out


## Projects and paints a polyline, skipping segments behind the camera.
static func _draw_polyline(p_canvas: Control, p_camera: Camera3D, p_points: Array,
		p_color: Color, p_width: float) -> void:
	if p_points.size() < 2:
		return

	for i: int in range(p_points.size() - 1):
		var a: Vector3 = p_points[i]
		var b: Vector3 = p_points[i + 1]
		if p_camera.is_position_behind(a) or p_camera.is_position_behind(b):
			continue
		var screen_a: Vector2 = p_camera.unproject_position(a)
		var screen_b: Vector2 = p_camera.unproject_position(b)
		p_canvas.draw_line(screen_a, screen_b, p_color, p_width)
		_bump("lines")


static func _draw_points(p_canvas: Control, p_camera: Camera3D, p_road: Terrain3DRoad,
		p_road_index: int, p_selected_road: int, p_selected_point: int) -> void:
	for j: int in p_road.points.size():
		var position: Vector3 = p_road.points[j].position
		if p_camera.is_position_behind(position):
			continue
		var screen: Vector2 = p_camera.unproject_position(position)

		var is_selected: bool = p_road_index == p_selected_road and j == p_selected_point
		var color: Color = COLOR_POINT_SELECTED if is_selected else COLOR_POINT
		var radius: float = POINT_RADIUS_SELECTED_PX if is_selected else POINT_RADIUS_PX
		if p_selected_road != -1 and p_road_index != p_selected_road:
			color = COLOR_POINT_DIM
			radius = POINT_RADIUS_PX * 0.8

		# Dark rim then fill, so the handle reads against any terrain color.
		p_canvas.draw_circle(screen, radius + 1.0, Color(0.05, 0.05, 0.05, color.a * 0.75))
		p_canvas.draw_circle(screen, radius, color)
		_bump("circles", 2)
		_note_radius(radius)


static func _draw_end_handles(p_canvas: Control, p_camera: Camera3D, p_road: Terrain3DRoad) -> void:
	var count: int = p_road.get_point_count()
	var first: Vector3 = p_road.points[0].position
	var second: Vector3 = p_road.points[1].position
	var last: Vector3 = p_road.points[count - 1].position
	var second_last: Vector3 = p_road.points[count - 2].position

	for entry: Array in [[first, second], [last, second_last]]:
		var end: Vector3 = entry[0]
		var neighbour: Vector3 = entry[1]
		if p_camera.is_position_behind(end):
			continue
		var screen_end: Vector2 = p_camera.unproject_position(end)
		var screen_neighbour: Vector2 = p_camera.unproject_position(neighbour)
		var dir: Vector2 = screen_end - screen_neighbour
		if dir.length_squared() < 1e-4:
			continue
		var handle: Vector2 = screen_end + dir.normalized() * HANDLE_DISTANCE_PX

		p_canvas.draw_circle(handle, HANDLE_RADIUS_PX + 1.0, Color(0.05, 0.05, 0.05, 0.75))
		p_canvas.draw_circle(handle, HANDLE_RADIUS_PX, COLOR_HANDLE)
		_bump("circles", 2)
		_note_radius(HANDLE_RADIUS_PX)


## Draws the translation gizmo in screen space: three axis lines with arrow heads
## plus a centre square, sized in pixels so it never becomes unusable at distance.
##
## An axis whose projection collapses (looking straight down Y, for instance) is
## skipped rather than drawn as a degenerate arrow. Picking uses the same rule, so
## what is drawn and what is clickable always agree.
static func _draw_gizmo_axes(p_canvas: Control, p_camera: Camera3D, p_position: Vector3,
		p_hover_axis: int) -> void:
	if p_camera.is_position_behind(p_position):
		return
	var origin: Vector2 = p_camera.unproject_position(p_position)
	const LENGTH_PX: float = 46.0

	var axes: Array = [
		{"axis": 1, "dir": Vector3.RIGHT, "color": Color(0.93, 0.27, 0.27)},
		{"axis": 3, "dir": Vector3.BACK, "color": Color(0.33, 0.55, 0.96)},
		{"axis": 2, "dir": Vector3.UP, "color": Color(0.40, 0.85, 0.40)},
	]

	for entry: Dictionary in axes:
		var world_end: Vector3 = p_position + (entry["dir"] as Vector3)
		var screen_end: Vector2 = p_camera.unproject_position(world_end)
		var dir: Vector2 = screen_end - origin
		if dir.length_squared() < 1e-4:
			continue
		dir = dir.normalized()
		var tip: Vector2 = origin + dir * LENGTH_PX
		var color: Color = entry["color"]
		if p_hover_axis == entry["axis"]:
			color = Color(1.0, 0.90, 0.30)

		p_canvas.draw_line(origin, tip, color, 2.0)
		# Arrow head as a filled triangle.
		var side: Vector2 = Vector2(-dir.y, dir.x)
		p_canvas.draw_colored_polygon(PackedVector2Array([
			tip,
			tip - dir * 9.0 + side * 4.5,
			tip - dir * 9.0 - side * 4.5,
		]), color)
		_bump("lines")
		_bump("polygons")

	# Centre square for free-plane dragging.
	var half: float = 4.0
	p_canvas.draw_rect(Rect2(origin - Vector2(half, half), Vector2(half, half) * 2.0),
		Color(0.85, 0.85, 0.85), true)
	_bump("rects")


static func _bump(p_key: String, p_amount: int = 1) -> void:
	if _counter.has(p_key):
		_counter[p_key] = int(_counter[p_key]) + p_amount


static func _note_radius(p_radius: float) -> void:
	if _counter.has("radius"):
		_counter["radius"] = maxf(float(_counter["radius"]), p_radius)
	else:
		_counter["radius"] = p_radius
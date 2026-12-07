# Copyright 漏 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Central controller for the road feature.
#
# This is the road equivalent of Terrain3DEditor: it owns the selected road and
# point, the resource set loaded from the data directory, and every
# apply/rebuild operation. It lives inside the editor plugin rather than in the
# scene, which is what makes roads feel like a terrain tool instead of a
# separate scene object.
#
# The path, its control points, the end handles and the translation gizmo are all
# painted by Terrain3DRoadOverlay2D through the editor's
# _forward_3d_draw_over_viewport hook. Earlier versions drew them with
# MeshInstance3D inside the edited scene, which depended on internal-node
# rendering, depth settings and a surface lift all agreeing; when any of them
# disagreed the overlay was simply invisible. The 2D overlay cannot be occluded
# and uses pixel sizes, so it cannot drift out of proportion.
#
# Interaction model (all handled here, because the road is not a scene node):
#
#   press  -> pick: gizmo axis > control point > end handle > centreline > blank
#   drag   -> depends on what was picked
#              gizmo / point  : move that point
#              centreline     : move the whole road
#              end handle     : continue the stroke from that end
#              blank          : draw a new stroke
#   release-> commit, then rebuild terrain if Auto Apply is on
#   dblclk -> insert a point on the nearest centreline segment
@tool
class_name Terrain3DRoadManager
extends Node

const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")
const Rebuild: Script = preload("res://addons/terrain_3d/src/features/road/road_rebuild.gd")
const Undo: Script = preload("res://addons/terrain_3d/src/features/road/road_undo.gd")
const Sampler: Script = preload("res://addons/terrain_3d/src/features/road/road_sampler.gd")
const Overlay: Script = preload("res://addons/terrain_3d/src/features/road/road_overlay_2d.gd")

## Emitted whenever the dock should refresh its widgets.
signal changed
## Emitted with a human readable message for the dock's status line.
signal status_message(p_message: String)
## Emitted when the selection changes.
signal selection_changed(p_road_index: int, p_point_index: int)
## Emitted whenever the overlay needs to be repainted.
signal overlay_changed

const REBUILD_DELAY: float = 0.15
## Minimum distance between recorded raw stroke points, in meters. This only
## guards against recording the same pixel many times; final point density is
## controlled by the `simplify` parameter.
const STROKE_DEDUPE: float = 0.25
## Screen-space pick radii, in pixels.
const PICK_POINT_PX: float = 10.0
const PICK_LINE_PX: float = 7.0
## Below this drag distance a press is treated as a click, not a drag.
const CLICK_SLOP_PX: float = 3.0

## What a press landed on.
enum Hit { NONE, GIZMO, POINT, END_HANDLE, LINE }

var plugin: EditorPlugin


## Resolves a plugin string through the editor's own translation tables.
func _t(p_text: String) -> String:
	if plugin == null or plugin.i18n == null:
		return p_text
	return plugin.i18n.text(p_text)
var terrain: Terrain3D

var road_set: Terrain3DRoadSet
var selected_road: int = -1
var selected_point: int = -1
## True while the Road tool is the active tool.
var is_drawing: bool = false

var _rebuild_timer: SceneTreeTimer

# --- Interaction state ---
var _hit: Hit = Hit.NONE
var _hit_road: int = -1
var _hit_point: int = -1
var _hit_handle_at_start: bool = true
var _press_mouse: Vector2 = Vector2.ZERO
var _press_world: Vector3 = Vector3.ZERO
var _dragging: bool = false
var _drag_axis: int = 0
## World position of the dragged point at drag start (absolute, drift free).
var _drag_origin: Vector3 = Vector3.ZERO
## Whole-road drag: original point positions, so the move is absolute.
var _drag_road_points: Array[Vector3] = []
## Raw stroke being drawn.
var _stroke_points: Array[Vector3] = []
## When continuing from an end handle, which end: true = prepend, false = append.
var _stroke_prepend: bool = false
## True only when the current stroke was started from an end handle.
var _stroke_started_from_handle: bool = false
## Gizmo state, read by the overlay.
var _gizmo_position: Vector3 = Vector3.ZERO
var _gizmo_active: bool = false
var _hover_axis: int = 0


func _ready() -> void:
	initialize()


## Explicit initialisation so the plugin can wire the dock right after adding
## the manager, before _ready() would normally fire.
##
## Translations are owned by Terrain3DEditorPlugin (see its _setup_i18n). They used
## to be created here, which tied the translation of every tool's UI to this
## feature initialising successfully.
func initialize() -> void:
	pass


## Notifies listeners that the overlay must be repainted.
func _notify_overlay() -> void:
	overlay_changed.emit()


## Called when the Terrain3D node being edited changes.
func set_terrain(p_terrain: Terrain3D) -> void:
	if terrain == p_terrain:
		_notify_overlay()
		return
	terrain = p_terrain
	selected_road = -1
	selected_point = -1
	load_roads()
	changed.emit()


func load_roads() -> void:
	var data_dir: String = ""
	if terrain != null:
		data_dir = terrain.data_directory
	road_set = RoadSet.load_from(data_dir)
	# The terrain no longer corresponds to the old delete history.
	clear_deleted_history()
	_notify_overlay()
	_selection_changed()


func has_data_directory() -> bool:
	return terrain != null and not terrain.data_directory.is_empty()


func get_road(p_index: int) -> Terrain3DRoad:
	if road_set == null:
		return null
	return road_set.get_road(p_index)


func get_selected_road() -> Terrain3DRoad:
	return get_road(selected_road)


func get_road_setting(p_name: String, p_default: Variant) -> Variant:
	if plugin == null or not plugin.has_method("get_setting"):
		return p_default
	return plugin.get_setting("terrain3d/tool_settings/" + p_name, p_default)


func is_auto_apply_enabled() -> bool:
	return bool(get_road_setting("road_auto_apply", true))


## Called when the Road tool becomes active.
func activate_tool() -> void:
	is_drawing = true
	_notify_overlay()
	_selection_changed()


func deactivate_tool() -> void:
	is_drawing = false
	_cancel_stroke()
	_reset_drag()
	_notify_overlay()
	if _gizmo_active:
		_gizmo_active = false


# ---------------------------------------------------------------------------
# Road creation and selection
# ---------------------------------------------------------------------------

## Builds a new road seeded from the bottom bar defaults and the texture currently
## selected in the Asset Dock.
##
## The road is *not* added to the set here. A press alone is not a road: only a
## completed stroke with at least two points becomes one. Adding on press is what
## produced dozens of empty `road_NNN.res` files, because every stray click left a
## zero-point road behind.
func create_road() -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	road.name = _t("Road") + " %03d" % (_next_road_number())

	var prof: Terrain3DRoadProfile = RoadProfile.new()
	prof.width = float(get_road_setting("road_width", prof.width))
	prof.tension = float(get_road_setting("road_tension", prof.tension))
	prof.simplify = float(get_road_setting("road_simplify", prof.simplify))
	prof.smooth = int(get_road_setting("road_smooth", prof.smooth))
	prof.max_curvature = float(get_road_setting("road_max_curvature", prof.max_curvature))
	prof.elevation_mode = int(get_road_setting("road_elevation_mode", prof.elevation_mode))

	# Seed the road texture from the Asset Dock, matching how Paint works.
	var texture_id: int = _get_selected_texture_id()
	prof.road_texture_id = texture_id

	road.profile = prof
	return road


## The road currently being drawn, if any. It is not in the set until it is
## committed by finish_stroke().
var _pending_road: Terrain3DRoad = null


## Arms a pending road without adding it to the set. Used by the dock's Add Road
## button: the road only appears once a stroke is drawn on the terrain.
func arm_new_road() -> void:
	_pending_road = create_road()
	selected_road = -1
	selected_point = -1
	_notify_overlay()
	_selection_changed()


func _next_road_number() -> int:
	var highest: int = 0
	if road_set != null:
		for road: Terrain3DRoad in road_set.roads:
			if road == null:
				continue
			var digits: String = road.name
			var num: int = int(digits.get_slice(" ", 1)) if digits.contains(" ") else 0
			highest = maxi(highest, num)
	return highest + 1


## Texture id currently highlighted in the Asset Dock.
##
## Falls back to 1 only when nothing is selected. Any id the user did select is used
## as-is, including 0: 0 is a real texture asset (the first one in the list) and the
## shader renders it normally. Earlier code promoted 0 to 1, which silently swapped the
## user's chosen texture for a different one.
func _get_selected_texture_id() -> int:
	var fallback: int = 1
	if plugin == null or plugin.asset_dock == null:
		return fallback
	var list = plugin.asset_dock.texture_list
	if list == null:
		return fallback
	if list.selected_list is Array and not (list.selected_list as Array).is_empty():
		return int((list.selected_list as Array)[0])
	return fallback


func select_road(p_index: int) -> void:
	if p_index < -1 or p_index >= (road_set.get_count() if road_set else 0):
		return
	selected_road = p_index
	selected_point = -1
	_notify_overlay()
	_selection_changed()


func select_point(p_point_index: int) -> void:
	selected_point = p_point_index
	_notify_overlay()
	_selection_changed()


func clear_selection() -> void:
	_cancel_stroke()
	_reset_drag()
	selected_road = -1
	selected_point = -1
	_notify_overlay()
	_selection_changed()


func _selection_changed() -> void:
	_update_gizmo()
	_notify_overlay()
	selection_changed.emit(selected_road, selected_point)
	changed.emit()


## Places the translation gizmo on the selected control point.
##
## The gizmo is shown only for a selected point. Selecting a whole road does not
## show it, because moving a road is done by dragging its centreline and the extra
## gizmo would just clutter the view.
func _update_gizmo() -> void:
	var road: Terrain3DRoad = get_selected_road()
	if road == null or not is_drawing or selected_point < 0 \
			or selected_point >= road.get_point_count():
		_gizmo_active = false
		_hover_axis = AXIS_NONE
		return

	_gizmo_position = road.points[selected_point].position
	_gizmo_active = true


# ---------------------------------------------------------------------------
# Stroke drawing
# ---------------------------------------------------------------------------

## Starts a stroke at p_position. p_from_handle true means the stroke extends the
## selected road from one of its end handles.
func start_stroke(p_position: Vector3, p_prepend: bool = false, p_from_handle: bool = false) -> void:
	_stroke_points = [p_position]
	_stroke_prepend = p_prepend
	_stroke_started_from_handle = p_from_handle
	_notify_overlay()


## Appends to the in-progress stroke when the cursor has moved far enough.
func drag_stroke(p_position: Vector3) -> void:
	if _stroke_points.is_empty():
		return
	var last: Vector3 = _stroke_points[_stroke_points.size() - 1]
	if last.distance_to(p_position) < STROKE_DEDUPE:
		return
	_stroke_points.push_back(p_position)
	_notify_overlay()


## Finishes the stroke: simplify -> smooth -> store as control points -> rebuild.
##
## A stroke that yields fewer than two control points is discarded entirely, so a
## stray click never becomes a road.
func finish_stroke() -> void:
	if _stroke_points.size() < 2:
		_cancel_stroke()
		return

	var road: Terrain3DRoad = get_selected_road()
	# Extending only happens when the stroke started from an end handle, which
	# always begins at a position adjacent to an existing end point. A stroke that
	# started on blank terrain never extends.
	var extend_existing: bool = road != null and road.get_point_count() > 0 \
		and _stroke_started_from_handle

	var prof: Terrain3DRoadProfile = null
	if extend_existing:
		prof = road.get_profile()
	else:
		# Build on the pending road so the defaults (width, simplify, texture) are
		# applied before the points are reduced.
		road = _pending_road if _pending_road != null else create_road()
		prof = road.get_profile()

	var points: Array[Vector3] = []
	for point: Variant in _stroke_points:
		points.push_back(point)

	points = Sampler.simplify_points(points, prof.simplify)
	points = Sampler.smooth_points(points, prof.smooth)

	# Reject degenerate strokes instead of storing an unusable road.
	if points.size() < 2:
		_pending_road = null
		_cancel_stroke()
		status_message.emit(_t("Road needs at least two points."))
		return

	var created: Array[Terrain3DRoadPoint] = []
	for position: Vector3 in points:
		var point: Terrain3DRoadPoint = Terrain3DRoadPoint.new()
		point.position = position
		created.push_back(point)

	if extend_existing:
		if _stroke_prepend:
			# The stroke ran outward from the current start, so it is stored in
			# reverse to keep the path ordered start-to-end.
			created.reverse()
			road.points = created + road.points
		else:
			road.points.append_array(created)
	else:
		road.points = created
		# Only now does the road become part of the set.
		if road_set == null:
			road_set = RoadSet.new()
		road_set.add_road(road)
		_pending_road = null

	selected_road = road_set.roads.find(road)
	selected_point = -1
	_stroke_points.clear()
	_stroke_prepend = false
	_stroke_started_from_handle = false

	_notify_overlay()
	_selection_changed()
	request_rebuild()
	status_message.emit(_t("Click the terrain to add a point. Press Esc to finish."))


## Removes the selected point, or the whole road when only the road is selected.
func delete_selection() -> void:
	var road: Terrain3DRoad = get_selected_road()
	if road == null or road_set == null:
		return

	var removed: Array = []
	var deleted_road: bool = false

	if selected_point >= 0 and selected_point < road.get_point_count():
		road.points.remove_at(selected_point)
		if road.get_point_count() == 0:
			removed = _take_road(selected_road)
			deleted_road = true
		else:
			selected_point = mini(selected_point, road.get_point_count() - 1)
	else:
		removed = _take_road(selected_road)
		deleted_road = true

	_notify_overlay()
	_selection_changed()

	if deleted_road:
		# Unwind the removed road's pixels and replay the survivors.
		var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
		# Pass every road deleted during this session, not just the last one. A road
		# removed earlier can have its pixels restored by a later road's baseline, and
		# its footprint is needed to find and clear them.
		removed = _deleted_history + removed
		rebuild.rebuild_all(road_set, removed)
	else:
		request_rebuild()


## Roads deleted during this session, kept so their footprints remain known.
##
## A road's pixels can survive its own deletion: when a later road was applied on top,
## that road's baseline captured the earlier pixels, and deleting the later road
## restores them. Without the earlier road's footprint those pixels cannot be located
## and become permanent residue.
##
## Verified by experiment, not assumed: deleting two overlapping roads while passing
## only the most recent one leaves ~509 stale pixels of the older road behind, because
## the newer road's baseline restore brings them back and nothing knows to clear them.
## So the list genuinely has to accumulate, and trimming it after each rebuild is not
## safe. It is bounded by one Road resource per deletion in a single editor session and
## is cleared on load_roads(), which is when the terrain state stops matching it.
var _deleted_history: Array = []


func _take_road(p_index: int) -> Array:
	if road_set == null:
		return []
	var road: Terrain3DRoad = road_set.remove_road(p_index)
	selected_road = -1 if road_set.is_empty() else clampi(p_index, 0, road_set.get_count() - 1)
	selected_point = -1
	if road != null:
		_deleted_history.push_back(road)
	return [road] if road != null else []


## Forgets the delete history. Called when the road set is reloaded from disk, since
## the terrain state no longer corresponds to it.
func clear_deleted_history() -> void:
	_deleted_history.clear()


func _cancel_stroke() -> void:
	_stroke_points.clear()
	_stroke_prepend = false
	# Reset this too: leaving it true made the next stroke, drawn on blank terrain,
	# extend the previously selected road instead of creating a new one.
	_stroke_started_from_handle = false
	# Drop the pending road: an abandoned stroke must not leave a road behind.
	_pending_road = null


func _is_stroke_active() -> bool:
	return not _stroke_points.is_empty()


# ---------------------------------------------------------------------------
# Press / drag / release from the editor plugin
# ---------------------------------------------------------------------------

## Called on LMB press. Returns true when the road tool consumed the event.
func on_press(p_camera: Camera3D, p_mouse: Vector2, p_world: Vector3) -> bool:
	if not is_drawing or p_camera == null:
		return false

	_press_mouse = p_mouse
	_press_world = p_world
	_dragging = false
	_hit = Hit.NONE
	_hit_road = -1
	_hit_point = -1

	# 1. Translation gizmo.
	if _gizmo_active:
		var axis: int = _pick_gizmo_axis(p_camera, p_mouse)
		if axis != 0:
			_hit = Hit.GIZMO
			_drag_axis = axis
			_drag_origin = _gizmo_position
			var road: Terrain3DRoad = get_selected_road()
			if road != null:
				_drag_road_points.clear()
				for point: Terrain3DRoadPoint in road.points:
					_drag_road_points.push_back(point.position)
			return true

	# 2. Control point.
	var point_hit: Dictionary = _pick_point(p_camera, p_mouse)
	if not point_hit.is_empty():
		_hit = Hit.POINT
		_hit_road = point_hit["road"]
		_hit_point = point_hit["point"]
		selected_road = _hit_road
		select_point(_hit_point)
		_drag_origin = get_road(_hit_road).points[_hit_point].position
		return true

	# 3. End handle.
	var handle_hit: Dictionary = _pick_end_handle(p_camera, p_mouse)
	if not handle_hit.is_empty():
		_hit = Hit.END_HANDLE
		_hit_road = handle_hit["road"]
		_hit_handle_at_start = handle_hit["at_start"]
		selected_road = _hit_road
		select_point(-1)
		start_stroke(p_world, _hit_handle_at_start, true)
		return true

	# 4. Centreline: select, and allow dragging the whole road.
	var line_hit: Dictionary = _pick_line(p_camera, p_mouse)
	if not line_hit.is_empty():
		_hit = Hit.LINE
		_hit_road = line_hit["road"]
		selected_road = _hit_road
		select_point(-1)
		var road: Terrain3DRoad = get_road(_hit_road)
		if road != null:
			_drag_road_points.clear()
			for point: Terrain3DRoadPoint in road.points:
				_drag_road_points.push_back(point.position)
		return true

	# 5. Blank terrain: start a new stroke on a new road.
	_hit = Hit.NONE
	# The road is only created here as a pending object; it joins the set when the
	# stroke is committed, so an accidental click leaves nothing behind.
	if _pending_road == null:
		_pending_road = create_road()
	start_stroke(p_world)
	return true


## Called on mouse motion with LMB held.
func on_drag(p_camera: Camera3D, p_mouse: Vector2, p_world: Vector3) -> bool:
	if not is_drawing:
		return false

	# Dead zone so a click does not turn into a micro-drag.
	if not _dragging:
		if p_mouse.distance_to(_press_mouse) < CLICK_SLOP_PX:
			return _hit != Hit.NONE
		_dragging = true

	match _hit:
		Hit.GIZMO:
			_drag_gizmo(p_camera, p_mouse)
			return true
		Hit.POINT:
			_drag_single_point(p_world)
			return true
		Hit.LINE:
			_drag_whole_road(p_world)
			return true
		Hit.END_HANDLE:
			drag_stroke(p_world)
			return true
		_:
			# Drawing a new road.
			drag_stroke(p_world)
			return true


## Called on LMB release.
func on_release() -> void:
	if not is_drawing:
		return

	var was_dragging: bool = _dragging
	var hit: Hit = _hit

	if hit == Hit.END_HANDLE or (hit == Hit.NONE and _is_stroke_active()):
		finish_stroke()
	elif was_dragging and (hit == Hit.POINT or hit == Hit.LINE or hit == Hit.GIZMO):
		# Commit the edit: refresh overlays and rebuild terrain.
		_notify_overlay()
		_selection_changed()
		request_rebuild()

	_reset_drag()


func _reset_drag() -> void:
	_dragging = false
	_hit = Hit.NONE
	_hit_road = -1
	_hit_point = -1
	_drag_road_points.clear()
	_drag_axis = AXIS_NONE


func _drag_gizmo(p_camera: Camera3D, p_mouse: Vector2) -> void:
	if not _dragging:
		return

	var result: Variant = _drag_gizmo_position(p_camera, p_mouse)
	if result == null:
		return
	var new_pos: Vector3 = result

	var road: Terrain3DRoad = get_selected_road()
	if road == null:
		return
	# The gizmo only exists for a selected control point.
	if selected_point < 0 or selected_point >= road.get_point_count():
		return

	var point: Terrain3DRoadPoint = road.points[selected_point]
	if _drag_axis == AXIS_Y:
		# Dragging Y is an explicit request to pin this point's height, because
		# road elevation is otherwise derived from the terrain.
		point.snap_mode = Terrain3DRoadPoint.SnapMode.PIN_Y
	point.position = new_pos
	_gizmo_position = new_pos

	_notify_overlay()


func _drag_single_point(p_world: Vector3) -> void:
	var road: Terrain3DRoad = get_road(_hit_road)
	if road == null or _hit_point < 0 or _hit_point >= road.get_point_count():
		return
	var delta: Vector3 = p_world - _press_world
	delta.y = 0.0
	road.points[_hit_point].position = _drag_origin + delta
	_notify_overlay()
	_update_gizmo()


func _drag_whole_road(p_world: Vector3) -> void:
	var road: Terrain3DRoad = get_road(_hit_road)
	if road == null:
		return
	var delta: Vector3 = p_world - _press_world
	delta.y = 0.0
	for i: int in _drag_road_points.size():
		if i < road.points.size():
			road.points[i].position = _drag_road_points[i] + delta
	_notify_overlay()


# ---------------------------------------------------------------------------
# Double click: insert a point
# ---------------------------------------------------------------------------

## Inserts a control point on the nearest segment of the road under the cursor.
func on_double_click(p_camera: Camera3D, p_mouse: Vector2, p_world: Vector3) -> bool:
	if not is_drawing:
		return false
	var line_hit: Dictionary = _pick_line(p_camera, p_mouse)
	if line_hit.is_empty():
		return false

	var road: Terrain3DRoad = get_road(line_hit["road"])
	if road == null or road.get_point_count() < 2:
		return false

	var segment: int = line_hit["segment"]
	var point: Terrain3DRoadPoint = Terrain3DRoadPoint.new()
	point.position = p_world
	road.points.insert(segment + 1, point)

	selected_road = line_hit["road"]
	select_point(segment + 1)
	request_rebuild()
	return true


# ---------------------------------------------------------------------------
# Picking helpers
# ---------------------------------------------------------------------------

func _pick_point(p_camera: Camera3D, p_mouse: Vector2) -> Dictionary:
	if road_set == null:
		return {}
	var best: Dictionary = {}
	var best_distance: float = PICK_POINT_PX
	for i: int in road_set.roads.size():
		var road: Terrain3DRoad = road_set.roads[i]
		if road == null:
			continue
		for j: int in road.points.size():
			var screen: Vector2 = p_camera.unproject_position(road.points[j].position)
			var distance: float = p_mouse.distance_to(screen)
			if distance < best_distance:
				best_distance = distance
				best = {"road": i, "point": j}
	return best



## Mirrors the overlay's end handle placement so picking matches what is drawn.
##
## The overlay places the handle a fixed number of *pixels* beyond the end point,
## so picking has to project the two end points and step out in screen space too.
## Using a world-space offset instead makes the click target drift away from the
## drawn marker as the camera distance changes.
func _pick_end_handle(p_camera: Camera3D, p_mouse: Vector2) -> Dictionary:
	if road_set == null or selected_road < 0:
		return {}
	var road: Terrain3DRoad = get_road(selected_road)
	if road == null or road.get_point_count() < 2:
		return {}

	const HANDLE_PX: float = 26.0
	const PICK_PX: float = 12.0

	var count: int = road.get_point_count()
	var ends: Array = [
		{"end": road.points[0].position, "neighbour": road.points[1].position, "at_start": true},
		{"end": road.points[count - 1].position, "neighbour": road.points[count - 2].position,
			"at_start": false},
	]

	var best: Dictionary = {}
	var best_distance: float = PICK_PX
	for entry: Dictionary in ends:
		var end: Vector3 = entry["end"]
		var neighbour: Vector3 = entry["neighbour"]
		if p_camera.is_position_behind(end):
			continue
		var screen_end: Vector2 = p_camera.unproject_position(end)
		var screen_neighbour: Vector2 = p_camera.unproject_position(neighbour)
		var dir: Vector2 = screen_end - screen_neighbour
		if dir.length_squared() < 1e-4:
			continue
		var handle: Vector2 = screen_end + dir.normalized() * HANDLE_PX
		var distance: float = p_mouse.distance_to(handle)
		if distance < best_distance:
			best_distance = distance
			best = {"road": selected_road, "at_start": entry["at_start"]}
	return best


func _pick_line(p_camera: Camera3D, p_mouse: Vector2) -> Dictionary:
	if road_set == null:
		return {}
	var best: Dictionary = {}
	var best_distance: float = PICK_LINE_PX
	for i: int in road_set.roads.size():
		var road: Terrain3DRoad = road_set.roads[i]
		if road == null or road.get_point_count() < 2:
			continue
		# Pick against the same curve the overlay draws. Using straight chords between
		# control points here meant a click on the visible bend could miss the road,
		# because on a bend the chord sits away from the curve by up to 0.4 m - more than
		# the pick tolerance in screen terms at typical zoom.
		var frames: Array = Sampler.sample_curve(road, Overlay.PATH_SAMPLE_STEP)
		if frames.size() < 2:
			continue
		for j: int in range(frames.size() - 1):
			var a_world: Vector3 = frames[j].position
			var b_world: Vector3 = frames[j + 1].position
			if p_camera.is_position_behind(a_world) or p_camera.is_position_behind(b_world):
				continue
			var a: Vector2 = p_camera.unproject_position(a_world)
			var b: Vector2 = p_camera.unproject_position(b_world)
			var distance: float = _distance_to_segment_2d(p_mouse, a, b)
			if distance < best_distance:
				best_distance = distance
				# Use the frame's own segment index. Deriving it from the sample
				# position assumed samples were spread evenly across control segments,
				# which they are not; double-click then inserted into the wrong segment.
				best = {"road": i, "segment": frames[j].segment}
	return best


## Returns the gizmo axis under the cursor, for hover highlighting.
func update_hover(p_camera: Camera3D, p_mouse: Vector2) -> void:
	if not _gizmo_active:
		return
	_hover_axis = _pick_gizmo_axis(p_camera, p_mouse)
	_notify_overlay()


# ---------------------------------------------------------------------------
# Overlay accessors
#
# These are what Terrain3DRoadOverlay2D reads every repaint.
# ---------------------------------------------------------------------------

## Raw stroke points while a stroke is in progress, empty otherwise.
func get_raw_path() -> Array:
	return _stroke_points


## Frames with resolved surface heights, keyed by road index.
##
## The overlay draws the centreline; without these it would draw at the authored
## control-point Y, which for PROJECT_TERRAIN / PROJECT_SMOOTH is metres away from the
## surface the road is actually baked into. Resolving uses the same code path the writer
## uses, so the drawn line and the painted band cannot disagree.
func get_surface_frames() -> Dictionary:
	var out: Dictionary = {}
	if road_set == null or terrain == null:
		return out
	for i: int in road_set.roads.size():
		var road: Terrain3DRoad = road_set.roads[i]
		if road == null or road.get_point_count() < 2:
			continue
		var prof: Terrain3DRoadProfile = road.get_profile()
		var frames: Array = Sampler.sample_curve(road, 1.0)
		if frames.size() < 2:
			continue
		if prof.max_curvature > 0.0:
			Sampler.limit_curvature(frames, prof.max_curvature, road)
		var writer: Terrain3DRoadWriter = Writer.new(terrain)
		writer.resolve_heights(frames, prof, road)
		out[i] = frames
	return out


func is_stroke_active() -> bool:
	return not _stroke_points.is_empty()


func get_hover_axis() -> int:
	return _hover_axis


func get_gizmo_position() -> Vector3:
	return _gizmo_position


func is_gizmo_active() -> bool:
	return _gizmo_active


# ---------------------------------------------------------------------------
# Gizmo maths (screen space)
#
# The gizmo is drawn by the 2D overlay, so picking and dragging work in screen
# pixels. That keeps the handle sizes constant and removes the depth problems the
# old 3D gizmo had.
# ---------------------------------------------------------------------------

## Axis ids mirror Terrain3DRoadOverlay2D's drawing order.
const AXIS_NONE: int = 0
const AXIS_X: int = 1
const AXIS_Y: int = 2
const AXIS_Z: int = 3
const AXIS_SCREEN: int = 4

## Screen length of the axis arrows, matching the overlay.
const GIZMO_LENGTH_PX: float = 46.0
const GIZMO_PICK_PX: float = 10.0


## Returns the gizmo axis under the cursor, or AXIS_NONE.
func _pick_gizmo_axis(p_camera: Camera3D, p_mouse: Vector2) -> int:
	if not _gizmo_active or p_camera == null:
		return AXIS_NONE
	if p_camera.is_position_behind(_gizmo_position):
		return AXIS_NONE

	var origin: Vector2 = p_camera.unproject_position(_gizmo_position)

	# Centre square wins when it overlaps the shafts.
	var best: int = AXIS_NONE
	var best_distance: float = GIZMO_PICK_PX
	if p_mouse.distance_to(origin) <= GIZMO_PICK_PX:
		best = AXIS_SCREEN
		best_distance = p_mouse.distance_to(origin)

	var axes: Array = [
		{"axis": AXIS_X, "dir": Vector3.RIGHT},
		{"axis": AXIS_Y, "dir": Vector3.UP},
		{"axis": AXIS_Z, "dir": Vector3.BACK},
	]
	for entry: Dictionary in axes:
		var tip: Vector2 = _gizmo_tip(p_camera, origin, entry["dir"])
		var distance: float = _distance_to_segment_2d(p_mouse, origin, tip)
		if distance < best_distance:
			best_distance = distance
			best = entry["axis"]
	return best


## Screen position of an axis arrow tip.
func _gizmo_tip(p_camera: Camera3D, p_origin: Vector2, p_dir: Vector3) -> Vector2:
	var world_end: Vector3 = _gizmo_position + p_dir
	if p_camera.is_position_behind(world_end):
		return p_origin
	var screen_end: Vector2 = p_camera.unproject_position(world_end)
	var delta: Vector2 = screen_end - p_origin
	if delta.length_squared() < 1e-4:
		return p_origin + Vector2(GIZMO_LENGTH_PX, 0.0)
	return p_origin + delta.normalized() * GIZMO_LENGTH_PX


## Computes a new world position while dragging p_axis.
##
## Works off the position captured at drag start, so the result is absolute and
## never accumulates drift.
func _drag_gizmo_position(p_camera: Camera3D, p_mouse: Vector2) -> Variant:
	var ray_origin: Vector3 = p_camera.project_ray_origin(p_mouse)
	var ray_dir: Vector3 = p_camera.project_ray_normal(p_mouse)

	if _drag_axis == AXIS_SCREEN or _drag_axis == AXIS_NONE:
		var normal: Vector3 = -p_camera.global_transform.basis.z
		var plane: Plane = Plane(normal, _press_world.dot(normal))
		var hit: Variant = plane.intersects_ray(ray_origin, ray_dir)
		if hit == null:
			return null
		return _drag_origin + ((hit as Vector3) - _press_world)

	var axis: Vector3 = Vector3.RIGHT
	if _drag_axis == AXIS_Y:
		axis = Vector3.UP
	elif _drag_axis == AXIS_Z:
		axis = Vector3.BACK

	var helper: Vector3 = Vector3.UP if absf(axis.dot(Vector3.UP)) < 0.9 else Vector3.RIGHT
	var plane_normal: Vector3 = axis.cross(helper).normalized()
	if plane_normal.length_squared() < 1e-8:
		return null
	var drag_plane: Plane = Plane(plane_normal, _press_world.dot(plane_normal))
	var hit_axis: Variant = drag_plane.intersects_ray(ray_origin, ray_dir)
	if hit_axis == null:
		return null
	var offset: Vector3 = (hit_axis as Vector3) - _drag_origin
	return _drag_origin + axis * offset.dot(axis)


static func _distance_to_segment_2d(p_point: Vector2, p_a: Vector2, p_b: Vector2) -> float:
	var ab: Vector2 = p_b - p_a
	var length_sq: float = ab.length_squared()
	if length_sq < 1e-6:
		return p_point.distance_to(p_a)
	var t: float = clampf((p_point - p_a).dot(ab) / length_sq, 0.0, 1.0)
	return p_point.distance_to(p_a + ab * t)


# ---------------------------------------------------------------------------
# Apply / rebuild
# ---------------------------------------------------------------------------

func apply_selected() -> void:
	var road: Terrain3DRoad = get_selected_road()
	if road == null and (road_set == null or road_set.is_empty()):
		status_message.emit(_t("No road selected."))
		return

	# rebuild_all() replays the whole stack, not just the selected road, so the
	# precondition is "the set contains at least one usable road". Checking only the
	# selection refused to apply when nothing was selected, even though the click that
	# triggered the rebuild had just deselected everything.
	if road_set == null or road_set.is_empty():
		status_message.emit(_t("No road selected."))
		return

	var undo: Terrain3DRoadUndo = Undo.new(plugin)
	var before: Dictionary = Terrain3DRoadUndo.capture_state(terrain, self)

	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
	var result: int = rebuild.rebuild_all(road_set)
	if result < 0:
		status_message.emit(rebuild.error)
		return

	var after: Dictionary = Terrain3DRoadUndo.capture_state(terrain, self)
	undo.push_action(terrain, self, before, after, "Apply Road")

	_notify_overlay()
	changed.emit()
	if not has_data_directory():
		status_message.emit(_t("No data directory specified. Select a directory then save the scene to write data."))


func refresh_from_undo() -> void:
	_notify_overlay()
	_selection_changed()


func request_rebuild() -> void:
	if not is_auto_apply_enabled():
		return
	if _rebuild_timer != null:
		return
	_rebuild_timer = get_tree().create_timer(REBUILD_DELAY)
	_rebuild_timer.timeout.connect(_on_rebuild_timeout)


func _on_rebuild_timeout() -> void:
	_rebuild_timer = null
	# Never rebuild mid-gesture: update_maps() is far too heavy for that.
	if Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT):
		request_rebuild()
		return
	if _is_stroke_active():
		return
	apply_selected()


func save_roads() -> Error:
	if not has_data_directory():
		return ERR_UNCONFIGURED
	var dir: String = terrain.data_directory

	# An empty set still has to be written. It must clear the index and remove the
	# road files, otherwise deleting the last road leaves its file on disk and the
	# loader picks it straight back up next session.
	if road_set == null:
		road_set = RoadSet.new()

	var err: Error = road_set.save_to(dir)
	# Prune afterwards: saving first avoids a window where the index is gone but the
	# new one has not been written yet.
	if err == OK:
		road_set.prune_orphans()
	return err

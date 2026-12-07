# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Editor Plugin for Terrain3D
@tool
extends EditorPlugin


# Includes
const Terrain3DUI: Script = preload("res://addons/terrain_3d/src/ui.gd")
const ExportPlugin: Script = preload("res://addons/terrain_3d/src/export_plugin.gd")
const ASSET_DOCK: String = "res://addons/terrain_3d/src/asset_dock.tscn"
const RoadDock: Script = preload("res://addons/terrain_3d/src/features/road/road_dock.gd")
const RoadOverlay2D: Script = preload("res://addons/terrain_3d/src/features/road/road_overlay_2d.gd")
const RoadConst: Script = preload("res://addons/terrain_3d/src/features/road/road_const.gd")
const I18n: Script = preload("res://addons/terrain_3d/src/locales/i18n.gd")

# Editor Plugin
var debug: int = 0 # Set in _edit()
var editor: Terrain3DEditor
var editor_settings: EditorSettings
var i18n: I18n
var ui: Node # Terrain3DUI see Godot #75388
var asset_dock: PanelContainer
var road_dock: Terrain3DRoadDock
var _road_dock_wrapper: EditorDock
var current_region_position: Vector2
var mouse_global_position: Vector3 = Vector3.ZERO
var godot_editor_window: Window # The Godot Editor window
var godot_editor_viewport_container: Node # The Node3DEditorViewportContainer that contains all viewports
var viewport: SubViewport # Viewport the mouse was last in
var mouse_in_main: bool = false # Helper to track when mouse is in the editor vp
var _viewport_camera: Camera3D # Last camera the 3D viewport reported, for overlays
var export_plugin: EditorExportPlugin = ExportPlugin.new()

# Terrain
var terrain: Terrain3D
var _last_terrain: Terrain3D
var nav_region: NavigationRegion3D

# Input
var modifier_ctrl: bool
var modifier_alt: bool
var modifier_shift: bool
var _last_modifiers: int = 0
var _input_mode: int = 0 # -1: camera move, 0: none, 1: operating
var rmb_release_time: int = 0
var _use_meta: bool = false


func _init() -> void:
	if debug:
		print("Terrain3DEditorPlugin: _init")
	if OS.get_name() == "macOS":
		_use_meta = true
	
	# Get the Godot Editor window. Structure is root:Window/EditorNode/Base Control
	godot_editor_window = EditorInterface.get_base_control().get_parent().get_parent()
	godot_editor_window.focus_entered.connect(_on_godot_focus_entered)
	EditorInterface.get_inspector().mouse_entered.connect(func(): mouse_in_main = false)


func get_editor_viewport_container() -> Node:
	if godot_editor_viewport_container:
		return godot_editor_viewport_container
	# 4.8 could also use this option
	# EditorInterface.get_dock_by_name("3D").find_child("*Node3DEditorViewportContainer*", true, false)
	var node: Node = EditorInterface.get_editor_viewport_3d(0)
	while node != null and node.get_class() != "Node3DEditorViewportContainer":
		node = node.get_parent()
	godot_editor_viewport_container = node
	return node


func _enter_tree() -> void:
	if debug:
		print("Terrain3DEditorPlugin: _enter_tree")
	RoadConst.verify()
	editor = Terrain3DEditor.new()
	setup_editor_settings()
	# Register translations before any UI is built. The toolbar and the bottom bar
	# resolve their labels once, in _enter_tree, so a locale set afterwards would
	# only apply to widgets created later.
	_setup_i18n()
	ui = Terrain3DUI.new()
	ui.plugin = self
	add_child(ui)

	scene_changed.connect(_on_scene_changed)

	asset_dock = load(ASSET_DOCK).instantiate()
	asset_dock.initialize(self)
	export_plugin.plugin = self
	add_export_plugin(export_plugin)

	_setup_road_feature()


func _exit_tree() -> void:
	if debug:
		print("Terrain3DEditorPlugin: _exit_tree")
	# Tear down in reverse dependency order. The toolbar holds signal connections
	# into this plugin and the asset dock, so it must go before either is freed,
	# otherwise a queued button press can fire into a released object.
	if ui and ui.toolbar and asset_dock:
		if ui.toolbar.tool_changed.is_connected(asset_dock._on_tool_changed):
			ui.toolbar.tool_changed.disconnect(asset_dock._on_tool_changed)

	if _road_dock_wrapper:
		remove_dock(_road_dock_wrapper)
		_road_dock_wrapper = null
	road_dock = null

	if is_instance_valid(asset_dock):
		asset_dock.remove_dock(true)
		asset_dock.queue_free()
	asset_dock = null

	if is_instance_valid(ui):
		ui.queue_free()
	ui = null
	editor.free()

	scene_changed.disconnect(_on_scene_changed)
	godot_editor_window.focus_entered.disconnect(_on_godot_focus_entered)
	remove_export_plugin(export_plugin)


## Sets up the Road feature: dock and save hook.
## Registers the plugin's translations with TranslationServer.
##
## Called before the UI is built, so labels created in Terrain3DUI._enter_tree()
## resolve against a locale that is already active.
func _setup_i18n() -> void:
	i18n = I18n.new()
	i18n.setup(self)


func _setup_road_feature() -> void:
	road_dock = RoadDock.new()
	road_dock.name = "RoadDock"
	road_dock.initialize(self, ui.road_manager)
	# Any manager state change repaints the editor overlay.
	if not ui.road_manager.overlay_changed.is_connected(_refresh_road_overlay):
		ui.road_manager.overlay_changed.connect(_refresh_road_overlay)

	_road_dock_wrapper = EditorDock.new()
	_road_dock_wrapper.title = "Terrain3D Road"
	_road_dock_wrapper.dock_icon = load("res://addons/terrain_3d/icons/road.svg")
	_road_dock_wrapper.default_slot = EditorDock.DockSlot.DOCK_SLOT_RIGHT_UL
	_road_dock_wrapper.closable = true
	_road_dock_wrapper.available_layouts = EditorDock.DOCK_LAYOUT_ALL
	_road_dock_wrapper.add_child(road_dock)
	add_dock(_road_dock_wrapper)


func _on_godot_focus_entered() -> void:
	if debug > 1:
		print("Terrain3DEditorPlugin: _on_godot_focus_entered")
	_read_input()


## EditorPlugin selection function call chain isn't consistent. Here's the map of calls:
## Assume we handle Terrain3D and NavigationRegion3D  
# Click Terrain3D: 					_handles(Terrain3D), _edit(Terrain3D), _make_visible(true)
# Deselect:							_edit(null), _make_visible(false)
# Click other node:					_handles(OtherNode)
# Click NavRegion3D:				_handles(NavReg3D), _edit(NavReg3D), _make_visible(true)
# Click NavRegion3D, Terrain3D:		_handles(Terrain3D), _make_visible(true), _edit(Terrain3D)
# Click Terrain3D, NavRegion3D:		_handles(NavReg3D), _make_visible(true), _edit(NavReg3D)
func _handles(p_object: Object) -> bool:
	if p_object is Terrain3D:
		return true
	elif p_object is NavigationRegion3D and is_instance_valid(_last_terrain):
		return true
	
	# Terrain3DObjects requires access to EditorUndoRedoManager. The only way to make sure it
	# always has it, is to pass it in here. _edit is NOT called if the node is cut and pasted.
	elif p_object is Terrain3DObjects:
		p_object.editor_setup(self)
	elif p_object is Node3D and p_object.get_parent() is Terrain3DObjects:
		p_object.get_parent().editor_setup(self)
	
	return false


func _edit(p_object: Object) -> void:
	if !p_object:
		_clear()

	if p_object is Terrain3D:
		if p_object == terrain:
			return
		terrain = p_object
		_last_terrain = terrain
		terrain.set_plugin(self)
		terrain.set_editor(editor)
		debug = terrain.debug_level
		editor.set_terrain(terrain)
		terrain.set_meta("_edit_lock_", true)
		ui.set_visible(true)
		if ui.road_manager:
			ui.road_manager.set_terrain(terrain)

		# Get alerted when a new asset list is loaded
		if not terrain.assets_changed.is_connected(asset_dock.update_assets):
			terrain.assets_changed.connect(asset_dock.update_assets)
		asset_dock.update_assets()
	else:
		_clear()

	if is_terrain_valid(_last_terrain):
		if p_object is NavigationRegion3D:
			ui.set_visible(true, true)
			nav_region = p_object
		else:
			nav_region = null

	
func _make_visible(p_visible: bool, p_redraw: bool = false) -> void:
	if debug:
		print("Terrain3DEditorPlugin: _make_visible(%s, %s)" % [ p_visible, p_redraw ])
	if p_visible and is_selected():
		ui.set_visible(true)
		asset_dock.update_dock()
	else:
		ui.set_visible(false)


func _clear() -> void:
	if is_terrain_valid():
		editor.set_tool(Terrain3DEditor.TOOL_MAX)
		editor.set_operation(Terrain3DEditor.OP_MAX)
		terrain = null
		editor.set_terrain(null)
		ui.clear_picking()


func _forward_3d_gui_input(p_viewport_camera: Camera3D, p_event: InputEvent) -> AfterGUIInput:
	mouse_in_main = true
	if not is_terrain_valid():
		return AFTER_GUI_INPUT_PASS

	# Snapshot the camera/mouse state the road tool needs. Reading it here keeps
	# the road path independent of the brush pipeline below.
	var road_mouse: Vector2 = Vector2.ZERO
	var road_world: Vector3 = Vector3.ZERO
	var road_has_world: bool = false
	if _is_road_tool_active():
		# Remember the camera so the overlay can project world points to screen.
		# _forward_3d_draw_over_viewport does not receive a camera, so this is the
		# only place it can be captured.
		_viewport_camera = p_viewport_camera
		var vp: Node = p_viewport_camera.get_parent()
		var shrink: bool = false if vp == null or vp.get_parent() == null else vp.get_parent().stretch_shrink == 2
		road_mouse = vp.get_mouse_position() if vp != null else Vector2.ZERO
		if shrink:
			road_mouse /= 2.0
		terrain.set_camera(p_viewport_camera)
		var ray_origin: Vector3 = p_viewport_camera.project_ray_origin(road_mouse)
		var ray_dir: Vector3 = p_viewport_camera.project_ray_normal(road_mouse)
		var hit_world: Vector3 = terrain.get_intersection(ray_origin, ray_dir, true)
		if hit_world.z <= 3.4e38 and not is_nan(hit_world.y):
			road_world = hit_world
			road_has_world = true
			mouse_global_position = hit_world
			viewport = vp

		# Keyboard events never need a world position; mouse events do.
		var needs_world: bool = p_event is InputEventMouseButton or p_event is InputEventMouseMotion
		if not needs_world or road_has_world:
			var road_result: AfterGUIInput = _handle_road_input(
				p_viewport_camera, road_mouse, road_world, p_event)
			if road_result != AFTER_GUI_INPUT_PASS:
				return road_result

		# The Road tool draws its own overlay, so Terrain3D's brush decal must not
		# appear. Returning here also keeps the brush pipeline below from running.
		ui.hide_decal()
		# Repaint so hover highlights and the in-progress stroke follow the cursor.
		update_overlays()
		return AFTER_GUI_INPUT_PASS

	var continue_input: AfterGUIInput = _read_input(p_event)
	if continue_input != AFTER_GUI_INPUT_CUSTOM:
		return continue_input
	
	## Setup active camera & viewport
	# Always update this for all inputs, as the mouse position can move without
	# necessarily being a InputEventMouseMotion object. get_intersection() also
	# returns the last frame position, and should be updated more frequently.
	
	# Snap terrain to current camera 
	terrain.set_camera(p_viewport_camera)

	# Detect if viewport is set to half_resolution
	# Structure is: Node3DEditorViewportContainer/Node3DEditorViewport(4)/SubViewportContainer/SubViewport/Camera3D
	viewport = p_viewport_camera.get_parent()
	var full_resolution: bool = false if viewport.get_parent().stretch_shrink == 2 else true

	## Get mouse location on terrain
	# Project 2D mouse position to 3D position and direction
	var vp_mouse_pos: Vector2 = viewport.get_mouse_position()
	var mouse_pos: Vector2 = vp_mouse_pos if full_resolution else vp_mouse_pos / 2
	var camera_pos: Vector3 = p_viewport_camera.project_ray_origin(mouse_pos)
	var camera_dir: Vector3 = p_viewport_camera.project_ray_normal(mouse_pos)

	ui.update_decal()

	# DEPRECATED - Remove 1.2 - If region tool, grab mouse position without considering height
	#if editor.get_tool() == Terrain3DEditor.REGION:
		#var t = -Vector3(0, 1, 0).dot(camera_pos) / Vector3(0, 1, 0).dot(camera_dir)
		#mouse_global_position = (camera_pos + t * camera_dir)
	#else:
	#Else look for intersection with terrain
	var intersection_point: Vector3 = terrain.get_intersection(camera_pos, camera_dir, true)
	if intersection_point.z > 3.4e38 or is_nan(intersection_point.y): # max double or nan
		return AFTER_GUI_INPUT_PASS
	mouse_global_position = intersection_point
	
	## Handle mouse movement
	if p_event is InputEventMouseMotion:

		if ui.live_info_panel:
			ui.live_info_panel.update(mouse_global_position)

		if _input_mode != -1: # Not cam rotation
			## Update region highlight
			var region_position: Vector2 = ( Vector2(mouse_global_position.x, mouse_global_position.z) \
				/ (terrain.get_region_size() * terrain.get_vertex_spacing()) ).floor()

			# The Road tool paints from GDScript and never starts a C++ operation,
			# so keep the brush loop out of the picture entirely.
			if _is_road_tool_active():
				return AFTER_GUI_INPUT_PASS

			if _input_mode > 0 and editor.is_operating():
				# Inject pressure - Relies on C++ set_brush_data() using same dictionary instance
				ui.brush_data["mouse_pressure"] = p_event.pressure

				editor.operate(mouse_global_position, p_viewport_camera.rotation.y)
				return AFTER_GUI_INPUT_STOP
			
		return AFTER_GUI_INPUT_PASS

	if p_event is InputEventMouseButton and _input_mode > 0:
		if p_event.is_pressed():
			# If picking
			if ui.is_picking():
				ui.pick(mouse_global_position)
				if not ui.operation_builder or not ui.operation_builder.is_ready():
					return AFTER_GUI_INPUT_STOP
			
			if modifier_ctrl and editor.get_tool() == Terrain3DEditor.HEIGHT:
				var height: float = terrain.data.get_height(mouse_global_position)
				ui.brush_data["height"] = height
				ui.tool_settings.set_setting("height", height)
				
			# If adjusting regions
			if editor.get_tool() == Terrain3DEditor.REGION:
				# Skip regions that already exist or don't
				var has_region: bool = terrain.data.has_regionp(mouse_global_position)
				var op: int = editor.get_operation()
				if	( has_region and op == Terrain3DEditor.ADD) or \
					( not has_region and op == Terrain3DEditor.SUBTRACT ):
					return AFTER_GUI_INPUT_STOP
			
			# If an automatic operation is ready to go (e.g. gradient)
			if ui.operation_builder and ui.operation_builder.is_ready():
				ui.operation_builder.apply_operation(editor, mouse_global_position, p_viewport_camera.rotation.y)
				return AFTER_GUI_INPUT_STOP

			# The Road tool owns its click handling: it adds a curve point via
			# ui.pick() above and never runs the C++ brush loop.
			if _is_road_tool_active():
				return AFTER_GUI_INPUT_STOP

			# Mouse clicked, start editing
			editor.start_operation(mouse_global_position)
			editor.operate(mouse_global_position, p_viewport_camera.rotation.y)
			return AFTER_GUI_INPUT_STOP
		
		# _input_apply released, save undo data
		elif editor.is_operating():
			editor.stop_operation()
			return AFTER_GUI_INPUT_STOP

	return AFTER_GUI_INPUT_PASS


func _read_input(p_event: InputEvent = null) -> AfterGUIInput:
	## Determine if user is moving camera or applying
	if Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT) or \
		p_event is InputEventMouseButton and p_event.is_released() and \
		p_event.get_button_index() == MOUSE_BUTTON_LEFT:
			_input_mode = 1 
	else:
			_input_mode = 0
	
	match get_setting("editors/3d/navigation/navigation_scheme", 0):
		2, 1: # Modo, Maya
			if Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT) or \
	 			( Input.is_key_pressed(KEY_ALT) and Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT) ):
					_input_mode = -1 
			if p_event is InputEventMouseButton and p_event.is_released() and \
				( p_event.get_button_index() == MOUSE_BUTTON_RIGHT or \
				( Input.is_key_pressed(KEY_ALT) and p_event.get_button_index() == MOUSE_BUTTON_LEFT )):
					rmb_release_time = Time.get_ticks_msec()
		0, _: # Godot
			if Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT) or \
				Input.is_mouse_button_pressed(MOUSE_BUTTON_MIDDLE):
					_input_mode = -1 
			if p_event is InputEventMouseButton and p_event.is_released() and \
				( p_event.get_button_index() == MOUSE_BUTTON_RIGHT or \
				p_event.get_button_index() == MOUSE_BUTTON_MIDDLE ):
					rmb_release_time = Time.get_ticks_msec()
	if _input_mode < 0:
		# Camera is moving, skip input
		return AFTER_GUI_INPUT_PASS

	## Determine modifiers pressed
	modifier_shift = Input.is_key_pressed(KEY_SHIFT)
	
	# Editor responds to modifier_ctrl so we must register touchscreen Invert 
	if _use_meta:
		modifier_ctrl = Input.is_key_pressed(KEY_META) || ui.inverted_input
	else:
		modifier_ctrl = Input.is_key_pressed(KEY_CTRL) || ui.inverted_input
	
	# Keybind enum: Alt,Space,Meta,Capslock
	var alt_key: int
	match get_setting("terrain3d/config/alt_key_bind", 0):
		3: alt_key = KEY_CAPSLOCK
		2: alt_key = KEY_META
		1: alt_key = KEY_SPACE
		0, _: alt_key = KEY_ALT
	modifier_alt = Input.is_key_pressed(alt_key)
	var current_mods: int = int(modifier_shift) | int(modifier_ctrl) << 1 | int(modifier_alt) << 2

	## Process Hotkeys
	if p_event is InputEventKey and \
			current_mods == 0 and \
			p_event.is_pressed() and \
			consume_hotkey(p_event):
		# Hotkey found, consume event, and stop input processing
		EditorInterface.get_editor_viewport_3d().set_input_as_handled()
		return AFTER_GUI_INPUT_STOP

	# Brush data is cleared on set_tool, or clicking textures in the asset dock
	# Update modifiers if changed or missing
	if  _last_modifiers != current_mods or not ui.brush_data.has("modifier_shift"):
		_last_modifiers = current_mods
		ui.brush_data["modifier_shift"] = modifier_shift
		ui.brush_data["modifier_ctrl"] = modifier_ctrl
		ui.brush_data["modifier_alt"] = modifier_alt
		ui.set_active_operation()

	## Continue processing input
	return AFTER_GUI_INPUT_CUSTOM


# Returns true if hotkey matches and operation triggered
func consume_hotkey(p_event: InputEventKey) -> bool:
	# Handle repeatable keys
	match p_event.keycode:
		KEY_BRACKETLEFT:
			ui.tool_settings.set_setting("size", ui.tool_settings.get_setting("size") - 1)
			return true
		KEY_BRACKETRIGHT:
			ui.tool_settings.set_setting("size", ui.tool_settings.get_setting("size") + 1)
			return true
		KEY_MINUS:
			ui.tool_settings.set_setting("strength", ui.tool_settings.get_setting("strength") - 1)
			return true
		KEY_EQUAL:
			ui.tool_settings.set_setting("strength", ui.tool_settings.get_setting("strength") + 1)
			return true
		
	if p_event.is_echo():
		return false
		
	# Handle non-repeatable keys
	match p_event.keycode:
		KEY_1, KEY_KP_1:
			terrain.set_show_region_grid(!terrain.get_show_region_grid())
		KEY_2, KEY_KP_2:
			terrain.label_distance = 4096.0 if is_zero_approx(terrain.label_distance) else 0.0 
		KEY_3, KEY_KP_3:
			terrain.material.set_show_contours(!terrain.get_show_contours())
		KEY_4, KEY_KP_4:
			terrain.set_show_slope(!terrain.get_show_slope())
		KEY_5, KEY_KP_5:
			terrain.set_show_vertex_grid(!terrain.get_show_vertex_grid())
		KEY_E:
			ui.toolbar.get_button("AddRegion").set_pressed(true)
		KEY_R:
			ui.toolbar.get_button("Raise").set_pressed(true)
		KEY_H:
			ui.toolbar.get_button("Height").set_pressed(true)
		KEY_S:
			ui.toolbar.get_button("Slope").set_pressed(true)
		KEY_C:
			ui.toolbar.get_button("PaintColor").set_pressed(true)
		KEY_N:
			ui.toolbar.get_button("PaintNavigableArea").set_pressed(true)
		KEY_I:
			ui.toolbar.get_button("InstanceMeshes").set_pressed(true)
		KEY_X:
			ui.toolbar.get_button("AddHoles").set_pressed(true)
		KEY_W:
			ui.toolbar.get_button("PaintWetness").set_pressed(true)
		KEY_B:
			ui.toolbar.get_button("PaintTexture").set_pressed(true)
		KEY_V:
			ui.toolbar.get_button("SprayTexture").set_pressed(true)
		KEY_A:
			ui.toolbar.get_button("PaintAutoshader").set_pressed(true)
		KEY_D:
			ui.toolbar.get_button("Road").set_pressed(true)
		KEY_T:
			ui.tool_settings.inverse_slope_range()
		_:
			return false
	return true


## Road Helpers


func _is_road_tool_active() -> bool:
	return editor != null and int(editor.get_tool()) == RoadConst.TOOL_ROAD


## Handles the inputs the road tool owns. The road is not a scene node, so all
## picking, dragging and drawing is routed here instead of through the C++ brush
## pipeline.
func _handle_road_input(p_camera: Camera3D, p_mouse: Vector2, p_world: Vector3, p_event: InputEvent) -> AfterGUIInput:
	var manager: Terrain3DRoadManager = ui.road_manager if ui else null
	if manager == null:
		return AFTER_GUI_INPUT_PASS

	# Modifier keys are needed before the road manager runs.
	_read_input(p_event)

	if p_event is InputEventKey and p_event.is_pressed() and not p_event.is_echo():
		match p_event.keycode:
			KEY_ESCAPE:
				manager.clear_selection()
				EditorInterface.get_editor_viewport_3d().set_input_as_handled()
				return AFTER_GUI_INPUT_STOP
			KEY_DELETE, KEY_BACKSPACE:
				manager.delete_selection()
				EditorInterface.get_editor_viewport_3d().set_input_as_handled()
				return AFTER_GUI_INPUT_STOP
		return AFTER_GUI_INPUT_PASS

	if p_event is InputEventMouseButton and p_event.get_button_index() == MOUSE_BUTTON_LEFT:
		if p_event.is_pressed():
			if p_event.is_double_click():
				if manager.on_double_click(p_camera, p_mouse, p_world):
					EditorInterface.get_editor_viewport_3d().set_input_as_handled()
					return AFTER_GUI_INPUT_STOP
				return AFTER_GUI_INPUT_PASS
			if manager.on_press(p_camera, p_mouse, p_world):
				EditorInterface.get_editor_viewport_3d().set_input_as_handled()
				return AFTER_GUI_INPUT_STOP
		else:
			manager.on_release()
			EditorInterface.get_editor_viewport_3d().set_input_as_handled()
			return AFTER_GUI_INPUT_STOP
		return AFTER_GUI_INPUT_PASS

	if p_event is InputEventMouseMotion:
		if Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT):
			if manager.on_drag(p_camera, p_mouse, p_world):
				return AFTER_GUI_INPUT_STOP
		else:
			manager.update_hover(p_camera, p_mouse)
		return AFTER_GUI_INPUT_PASS

	return AFTER_GUI_INPUT_PASS


## EditorPlugin hook: draws the road overlay on top of the 3D viewport.
##
## This is the editor's own overlay layer, so it cannot be occluded by terrain and
## needs no depth or lift tricks. All sizes are in pixels.
func _forward_3d_draw_over_viewport(p_overlay: Control) -> void:
	if not _is_road_tool_active():
		return
	var manager: Terrain3DRoadManager = ui.road_manager if ui else null
	if manager == null or not manager.is_drawing:
		return

	# Fall back to the viewport's own camera when no input has been received yet,
	# so the path is visible the moment the tool is selected instead of only after
	# the first mouse movement.
	var camera: Camera3D = _viewport_camera
	if camera == null or not is_instance_valid(camera):
		camera = _resolve_viewport_camera()
	if camera == null:
		return
	_viewport_camera = camera

	RoadOverlay2D.draw(p_overlay, camera, manager.road_set,
		manager.selected_road, manager.selected_point, manager.get_raw_path(),
		manager.is_stroke_active(), manager.get_hover_axis(),
		manager.get_gizmo_position(), manager.is_gizmo_active(),
		manager.get_surface_frames())


## Finds the 3D viewport camera without waiting for an input event.
func _resolve_viewport_camera() -> Camera3D:
	var viewport_3d: Node = EditorInterface.get_editor_viewport_3d(0)
	if viewport_3d == null:
		return null
	if viewport_3d is SubViewport:
		return (viewport_3d as SubViewport).get_camera_3d()
	if viewport_3d is Node:
		var vp: Viewport = viewport_3d.get_viewport()
		if vp != null:
			return vp.get_camera_3d()
	return null


## Asks the editor to repaint the overlay. Called after every interaction so the
## path follows the cursor while drawing.
func _refresh_road_overlay() -> void:
	if _is_road_tool_active():
		update_overlays()


## Called by the editor before the scene is saved. Roads live outside the scene,
## so they are written to the terrain data directory here.
func save_road_data() -> void:
	if ui == null or ui.road_manager == null:
		return
	var err: Error = ui.road_manager.save_roads()
	if err != OK and err != ERR_UNCONFIGURED:
		push_warning("Terrain3D Road: saving roads failed with error %d" % err)


## EditorPlugin hook: fires when the project is saved or the editor closes.
func _save_external_data() -> void:
	save_road_data()


func _on_scene_changed(scene_root: Node) -> void:
	if debug:
		print("Terrain3DEditorPlugin: _on_scene_changed: ", scene_root)
	if not scene_root:
		return

	if ui and ui.road_manager:
		ui.road_manager.load_roads()

	for node in scene_root.find_children("", "Terrain3DObjects"):
		node.editor_setup(self)

	asset_dock.update_assets()


func get_terrain() -> Terrain3D:
	if is_terrain_valid():
		return terrain
	elif is_instance_valid(_last_terrain) and is_terrain_valid(_last_terrain):
		return _last_terrain
	else:
		return null


func is_terrain_valid(p_terrain: Terrain3D = null) -> bool:
	var t: Terrain3D
	if p_terrain:
		t = p_terrain
	else:
		t = terrain
	if is_instance_valid(t) and t.is_inside_tree() and t.data:
		return true
	return false


func is_selected() -> bool:
	var selected: Array[Node] = EditorInterface.get_selection().get_selected_nodes()
	for node in selected:
		if ( is_instance_valid(_last_terrain) and node.get_instance_id() == _last_terrain.get_instance_id() ) or \
			node is Terrain3D:
				return true
	return false	


func select_terrain() -> void:
	if debug and is_selected():
		print("Terrain3DEditorPlugin: Terrain is selected, skipping")
	if is_instance_valid(_last_terrain) and is_terrain_valid(_last_terrain) and not is_selected():
		var es: EditorSelection = EditorInterface.get_selection()
		if debug:
			print("Terrain3DEditorPlugin: Clearing and reselecting terrain")
		es.clear()
		es.add_node(_last_terrain)


## Editor Settings


func setup_editor_settings() -> void:
	editor_settings = EditorInterface.get_editor_settings()
	if not editor_settings.has_setting("terrain3d/config/alt_key_bind"):
		editor_settings.set("terrain3d/config/alt_key_bind", 0)
	var property_info = {
		"name": "terrain3d/config/alt_key_bind",
		"type": TYPE_INT,
		"hint": PROPERTY_HINT_ENUM,
		"hint_string": "Alt,Space,Meta,Capslock"
	}
	editor_settings.add_property_info(property_info)
	

func set_setting(p_str: String, p_value: Variant) -> void:
	editor_settings.set_setting(p_str, p_value)


func get_setting(p_str: String, p_default: Variant) -> Variant:
	if editor_settings.has_setting(p_str):
		return editor_settings.get_setting(p_str)
	else:
		return p_default


func has_setting(p_str: String) -> bool:
	return editor_settings.has_setting(p_str)


func erase_setting(p_str: String) -> void:
	editor_settings.erase(p_str)


## Undo / Redo Functions


func create_undo_action(p_action_name: String) -> void:
	get_undo_redo().create_action(p_action_name, UndoRedo.MERGE_DISABLE, terrain)


func add_undo_method(p_method: Callable) -> void:
	var args := [ p_method.get_object(), p_method.get_method() ]
	args.append_array(p_method.get_bound_arguments())
	get_undo_redo().add_undo_method.callv(args)


func add_do_method(p_method: Callable) -> void:
	var args := [ p_method.get_object(), p_method.get_method() ]
	args.append_array(p_method.get_bound_arguments())
	get_undo_redo().add_do_method.callv(args)


func commit_action(p_execute: bool) -> void:
	get_undo_redo().commit_action(p_execute)

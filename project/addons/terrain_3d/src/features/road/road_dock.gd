# Copyright 漏 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Dock for the Terrain3D Road tool.
#
# Live re-builds every time the selection or a road value changes. Values are
# bound directly to the selected road's profile, so editing width here is the
# same as editing the .tres resource.
@tool
class_name Terrain3DRoadDock
extends PanelContainer

const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")

var manager: Terrain3DRoadManager
var plugin: EditorPlugin


## Resolves a plugin string through the editor's own translation tables.
func _t(p_text: String) -> String:
	if plugin == null or plugin.i18n == null:
		return p_text
	return plugin.i18n.text(p_text)

var _road_list: ItemList
var _status: Label
var _warning: Label
var _language: OptionButton

var _applying: bool = false

# Road (profile) property widgets, keyed by property name.
var _road_widgets: Dictionary = {}
# Point property widgets, keyed by property name.
var _point_widgets: Dictionary = {}

var _root_box: VBoxContainer


func initialize(p_plugin: EditorPlugin, p_manager: Terrain3DRoadManager) -> void:
	plugin = p_plugin
	manager = p_manager
	_build_ui()
	manager.changed.connect(refresh)
	manager.status_message.connect(_on_status_message)
	refresh()


func _build_ui() -> void:
	var scroll: ScrollContainer = ScrollContainer.new()
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	add_child(scroll)
	scroll.set_v_size_flags(Control.SIZE_EXPAND_FILL)

	_root_box = VBoxContainer.new()
	_root_box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(_root_box)

	# --- Warning line (data directory missing) ---
	_warning = Label.new()
	_warning.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_warning.add_theme_color_override("font_color", Color(1.0, 0.75, 0.3))
	_warning.hide()
	_root_box.add_child(_warning)

	# --- Toolbar buttons ---
	var buttons: HBoxContainer = HBoxContainer.new()
	_root_box.add_child(buttons)
	buttons.add_child(_make_button("AddRoad", _t("Road"), _on_add_road))
	buttons.add_child(_make_button("ApplyRoad", _t("Apply Road"), _on_apply))
	buttons.add_child(_make_button("RebuildAll", _t("Rebuild All Roads"), _on_rebuild_all))
	buttons.add_child(_make_button("BakeRoads", _t("Bake Roads"), _on_bake))

	# --- Road list ---
	_root_box.add_child(HSeparator.new())
	_root_box.add_child(_make_section_label(_t("Roads")))

	_road_list = ItemList.new()
	_road_list.custom_minimum_size.y = 120
	_road_list.item_selected.connect(_on_road_selected)
	_root_box.add_child(_road_list)

	# --- Selected road properties ---
	_root_box.add_child(HSeparator.new())
	_root_box.add_child(_make_section_label(_t("Selected Road")))
	_add_road_properties()

	# --- Selected point properties ---
	_root_box.add_child(HSeparator.new())
	_root_box.add_child(_make_section_label(_t("Selected Point")))
	_add_point_properties()

	# --- Status + language ---
	_root_box.add_child(HSeparator.new())
	_status = Label.new()
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status.add_theme_color_override("font_color", Color(0.7, 0.7, 0.7))
	_root_box.add_child(_status)

	var lang_row: HBoxContainer = HBoxContainer.new()
	_root_box.add_child(lang_row)
	var lang_label: Label = Label.new()
	lang_label.text = _t("Language") + ":"
	lang_row.add_child(lang_label)
	_language = OptionButton.new()
	_language.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lang_row.add_child(_language)
	_language.item_selected.connect(_on_language_selected)
	# Filled by refresh() -> _refresh_language(), which also selects the saved locale.


func _make_button(p_name: String, p_text: String, p_callback: Callable) -> Button:
	var button: Button = Button.new()
	button.name = p_name
	button.text = p_text
	button.pressed.connect(p_callback)
	return button


func _make_section_label(p_text: String) -> Label:
	var label: Label = Label.new()
	label.text = p_text
	label.add_theme_font_size_override("font_size", 13)
	return label


## Adds a labelled editor widget bound to a road profile property.
func _add_road_property(p_property: String, p_label: String, p_hint: int, p_min: float = 0.0, p_max: float = 0.0, p_step: float = 0.0) -> void:
	var row: HBoxContainer = HBoxContainer.new()
	_root_box.add_child(row)

	var label: Label = Label.new()
	label.text = p_label
	label.custom_minimum_size.x = 130
	row.add_child(label)

	var widget: Control
	match p_hint:
		PROPERTY_HINT_RANGE:
			var spin: EditorSpinSlider = EditorSpinSlider.new()
			spin.min_value = p_min
			spin.max_value = p_max
			spin.step = p_step
			spin.hide_slider = true
			spin.value_changed.connect(_on_road_value_changed.bind(p_property))
			widget = spin
		PROPERTY_HINT_ENUM:
			var option: OptionButton = OptionButton.new()
			option.item_selected.connect(_on_road_enum_changed.bind(p_property))
			widget = option
		_:
			var check: CheckBox = CheckBox.new()
			check.toggled.connect(_on_road_value_changed.bind(p_property))
			widget = check

	widget.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(widget)
	_road_widgets[p_property] = {"widget": widget, "hint": p_hint}


func _add_road_properties() -> void:
	_add_road_property("width", _t("Width"), PROPERTY_HINT_RANGE, 0.5, 64.0, 0.1)
	_add_road_property("shoulder_width", _t("Shoulder Width"), PROPERTY_HINT_RANGE, 0.0, 16.0, 0.05)
	_add_road_property("height_offset", _t("Height Offset"), PROPERTY_HINT_RANGE, -20.0, 20.0, 0.01)
	_add_road_property("tension", _t("Tension"), PROPERTY_HINT_RANGE, 0.0, 1.0, 0.01)
	_add_road_property("simplify", _t("Simplify"), PROPERTY_HINT_RANGE, 0.0, 20.0, 0.1)
	_add_road_property("smooth", _t("Smooth"), PROPERTY_HINT_RANGE, 0.0, 5.0, 1.0)
	_add_road_property("max_curvature", _t("Max Curvature"), PROPERTY_HINT_RANGE, 0.0, 1.0, 0.001)
	_add_road_property("elevation_mode", _t("Elevation Mode"), PROPERTY_HINT_ENUM)
	_add_road_property("max_grade", _t("Max Grade"), PROPERTY_HINT_RANGE, 0.0, 2.0, 0.01)
	_add_road_property("max_cut", _t("Max Cut"), PROPERTY_HINT_RANGE, 0.0, 100.0, 0.1)
	_add_road_property("max_fill", _t("Max Fill"), PROPERTY_HINT_RANGE, 0.0, 100.0, 0.1)
	_add_road_property("edge_margin", _t("Edge Margin"), PROPERTY_HINT_RANGE, 0.0, 16.0, 0.05)
	_add_road_property("edge_falloff", _t("Edge Falloff"), PROPERTY_HINT_RANGE, 0.0, 32.0, 0.05)
	_add_road_property("falloff_ease", _t("Falloff Ease"), PROPERTY_HINT_RANGE, -4.0, 4.0, 0.05)
	# Id 0 is not offered: it encodes "unpainted", so a road using it would be invisible.
	_add_road_property("road_texture_id", _t("Road Texture"), PROPERTY_HINT_RANGE, 1, 31, 1)
	_add_road_property("blend_jitter", _t("Blend Jitter"), PROPERTY_HINT_RANGE, 0.0, 1.0, 0.01)
	_add_road_property("align_uv", _t("Align UV"), PROPERTY_HINT_NONE)
	_add_road_property("mark_navigation", _t("Mark Navigation"), PROPERTY_HINT_NONE)
	_add_road_property("carve_holes", _t("Carve Holes"), PROPERTY_HINT_NONE)


func _add_point_property(p_property: String, p_label: String) -> void:
	var row: HBoxContainer = HBoxContainer.new()
	_root_box.add_child(row)

	var label: Label = Label.new()
	label.text = p_label
	label.custom_minimum_size.x = 130
	row.add_child(label)

	var spin: EditorSpinSlider = EditorSpinSlider.new()
	spin.min_value = 0.0
	spin.max_value = 64.0
	spin.step = 0.1
	spin.hide_slider = true
	spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	spin.value_changed.connect(_on_point_value_changed.bind(p_property))
	row.add_child(spin)
	_point_widgets[p_property] = spin


func _add_point_properties() -> void:
	_add_point_property("width_override", _t("Width Override"))


# ---------------------------------------------------------------------------
# Refresh
# ---------------------------------------------------------------------------

func refresh() -> void:
	if manager == null:
		return
	_refresh_warning()
	_refresh_road_list()
	_refresh_road_properties()
	_refresh_point_properties()
	_refresh_language()


func _refresh_warning() -> void:
	var missing: bool = not manager.has_data_directory()
	if missing:
		_warning.visible = true
		_warning.text = _t("No data directory specified. Select a directory then save the scene to write data.")
		return

	# Warn when the road is thinner than the terrain can represent.
	#
	# The control map stores one texture id per vertex-spacing cell, so a road narrower
	# than roughly two cells cannot have a smooth border: its edge snaps to whole cells
	# and the width visibly oscillates by up to 0.7 of a cell. That is a property of the
	# data format, not of the rasteriser, so the tool's job is to say so rather than to
	# quietly bake a wavy ribbon.
	var narrow: String = _narrow_road_warning()
	if narrow.is_empty():
		_warning.visible = false
		return
	_warning.visible = true
	_warning.text = _t(narrow)


## Returns a warning string when any road is narrower than two terrain cells.
func _narrow_road_warning() -> String:
	var info: Dictionary = narrow_road_info(manager.road_set if manager != null else null,
		manager.terrain.vertex_spacing if manager != null and manager.terrain != null else 0.0)
	if info.is_empty():
		return ""
	# Translate the template before substituting, so the msgid still matches the .po file.
	return _t("\"%s\" is %.2f m wide, but the terrain grid is %.2f m. Roads narrower than %.2f m cannot have a smooth edge and will look uneven. Increase the width or reduce Vertex Spacing.") % [
		info["road"], info["width"], info["spacing"], info["minimum"]]


## Pure form of the narrow-road rule, so it can be tested without an editor.
##
## Returns {} when every road is at least two cells wide, otherwise a dictionary with
## the offending road's name, its narrowest width, the grid spacing and the minimum
## width that would render smoothly.
##
## The control map stores one texture id per vertex-spacing cell. A road thinner than
## about two cells cannot have a smooth border: its edge snaps to whole cells and the
## width oscillates by up to 0.7 of a cell. That is a property of the data format rather
## than of the rasteriser, so the tool reports it instead of quietly baking a wavy ribbon
## the user cannot fix by adjusting road parameters.
static func narrow_road_info(p_set: Terrain3DRoadSet, p_vertex_spacing: float) -> Dictionary:
	if p_set == null or p_vertex_spacing <= 0.0:
		return {}
	var spacing: float = maxf(p_vertex_spacing, 0.01)
	var minimum: float = spacing * 2.0

	var narrowest: float = INF
	var road_name: String = ""
	for i: int in p_set.get_count():
		var road: Terrain3DRoad = p_set.get_road(i)
		if road == null or road.get_point_count() < 2:
			continue
		var prof: Terrain3DRoadProfile = road.get_profile()
		if prof == null:
			continue
		var width: float = prof.width
		for j: int in road.get_point_count():
			width = minf(width, road.get_width_at(j))
		if width < narrowest:
			narrowest = width
			road_name = road.name

	if narrowest >= minimum:
		return {}
	return {
		"road": road_name,
		"width": narrowest,
		"spacing": spacing,
		"minimum": minimum,
	}


func _refresh_road_list() -> void:
	_road_list.clear()
	if manager.road_set == null:
		return
	var set: Terrain3DRoadSet = manager.road_set
	for i: int in set.get_count():
		var road: Terrain3DRoad = set.get_road(i)
		if road == null:
			continue
		# Select by the item's own index, not by the set index. Skipping a null road
		# shifts every later item, so using `i` selected the wrong row.
		var item: int = _road_list.add_item(
			"%d. %s (%d)" % [i + 1, road.name, road.get_point_count()])
		_road_list.set_item_metadata(item, i)
		if i == manager.selected_road:
			_road_list.select(item)


func _refresh_road_properties() -> void:
	var road: Terrain3DRoad = manager.get_selected_road()
	var prof: Terrain3DRoadProfile = null
	if road != null:
		prof = road.get_profile()

	for property: String in _road_widgets:
		var entry: Dictionary = _road_widgets[property]
		var widget: Control = entry["widget"]
		var hint: int = entry["hint"]
		_set_widget_enabled(widget, prof != null)

		if prof == null:
			continue

		var value: Variant = prof.get(property)
		if value == null:
			continue
		_applying = true
		match hint:
			PROPERTY_HINT_ENUM:
				var option: OptionButton = widget
				_populate_elevation_options(option)
				option.selected = int(value)
			PROPERTY_HINT_RANGE:
				var spin: EditorSpinSlider = widget
				spin.set_value_no_signal(float(value))
			_:
				var check: CheckBox = widget
				check.set_pressed_no_signal(bool(value))
		_applying = false


## EditorSpinSlider and friends have no `editable` property, so disable by
## blocking input instead.
func _set_widget_enabled(p_widget: Control, p_enabled: bool) -> void:
	p_widget.mouse_filter = Control.MOUSE_FILTER_STOP if p_enabled else Control.MOUSE_FILTER_IGNORE
	p_widget.modulate = Color.WHITE if p_enabled else Color(1, 1, 1, 0.45)
	if p_widget is BaseButton:
		(p_widget as BaseButton).disabled = not p_enabled


func _refresh_point_properties() -> void:
	var road: Terrain3DRoad = manager.get_selected_road()
	var point: Terrain3DRoadPoint = null
	if road != null and manager.selected_point >= 0 and manager.selected_point < road.get_point_count():
		point = road.points[manager.selected_point]

	for property: String in _point_widgets:
		var spin: EditorSpinSlider = _point_widgets[property]
		_set_widget_enabled(spin, point != null)
		if point == null:
			continue
		_applying = true
		spin.set_value_no_signal(float(point.get(property)))
		_applying = false


func _refresh_language() -> void:
	if _language == null or plugin == null or plugin.i18n == null:
		return
	var saved: String = plugin.i18n.get_saved_locale()
	var options: Array = plugin.i18n.get_locale_options()
	_applying = true
	_language.clear()
	for i: int in options.size():
		_language.add_item(_t(options[i]["label"]), i)
		if options[i]["code"] == saved:
			_language.select(i)
	_applying = false


func _populate_elevation_options(p_option: OptionButton) -> void:
	if p_option.item_count > 0:
		return
	p_option.add_item(_t("Follow Curve"), Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE)
	p_option.add_item(_t("Project Terrain"), Terrain3DRoadProfile.ElevationMode.PROJECT_TERRAIN)
	p_option.add_item(_t("Project Smooth"), Terrain3DRoadProfile.ElevationMode.PROJECT_SMOOTH)


# ---------------------------------------------------------------------------
# Callbacks
# ---------------------------------------------------------------------------

func _on_add_road() -> void:
	manager.clear_selection()
	# Arm a pending road; it joins the set once the user draws a stroke. Creating it
	# immediately would leave an empty road behind if they change their mind.
	manager.arm_new_road()


func _on_apply() -> void:
	manager.apply_selected()


func _on_rebuild_all() -> void:
	if manager.road_set == null:
		return
	var rebuild: Terrain3DRoadRebuild = preload("res://addons/terrain_3d/src/features/road/road_rebuild.gd").new(manager.terrain)
	var result: int = rebuild.rebuild_all(manager.road_set)
	if result < 0:
		manager.status_message.emit(rebuild.error)
		return
	# rebuild_all() already replayed every road, so scheduling another rebuild would
	# bake the whole stack a second time for no reason.
	manager.refresh_from_undo()


func _on_bake() -> void:
	if manager.road_set == null:
		return
	var rebuild: Terrain3DRoadRebuild = preload("res://addons/terrain_3d/src/features/road/road_rebuild.gd").new(manager.terrain)
	rebuild.bake_all(manager.road_set)


func _on_road_selected(p_index: int) -> void:
	# p_index is the ItemList row. Map it back to the set index via metadata, because
	# rows and set entries diverge when a null road is skipped.
	if p_index < 0 or p_index >= _road_list.item_count:
		return
	var set_index: Variant = _road_list.get_item_metadata(p_index)
	if set_index == null:
		return
	manager.select_road(int(set_index))


func _on_road_value_changed(p_value: float, p_property: String) -> void:
	if _applying:
		return
	var road: Terrain3DRoad = manager.get_selected_road()
	if road == null:
		return
	var prof: Terrain3DRoadProfile = road.get_profile()
	prof.set(p_property, p_value)
	manager.request_rebuild()


func _on_road_enum_changed(p_index: int, p_property: String) -> void:
	if _applying:
		return
	var road: Terrain3DRoad = manager.get_selected_road()
	if road == null:
		return
	var prof: Terrain3DRoadProfile = road.get_profile()
	prof.set(p_property, p_index)
	manager.request_rebuild()


func _on_point_value_changed(p_value: float, p_property: String) -> void:
	if _applying:
		return
	var road: Terrain3DRoad = manager.get_selected_road()
	if road == null:
		return
	if manager.selected_point < 0 or manager.selected_point >= road.get_point_count():
		return
	var point: Terrain3DRoadPoint = road.points[manager.selected_point]
	point.set(p_property, p_value)
	manager.request_rebuild()


func _on_language_selected(p_index: int) -> void:
	if _applying:
		return
	if plugin == null or plugin.i18n == null:
		return
	var options: Array = plugin.i18n.get_locale_options()
	if p_index < 0 or p_index >= options.size():
		return
	plugin.i18n.set_locale(options[p_index]["code"])
	# Rebuild the whole dock so every label picks up the new locale.
	_rebuild_translated_labels()
	refresh()


## Updates text on widgets created once in _build_ui().
func _rebuild_translated_labels() -> void:
	var add: Button = find_child("AddRoad", true, false)
	if add:
		add.text = _t("Road")
	var apply: Button = find_child("ApplyRoad", true, false)
	if apply:
		apply.text = _t("Apply Road")
	var rebuild: Button = find_child("RebuildAll", true, false)
	if rebuild:
		rebuild.text = _t("Rebuild All Roads")
	var bake: Button = find_child("BakeRoads", true, false)
	if bake:
		bake.text = _t("Bake Roads")
	if _status:
		_status.text = ""
	_refresh_language()


func _on_status_message(p_message: String) -> void:
	if _status:
		_status.text = p_message
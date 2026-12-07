@tool
class_name Terrain3DLiveInfoPanel
extends MarginContainer

@onready var info_label: Label = %InfoLabel
@onready var panel_container: PanelContainer = $PanelContainer

var plugin: EditorPlugin
var enabled: bool = false: set = set_enabled


## Resolves a plugin string through the editor's own translation tables.
func _t(p_text: String) -> String:
	if plugin == null or plugin.i18n == null:
		return p_text
	return plugin.i18n.text(p_text)


func _ready() -> void:
	if not plugin.has_setting("terrain3d/config/live_info_panel_enabled"):
		plugin.set_setting("terrain3d/config/live_info_panel_enabled", enabled)
	set_enabled(plugin.get_setting("terrain3d/config/live_info_panel_enabled", false))
	panel_container.add_theme_stylebox_override(&"panel", get_theme_stylebox(&"Information3dViewport", &"EditorStyles"))
	info_label.text = _labels()


func update(cursor_position: Vector3) -> void:
	if not enabled:
		return
		
	var region_loc: Vector2i = plugin.terrain.data.get_region_location(cursor_position)
	var in_region: bool = plugin.terrain.data.has_region(region_loc)
	var lbl_text: String
	lbl_text += _t("Cursor Pos") + ": %0.1f, %0.1f\n" % [ cursor_position.x, cursor_position.z ]
	lbl_text += _t("Region") + ": %s, %s\n" % [region_loc.x, region_loc.y]

	var slope: float = rad_to_deg(plugin.terrain.data.get_normal(cursor_position).angle_to(Vector3.UP))
	if  not in_region or is_nan(slope):
		lbl_text += _t("Height") + ": (%.2f)\n" % cursor_position.y
		lbl_text += _t("Slope") + ": -\n"
		lbl_text += _t("Texture") + ": -"
	else:
		var heights := Vector2(plugin.terrain.data.get_height(cursor_position), plugin.terrain.data.get_surface_height(cursor_position))
		lbl_text += _t("Height") + ": %0.2f" % heights.x + ( " (%.2f)\n" % heights.y if abs(heights.x - heights.y) > .1 else "\n" )
		lbl_text += _t("Slope") + ": %0.1f掳\n" % slope
		var texture_id: Vector3 = plugin.terrain.data.get_texture_id(cursor_position)
		var auto: String = _t("Auto") if plugin.terrain.data.get_control_auto(cursor_position) else "-"
		lbl_text += _t("Texture") + ": %02d | %02d | %.1f | %s" % [texture_id.x, texture_id.y, texture_id.z, auto ]
	info_label.text = lbl_text


## Empty-state labels, one per line, shown before the cursor is over terrain.
func _labels() -> String:
	return "%s:\n%s:\n%s:\n%s:\n%s:" % [
		_t("Cursor Pos"), _t("Region"), _t("Height"), _t("Slope"), _t("Texture")]

	
func _enter_tree() -> void:
	if not visibility_changed.is_connected(_on_visibilty_changed):
		visibility_changed.connect(_on_visibilty_changed)
		

func _exit_tree() -> void:
	if visibility_changed.is_connected(_on_visibilty_changed):
		visibility_changed.disconnect(_on_visibilty_changed)


func set_enabled(value: bool) -> void:
	enabled = value
	visible = enabled
	plugin.set_setting("terrain3d/config/live_info_panel_enabled", enabled)


# When de/selecting the Terrain3D node the live info panel is hidden/shown
# We don't want it to be revealed if it is not enabled 
func _on_visibilty_changed() -> void:
	if not enabled and visible:
		visible = false

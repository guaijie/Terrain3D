# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Internationalization helper for the Terrain3D editor plugin.
#
# Loads the .po files that live next to this script and resolves plugin strings.
#
# This is owned by Terrain3DEditorPlugin, not by any feature. The toolbar and the
# bottom bar belong to the tools that shipped before this file existed, so their
# translation must not depend on any one feature initialising correctly.
#
# Strings are resolved through text() rather than TranslationServer.
#
# The editor owns TranslationServer.set_locale() and rewrites it after plugins load:
# with the editor's own language set to "auto", the locale ends up as "auto" or the
# system default, and every tr() call in the plugin falls back to English. Setting
# the locale from a plugin only holds until the editor's next pass, and there is no
# locale-changed signal to react to. Reading our own Translation objects directly
# is immune to that, and costs nothing extra because the files are already loaded.
#
# The language preference is stored in EditorSettings under `terrain3d/locale`.
@tool
extends RefCounted

const LOCALE_DIR: String = "res://addons/terrain_3d/src/locales"
const ES_LOCALE: String = "terrain3d/locale"

## Written with a leading underscore so it never collides with a real locale code.
const LOCALE_AUTO: String = "auto"

## Locale codes that have a .po file in LOCALE_DIR.
const SUPPORTED: PackedStringArray = ["en", "zh_CN"]

## Display names for the language dropdown. Keys must match SUPPORTED.
const DISPLAY_NAMES: Dictionary = {
	LOCALE_AUTO: "Follow System",
	"en": "English",
	"zh_CN": "Simplified Chinese",
}

## code -> Translation, kept separate from TranslationServer on purpose.
var _tables: Dictionary = {}
var _plugin: EditorPlugin

## The instance registered by Terrain3DEditorPlugin. Lets scripts that have no
## path back to the plugin (asset dock entries, multi_picker) resolve strings.
static var _instance: RefCounted = null


func setup(p_plugin: EditorPlugin) -> void:
	_plugin = p_plugin
	_instance = self
	_load_all()
	# Still register with TranslationServer so the editor's own tooltips and
	# built-in controls pick the locale up when they can. Correctness does not
	# depend on it: text() reads _tables directly.
	TranslationServer.set_locale(get_effective_locale())
	print("Terrain3D i18n: OS=%s saved=%s effective=%s loaded=%s"
		% [OS.get_locale(), get_saved_locale(), get_effective_locale(), _tables.keys()])


## Loads every .po in LOCALE_DIR into _tables. Safe to call more than once.
func _load_all() -> void:
	_tables.clear()
	for code: String in SUPPORTED:
		var path: String = "%s/%s.po" % [LOCALE_DIR, code]
		if not ResourceLoader.exists(path):
			push_warning("Terrain3D i18n: %s does not exist" % path)
			continue
		var res: Resource = load(path)
		var translation: Translation = res as Translation
		if translation == null:
			push_warning("Terrain3D i18n: %s did not import as a Translation" % path)
			continue
		_tables[code] = translation


## Translates p_text into the plugin's active locale.
##
## Returns p_text unchanged when the locale has no entry, which is what lets a
## partially translated locale ship without blank labels.
func text(p_text: String) -> String:
	if p_text.is_empty() or _tables.is_empty():
		return p_text
	var table: Translation = _tables.get(_resolve(get_saved_locale()))
	if table == null:
		return p_text
	var translated: String = table.get_message(p_text)
	return p_text if translated.is_empty() else translated


## Static entry point for scripts with no reference to the plugin node.
static func translate(p_text: String) -> String:
	if _instance == null:
		return p_text
	return _instance.text(p_text)


## Returns the locale that should actually be used, resolving LOCALE_AUTO
## against the editor's/system's current locale.
func get_effective_locale() -> String:
	return _resolve(get_saved_locale())


func get_saved_locale() -> String:
	if _plugin == null:
		return LOCALE_AUTO
	return _plugin.get_setting(ES_LOCALE, LOCALE_AUTO)


func set_locale(p_locale: String) -> void:
	if _plugin == null:
		return
	_plugin.set_setting(ES_LOCALE, p_locale)
	TranslationServer.set_locale(_resolve(p_locale))


## LOCALE_AUTO maps to the OS locale, clamped to a language we ship.
func _resolve(p_locale: String) -> String:
	if p_locale != LOCALE_AUTO:
		return p_locale
	var os_locale: String = OS.get_locale()
	if os_locale.begins_with("zh"):
		return "zh_CN"
	return "en"


## Builds the entries for the dock's language dropdown.
## Returns an Array of { code: String, label: String }.
func get_locale_options() -> Array:
	var options: Array = []
	for code: String in ([LOCALE_AUTO] + Array(SUPPORTED)):
		options.push_back({
			"code": code,
			"label": DISPLAY_NAMES.get(code, code),
		})
	return options
# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Ordered collection of roads belonging to one Terrain3D.
#
# One set per terrain data directory. Saved as `<data_directory>/roads/road_set.res`
# and every road as its own file so that concurrent edits rarely conflict.
@tool
class_name Terrain3DRoadSet
extends Resource

## Directory name inside the terrain data directory.
const ROAD_DIR: String = "roads"
const SET_FILENAME: String = "road_set.res"
const ROAD_PREFIX: String = "road_"

## Roads in draw order. Later roads are applied on top of earlier ones.
@export var roads: Array[Terrain3DRoad] = []

var _dir: String = ""


func get_set_path() -> String:
	return _dir.path_join(SET_FILENAME)


func get_road_path(p_index: int) -> String:
	return _dir.path_join("%s%03d.res" % [ROAD_PREFIX, p_index])


func is_empty() -> bool:
	return roads.is_empty()


func get_count() -> int:
	return roads.size()


func add_road(p_road: Terrain3DRoad) -> void:
	roads.push_back(p_road)


## Removes a road from the set and returns it, so the caller can restore its
## baseline before dropping it.
func remove_road(p_index: int) -> Terrain3DRoad:
	if p_index < 0 or p_index >= roads.size():
		return null
	var road: Terrain3DRoad = roads[p_index]
	roads.remove_at(p_index)
	return road


func get_road(p_index: int) -> Terrain3DRoad:
	if p_index < 0 or p_index >= roads.size():
		return null
	return roads[p_index]


## Loads the road set from a terrain data directory.
##
## If the index file is missing or empty, the individual `road_NNN.res` files are
## scanned and the index is rebuilt from them. This matters because the index is a
## single point of failure: losing it otherwise orphans every road file and makes
## the whole feature appear empty even though the data is still on disk.
static func load_from(p_data_dir: String) -> Terrain3DRoadSet:
	var set: Terrain3DRoadSet = Terrain3DRoadSet.new()
	set._dir = p_data_dir.path_join(ROAD_DIR)
	if p_data_dir.is_empty():
		return set

	var set_path: String = set.get_set_path()
	if not ResourceLoader.exists(set_path):
		return set._recover_from_files()

	var loaded: Resource = ResourceLoader.load(set_path, "", ResourceLoader.CACHE_MODE_REPLACE)
	var loaded_set: Terrain3DRoadSet = loaded as Terrain3DRoadSet
	if loaded_set == null:
		push_warning("Road: %s did not load as Terrain3DRoadSet" % set_path)
		return set._recover_from_files()

	loaded_set._dir = set._dir
	# A non-empty index is authoritative.
	if not loaded_set.roads.is_empty():
		# Road resources are saved with their own file path; make sure each one is
		# attached so a later save writes back to the same file.
		for i: int in loaded_set.roads.size():
			var road: Terrain3DRoad = loaded_set.roads[i]
			if road == null:
				continue
			var road_path: String = loaded_set.get_road_path(i + 1)
			if ResourceLoader.exists(road_path):
				road.take_over_path(road_path)
		return loaded_set

	# The index exists but references nothing. Fall back to the files, which is the
	# state left behind when an older build pruned the index away.
	return set._recover_from_files()


## Rebuilds the set by scanning the road directory for `road_NNN.res` files.
##
## Files are read in numeric order so draw order stays deterministic. Roads with
## fewer than two points cannot be displayed or edited and are skipped.
func _recover_from_files() -> Terrain3DRoadSet:
	if _dir.is_empty():
		return self

	var da: DirAccess = DirAccess.open(_dir)
	if da == null:
		return self

	var entries: Dictionary = {}
	for file: String in da.get_files():
		var fname: String = file.trim_suffix(".remap")
		if fname == SET_FILENAME:
			continue
		if not fname.begins_with(ROAD_PREFIX):
			continue
		if not fname.ends_with(".res"):
			continue
		# road_007.res -> 7
		var digits: String = fname.trim_prefix(ROAD_PREFIX).trim_suffix(".res")
		if not digits.is_valid_int():
			continue
		entries[int(digits)] = fname

	if entries.is_empty():
		return self

	var indices: Array = entries.keys()
	indices.sort()
	var recovered: int = 0
	for index: int in indices:
		var path: String = _dir.path_join(entries[index])
		var res: Resource = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REPLACE)
		var road: Terrain3DRoad = res as Terrain3DRoad
		if road == null:
			push_warning("Road: %s is not a Terrain3DRoad, skipping" % path)
			continue
		if road.get_point_count() < 2:
			continue
		road.take_over_path(path)
		roads.push_back(road)
		recovered += 1

	if recovered > 0:
		push_warning("Road: rebuilt index from %d road file(s) in %s. Save the scene to persist it."
			% [recovered, _dir])
	return self


## Writes the set and all of its roads, then the index.
##
## Every road is rewritten rather than only dirty ones: resources outside a scene
## have no reliable modified flag, and a road whose file was deleted by hand must
## come back. Roads with fewer than two control points are dropped first, so a
## deleted road cannot be resurrected by a stale file in the same slot.
func save_to(p_data_dir: String) -> Error:
	if p_data_dir.is_empty():
		return ERR_UNCONFIGURED
	_dir = p_data_dir.path_join(ROAD_DIR)

	var err: Error = DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(_dir))
	if err != OK and err != ERR_ALREADY_EXISTS:
		# Fall back to res:// relative creation, which also works in an exported
		# editor build.
		err = DirAccess.make_dir_recursive_absolute(_dir)
		if err != OK and err != ERR_ALREADY_EXISTS:
			push_error("Road: cannot create directory %s (error %d)" % [_dir, err])
			return err

	# Roads with fewer than two points cannot be drawn or selected, so they must not
	# be written. Dropping them here also keeps a stale file from surviving under
	# the same slot number.
	var valid: Array[Terrain3DRoad] = []
	for road: Terrain3DRoad in roads:
		if road != null and road.get_point_count() >= 2:
			valid.push_back(road)
	if valid.size() != roads.size():
		roads = valid

	for i: int in roads.size():
		var road: Terrain3DRoad = roads[i]
		if road == null:
			continue
		var road_path: String = get_road_path(i + 1)
		road.take_over_path(road_path)
		var road_err: Error = ResourceSaver.save(road, road_path, ResourceSaver.FLAG_COMPRESS)
		if road_err != OK:
			push_error("Road: cannot save %s (error %d)" % [road_path, road_err])
			return road_err

	var set_err: Error = ResourceSaver.save(self, get_set_path(), ResourceSaver.FLAG_COMPRESS)
	if set_err != OK:
		push_error("Road: cannot save %s (error %d)" % [get_set_path(), set_err])
	return set_err


## Removes every road file that no longer corresponds to an entry in the set.
##
## The set file itself is excluded explicitly. It lives in the same directory and
## is named `road_set.res`, which also starts with ROAD_PREFIX, so a naive prefix
## match deleted the index on every save. Losing the index makes the loader return
## an empty set: the road_XXX.res files are then orphaned and nothing can be
## displayed or edited.
func prune_orphans() -> void:
	if _dir.is_empty():
		return
	var da: DirAccess = DirAccess.open(_dir)
	if da == null:
		return

	var set_filename: String = SET_FILENAME
	var keep: Dictionary = {}
	for i: int in roads.size():
		keep[get_road_path(i + 1).get_file()] = true

	for file: String in da.get_files():
		var fname: String = file.trim_suffix(".remap")
		if fname == set_filename:
			continue
		if not fname.begins_with(ROAD_PREFIX):
			continue
		if keep.has(fname):
			continue
		var err: Error = da.remove(fname)
		if err != OK:
			push_warning("Road: could not remove orphan %s (error %d)" % [fname, err])
# One-shot repair for road pixels left behind by deletions made before the erase sweep
# understood the transition ring.
#
# Old builds only cleared pavement pixels (base == overlay). Ring pixels carry
# base=0 / overlay=<edge id> and survived every delete, so the terrain accumulated
# permanent patches of edge texture with no road left to control them.
#
# Ownership is decided by GEOMETRY, not by texture id. Deciding by id is wrong: two
# different roads can share a texture, so a surviving road's id kept every stale patch
# of that same texture alive. Here a pixel is preserved only when a surviving road's own
# footprint actually covers it.
#
# This reads and rewrites the region files directly, so it works headless.
#
#   godot --headless --script res://addons/terrain_3d/src/features/road/tools/repair_orphans.gd -- res://configs/terrain
#   godot --headless --script res://addons/terrain_3d/src/features/road/tools/repair_orphans.gd -- --dry-run res://configs/terrain
extends SceneTree

const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")
const Sampler: Script = preload("res://addons/terrain_3d/src/features/road/road_sampler.gd")

const REGION_SIZE: int = 256


func _init() -> void:
	await process_frame

	var args: PackedStringArray = OS.get_cmdline_user_args()
	var dry_run: bool = false
	var data_dir: String = ""
	for a: String in args:
		if a == "--dry-run":
			dry_run = true
		elif not a.begins_with("--") and a != "":
			data_dir = a
	if data_dir.is_empty():
		data_dir = "res://configs/terrain"
	print("data directory: ", data_dir)

	var set: Terrain3DRoadSet = RoadSet.load_from(data_dir)
	print("surviving roads: %d" % set.get_count())

	# Build a 1 m world occupancy grid from every surviving road's footprint.
	var covered: Dictionary = {}
	for i: int in set.get_count():
		var road: Terrain3DRoad = set.get_road(i)
		if road == null or road.get_point_count() < 2:
			continue
		var prof: Terrain3DRoadProfile = road.get_profile()
		var outer: float = prof.get_outer_half_width()
		var frames: Array = Sampler.sample_curve(road, 1.0)
		if frames.size() < 2:
			continue
		for f: Variant in frames:
			var d: float = -outer
			while d <= outer:
				var w: Vector3 = f.position + f.lateral * d
				covered[Vector2i(int(floor(w.x)), int(floor(w.z)))] = true
				d += 0.5
		print("  road %d '%s' covers %d cells (outer half %.1f m)" % [
			i + 1, road.name, covered.size(), outer])

	var da: DirAccess = DirAccess.open(data_dir)
	if da == null:
		print("cannot open ", data_dir)
		quit(1)
		return
	var names: Array[String] = []
	for f: String in da.get_files():
		if f.begins_with("terrain3d") and f.ends_with(".res"):
			names.push_back(f)
	names.sort()

	var total_cleared: int = 0
	var total_kept: int = 0
	var files_changed: int = 0

	for fname: String in names:
		var path: String = data_dir.path_join(fname)
		var res: Resource = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE)
		var region: Terrain3DRegion = res as Terrain3DRegion
		if region == null:
			continue
		var ctrl: Image = region.get_control_map()
		if ctrl == null:
			continue
		var loc: Vector2i = region.get_location()
		var size: Vector2i = ctrl.get_size()

		var cleared: int = 0
		var kept: int = 0
		var bbox_min: Vector2i = Vector2i(size.x, size.y)
		var bbox_max: Vector2i = Vector2i(-1, -1)
		var samples: Dictionary = {}

		for z: int in size.y:
			for x: int in size.x:
				var pixel: Vector2i = Vector2i(x, z)
				var bits: int = Terrain3DUtil.as_uint(ctrl.get_pixelv(pixel).r)
				var b: int = Terrain3DUtil.get_base(bits)
				var o: int = Terrain3DUtil.get_overlay(bits)
				if b == 0 and o == 0:
					continue

				# Only the two shapes the writer produces.
				var is_pavement: bool = b != 0 and b == o
				var is_ring: bool = b == 0 and o != 0
				if not is_pavement and not is_ring:
					continue

				var world: Vector2i = Vector2i(loc.x * REGION_SIZE + x, loc.y * REGION_SIZE + z)
				if covered.has(world):
					kept += 1
					continue

				cleared += 1
				bbox_min.x = mini(bbox_min.x, x)
				bbox_min.y = mini(bbox_min.y, z)
				bbox_max.x = maxi(bbox_max.x, x)
				bbox_max.y = maxi(bbox_max.y, z)
				var key: String = "%d/%d" % [b, o]
				samples[key] = int(samples.get(key, 0)) + 1
				if not dry_run:
					ctrl.set_pixelv(pixel, Color(Terrain3DUtil.as_float(0x1), 0, 0, 1))

		if cleared > 0:
			print("  %s: %d %s, bbox (%d..%d, %d..%d), signatures %s" % [
				fname, cleared, "would clear" if dry_run else "cleared",
				bbox_min.x, bbox_max.x, bbox_min.y, bbox_max.y, samples])
			total_cleared += cleared
			files_changed += 1
		total_kept += kept

		if not dry_run and cleared > 0:
			region.set_edited(true)
			region.set_modified(true)
			var err: Error = region.save(path, false, 0)
			if err != OK:
				print("    save failed: %d" % err)

	print("")
	if dry_run:
		print("DRY RUN: %d pixel(s) would be cleared in %d file(s)." % [
			total_cleared, files_changed])
	else:
		print("cleared %d pixel(s) in %d file(s)." % [total_cleared, files_changed])
	print("kept %d pixel(s) inside a surviving road's footprint." % total_kept)
	quit(0)
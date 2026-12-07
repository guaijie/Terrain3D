# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Replays roads in order to give Terrain3D a layer-like workflow.
#
# Terrain3D has no layer system of its own (upstream issues #129 and #280 are
# still open), so the road feature emulates one:
#
#   * every road stores the pixels that were underneath it before its first
#     apply (Terrain3DRoad.baseline)
#   * restoring all baselines in reverse order yields "terrain with no roads"
#   * replaying every road in draw order then reproduces the correct stack,
#     including overlapping roads and deletion of a road in the middle
#
# Replay is an explicit, debounced operation rather than a per-frame one,
# because Terrain3DData.update_maps() rebuilds region texture arrays.
@tool
class_name Terrain3DRoadRebuild
extends RefCounted

const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")

var _terrain: Terrain3D
var error: String = ""


func _init(p_terrain: Terrain3D) -> void:
	_terrain = p_terrain


## Restores the pixels a single road saved before it was applied.
##
## p_push controls whether the GPU is refreshed immediately. rebuild_all()
## passes false and refreshes once at the end.
##
## After restoring the baseline, any pixel still carrying this road's texture inside
## the road's current footprint is cleared as well. That is the safety net for a
## baseline captured by an older build, or captured before the road was widened: the
## stored rect can be smaller than what was actually painted, and a partial restore
## leaves an unremovable strip of road texture with no path left to control it.
func restore_road(p_road: Terrain3DRoad, p_push: bool = true) -> void:
	if _terrain == null or _terrain.data == null or p_road == null:
		return

	var touched: Dictionary = {}

	# 1. Restore the captured rectangles.
	var skip: Dictionary = {}
	for loc: Variant in p_road.baseline:
		var entry: Dictionary = p_road.baseline[loc]
		var region: Terrain3DRegion = _terrain.data.get_region(loc)
		if region == null:
			continue
		var rect: Rect2i = entry["rect"]
		var height_map: Image = region.get_height_map()
		var control_map: Image = region.get_control_map()
		if height_map == null or control_map == null:
			continue
		if not _rect_fits(rect, height_map.get_size()):
			continue
		height_map.blit_rect(entry["height"], Rect2i(Vector2i.ZERO, rect.size), rect.position)
		control_map.blit_rect(entry["control"], Rect2i(Vector2i.ZERO, rect.size), rect.position)
		region.calc_height_range()
		region.set_modified(true)
		region.set_edited(true)
		touched[loc] = region
		skip[loc] = rect

	# 2. Clear anything the baseline missed, using the road's own geometry.
	#
	# The captured rect is an upper bound from the time of the first apply, so it only
	# covers everything the road can currently write while the road has not grown since.
	# Widening it invalidates the shortcut: the sweep must then cover the new, larger
	# footprint, so the skip list is dropped entirely rather than applied partially.
	var skip_ok: bool = not skip.is_empty() and not _footprint_exceeds_baseline(p_road, skip)
	touched.merge(_scrub_road_footprint(p_road, skip if skip_ok else {}), true)

	if p_push:
		_push(touched)


## Clears this road's texture from every pixel inside its current footprint.
##
## Delegates to the writer, which already has the sampling and profile helpers needed
## to walk the footprint. Only pixels that still report this road's texture id are
## touched, so a neighbouring road with a different texture is preserved.
##
## p_skip_rects names per-region rectangles a baseline restore already fixed.
func _scrub_road_footprint(p_road: Terrain3DRoad,
		p_skip_rects: Dictionary = {}) -> Dictionary:
	var writer: Terrain3DRoadWriter = Writer.new(_terrain)
	return writer.clear_road_footprint(p_road, p_skip_rects)


## True when the road's current footprint is not fully inside the captured rectangles.
##
## This decides whether the baseline restore can be trusted to have cleaned the whole
## road by itself. The comparison is a geometric upper bound - the road's lateral extent
## plus its end caps - so it is cheap and errs towards "exceeds", which just means the
## full sweep runs. Growing the road (wider profile, longer path, larger falloff) moves
## the footprint outside the old rect and correctly disables the shortcut.
##
## The test walks each sampled frame and checks the row of regions its lateral reach
## touches. Testing only the four corners of the reach is not enough: a corner can land
## exactly on a region boundary and be attributed to the neighbouring region, which then
## has no captured rect even though every painted pixel is inside one.
func _footprint_exceeds_baseline(p_road: Terrain3DRoad, p_skip: Dictionary) -> bool:
	var prof: Terrain3DRoadProfile = p_road.get_profile()
	var spacing: float = _terrain.vertex_spacing
	var region_px: float = float(_terrain.get_region_size()) * spacing

	var frames: Array = Writer.new(_terrain).sample_frames(p_road, spacing)
	if frames.size() < 2:
		return true

	for frame: Variant in frames:
		var reach: float = float(frame.width) * 0.5 + prof.gutter.x \
			+ prof.edge_margin + prof.edge_falloff + spacing
		var p: Vector3 = frame.position
		# Sample the lateral span at a few points rather than only its ends, so a rect
		# that covers part of the road but not all of it is still detected.
		for t: float in [-1.0, -0.5, 0.0, 0.5, 1.0]:
			var sample: Vector3 = p + Vector3(t * reach, 0.0, 0.0)
			var loc: Vector2i = _terrain.data.get_region_location(sample)
			var rect: Variant = p_skip.get(loc)
			if not rect is Rect2i:
				return true # Reach lands in a region with no captured rect.
			var origin: Vector2 = Vector2(
				float(loc.x) * region_px, float(loc.y) * region_px)
			var px: int = int(floor((sample.x - origin.x) / spacing))
			var pz: int = int(floor((sample.z - origin.y) / spacing))
			if not (rect as Rect2i).has_point(Vector2i(px, pz)):
				return true
		# Also verify the band along the travel direction, which the lateral samples
		# above do not cover at the leading and trailing edges of the footprint.
		var forward: Vector3 = Vector3(frame.tangent.x, 0.0, frame.tangent.z).normalized()
		for s: float in [-reach, reach]:
			for t: float in [-1.0, 0.0, 1.0]:
				var sample: Vector3 = p + forward * s + Vector3(t * reach, 0.0, 0.0)
				var loc: Vector2i = _terrain.data.get_region_location(sample)
				var rect: Variant = p_skip.get(loc)
				if not rect is Rect2i:
					return true
				var origin: Vector2 = Vector2(
					float(loc.x) * region_px, float(loc.y) * region_px)
				var px: int = int(floor((sample.x - origin.x) / spacing))
				var pz: int = int(floor((sample.z - origin.y) / spacing))
				if not (rect as Rect2i).has_point(Vector2i(px, pz)):
					return true
	return false


## Rebuilds the whole road stack: restore every baseline, then replay in order.
##
## Baseline restore and replay alone cannot handle deletion from the middle of an
## overlapping stack. When road B was applied on top of road A, B's baseline captured
## A's pixels. Deleting A then B restores B's baseline, which puts A's texture back
## even though A no longer exists - those pixels then belong to nothing and can never
## be cleared. A final scrub inside the union of every removed footprint fixes it.
func rebuild_all(p_set: Terrain3DRoadSet, p_removed: Array = []) -> int:
	error = ""
	if _terrain == null or _terrain.data == null:
		error = "Terrain is not initialized"
		return -1
	if p_set == null:
		return 0

	# Reverse order matters: the newest road captured pixels that already
	# include every older road, so it has to be unwound first. Roads that were
	# just removed are unwound before the surviving set, otherwise their pixels
	# would be stranded in the terrain.
	var unwound: Dictionary = {}
	for i: int in range(p_removed.size() - 1, -1, -1):
		var removed: Terrain3DRoad = p_removed[i]
		if removed != null:
			unwound[removed.get_instance_id()] = true
			restore_road(removed, false)

	for i: int in range(p_set.roads.size() - 1, -1, -1):
		var road: Terrain3DRoad = p_set.roads[i]
		if road != null and not unwound.has(road.get_instance_id()):
			restore_road(road, false)
	_push_all_regions(p_set)
	_push_removed_regions(p_removed)

	var applied: int = 0
	# One writer for the whole replay, flushed once at the end. Each road used to get
	# its own writer and its own flush, and flush() rebuilds every touched region's
	# texture array, so a multi-road rebuild paid one full refresh per road on top of
	# the painting. Measured at ~110 ms per 10 roads, so this is a correctness/simplicity
	# win rather than the main speedup: the expensive phase is restore_road()'s scrub.
	var writer: Terrain3DRoadWriter = Writer.new(_terrain)
	for road: Terrain3DRoad in p_set.roads:
		if road == null or road.get_point_count() < 2:
			continue
		# Do NOT clear the baseline here. It records the pixels underneath the road
		# from before its first apply, which is the only way to undo the road later.
		# Overwriting it with the current state would make the road unremovable:
		# restore_road() would then "restore" the road's own pixels and deletion
		# would leave a strip of road texture behind with no path to control it.
		var result: int = writer.apply_road(road, Writer.Writes.HEIGHT | Writer.Writes.CONTROL,
			false)
		if result < 0:
			error = writer.error
			return -1
		applied += 1
	if applied > 0:
		writer.flush()

	# Finally, remove any road texture that no surviving road owns.
	_sweep_orphan_texture(p_set, p_removed)
	return applied


## Clears road texture left behind by roads that no longer exist.
##
## The area swept is the union of every removed road's footprint.
##
## Ownership is decided by GEOMETRY, not by texture id. Deciding by id is fundamentally
## broken: every road in a project usually shares the same few textures, so as soon as a
## surviving road uses texture 1, every stale patch of texture 1 in the world counts as
## "owned" and is never cleared. That is why deleting a road left its whole surface
## behind - the sweep saw its own texture id still in use by an unrelated road.
##
## A pixel is therefore preserved only when the footprint of some surviving road actually
## covers it.
func _sweep_orphan_texture(p_set: Terrain3DRoadSet, p_removed: Array) -> void:
	if p_removed.is_empty():
		return

	var writer: Terrain3DRoadWriter = Writer.new(_terrain)
	var touched: Dictionary = {}

	# Footprints of everything that still exists.
	var covered: Dictionary = {}
	for road: Terrain3DRoad in p_set.roads:
		if road == null or road.get_point_count() < 2:
			continue
		_collect_footprint_pixels(road, writer, covered)

	# Pixels inside a removed road's footprint, which are the only candidates.
	var candidate_pixels: Dictionary = {}
	for entry: Variant in p_removed:
		var removed: Terrain3DRoad = entry
		if removed == null or removed.get_point_count() < 2:
			continue
		_collect_footprint_pixels(removed, writer, candidate_pixels)

	if candidate_pixels.is_empty():
		return

	for loc: Variant in candidate_pixels.keys():
		var region: Terrain3DRegion = _region_at(Vector3(
			(float(loc.x) + 0.5) * float(_terrain.get_region_size()) * _terrain.vertex_spacing,
			0.0,
			(float(loc.y) + 0.5) * float(_terrain.get_region_size()) * _terrain.vertex_spacing))
		if region == null:
			continue
		var control_map: Image = region.get_control_map()
		if control_map == null:
			continue
		# Pixels a surviving road still covers, for this region only.
		var kept: Dictionary = covered.get(loc, {})
		var changed: bool = false
		var pixel_set: Dictionary = candidate_pixels[loc]
		for pixel: Vector2i in pixel_set.keys():
			if not _pixel_in_bounds(pixel, control_map.get_size()):
				continue
			if kept.has(pixel):
				continue
			if not _clear_road_pixel(control_map, pixel):
				continue
			changed = true
		if changed:
			region.set_modified(true)
			region.set_edited(true)
			touched[loc] = region

	if not touched.is_empty():
		_push(touched)


## Adds every pixel covered by a road's footprint to p_pixels, keyed by region.
##
## Fills the interior of the footprint rather than testing individual sample points:
## for each row of frames the lateral span is a contiguous run, so the run is emitted
## directly. That keeps the work proportional to painted area instead of sample count.
##
## Pixel indices are stored as a Dictionary for set semantics. The old version appended
## to an Array, so a pixel sampled several times by overlapping lateral scans and
## inter-frame interpolation appeared dozens of times in the list and was then retested
## and rewritten that many times.
func _collect_footprint_pixels(p_road: Terrain3DRoad, p_writer: Terrain3DRoadWriter,
		r_pixels: Dictionary) -> void:
	var prof: Terrain3DRoadProfile = p_road.get_profile()
	var spacing: float = maxf(_terrain.vertex_spacing, 0.25)
	var frames: Array = p_writer.sample_frames(p_road, spacing)
	if frames.size() < 2:
		return

	var outer: float = prof.get_outer_half_width()

	var collect := func(p_world: Vector3) -> void:
		var loc: Vector2i = _terrain.data.get_region_location(p_world)
		var pixel: Vector2i = _terrain.data.world_to_pixelv(p_world)
		if not r_pixels.has(loc):
			r_pixels[loc] = {}
		(r_pixels[loc] as Dictionary)[pixel] = true

	for i: int in frames.size():
		var frame: Variant = frames[i]
		# Walk the full width in sub-pixel steps and record each pixel once.
		var offset: float = -outer
		while offset <= outer:
			collect.call(frame.position + frame.lateral * offset)
			offset += spacing * 0.5

		# Fill between this frame and the next so bends are covered.
		if i + 1 < frames.size():
			var next_frame: Variant = frames[i + 1]
			var gap: float = frame.position.distance_to(next_frame.position)
			var steps: int = maxi(int(ceil(gap / (spacing * 0.5))), 1)
			for k: int in range(1, steps):
				var t: float = float(k) / float(steps)
				var pos: Vector3 = frame.position.lerp(next_frame.position, t)
				var lat: Vector3 = frame.lateral.lerp(next_frame.lateral, t).normalized()
				var lateral: float = -outer
				while lateral <= outer:
					collect.call(pos + lat * lateral)
					lateral += spacing * 0.5

	# Include both end caps so extra width at the ends is covered too.
	for cap: Variant in [
		p_writer.make_cap_frame(frames[0], prof, true),
		p_writer.make_cap_frame(frames[frames.size() - 1], prof, false),
	]:
		if cap == null:
			continue
		var lateral: float = -outer
		while lateral <= outer:
			collect.call(cap.position + cap.lateral * lateral)
			lateral += spacing * 0.5



func _region_at(p_world: Vector3) -> Terrain3DRegion:
	return _terrain.data.get_region(_terrain.data.get_region_location(p_world))


static func _pixel_in_bounds(p_pixel: Vector2i, p_size: Vector2i) -> bool:
	return p_pixel.x >= 0 and p_pixel.y >= 0 and p_pixel.x < p_size.x and p_pixel.y < p_size.y


## Clears one control pixel if it carries a road signature.
##
## A road writes two shapes:
##
##   base=X overlay=X   pavement  (X is the road's own texture)
##   base=T overlay=X   ring      (T is whatever terrain texture was there, X the road)
##
## The ring deliberately keeps the terrain's own base and puts the road surface in
## overlay. That is what makes `blend` visible: the shader mixes base and overlay, so
## writing X into both would mix a texture with itself and produce no gradient.
##
## A ring over unpainted ground therefore has base=0 / overlay=X. Rejecting base==0
## here would leave exactly those pixels behind after a delete, which is why the test
## below covers it. What distinguishes a road pixel is: not autoshader, and not the
## fully-unpainted word (base 0 with no overlay).
##
## Ownership is decided by geometry before this is called, so no id comparison happens
## here. Comparing ids is what made deletion a no-op: every road shared the same texture,
## so every stale pixel looked owned.
##
## Returns true when changed.
static func _clear_road_pixel(p_control_map: Image, p_pixel: Vector2i) -> bool:
	var bits: int = Terrain3DUtil.as_uint(p_control_map.get_pixelv(p_pixel).r)
	var base_id: int = Terrain3DUtil.get_base(bits)
	var overlay_id: int = Terrain3DUtil.get_overlay(bits)
	# Fully unpainted: nothing to clear.
	if base_id == 0 and overlay_id == 0:
		return false
	# Only touch pixels this writer made: the writer always clears the autoshader bit,
	# while Paint leaves it as it was.
	if Terrain3DUtil.is_auto(bits):
		return false
	# Neutral value with autoshader back on and the blend cleared.
	p_control_map.set_pixelv(p_pixel, Color(Terrain3DUtil.as_float(0x1), 0.0, 0.0, 1.0))
	return true

## Restores all baselines, leaving bare terrain, then drops the baseline so the
## next apply treats the current pixels as pristine. This is the "Bake" escape
## hatch: changes become permanent and no longer reversible.
func bake_all(p_set: Terrain3DRoadSet) -> void:
	if p_set == null:
		return
	for i: int in range(p_set.roads.size() - 1, -1, -1):
		restore_road(p_set.roads[i])
	for road: Terrain3DRoad in p_set.roads:
		if road != null:
			road.baseline = {}
	# Replay so the baked terrain still shows the roads, now with no history.
	# Same batching as rebuild_all(): one writer, one flush.
	var writer: Terrain3DRoadWriter = Writer.new(_terrain)
	var replayed: int = 0
	for road: Terrain3DRoad in p_set.roads:
		if road != null and road.get_point_count() >= 2:
			writer.apply_road(road, Writer.Writes.HEIGHT | Writer.Writes.CONTROL, false)
			replayed += 1
	if replayed > 0:
		writer.flush()


func _push(p_touched: Dictionary) -> void:
	if p_touched.is_empty():
		return
	_terrain.data.update_maps(Terrain3DRegion.TYPE_HEIGHT, false, false)
	_terrain.data.update_maps(Terrain3DRegion.TYPE_CONTROL, false, false)
	_terrain.data.calc_height_range()
	for loc: Variant in p_touched:
		var region: Terrain3DRegion = p_touched[loc]
		if region != null:
			region.set_edited(false)
	if _terrain.collision and _terrain.collision.is_dynamic_mode():
		_terrain.collision.update()


## Refreshes the GPU for every region a road set touches. Used after a batched
## restore, where each road already pushed nothing.
func _push_all_regions(p_set: Terrain3DRoadSet) -> void:
	var touched: Dictionary = {}
	for road: Terrain3DRoad in p_set.roads:
		if road == null:
			continue
		for loc: Variant in road.baseline:
			var region: Terrain3DRegion = _terrain.data.get_region(loc)
			if region != null:
				touched[loc] = region
	_push(touched)


## Same as _push_all_regions but for roads that were just removed from the set.
func _push_removed_regions(p_removed: Array) -> void:
	var touched: Dictionary = {}
	for road: Variant in p_removed:
		if road == null:
			continue
		for loc: Variant in road.baseline:
			var region: Terrain3DRegion = _terrain.data.get_region(loc)
			if region != null:
				touched[loc] = region
	_push(touched)


static func _rect_fits(p_rect: Rect2i, p_size: Vector2i) -> bool:
	return p_rect.position.x >= 0 and p_rect.position.y >= 0 \
		and p_rect.end.x <= p_size.x and p_rect.end.y <= p_size.y \
		and p_rect.size.x > 0 and p_rect.size.y > 0
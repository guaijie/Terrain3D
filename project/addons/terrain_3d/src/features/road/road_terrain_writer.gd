# Copyright 漏 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Writes a road into Terrain3D's height and control maps.
#
# The write is destructive at the pixel level, exactly like painting with a
# brush. Non-destructive behavior comes from Terrain3DRoad.baseline, which
# stores the pre-apply pixels of the affected rectangles so the road can be
# re-applied after its curve changes.
@tool
class_name Terrain3DRoadWriter
extends RefCounted

const Sampler: Script = preload("res://addons/terrain_3d/src/features/road/road_sampler.gd")

## Which maps a write should touch.
enum Writes {
	HEIGHT = 1,
	CONTROL = 2,
}

var _terrain: Terrain3D
## region location -> { "region": Terrain3DRegion, "height": Image, "control": Image }
var _cache: Dictionary = {}
## region location -> { "height": Image, "control": Image } original pixels
var _captured: Dictionary = {}

var error: String = ""


func _init(p_terrain: Terrain3D) -> void:
	_terrain = p_terrain


## Returns the maps for a region, creating working copies on first access.
##
## The images are duplicated so the road writer never mutates the region's
## live maps in place. That keeps baseline capture honest: whatever we read
## during _begin_capture() is the true pre-apply state.
func _get_maps(p_region_loc: Vector2i) -> Dictionary:
	if _cache.has(p_region_loc):
		return _cache[p_region_loc]

	if _terrain == null or _terrain.data == null:
		return {}

	var region: Terrain3DRegion = _terrain.data.get_region(p_region_loc)
	if region == null or region.is_deleted():
		return {}

	var height_map: Image = region.get_height_map()
	var control_map: Image = region.get_control_map()
	if height_map == null or control_map == null:
		return {}

	var entry: Dictionary = {
		"region": region,
		"height": height_map.duplicate(),
		"control": control_map.duplicate(),
	}
	_cache[p_region_loc] = entry
	return entry


## Starts capturing originals for the regions a road will touch.
##
## p_bounds is the world space box the road covers. Only pixels inside it are
## captured, so the baseline stays small.
func _begin_capture(p_bounds: AABB) -> void:
	_captured.clear()
	if _terrain == null or _terrain.data == null:
		return

	var spacing: float = _terrain.vertex_spacing
	for loc: Vector2i in _regions_in_bounds(p_bounds):
		var maps: Dictionary = _get_maps(loc)
		if maps.is_empty():
			continue
		var rect: Rect2i = _pixel_rect_for_bounds(loc, p_bounds, spacing)
		if rect.size.x <= 0 or rect.size.y <= 0:
			continue
		var orig_height: Image = maps["height"].get_region(rect)
		var orig_control: Image = maps["control"].get_region(rect)
		_captured[loc] = {
			"rect": rect,
			"height": orig_height,
			"control": orig_control,
		}


## Applies a road. Returns the number of pixels written, or -1 on error.
##
## p_flush pushes the working maps back into their regions and refreshes the GPU.
## Callers that apply several roads in a row pass false and call flush() once at the
## end: update_maps() rebuilds the whole region texture array, so doing it per road
## made a 10-road rebuild cost ten full refreshes on top of the painting itself.
func apply_road(p_road: Terrain3DRoad, p_writes: int = Writes.HEIGHT | Writes.CONTROL,
		p_flush: bool = true) -> int:
	error = ""
	if _terrain == null or _terrain.data == null:
		error = "Terrain is not initialized"
		return -1

	var prof: Terrain3DRoadProfile = p_road.get_profile()
	var spacing: float = _terrain.vertex_spacing
	var step: float = minf(spacing, 1.0)

	var frames: Array = Sampler.sample_curve(p_road, step)
	if frames.is_empty():
		error = "Road has fewer than 2 usable points"
		return -1

	if prof.max_curvature > 0.0:
		Sampler.limit_curvature(frames, prof.max_curvature, p_road)

	resolve_heights(frames, prof, p_road)

	var written: int = 0
	# Bounds for the baseline capture must be an upper bound, not the current
	# footprint. If the user widens the road later, restore_road() still has to
	# cover the original pixels; capturing only today's width leaves strips of road
	# texture behind after a delete. The margin below covers any later widening of
	# width, shoulder, gutter, margin and falloff.
	const CAPTURE_MARGIN: float = 16.0
	var outer: float = 0.0
	for frame: Variant in frames:
		outer = maxf(outer, _frame_outer(frame, prof))
	# Cover the end caps as well as the lateral footprint, so restore_road() can
	# undo every pixel a road wrote.
	outer += _capture_padding(prof)
	outer += CAPTURE_MARGIN
	var bounds: AABB = Sampler.get_bounds(frames, outer)
	# Only capture the pristine pixels the first time this road is applied.
	# Later re-applies reuse the stored baseline so editing stays non-destructive.
	_captured.clear()
	if p_road.baseline.is_empty():
		_begin_capture(bounds)

	var relief: Image = _get_relief_image(prof)

	# Rasterise with a signed distance field.
	#
	# Every pixel inside the road's bounding box asks one question: how far is my
	# centre from the road's centreline? The distance is a continuous function of
	# position, so the road edge is smooth by construction. The previous approach
	# filled trapezoids between sampled frames, which made the border depend on frame
	# spacing, frame rotation and pixel alignment - and produced a visible wave.
	#
	# This is the same approach Godot Road Generator and Unreal's Landscape Spline use
	# for road surfaces.
	written = _rasterize_sdf(frames, prof, relief, spacing, p_writes)

	if p_flush:
		flush()

	if p_road.baseline.is_empty() and not _captured.is_empty():
		p_road.baseline = _captured.duplicate()
	_captured.clear()

	return written


## Fills the road footprint using a distance field from the centreline polyline.
##
## For every pixel in the road's corridor the nearest point on the centreline is found,
## giving a distance and the arc-length of that projection. Those two values drive the
## whole cross-section: lateral offset, height, width, relief scale and UV tangent all
## come from the projection rather than from a sampled frame. Nothing is quantised to a
## sampling grid, so the border is smooth at any resolution.
func _rasterize_sdf(p_frames: Array, p_profile: Terrain3DRoadProfile, p_relief: Image,
		p_spacing: float, p_writes: int) -> int:
	if p_frames.size() < 2:
		return 0

	# Maximum lateral extent any pixel could need, plus one pixel so the outermost
	# blended ring is not clipped.
	var outer: float = 0.0
	for frame: Variant in p_frames:
		outer = maxf(outer, _frame_outer(frame, p_profile))
	outer += p_spacing

	var half_pixel: float = p_spacing * 0.5

	# Collect the nearest centreline point for every covered pixel first, then write.
	#
	# Collecting first is what makes this fast: each centreline segment stamps only the
	# pixels within `outer` of itself, so the cost is proportional to the corridor area.
	# The previous version walked the whole bounding box and rescanned every frame for
	# every pixel, i.e. O(bounding box area x frame count). A 400 m diagonal road has a
	# square bounding box but a thin corridor: 2.5 million pixels x 1601 frames, which
	# took eight minutes and got quadratically worse as the road got longer.
	var hits: Dictionary = _collect_candidates(p_frames, outer, p_spacing)

	var written: int = 0
	for key: Variant in hits:
		var pixel: Vector2i = key
		var center: Vector2 = Vector2(
			(float(pixel.x) + 0.5) * p_spacing, (float(pixel.y) + 0.5) * p_spacing)
		var nearest: Dictionary = _hit_to_nearest(hits[key] as Vector4, p_frames, center)
		if nearest.is_empty():
			continue

		var distance: float = nearest["distance"]
		if distance > outer:
			continue

		var world: Vector3 = Vector3(center.x, nearest["height"], center.y)

		# Break up the perfectly mathematical edge with a little noise. A real road
		# border is not an ideal curve; without this the feather band reads as
		# artificial.
		#
		# The amplitude is capped well below one texel and is only applied outside the
		# paved surface. Scaling by edge_falloff alone made the amplitude independent
		# of resolution: at 1 m texels the project's 0.35 jitter became 0.7 m, which
		# pushed the boundary across a whole cell and turned a straight edge into a
		# scalloped one that changed width on 26 of 125 scanlines. Keeping the
		# perturbation under half a texel lets it dither the pixel staircase without
		# ever moving the edge off the cells the road actually covers.
		if p_profile.blend_jitter > 0.0 and distance > outer - p_spacing:
			var noise: float = _edge_noise(nearest["distance_along"], distance)
			var amplitude: float = minf(
				p_profile.blend_jitter * p_profile.edge_falloff, half_pixel)
			distance += (noise - 0.5) * amplitude

		# Coverage: a pixel is fully inside when its centre is at least half a
		# pixel inside the boundary. This is what gives the edge a one-pixel
		# antialiased ramp instead of a hard step.
		var coverage: float = 1.0
		if distance > outer - half_pixel:
			coverage = clampf((outer - distance) / half_pixel, 0.0, 1.0)
			if coverage <= 0.0:
				continue

		# Lateral offset is signed: negative left of the direction of travel.
		var offset: float = distance * float(nearest["side"])

		var context: Dictionary = {
			"position": nearest["point"],
			"distance": nearest["distance_along"],
			"tangent": nearest["tangent"],
			"width": nearest["width"],
			"relief_scale": nearest["relief_scale"],
		}

		if _write_pixel(world, offset, context, p_profile, p_relief, p_writes, coverage):
			written += 1

	return written


## Collects every pixel that can possibly be covered, with its nearest centreline
## segment already resolved.
##
## Returns a dictionary mapping a pixel grid coordinate to a Vector4:
##   x = squared distance to the nearest segment
##   y = parametric position t along that segment
##   z = segment index
##   w = +1 / -1, which side of the travel direction
##
## Segments are bucketed into a uniform grid one `p_outer` wide. A pixel tests the
## segments in its own cell and the eight around it, so the shortlist is exhaustive
## rather than approximate: any segment within `p_outer` of a pixel has at least one
## point inside that 3x3 block.
##
## Segment positions are read from a PackedVector2Array built once per call rather
## than from the frame objects. GDScript property access on a RefCounted frame is a
## Variant lookup; the same arithmetic over packed data measured 2.2x faster in the
## inner loop, which is where all the time goes.
##
## p_skip_rects, when given, names per-region pixel rectangles to leave out. The check
## runs before the per-pixel distance work, which is the expensive part, so skipping a
## region actually saves the scan rather than only the write.
##
## This is the fix for the drawing stall. The previous version walked the road's
## entire bounding box and rescanned every frame for every pixel, so cost grew with
## box area x frame count: a 400 m diagonal road meant 2.5 million pixels x 1601
## frames and took over eight minutes, getting quadratically worse with length. Cost
## here grows with corridor area, which is proportional to road length.
func _collect_candidates(p_frames: Array, p_outer: float, p_spacing: float,
		p_skip_rects: Dictionary = {}) -> Dictionary:
	var hits: Dictionary = {}
	var cell: float = maxf(p_outer, p_spacing)

	# Flatten the segment endpoints once. Everything below indexes these instead of
	# touching frame objects.
	var seg_count: int = p_frames.size() - 1
	var seg_a: PackedVector2Array = PackedVector2Array()
	var seg_b: PackedVector2Array = PackedVector2Array()
	var seg_len_sq: PackedFloat32Array = PackedFloat32Array()
	seg_a.resize(seg_count)
	seg_b.resize(seg_count)
	seg_len_sq.resize(seg_count)
	for i: int in seg_count:
		var pa: Vector3 = p_frames[i].position
		var pb: Vector3 = p_frames[i + 1].position
		var a: Vector2 = Vector2(pa.x, pa.z)
		var b: Vector2 = Vector2(pb.x, pb.z)
		seg_a[i] = a
		seg_b[i] = b
		seg_len_sq[i] = (b - a).length_squared()

	var grid: Dictionary = _segment_grid(seg_a, seg_b, cell)

	# The square end caps reach half a road width beyond the last segment, so a pixel
	# can be inside the footprint while sitting further than `p_outer` from every
	# segment. Culling on segment distance alone dropped those pixels, which left the
	# two ends of a deleted road unpainted and unscoured. Grow the cull radius by the
	# cap reach; _hit_to_nearest() still applies the real distance test.
	var cap_reach: float = 0.0
	for frame: Variant in p_frames:
		cap_reach = maxf(cap_reach, frame.width * 0.5)
	var reach: float = p_outer + cap_reach
	var reach_sq: float = reach * reach
	var grow: int = maxi(1, ceili(reach / cell))

	# Visit only the cells that hold a segment, grown by the corridor radius, so the
	# tiles either side of the centreline and past both ends are included. The cell
	# set is deduplicated first, so no pixel is examined twice.
	var cells: Dictionary = {}
	for key: Variant in grid:
		var c: Vector2i = key
		for dz: int in range(-grow, grow + 1):
			for dx: int in range(-grow, grow + 1):
				cells[Vector2i(c.x + dx, c.y + dz)] = true

	for key: Variant in cells:
		var c2: Vector2i = key
		# Cell bounds in world metres, then converted to the pixel range they cover.
		var lo: Vector2i = Vector2i(floori(c2.x * cell / p_spacing),
			floori(c2.y * cell / p_spacing))
		var hi: Vector2i = Vector2i(ceili((c2.x + 1) * cell / p_spacing),
			ceili((c2.y + 1) * cell / p_spacing))
		# Locate the region this cell lives in once, not per pixel. A cell is far
		# smaller than a region, so every pixel in it shares the region rectangle.
		var skip_rect: Variant = null
		if not p_skip_rects.is_empty():
			var mid: Vector3 = Vector3(
				(float(lo.x) + float(hi.x)) * 0.5 * p_spacing, 0.0,
				(float(lo.y) + float(hi.y)) * 0.5 * p_spacing)
			skip_rect = p_skip_rects.get(_terrain.data.get_region_location(mid))
		for py: int in range(lo.y, hi.y):
			for px: int in range(lo.x, hi.x):
				var pixel: Vector2i = Vector2i(px, py)
				if hits.has(pixel):
					continue
				if skip_rect is Rect2i and (skip_rect as Rect2i).has_point(pixel):
					continue
				var center: Vector2 = Vector2(
					(float(px) + 0.5) * p_spacing, (float(py) + 0.5) * p_spacing)
				var best: Vector4 = _closest_segment(center, grid, c2,
					seg_a, seg_b, seg_len_sq)
				if best.z < 0.0 or best.x > reach_sq:
					continue
				hits[pixel] = best
	return hits


## Buckets centreline segments into a uniform grid keyed by cell coordinate.
func _segment_grid(p_seg_a: PackedVector2Array, p_seg_b: PackedVector2Array,
		p_cell: float) -> Dictionary:
	var grid: Dictionary = {}
	for i: int in p_seg_a.size():
		var a: Vector2 = p_seg_a[i]
		var b: Vector2 = p_seg_b[i]
		var lo: Vector2i = Vector2i(
			floori(minf(a.x, b.x) / p_cell), floori(minf(a.y, b.y) / p_cell))
		var hi: Vector2i = Vector2i(
			floori(maxf(a.x, b.x) / p_cell), floori(maxf(a.y, b.y) / p_cell))
		for cz: int in range(lo.y, hi.y + 1):
			for cx: int in range(lo.x, hi.x + 1):
				var key: Vector2i = Vector2i(cx, cz)
				var bucket: PackedInt32Array = grid.get(key, PackedInt32Array())
				bucket.push_back(i)
				grid[key] = bucket
	return grid


## Nearest centreline segment to p_center, testing only the local 3x3 cell block.
func _closest_segment(p_center: Vector2, p_grid: Dictionary, p_cell_key: Vector2i,
		p_seg_a: PackedVector2Array, p_seg_b: PackedVector2Array,
		p_seg_len_sq: PackedFloat32Array) -> Vector4:
	var best_d_sq: float = INF
	var best_t: float = 0.0
	var best_index: int = -1
	var best_side: float = 1.0
	for dz: int in range(-1, 2):
		for dx: int in range(-1, 2):
			var key: Vector2i = Vector2i(p_cell_key.x + dx, p_cell_key.y + dz)
			if not p_grid.has(key):
				continue
			var bucket: PackedInt32Array = p_grid[key]
			for i: int in bucket:
				var length_sq: float = p_seg_len_sq[i]
				if length_sq < 1e-9:
					continue
				var a: Vector2 = p_seg_a[i]
				var ab: Vector2 = p_seg_b[i] - a
				var t: float = clampf((p_center - a).dot(ab) / length_sq, 0.0, 1.0)
				var delta: Vector2 = p_center - (a + ab * t)
				var distance_sq: float = delta.length_squared()
				if distance_sq >= best_d_sq:
					continue
				best_d_sq = distance_sq
				best_t = t
				best_index = i
				var cross: float = ab.x * delta.y - ab.y * delta.x
				best_side = 1.0 if cross >= 0.0 else -1.0
	if best_index < 0:
		return Vector4(INF, 0.0, -1.0, 1.0)
	return Vector4(best_d_sq, best_t, float(best_index), best_side)


## Rebuilds the full nearest-point record from a packed candidate.
##
## p_center is the pixel centre the candidate was measured from. The end caps are
## tested here against that same centre, so a cap can win over the nearest segment.
func _hit_to_nearest(p_hit: Vector4, p_frames: Array, p_center: Vector2) -> Dictionary:
	var index: int = int(p_hit.z)
	if index < 0 or index + 1 >= p_frames.size():
		return {}
	var f0: Variant = p_frames[index]
	var f1: Variant = p_frames[index + 1]
	var t: float = p_hit.y

	var tangent: Vector3 = (f0.tangent as Vector3).lerp(f1.tangent as Vector3, t)
	tangent.y = 0.0
	if tangent.length_squared() < 1e-8:
		tangent = f0.tangent
	tangent = tangent.normalized()

	var a: Vector2 = Vector2(f0.position.x, f0.position.z)
	var b: Vector2 = Vector2(f1.position.x, f1.position.z)
	var closest: Vector2 = a.lerp(b, t)

	var best: Dictionary = {
		"distance": sqrt(p_hit.x),
		"side": p_hit.w,
		"point": Vector3(closest.x, 0.0, closest.y),
		"height": lerpf(f0.surface_height, f1.surface_height, t),
		"distance_along": lerpf(f0.distance, f1.distance, t),
		"tangent": tangent,
		"width": lerpf(f0.width, f1.width, t),
		"relief_scale": lerpf(f0.relief_scale, f1.relief_scale, t),
	}

	# The square end caps extend past the sampled centreline. There are only two, so
	# testing them directly costs less than bucketing them.
	best = _consider_cap_at(p_center, p_frames[0], true, best)
	best = _consider_cap_at(p_center, p_frames[p_frames.size() - 1], false, best)
	return best


## Considers the straight extension beyond one end of the road.
##
## The extension is as long as half the end width, which is what squares the end off
## instead of tapering it to a point.
func _consider_cap_at(p_center: Vector2, p_frame: Variant, p_at_start: bool,
		p_best: Dictionary) -> Dictionary:
	var half_width: float = maxf(p_frame.width * 0.5, 0.25)
	var direction: Vector2 = Vector2(p_frame.tangent.x, p_frame.tangent.z)
	if direction.length_squared() < 1e-8:
		return p_best
	direction = direction.normalized()
	if p_at_start:
		direction = -direction

	var start: Vector2 = Vector2(p_frame.position.x, p_frame.position.z)
	var end: Vector2 = start + direction * half_width
	var ab: Vector2 = end - start
	var t: float = clampf((p_center - start).dot(ab) / maxf(ab.length_squared(), 1e-9),
		0.0, 1.0)
	var closest: Vector2 = start + ab * t
	var delta: Vector2 = p_center - closest
	var distance: float = delta.length()
	if not p_best.is_empty() and distance >= float(p_best["distance"]):
		return p_best

	var cross: float = ab.x * delta.y - ab.y * delta.x
	return {
		"distance": distance,
		"side": 1.0 if cross >= 0.0 else -1.0,
		"point": Vector3(closest.x, 0.0, closest.y),
		"height": p_frame.surface_height,
		"distance_along": p_frame.distance + t * half_width * (-1.0 if p_at_start else 1.0),
		"tangent": p_frame.tangent,
		"width": p_frame.width,
		"relief_scale": p_frame.relief_scale,
	}


## Cheap deterministic noise for the feather band.
##
## Two sine waves at incommensurate frequencies, no texture lookup and no state, so it
## is stable across a rebuild and identical on every machine.
static func _edge_noise(p_along: float, p_distance: float) -> float:
	var a: float = sin(p_along * 0.9) * 0.6
	var b: float = sin(p_along * 2.3 + p_distance * 0.7) * 0.4
	return clampf((a + b) * 0.5 + 0.5, 0.0, 1.0)



## How far each frame's footprint extends laterally, in meters.
func _frame_outer(p_frame: Variant, p_profile: Terrain3DRoadProfile) -> float:
	return p_frame.width * 0.5 + p_profile.gutter.x \
		+ p_profile.edge_margin + p_profile.edge_falloff


## Public wrappers for Terrain3DRoadRebuild's cleanup path.
##
## The rebuild step needs the same sampling and padding the writer uses, so reusing
## them here keeps the swept area identical to the painted area. In particular this
## must apply the same curvature limiting apply_road() does: when only the writer
## limited curvature, erasing swept a slightly different centreline than painting
## wrote, so deleting a curved road left a sliver of pixels behind with no owner.
func sample_frames(p_road: Terrain3DRoad, p_step: float) -> Array:
	var frames: Array = Sampler.sample_curve(p_road, p_step)
	if frames.is_empty():
		return frames
	var prof: Terrain3DRoadProfile = p_road.get_profile()
	if prof != null and prof.max_curvature > 0.0:
		Sampler.limit_curvature(frames, prof.max_curvature, p_road)
	return frames


func make_cap_frame(p_frame: Variant, p_profile: Terrain3DRoadProfile, p_at_start: bool) -> Variant:
	return _make_cap_frame(p_frame, p_profile, p_at_start)


## Full lateral extent a road can write at any point, ignoring per-frame width.
func _profile_padding(p_profile: Terrain3DRoadProfile) -> float:
	return p_profile.width * 0.5 + p_profile.gutter.x \
		+ p_profile.edge_margin + p_profile.edge_falloff


## Extra distance a road can write beyond its sampled centreline bounds.
##
## Two things extend past the centreline: the lateral footprint and the square end
## caps, which reach half a road width beyond the first and last frame. Baselines,
## scrubbing and capture bounds must all cover both, otherwise pixels written into a
## cap fall outside and survive a delete as an unremovable strip of road texture.
##
## Uses the profile's maximum width rather than the sampled frames, so the value is a
## true upper bound even after the road is widened.
func _capture_padding(p_profile: Terrain3DRoadProfile) -> float:
	var widest: float = _profile_padding(p_profile)
	# Lateral footprint plus the end cap extension (half a paved width).
	return widest + widest


## Clears a road's texture from every terrain pixel inside its footprint.
##
## Used when deleting a road. It works from the road's geometry alone, so it does not
## depend on the stored baseline being complete: a baseline captured by an older
## build, or captured before the road was widened, can be smaller than what was
## actually painted, and a partial restore leaves road texture on the ground with no
## path left to control it.
##
## The sweep uses the same distance-field test as apply_road(), so the cleared area is
## exactly the painted area. A frame-by-frame sweep does not match: the writer covers
## every pixel whose centre is within the distance field, which includes positions
## between sampled frames and beyond the end caps.
##
## Only pixels that still report this road's texture id are touched, so a neighbour
## painted with a different texture survives. Returns the regions modified.
##
## p_skip_rects lets the caller name areas that a baseline restore already returned to
## their original pixels. Pixels inside them cannot still carry road texture, so the
## sweep skips them. This is what keeps deleting a well-formed road from re-walking its
## entire footprint after the baseline has already fixed it; restore_road() passes its
## captured rectangles here. An empty list (the default) sweeps everything, which is
## what a deletion with no baseline, or one whose baseline predates a widening, needs.
func clear_road_footprint(p_road: Terrain3DRoad,
		p_skip_rects: Dictionary = {}) -> Dictionary:
	var touched: Dictionary = {}
	if _terrain == null or _terrain.data == null or p_road == null:
		return touched
	if p_road.get_point_count() < 2:
		return touched

	var prof: Terrain3DRoadProfile = p_road.get_profile()
	var road_texture: int = prof.road_texture_id
	var spacing: float = maxf(_terrain.vertex_spacing, 0.25)
	# Route through sample_frames() so the sweep uses exactly the frames apply_road()
	# used, curvature limiting included. Sampling the curve directly here made erase and
	# paint disagree about where the centreline was.
	var frames: Array = sample_frames(p_road, minf(spacing, 1.0))
	if frames.size() < 2:
		return touched

	# Same extent apply_road() can write, plus one pixel for the antialiased rim.
	var outer: float = 0.0
	for frame: Variant in frames:
		outer = maxf(outer, _frame_outer(frame, prof))
	outer += spacing

	# Visit the same corridor the writer paints, using the same grid. Walking the
	# bounding box instead rescanned every frame per pixel and made deleting a long
	# diagonal road take minutes just like drawing it did.
	#
	# p_skip_rects is applied inside the collection loop, before the per-pixel distance
	# work, so a rect that a baseline restore already fixed actually saves the scan.
	var hits: Dictionary = _collect_candidates(frames, outer, spacing, p_skip_rects)

	for key: Variant in hits:
		var pixel: Vector2i = key
		var center: Vector2 = Vector2(
			(float(pixel.x) + 0.5) * spacing, (float(pixel.y) + 0.5) * spacing)
		# Rebuild the full nearest record, end caps included. Comparing the raw segment
		# distance here dropped the cap pixels: a cap reaches half a road width past the
		# last segment, so those pixels always measure further than `outer` from the
		# centreline even though the writer covered them. That left a stub of road
		# texture on each end of a deleted road.
		var nearest: Dictionary = _hit_to_nearest(hits[key] as Vector4, frames, center)
		# One extra pixel of tolerance so the antialiased rim the writer may have
		# touched is also swept. A pixel can be painted when its centre sits just
		# outside `outer` but within the half-pixel coverage ramp.
		if nearest.is_empty() or float(nearest["distance"]) > outer + spacing:
			continue
		# Pass the pixel index directly. Round-tripping through world_to_pixelv()
		# re-floors a value that is already a pixel centre, and floating point can
		# land it one cell over.
		#
		# The transition ring now carries the road surface in overlay over the
		# terrain's own texture in base, so sweeping the road texture id alone
		# catches pavement and ring alike: _scrub_pixel_at matches either field.
		_scrub_pixel_at(Vector3(center.x, 0.0, center.y), pixel, road_texture, touched)

	return touched


## Clears one pixel identified by both its world position and its exact pixel index.
func _scrub_pixel_at(p_world: Vector3, p_pixel: Vector2i, p_texture: int, r_touched: Dictionary) -> void:
	var region_loc: Vector2i = _terrain.data.get_region_location(p_world)
	if not _terrain.data.has_region(region_loc):
		return
	var region: Terrain3DRegion = _terrain.data.get_region(region_loc)
	if region == null:
		return
	var control_map: Image = region.get_control_map()
	if control_map == null:
		return
	if not _in_bounds(p_pixel, control_map.get_size()):
		return
	if _clear_pixel_if_ours(control_map, p_pixel, p_texture):
		region.set_modified(true)
		region.set_edited(true)
		r_touched[region_loc] = region

func _make_cap_frame(p_frame: Variant, p_profile: Terrain3DRoadProfile, p_at_start: bool) -> Variant:
	var half_paved: float = p_frame.width * 0.5
	var direction: float = -1.0 if p_at_start else 1.0
	var extension: Vector3 = p_frame.tangent * half_paved * direction
	if extension.length_squared() < 1e-6:
		return null

	var tip: Sampler.Frame = Sampler.Frame.new()
	tip.position = p_frame.position + extension
	tip.tangent = p_frame.tangent
	tip.lateral = p_frame.lateral
	tip.distance = p_frame.distance
	tip.t = p_frame.t
	tip.width = p_frame.width
	tip.height_offset = p_frame.height_offset
	tip.relief_scale = p_frame.relief_scale
	tip.surface_height = p_frame.surface_height
	tip.segment = p_frame.segment
	return tip


## Clears one control pixel if it carries a road signature. Returns true if changed.
##
## Matching is by shape, not by id alone. Id matching misses the transition ring whenever
## the ring's base differs from the road texture, and it also misses every pixel of a road
## that shares its texture with another road. Shape matching is reliable because this
## writer always clears the autoshader bit, while the Paint tool never does.
func _clear_pixel_if_ours(p_control_map: Image, p_pixel: Vector2i, p_texture: int) -> bool:
	var raw: float = p_control_map.get_pixelv(p_pixel).r
	var bits: int = Terrain3DUtil.as_uint(raw)
	var base_id: int = Terrain3DUtil.get_base(bits)
	var overlay_id: int = Terrain3DUtil.get_overlay(bits)
	# Unpainted, or a pixel this writer never touched.
	if base_id == 0 and overlay_id == 0:
		return false
	# A zero base is NOT proof of "not ours". The transition ring keeps the terrain's own
	# texture in base and puts the road surface in overlay, so over unpainted ground
	# (base 0) a ring pixel is base=0 / overlay=road. Rejecting base 0 here left every
	# such pixel behind after a delete.
	if Terrain3DUtil.is_auto(bits):
		return false
	# Do not erase a different road's pavement just because it shares this road's span.
	if base_id != p_texture and overlay_id != p_texture:
		return false
	# Neutral value with autoshader back on and the blend cleared.
	p_control_map.set_pixelv(p_pixel, Color(Terrain3DUtil.as_float(0x1), 0.0, 0.0, 1.0))
	return true


## Resolves the surface height for every frame according to the elevation mode.
##
## A per-point snap_mode wins over the profile's elevation_mode: PIN_Y keeps the
## authored height (bridges, tunnels), SNAP forces the frame onto the terrain. Without
## this check the dock's Y-axis drag set snap_mode and nothing read it, so dragging a
## point's height up or down changed the control point but never the baked surface.
func resolve_heights(p_frames: Array, p_profile: Terrain3DRoadProfile, p_road: Terrain3DRoad = null) -> void:
	match p_profile.elevation_mode:
		Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE:
			for frame: Variant in p_frames:
				frame.surface_height = frame.position.y + frame.height_offset

		Terrain3DRoadProfile.ElevationMode.PROJECT_TERRAIN:
			for frame: Variant in p_frames:
				var terrain_h: float = _sample_terrain_height(frame.position)
				frame.surface_height = terrain_h + frame.height_offset

		_:
			# PROJECT_SMOOTH: sample, smooth along the arc, clamp grade, offset.
			var heights: PackedFloat32Array = PackedFloat32Array()
			heights.resize(p_frames.size())
			for i: int in p_frames.size():
				heights[i] = _sample_terrain_height(p_frames[i].position)

			_smooth_heights(heights, 6, 3)
			_clamp_grade(p_frames, heights, p_profile.max_grade)

			for i: int in p_frames.size():
				var frame: Variant = p_frames[i]
				var target: float = heights[i] + frame.height_offset
				var base: float = _sample_terrain_height(frame.position)
				target = clampf(target, base - p_profile.max_cut, base + p_profile.max_fill)
				frame.surface_height = target

	_apply_point_snap(p_frames, p_road)


## Overrides frame heights where the owning control point asks for it.
##
## The frame's control point is found from its arc-length position, the same mapping
## widen-up and width overrides use, so the point that owns a sample also owns its
## height.
func _apply_point_snap(p_frames: Array, p_road: Terrain3DRoad) -> void:
	if p_road == null or p_road.get_point_count() < 2:
		return
	var offsets: PackedFloat32Array = Sampler.control_point_offsets(p_road)
	if offsets.size() != p_road.get_point_count():
		return
	for frame: Variant in p_frames:
		var index: int = Sampler.segment_for_offset(offsets, frame.distance)
		var point: Terrain3DRoadPoint = p_road.points[index]
		if point == null:
			continue
		match point.snap_mode:
			Terrain3DRoadPoint.SnapMode.PIN_Y:
				frame.surface_height = point.position.y + frame.height_offset
			Terrain3DRoadPoint.SnapMode.SNAP:
				frame.surface_height = _sample_terrain_height(frame.position) \
					+ frame.height_offset
			_:
				pass


## Box blur over the height array, preserving both endpoints.
func _smooth_heights(p_heights: PackedFloat32Array, p_radius: int, p_passes: int) -> void:
	var count: int = p_heights.size()
	if count < 3:
		return
	for _pass: int in p_passes:
		var copy: PackedFloat32Array = p_heights.duplicate()
		for i: int in count:
			if i == 0 or i == count - 1:
				continue
			var sum: float = 0.0
			var n: int = 0
			for k: int in range(-p_radius, p_radius + 1):
				var idx: int = i + k
				if idx < 0 or idx >= count:
					continue
				sum += copy[idx]
				n += 1
			if n > 0:
				p_heights[i] = sum / float(n)


## Limits the elevation change between consecutive frames to p_max_grade.
func _clamp_grade(p_frames: Array, p_heights: PackedFloat32Array, p_max_grade: float) -> void:
	if p_max_grade <= 0.0 or p_frames.size() < 2:
		return
	for i: int in range(1, p_frames.size()):
		var run: float = p_frames[i - 1].position.distance_to(p_frames[i].position)
		var max_delta: float = run * p_max_grade
		var delta: float = p_heights[i] - p_heights[i - 1]
		if absf(delta) > max_delta:
			p_heights[i] = p_heights[i - 1] + signf(delta) * max_delta


## Writes one terrain pixel. Returns true when anything was written.
##
## p_coverage is 0..1: how much of this pixel lies inside the road footprint. The
## rasteriser derives it from the distance field, and it is consumed here to soften the
## outer one-pixel rim so the border reads as a curve instead of a staircase.
func _write_pixel(p_world: Vector3, p_offset: float, p_context: Dictionary,
		p_profile: Terrain3DRoadProfile, p_relief: Image, p_writes: int,
		p_coverage: float = 1.0) -> bool:
	var data: Terrain3DData = _terrain.data
	var region_loc: Vector2i = data.get_region_location(p_world)
	var maps: Dictionary = _get_maps(region_loc)
	if maps.is_empty():
		return false

	var pixel: Vector2i = data.world_to_pixelv(p_world)
	var height_map: Image = maps["height"]
	var control_map: Image = maps["control"]
	if not _in_bounds(pixel, height_map.get_size()):
		return false

	var profile: Dictionary = evaluate_profile(p_profile, p_offset, p_context["width"])
	var wrote: bool = false
	var coverage: float = clampf(p_coverage, 0.0, 1.0)

	# Partial coverage only affects the outermost ring, which is the feather band. The
	# solid interior must stay fully opaque so the road core does not thin out.
	if coverage < 0.999:
		profile["road_weight"] = float(profile["road_weight"]) * coverage
		profile["blend_weight"] = maxf(float(profile["blend_weight"]), 1.0 - coverage)
		profile["falloff_weight"] = minf(float(profile["falloff_weight"]), coverage)

	if p_writes & Writes.HEIGHT and profile["apply_height"]:
		var original: float = height_map.get_pixelv(pixel).r
		var target: float = p_world.y + profile["height_delta"]
		target += _sample_relief(p_relief, p_context, p_offset, p_profile) * p_context["relief_scale"]
		var result: float = lerpf(original, target, profile["height_weight"])
		result = lerpf(original, result, profile["falloff_weight"])
		height_map.set_pixelv(pixel, Color(result, 0.0, 0.0, 1.0))
		wrote = true

	if p_writes & Writes.CONTROL and profile["apply_control"]:
		var raw: float = control_map.get_pixelv(pixel).r
		var bits: int = Terrain3DUtil.as_uint(raw)
		bits = _encode_control(bits, p_context, profile, p_profile)
		control_map.set_pixelv(pixel, Color(Terrain3DUtil.as_float(bits), 0.0, 0.0, 1.0))
		wrote = true

	return wrote


## Encodes the control map bit field for one pixel.
func _encode_control(p_bits: int, p_context: Dictionary, p_profile_data: Dictionary, p_profile: Terrain3DRoadProfile) -> int:
	var bits: int = p_bits
	var road_weight: float = p_profile_data["road_weight"]
	var blend_weight: float = p_profile_data["blend_weight"]

	# Any id is a real texture, including 0. The shader samples texture_id directly with
	# no special case for 0, so a road may legitimately be painted with asset 0.
	var surface_texture: int = clampi(p_profile.road_texture_id, 0, 31)

	if road_weight >= 0.5:
		# Pure road surface: base and overlay both road texture, blend cleared.
		bits = _set_base(bits, surface_texture)
		bits = _set_overlay(bits, surface_texture)
		bits = _set_blend(bits, 0)
		bits &= ~0x1 # disable autoshader
	else:
		# Transition ring: fade the road surface into whatever terrain was there.
		#
		# The blend field only produces a visible gradient when base and overlay name
		# *different* textures: main.glsl mixes them by `blend`. Writing the same id
		# into both makes the blend a no-op, so the texel renders as that one texture
		# and the only visible edge is where `base` flips to the terrain id - a single
		# texel step. That was the sawtooth edge on a 1 m road, and it is why Spray
		# (which leaves base as the terrain texture) looked smooth while this did not.
		#
		# Matches terrain_3d_editor.cpp's ADD branch: keep the existing terrain
		# texture in base, put the road surface in overlay, and let blend_weight
		# carry the fade.
		var terrain_base: int = Terrain3DUtil.get_base(bits)
		bits = _set_base(bits, terrain_base)
		bits = _set_overlay(bits, surface_texture)
		# Clear the autoshader bit here too, not just on the pavement.
		#
		# auto_shader.glsl replaces the whole control word with auto_base_texture /
		# auto_overlay_texture whenever this bit is set. Leaving it set on ring pixels
		# meant every ring around every road rendered as the autoshader's grass, no matter
		# which texture the road actually used. That was the green halo reported on a
		# dirt road: the pavement was dirt, the ring was autoshader grass.
		bits &= ~0x1
		bits = _set_blend(bits, int(round(blend_weight * 255.0)))

	if p_profile.align_uv:
		bits = _set_uv_rotation(bits, _tangent_uv_index(p_context["tangent"]))
	bits = _set_uv_scale(bits, p_profile.uv_scale)

	if p_profile_data["is_road"] and p_profile.mark_navigation:
		bits |= 0x1 << 1
	# Punch a hole across the paved surface, not the gutter. The gutter branch is the
	# only place that set "carve", yet it also clears "is_road", so the two conditions
	# could never both be true and carve_holes silently did nothing.
	if p_profile_data["is_road"] and p_profile.carve_holes:
		bits |= 0x1 << 2

	return bits


static func _set_base(p_bits: int, p_id: int) -> int:
	return (p_bits & ~(0x1F << 27)) | ((p_id & 0x1F) << 27)


static func _set_overlay(p_bits: int, p_id: int) -> int:
	return (p_bits & ~(0x1F << 22)) | ((p_id & 0x1F) << 22)


static func _set_blend(p_bits: int, p_value: int) -> int:
	return (p_bits & ~(0xFF << 14)) | ((clampi(p_value, 0, 255) & 0xFF) << 14)


static func _set_uv_rotation(p_bits: int, p_index: int) -> int:
	return (p_bits & ~(0xF << 10)) | ((clampi(p_index, 0, 15) & 0xF) << 10)


static func _set_uv_scale(p_bits: int, p_scale_percent: int) -> int:
	# Matches the Paint tool: 8 buckets, negatives remapped to the high end.
	const SCALE_ALIGN: Array[int] = [5, 6, 7, 0, 1, 2, 3, 4]
	var index: int = clampi(int(round((p_scale_percent + 60) / 20.0)), 0, 7)
	return (p_bits & ~(0x7 << 7)) | ((SCALE_ALIGN[index] & 0x7) << 7)


## Converts a horizontal tangent into the 0-15 UV rotation bucket.
##
## The control map stores rotation in 22.5 degree steps, so this quantizes. The
## convention matches the Paint tool's dynamic angle so both produce the same
## look for the same heading.
static func _tangent_uv_index(p_tangent: Vector3) -> int:
	var angle: float = Vector2(-p_tangent.x, p_tangent.z).angle()
	var degrees: float = fmod(rad_to_deg(angle) + 450.0, 360.0)
	return ci_clamp(int(roundf(degrees / 22.5)), 0, 15)


static func ci_clamp(p_value: int, p_min: int, p_max: int) -> int:
	return mini(maxi(p_value, p_min), p_max)


## Cross-section evaluation. Pure, so it can be unit tested.
##
## Returns a dictionary with:
##   height_delta   meters to add at the surface centerline
##   height_weight  0..1 blend toward height_delta
##   falloff_weight 0..1 outer falloff, 1 = untouched
##   road_weight    1 inside the paved area, tapering to 0 at the shoulder
##   blend_weight   0 inside the paved area, rising to 1 at the edge texture band
##   is_road        true when inside the flat paved area
##   apply_height   whether the height map should be touched
##   apply_control  whether the control map should be touched
static func evaluate_profile(p_profile: Terrain3DRoadProfile, p_offset: float, p_width: float) -> Dictionary:
	var half: float = p_width * 0.5
	var dist: float = absf(p_offset)
	# Shoulders live inside `width`, so the shoulder band is the inner slice of the
	# pavement: [half - shoulder, half]. Adding shoulder_width on top of half was the
	# reason a 4 m road baked 5 m wide.
	var shoulder_inner: float = maxf(half - p_profile.shoulder_width, 0.0)
	var gutter_end: float = half + p_profile.gutter.x
	var margin_end: float = gutter_end + p_profile.edge_margin
	var falloff_end: float = margin_end + p_profile.edge_falloff

	var out: Dictionary = {
		"height_delta": 0.0,
		"height_weight": 0.0,
		"falloff_weight": 1.0,
		"road_weight": 0.0,
		"blend_weight": 0.0,
		"is_road": false,
		"apply_height": false,
		"apply_control": false,
	}

	if dist > falloff_end:
		return out

	# Paved lanes, with optional camber.
	if dist <= shoulder_inner:
		out["is_road"] = true
		out["apply_control"] = true
		out["road_weight"] = 1.0
		out["blend_weight"] = 0.0
		out["height_weight"] = 1.0
		# Inside the pavement the surface is fully road height, so falloff_weight stays
		# at 1. It is only reduced past the margin.
		out["falloff_weight"] = 1.0
		if p_profile.camber > 0.0 and half > 0.0:
			var norm: float = dist / half
			out["height_delta"] = -p_profile.camber * norm * norm
		out["apply_height"] = true
		return out

	# Shoulder: the outer slice of the pavement, dropping slightly below the lanes.
	if dist <= half:
		out["is_road"] = true
		out["apply_control"] = true
		out["road_weight"] = 1.0
		out["blend_weight"] = 0.0
		out["height_weight"] = 1.0
		out["falloff_weight"] = 1.0
		out["height_delta"] = -p_profile.camber
		out["apply_height"] = true
		return out

	# Gutter: V-shaped ditch.
	if p_profile.gutter.x > 0.0 and dist <= gutter_end:
		var t: float = (dist - half) / p_profile.gutter.x
		out["apply_control"] = true
		out["road_weight"] = 0.0
		out["blend_weight"] = clampf(t, 0.0, 1.0)
		out["height_weight"] = 1.0
		out["height_delta"] = -p_profile.camber - p_profile.gutter.y * t
		out["apply_height"] = true
		return out

	# Flat margin, then feathered falloff back to the original terrain.
	if dist <= margin_end:
		var t: float = (dist - gutter_end) / maxf(p_profile.edge_margin, 1e-4)
		out["apply_control"] = true
		out["road_weight"] = 0.0
		out["blend_weight"] = 1.0
		out["height_weight"] = 1.0
		out["height_delta"] = -p_profile.camber if p_profile.gutter.x <= 0.0 else -p_profile.camber - p_profile.gutter.y
		out["apply_height"] = true
		if p_profile.edge_margin > 0.0:
			# Fade the edge texture out across the margin.
			out["blend_weight"] = 1.0 - clampf(t, 0.0, 1.0)
		return out

	var f: float = (dist - margin_end) / maxf(p_profile.edge_falloff, 1e-4)
	var eased: float = _ease(clampf(f, 0.0, 1.0), p_profile.falloff_ease)
	out["apply_control"] = false
	out["road_weight"] = 0.0
	out["blend_weight"] = 1.0 - eased
	out["height_weight"] = 1.0
	# falloff_weight is the blend toward the road height: 1 = fully road,
	# 0 = untouched original terrain. It must fall to zero at the outer edge.
	out["falloff_weight"] = 1.0 - eased
	out["height_delta"] = -p_profile.camber if p_profile.gutter.x <= 0.0 else -p_profile.camber - p_profile.gutter.y
	out["apply_height"] = true
	return out


## Mirrors Godot's ease(). Godot defines:
##   curve > 0: pow(x, 1 + curve)
##   curve < 0: 1 - pow(1 - x, 1 - curve)
## The negative branch is what Road Generator uses (-1.5), giving a fast start
## and a long soft tail.
static func _ease(p_x: float, p_curve: float) -> float:
	if is_zero_approx(p_curve):
		return p_x
	if p_curve > 0.0:
		return pow(p_x, 1.0 + p_curve)
	return 1.0 - pow(1.0 - p_x, 1.0 + absf(p_curve))


## Samples the terrain height at a world position.
func _sample_terrain_height(p_position: Vector3) -> float:
	if _terrain == null or _terrain.data == null:
		return 0.0
	if not _terrain.data.has_regionp(p_position):
		return p_position.y
	var h: float = _terrain.data.get_height(p_position)
	if is_nan(h):
		return p_position.y
	return h


## Samples the relief texture. NoiseTexture2D is evaluated directly to stay
## continuous and deterministic; anything else samples the baked image.
func _sample_relief(p_relief: Image, p_context: Dictionary, p_offset: float, p_profile: Terrain3DRoadProfile) -> float:
	if p_relief == null:
		return 0.0

	var scale: float = maxf(p_profile.relief_scale, 0.01)
	var position: Vector3 = p_context["position"]
	var uv: Vector2
	if p_profile.relief_mode == Terrain3DRoadProfile.ReliefMode.CURVE:
		uv = Vector2(p_context["distance"], p_offset) / scale
	else:
		uv = Vector2(position.x, position.z) / scale

	if not is_zero_approx(p_profile.relief_angle):
		uv = uv.rotated(p_profile.relief_angle)

	var size: Vector2i = p_relief.get_size()
	if size.x <= 0 or size.y <= 0:
		return 0.0
	var px: int = posmod(int(floor(uv.x * float(size.x))), size.x)
	var py: int = posmod(int(floor(uv.y * float(size.y))), size.y)
	var value: float = p_relief.get_pixel(px, py).r

	return lerpf(p_profile.relief_min_height, p_profile.relief_max_height, clampf(value, 0.0, 1.0))


## Builds a small grayscale relief image for the profile, generating a seamless
## noise when no texture is assigned. Mirrors Terrain3DMaterial's approach.
func _get_relief_image(p_profile: Terrain3DRoadProfile) -> Image:
	var tex: Texture2D = p_profile.relief_texture
	if tex == null:
		return _generate_default_relief()

	var img: Image = tex.get_image()
	if img == null:
		return _generate_default_relief()
	if img.is_compressed():
		img = img.duplicate()
		img.decompress()
	return img


static func _generate_default_relief() -> Image:
	var noise: FastNoiseLite = FastNoiseLite.new()
	noise.noise_type = FastNoiseLite.TYPE_CELLULAR
	noise.frequency = 0.03
	noise.cellular_jitter = 3.0
	noise.cellular_return_type = FastNoiseLite.RETURN_CELL_VALUE
	noise.domain_warp_enabled = true
	noise.domain_warp_type = FastNoiseLite.DOMAIN_WARP_SIMPLEX_REDUCED
	noise.domain_warp_amplitude = 50.0
	noise.domain_warp_fractal_type = FastNoiseLite.DOMAIN_WARP_FRACTAL_INDEPENDENT
	noise.domain_warp_fractal_lacunarity = 1.5
	noise.domain_warp_fractal_gain = 1.0

	var size: int = 256
	var img: Image = Image.create_empty(size, size, false, Image.FORMAT_RF)
	for y: int in size:
		for x: int in size:
			var v: float = noise.get_noise_2d(float(x), float(y)) * 0.5 + 0.5
			img.set_pixel(x, y, Color(v, v, v, 1.0))
	return img


## Region locations overlapped by a world bounds box.
func _regions_in_bounds(p_bounds: AABB) -> Array[Vector2i]:
	var result: Array[Vector2i] = []
	if _terrain == null or _terrain.data == null:
		return result

	var region_size: float = float(_terrain.get_region_size()) * _terrain.vertex_spacing
	var min_loc: Vector2i = _terrain.data.get_region_location(p_bounds.position)
	var max_loc: Vector2i = _terrain.data.get_region_location(p_bounds.end)
	for x: int in range(min_loc.x, max_loc.x + 1):
		for y: int in range(min_loc.y, max_loc.y + 1):
			var loc: Vector2i = Vector2i(x, y)
			if _terrain.data.has_region(loc):
				result.push_back(loc)
	return result


## Pixel rectangle inside a region that corresponds to a world bounds box.
func _pixel_rect_for_bounds(p_region_loc: Vector2i, p_bounds: AABB, p_spacing: float) -> Rect2i:
	var region_size: int = _terrain.get_region_size()
	var region_origin: Vector2 = Vector2(
		float(p_region_loc.x * region_size) * p_spacing,
		float(p_region_loc.y * region_size) * p_spacing)
	var local_min: Vector2 = Vector2(p_bounds.position.x, p_bounds.position.z) - region_origin
	var local_max: Vector2 = Vector2(p_bounds.end.x, p_bounds.end.z) - region_origin
	var min_px: Vector2i = Vector2i(floori(local_min.x / p_spacing), floori(local_min.y / p_spacing))
	var max_px: Vector2i = Vector2i(ceili(local_max.x / p_spacing), ceili(local_max.y / p_spacing))
	min_px = min_px.clamp(Vector2i.ZERO, Vector2i(region_size, region_size))
	max_px = max_px.clamp(Vector2i.ZERO, Vector2i(region_size, region_size))
	var rect: Rect2i = Rect2i(min_px, max_px - min_px)
	return rect


static func _in_bounds(p_pixel: Vector2i, p_size: Vector2i) -> bool:
	return p_pixel.x >= 0 and p_pixel.y >= 0 and p_pixel.x < p_size.x and p_pixel.y < p_size.y


## Pushes the working maps back into their regions and refreshes the GPU.
##
## Public so a caller applying several roads can flush once at the end instead of
## paying a full region-array rebuild per road.
func flush() -> void:
	if _terrain == null or _terrain.data == null:
		return
	for loc: Vector2i in _cache:
		var entry: Dictionary = _cache[loc]
		var region: Terrain3DRegion = entry["region"]
		if region == null:
			continue
		region.set_height_map(entry["height"])
		region.set_control_map(entry["control"])
		region.calc_height_range()
		region.set_modified(true)
		region.set_edited(true)

	_terrain.data.update_maps(Terrain3DRegion.TYPE_HEIGHT, false, false)
	_terrain.data.update_maps(Terrain3DRegion.TYPE_CONTROL, false, false)
	_terrain.data.calc_height_range()

	for loc: Vector2i in _cache:
		var region: Terrain3DRegion = _cache[loc]["region"]
		if region != null:
			region.set_edited(false)

	if _terrain.collision and _terrain.collision.is_dynamic_mode():
		_terrain.collision.update()

	# Drop the working copies so the next apply starts from the committed maps.
	_cache.clear()


func clear() -> void:
	_cache.clear()
	_captured.clear()
	error = ""

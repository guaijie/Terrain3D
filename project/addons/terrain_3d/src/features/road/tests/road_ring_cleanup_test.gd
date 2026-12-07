# Verifies that deleting a road removes both its pavement and its transition ring.
#
# The transition ring carries the road texture in *overlay* over the terrain's own
# texture in base, so a ring pixel is any pixel whose overlay is the road texture but
# whose blend is non-zero. Pavement is the same id in base and overlay with blend 0.
#
# The test bakes a road, deletes it through the same code path the editor uses, and
# counts any pixel still carrying the road texture in either field.
#
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_ring_cleanup_test.gd
extends SceneTree

const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")
const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")
const Rebuild: Script = preload("res://addons/terrain_3d/src/features/road/road_rebuild.gd")

const REGION: int = 256
## Metres per texel. The shipping project runs at 0.25; at 1.0 a 0.5 m edge margin
## is thinner than a single texel and no partial blend value can ever be stored, so
## the ring would be empty no matter how the writer encodes it.
const SPACING: float = 0.25
const ROAD_TEX: int = 1

var failures: int = 0
var terrain: Terrain3D


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== Road ring cleanup test ===")
	print("")
	await process_frame
	await process_frame
	_build_terrain()

	_test_delete_removes_ring_and_pavement()
	_test_sweep_keeps_surviving_ring()
	_test_hand_painted_pixels_survive()
	_test_orphan_sweep_clears_zero_base_ring()

	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(1 if failures > 0 else 0)


func _test_delete_removes_ring_and_pavement() -> void:
	print("[delete removes both pavement and ring]")
	_reset(0)

	var road: Terrain3DRoad = _make_road(Vector3(10, 0, 32), Vector3(54, 0, 32))
	var writer: Terrain3DRoadWriter = Writer.new(terrain)
	var painted: int = writer.apply_road(road)
	check(painted > 0, "road baked (%d px)" % painted)

	var before: Dictionary = _count_ids()
	check(int(before.get("pavement", 0)) > 0, "pavement pixels exist (%d)" % before.get("pavement", 0))
	check(int(before.get("ring", 0)) > 0, "ring pixels exist (%d)" % before.get("ring", 0))

	# Delete the way the manager does: restore, then sweep the removed footprint.
	var set: Terrain3DRoadSet = Terrain3DRoadSet.new()
	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
	rebuild.rebuild_all(set, [road])

	var after: Dictionary = _count_ids()
	check(int(after.get("pavement", 0)) == 0,
		"no pavement left (%d)" % after.get("pavement", 0))
	check(int(after.get("ring", 0)) == 0,
		"no ring left (%d) - this is the fragment bug" % after.get("ring", 0))


func _test_sweep_keeps_surviving_ring() -> void:
	print("[sweep keeps a surviving road's ring]")
	_reset(0)

	var keep: Terrain3DRoad = _make_road(Vector3(10, 0, 48), Vector3(54, 0, 48))
	var gone: Terrain3DRoad = _make_road(Vector3(10, 0, 16), Vector3(54, 0, 16))
	var writer: Terrain3DRoadWriter = Writer.new(terrain)
	writer.apply_road(keep)
	writer.apply_road(gone)

	var before: Dictionary = _count_ids()
	check(int(before.get("ring", 0)) > 0, "ring exists before delete (%d)" % before.get("ring", 0))

	var set: Terrain3DRoadSet = Terrain3DRoadSet.new()
	set.add_road(keep)
	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
	rebuild.rebuild_all(set, [gone])

	var after: Dictionary = _count_ids()
	check(int(after.get("ring", 0)) > 0,
		"surviving road keeps its ring (%d)" % after.get("ring", 0))
	check(int(after.get("pavement", 0)) > 0,
		"surviving road keeps its pavement (%d)" % after.get("pavement", 0))


func _test_hand_painted_pixels_survive() -> void:
	print("[hand painted ids are not erased]")
	_reset(0)

	# A pixel that looks like Paint tool output: base and overlay differ, neither is 0.
	var region: Terrain3DRegion = terrain.data.get_region(Vector2i(0, 0))
	var ctrl: Image = region.get_control_map()
	var bits: int = Terrain3DUtil.enc_base(7) | Terrain3DUtil.enc_overlay(9) \
		| Terrain3DUtil.enc_blend(128) | 1
	ctrl.set_pixelv(Vector2i(128, 128), Color(Terrain3DUtil.as_float(bits), 0, 0, 1))

	# Ownership is decided by geometry before the per-pixel test runs, so the helper
	# only inspects the pixel itself.
	var cleared: bool = Terrain3DRoadRebuild._clear_road_pixel(
		ctrl, Vector2i(128, 128))
	check(not cleared, "mixed-id pixel is not erased by the sweep")
	# And it must still be exactly what it was.
	var after_bits: int = Terrain3DUtil.as_uint(ctrl.get_pixelv(Vector2i(128, 128)).r)
	check(after_bits == bits, "mixed-id pixel is unchanged")


## The orphan sweep must clear a ring pixel sitting on unpainted ground.
##
## A ring keeps the terrain's own texture in base, so over bare terrain it is
## base=0 / overlay=road. The sweep used to require base != 0, assuming the writer
## always overrode base; that rejected exactly these pixels and left a halo of road
## texture with no road left to control it. The restore path has its own copy of this
## test, which is why the bug survived until the sweep was exercised directly.
func _test_orphan_sweep_clears_zero_base_ring() -> void:
	print("[orphan sweep clears a ring over unpainted ground]")
	_reset(0)

	var region: Terrain3DRegion = terrain.data.get_region(Vector2i(0, 0))
	var ctrl: Image = region.get_control_map()
	# Blend is non-zero, so this is a transition-ring word rather than pavement.
	var bits: int = Terrain3DUtil.enc_base(0) | Terrain3DUtil.enc_overlay(ROAD_TEX) \
		| Terrain3DUtil.enc_blend(96)
	ctrl.set_pixelv(Vector2i(64, 64), Color(Terrain3DUtil.as_float(bits), 0, 0, 1))

	var cleared: bool = Terrain3DRoadRebuild._clear_road_pixel(ctrl, Vector2i(64, 64))
	check(cleared, "zero-base ring pixel is erased by the orphan sweep")
	var after: int = Terrain3DUtil.as_uint(ctrl.get_pixelv(Vector2i(64, 64)).r)
	check(Terrain3DUtil.get_overlay(after) != ROAD_TEX,
		"ring pixel no longer carries the road texture after the sweep")


func _make_road(p_from: Vector3, p_to: Vector3) -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	var prof: Terrain3DRoadProfile = RoadProfile.new()
	prof.width = 6.0
	prof.shoulder_width = 0.5
	# The ring only gets partial blend values if the margin is wider than one texel.
	# At SPACING = 0.25 this 0.5 m margin holds two texels, matching the shipping
	# project; the ring assertion below needs at least one.
	prof.edge_margin = 0.5
	prof.edge_falloff = 2.0
	prof.blend_jitter = 0.0
	prof.height_offset = 0.0
	prof.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	prof.road_texture_id = ROAD_TEX
	prof.max_curvature = 0.0
	road.profile = prof
	road.points.push_back(Terrain3DRoad.make_point(p_from))
	road.points.push_back(Terrain3DRoad.make_point(p_to))
	return road


## Counts road signatures present on the terrain.
##
## Pavement: base == overlay == ROAD_TEX, blend 0.
## Ring:     overlay == ROAD_TEX with a non-zero blend (base is the ground texture).
func _count_ids() -> Dictionary:
	var out: Dictionary = {"pavement": 0, "ring": 0}
	var region: Terrain3DRegion = terrain.data.get_region(Vector2i(0, 0))
	if region == null:
		return out
	var ctrl: Image = region.get_control_map()
	if ctrl == null:
		return out
	var size: Vector2i = ctrl.get_size()
	for z: int in size.y:
		for x: int in size.x:
			var bits: int = Terrain3DUtil.as_uint(ctrl.get_pixelv(Vector2i(x, z)).r)
			var b: int = Terrain3DUtil.get_base(bits)
			var o: int = Terrain3DUtil.get_overlay(bits)
			var bl: int = Terrain3DUtil.get_blend(bits)
			if b == ROAD_TEX and o == ROAD_TEX:
				out["pavement"] = int(out["pavement"]) + 1
			elif o == ROAD_TEX and bl > 0:
				out["ring"] = int(out["ring"]) + 1
	return out


func _reset(p_bits: int) -> void:
	var region: Terrain3DRegion = terrain.data.get_region(Vector2i(0, 0))
	var h: Image = Image.create_empty(REGION, REGION, false, Image.FORMAT_RF)
	h.fill(Color(0, 0, 0, 1))
	region.set_height_map(h)
	var c: Image = Image.create_empty(REGION, REGION, false, Image.FORMAT_RF)
	c.fill(Color(Terrain3DUtil.as_float(p_bits), 0, 0, 1))
	region.set_control_map(c)
	region.set_modified(false)


func _build_terrain() -> void:
	terrain = Terrain3D.new()
	terrain.region_size = Terrain3D.SIZE_256
	terrain.vertex_spacing = SPACING
	root.add_child(terrain)
	var region: Terrain3DRegion = Terrain3DRegion.new()
	region.set_region_size(REGION)
	region.set_vertex_spacing(SPACING)
	region.set_location(Vector2i(0, 0))
	var h: Image = Image.create_empty(REGION, REGION, false, Image.FORMAT_RF)
	h.fill(Color(0, 0, 0, 1))
	region.set_height_map(h)
	var c: Image = Image.create_empty(REGION, REGION, false, Image.FORMAT_RF)
	c.fill(Color(Terrain3DUtil.as_float(0), 0, 0, 1))
	region.set_control_map(c)
	terrain.data.add_region(region, true)
	terrain.assets = Terrain3DAssets.new()
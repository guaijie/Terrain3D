# Tests the ownership failure when roads overlap and are deleted out of order.
#
# This is the case that produces unremovable road texture in real use:
#   1. draw road A
#   2. draw road B overlapping A       -> B's baseline contains A's pixels
#   3. delete A                        -> A's res is gone, A's texture is replaced by B
#   4. delete B                        -> restoring B's baseline puts A's pixels back
# Because A no longer exists, those pixels belong to nothing and can never be cleared.
#
#   godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_overlap_test.gd
extends SceneTree

const RoadProfile: Script = preload("res://addons/terrain_3d/src/features/road/road_profile.gd")
const RoadData: Script = preload("res://addons/terrain_3d/src/features/road/road_data.gd")
const RoadSet: Script = preload("res://addons/terrain_3d/src/features/road/road_set.gd")
const Writer: Script = preload("res://addons/terrain_3d/src/features/road/road_terrain_writer.gd")
const Rebuild: Script = preload("res://addons/terrain_3d/src/features/road/road_rebuild.gd")

const SIZE: int = 256
const TEX_A: int = 3
const TEX_B: int = 7

var failures: int = 0
var terrain: Terrain3D


func check(p_condition: bool, p_message: String) -> void:
	if p_condition:
		print("  PASS: ", p_message)
	else:
		failures += 1
		print("  FAIL: ", p_message)


func _init() -> void:
	print("=== road overlap ownership test ===")
	await process_frame
	await process_frame
	_build_terrain()

	_test_delete_bottom_road_first()
	_test_delete_top_road_first()

	print("")
	if failures == 0:
		print("ALL TESTS PASSED")
	else:
		print("FAILURES: ", failures)
	quit(0 if failures == 0 else 1)


func _build_terrain() -> void:
	terrain = Terrain3D.new()
	terrain.region_size = Terrain3D.SIZE_256
	terrain.vertex_spacing = 1.0
	root.add_child(terrain)

	var region: Terrain3DRegion = Terrain3DRegion.new()
	region.set_region_size(SIZE)
	region.set_vertex_spacing(1.0)
	region.set_height_map(_flat(SIZE))
	region.set_control_map(_flat(SIZE))
	region.set_location(Vector2i(0, 0))
	terrain.data.add_region(region, true)


func _flat(p_size: int) -> Image:
	var img: Image = Image.create_empty(p_size, p_size, false, Image.FORMAT_RF)
	img.fill(Color(0, 0, 0, 1))
	return img


func _reset() -> void:
	var region: Terrain3DRegion = terrain.data.get_region(Vector2i(0, 0))
	region.set_height_map(_flat(SIZE))
	region.set_control_map(_flat(SIZE))
	terrain.data.update_maps(Terrain3DRegion.TYPE_MAX, true, false)


func _make_road(p_texture: int, p_offset: float) -> Terrain3DRoad:
	var road: Terrain3DRoad = RoadData.new()
	road.profile = RoadProfile.new()
	road.profile.width = 14.0
	road.profile.elevation_mode = Terrain3DRoadProfile.ElevationMode.FOLLOW_CURVE
	road.profile.height_offset = 0.0
	road.profile.road_texture_id = p_texture
	road.points.push_back(Terrain3DRoad.make_point(Vector3(40, 2, 60 + p_offset)))
	road.points.push_back(Terrain3DRoad.make_point(Vector3(110, 2, 60 + p_offset)))
	road.points.push_back(Terrain3DRoad.make_point(Vector3(180, 2, 90 + p_offset)))
	return road


func _count(p_texture: int) -> int:
	var n: int = 0
	for z: int in SIZE:
		for x: int in SIZE:
			var info: Vector3 = terrain.data.get_texture_id(Vector3(float(x) + 0.5, 0.0, float(z) + 0.5))
			if not info.is_finite():
				continue
			if int(info.x) == p_texture or int(info.y) == p_texture:
				n += 1
	return n


## Delete the older road first, then the newer one. Both textures must vanish.
func _test_delete_bottom_road_first() -> void:
	print("[delete bottom road first]")
	_reset()

	# B overlaps A by design: only 4 m apart with 14 m wide roads.
	var road_a: Terrain3DRoad = _make_road(TEX_A, 0.0)
	var road_b: Terrain3DRoad = _make_road(TEX_B, 4.0)

	var set: Terrain3DRoadSet = RoadSet.new()
	set.add_road(road_a)
	set.add_road(road_b)
	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
	rebuild.rebuild_all(set)

	print("  both painted: A=%d B=%d" % [_count(TEX_A), _count(TEX_B)])
	check(_count(TEX_A) > 0, "road A painted")
	check(_count(TEX_B) > 0, "road B painted")

	# Delete A (the older, lower one), remembering it as the manager does.
	var history: Array = [road_a]
	set.remove_road(0)
	rebuild.rebuild_all(set, history)
	print("  after deleting A: A=%d B=%d" % [_count(TEX_A), _count(TEX_B)])

	# Delete B, passing the accumulated history so A's footprint is still known.
	history.push_back(road_b)
	set.remove_road(0)
	rebuild.rebuild_all(set, history)

	var res_a: int = _count(TEX_A)
	var res_b: int = _count(TEX_B)
	print("  after deleting both: A=%d B=%d" % [res_a, res_b])
	check(res_a == 0, "A's texture gone after deleting both (%d px)" % res_a)
	check(res_b == 0, "B's texture gone after deleting both (%d px)" % res_b)


## Delete the newer road first, which is the order that used to work.
func _test_delete_top_road_first() -> void:
	print("[delete top road first]")
	_reset()

	var road_a: Terrain3DRoad = _make_road(TEX_A, 0.0)
	var road_b: Terrain3DRoad = _make_road(TEX_B, 4.0)

	var set: Terrain3DRoadSet = RoadSet.new()
	set.add_road(road_a)
	set.add_road(road_b)
	var rebuild: Terrain3DRoadRebuild = Rebuild.new(terrain)
	rebuild.rebuild_all(set)

	check(_count(TEX_A) > 0, "road A painted")
	check(_count(TEX_B) > 0, "road B painted")

	set.remove_road(1)
	rebuild.rebuild_all(set, [road_b])
	print("  after deleting B: A=%d B=%d" % [_count(TEX_A), _count(TEX_B)])

	set.remove_road(0)
	rebuild.rebuild_all(set, [road_a])

	var res_a: int = _count(TEX_A)
	var res_b: int = _count(TEX_B)
	print("  after deleting both: A=%d B=%d" % [res_a, res_b])
	check(res_a == 0, "A's texture gone after deleting both (%d px)" % res_a)
	check(res_b == 0, "B's texture gone after deleting both (%d px)" % res_b)
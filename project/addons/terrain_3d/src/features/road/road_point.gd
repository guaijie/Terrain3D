# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# One control point of a road.
#
# This lives in its own file rather than as an inner class of Terrain3DRoad.
# Godot cannot serialise a typed array whose element type is an inner class: the
# saved type name degrades to `Resource`, and on load it refuses to assign the
# result back into `Array[RoadPoint]`, silently emptying the array. That is why
# roads were saved with zero points.
@tool
class_name Terrain3DRoadPoint
extends Resource

## Corner behavior at this point.
enum CornerMode {
	## Respect the road's max_curvature.
	AUTO,
	## Force a straight segment through this point.
	STRAIGHT,
	## Ignore the curvature limit, allowing hairpins.
	FREE,
}

## Height sourcing at this point.
enum SnapMode {
	## Use the road's elevation_mode.
	INHERIT,
	## Force the point onto the terrain surface.
	SNAP,
	## Keep the authored Y (bridges, tunnels).
	PIN_Y,
}

## Position on the curve. X/Z are authoritative; Y depends on snap_mode.
@export var position: Vector3 = Vector3.ZERO
## Road width at this point. 0 inherits the profile width.
@export_range(0.0, 64.0, 0.1) var width_override: float = 0.0
## Height offset at this point, used when override_height_offset is true.
@export var height_offset_override: float = 0.0
## Whether height_offset_override is applied.
@export var override_height_offset: bool = false
## Relief amplitude scale at this point, used when override_relief is true.
@export_range(0.0, 4.0, 0.01) var relief_scale_override: float = 1.0
## Whether relief_scale_override is applied.
@export var override_relief: bool = false
@export var corner_mode: CornerMode = CornerMode.AUTO
@export var snap_mode: SnapMode = SnapMode.INHERIT
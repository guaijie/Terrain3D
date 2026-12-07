# Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.
# Cross-section profile for a Terrain3D road.
#
# A profile is a reusable resource: many roads can share one profile, and a road
# can override individual values. Values marked "(point)" can also be overridden
# per control point; see Terrain3DRoad.
@tool
class_name Terrain3DRoadProfile
extends Resource

## How the road surface height is derived.
enum ElevationMode {
	## Take the Y of the curve directly. Best when you have already authored an
	## elevation profile (bridges, tunnels, mountain passes).
	FOLLOW_CURVE,
	## Sample the terrain and flatten laterally, keeping local undulation.
	PROJECT_TERRAIN,
	## Sample the terrain, smooth along the arc length, clamp the grade, then
	## flatten laterally. Best default for winding paths.
	PROJECT_SMOOTH,
}

## Coordinate space used to sample the relief texture.
enum ReliefMode {
	## Sample along (arc length, lateral offset). The pattern sticks to the road
	## and does not drift when the curve is edited.
	CURVE,
	## Sample in world XZ. The pattern stays put in the world.
	WORLD,
}

@export_group("Shape")
## Total road width in meters, including shoulders.
@export_range(0.5, 64.0, 0.1) var width: float = 4.0
## Width of each shoulder on the outside of the paved lanes.
##
## Part of `width`, not additional to it: the pavement spans `width`, of which the outer
## `shoulder_width` on each side is shoulder. Treating it as extra made every road wider
## than the value the user typed - a 4 m road baked as 5 m.
@export_range(0.0, 16.0, 0.05) var shoulder_width: float = 0.5
## Gutter (drainage ditch) as (width, depth) in meters. Zero width disables it.
@export var gutter: Vector2 = Vector2.ZERO
## Crown the road surface by this many meters at the center, for drainage.
@export_range(0.0, 1.0, 0.01) var camber: float = 0.0
## Raise or lower the whole surface relative to the computed height.
@export_range(-20.0, 20.0, 0.01) var height_offset: float = -0.05

@export_group("Curve")
## Catmull-Rom tension. 0 = polyline, 1 = maximally smooth.
##
## 0.3 keeps the curve close to the drawn stroke. Higher values make the curve
## bulge past the control points, which fights the hand-drawn shape.
@export_range(0.0, 1.0, 0.01) var tension: float = 0.3
## Douglas-Peucker tolerance in meters. Points within this distance of the line
## between their neighbors are dropped.
@export_range(0.0, 20.0, 0.1) var simplify: float = 1.0
## Laplacian smoothing passes. Point count is preserved.
@export_range(0, 5, 1) var smooth: int = 1
## Maximum curvature, expressed as the reciprocal of the minimum turn radius in
## meters. 0 means no limit. A non-zero value re-aims the road's tangents so bends are
## gentler; unlike an earlier implementation it never moves the control points or the
## bakes centreline off its own path.
@export_range(0.0, 1.0, 0.001) var max_curvature: float = 0.0

@export_group("Elevation")
@export var elevation_mode: ElevationMode = ElevationMode.PROJECT_SMOOTH
## Maximum grade as a ratio (0.15 = 15%). 0 disables the limit.
@export_range(0.0, 2.0, 0.01) var max_grade: float = 0.15
## Maximum depth the road may cut into the terrain, in meters.
@export_range(0.0, 100.0, 0.1) var max_cut: float = 30.0
## Maximum height the road may fill above the terrain, in meters.
@export_range(0.0, 100.0, 0.1) var max_fill: float = 30.0

@export_group("Relief")
## Texture used to add surface undulation. Left empty, a seamless cellular
## noise is generated automatically (same approach as Terrain3DMaterial's
## macro variation noise). Any Texture2D can be assigned, including a
## NoiseTexture2D whose seed/frequency you control.
@export var relief_texture: Texture2D = null
## Feature size in meters per texture tile.
@export_range(0.5, 200.0, 0.5) var relief_scale: float = 12.0
## Rotate the relief sampling, in radians.
@export_range(0.0, 6.2832, 0.01) var relief_angle: float = 0.0
## Low end of the relief mapping, in meters.
@export_range(-2.0, 2.0, 0.005) var relief_min_height: float = -0.06
## High end of the relief mapping, in meters.
@export_range(-2.0, 2.0, 0.005) var relief_max_height: float = 0.10
@export var relief_mode: ReliefMode = ReliefMode.CURVE

@export_group("Texture")
## Texture asset id painted on the road surface.
##
## Must not be 0: this format encodes "unpainted" as base=0, overlay=0, so a road
## painted with id 0 writes exactly the bits of empty terrain and is invisible. The
## writer promotes 0 to 1 for that reason; the default here already avoids it.
@export_range(1, 31, 1) var road_texture_id: int = 1
## Randomize the blend edge so it does not read as a straight cut.
##
## The amplitude is capped at half a terrain cell, so this only dithers the pixel
## staircase and cannot push the outline across a whole cell. Before the cap the
## amplitude was `blend_jitter * edge_falloff` meters regardless of resolution, which on
## a 1 m grid at the default values meant 0.7 m - enough to make a straight edge change
## width on a fifth of all scanlines.
@export_range(0.0, 1.0, 0.01) var blend_jitter: float = 0.35
## Texture scale step in percent. Matches the Paint tool's `scale` convention.
@export_range(-60, 80, 20) var uv_scale: int = 0
## Rotate the texture to follow the curve tangent.
@export var align_uv: bool = true

@export_group("Falloff")
## Extra flat ground beyond the shoulder before the falloff starts.
@export_range(0.0, 16.0, 0.05) var edge_margin: float = 0.5
## Distance over which the road blends back into the original terrain.
@export_range(0.0, 32.0, 0.05) var edge_falloff: float = 2.0
## Exponent passed to ease() for the falloff curve. -1.5 matches Road Generator.
@export_range(-4.0, 4.0, 0.05) var falloff_ease: float = -1.5

@export_group("Masks")
## Mark the road as navigable terrain.
@export var mark_navigation: bool = false
## Punch holes under the road (useful for bridges and culverts).
@export var carve_holes: bool = false


## Total half width including gutter, margin and falloff. The paved area is `width`,
## which already contains the shoulders.
##
## p_width lets the caller pass an interpolated per-frame width, so the lateral
## scan range always matches the width evaluate_profile() actually judges against.
## Mixing the profile's fixed width with a per-frame width is what previously left
## gaps at the edges of a road whose points override the width.
func get_outer_half_width(p_width: float = -1.0) -> float:
	var w: float = width if p_width < 0.0 else p_width
	return w * 0.5 + gutter.x + edge_margin + edge_falloff


## Half width of the flat, paved area. Shoulders are inside `width`, so they are not
## added again.
func get_flat_half_width(p_width: float = -1.0) -> float:
	var w: float = width if p_width < 0.0 else p_width
	return w * 0.5 + gutter.x
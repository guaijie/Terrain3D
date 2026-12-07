# Road Tool

A curve-based road painting tool that extends Terrain3D's toolbar with a new
`Road` tool. Instead of hand-painting winding paths with the Paint and Spray
brushes, you draw a path once and the tool bakes the height, texture, UV
rotation and navigation flags along it.

## Why it exists

Terrain3D's brush tools are destructive, per-stroke operations with no memory of
what they drew. Painting a smooth winding road by hand means hundreds of
overlapping circular strokes, and any later change means repainting. The Road
tool keeps the path as data, so the road can be reshaped at any time and the
terrain follows.

Terrain3D has no layer system yet (upstream issues
[#129](https://github.com/TokisanGames/Terrain3D/issues/129) and
[#280](https://github.com/TokisanGames/Terrain3D/issues/280)), so this feature
emulates one: every road stores the pixels that were underneath it before it was
first applied, which makes roads individually removable and re-editable.

## Where it lives

| Layer | Location |
| --- | --- |
| Tool entry | Left toolbar, `Road (D)` |
| Road parameters | `Terrain3D Road` dock, right side |
| Path data | `<data_directory>/roads/road_set.res` + `road_NNN.res` |
| Pixel result | Terrain3D height / control maps (normal terrain data) |

Roads are not scene nodes. They are resources stored next to the region files,
so they never appear in the Scene dock and never bloat `.tscn` files.

## Usage

1. Select the `Terrain3D` node and set a **Data Directory**. Roads cannot be
   saved without one, the same rule regions follow.
2. Pick the **Road** tool in the left toolbar (hotkey `D`).
3. Select a texture in the Asset Dock. It becomes the road surface texture for
   new roads, and selecting a texture no longer switches you back to Paint.
4. **Press LMB on the terrain and drag** to draw the path, like drawing a line by
   hand. The stroke is shown as a thin white centreline while you drag.
5. Release. The stroke is simplified, smoothed and turned into control points,
   and the terrain is baked (when **Auto Apply** is on).

Drawing produces a persistent path with control points, not just painted pixels.

Two distinct things are involved:

* **Path** — the thin white line drawn while dragging, and afterwards the
  persistent centreline with its control points. This is what you select, drag,
  delete and extend.
* **Road surface** — the texture baked into the terrain when you release the
  mouse.

The path and its control points are shown **whenever the Road tool is selected**,
and hidden when any other tool is selected. They are not tied to hovering: the
control handles are the only way to edit a road, so hiding them behind a hover
would make the road unmanageable.

### Editing an existing road

| Action | Result |
| --- | --- |
| Click the **centreline** | Select that road |
| Drag the **centreline** | Move the whole road in XZ |
| Click a **control point** | Select it; a translation gizmo appears on that point |
| Drag a **control point** | Move it |
| Drag a **gizmo axis** | Move along X / Y / Z (Godot-style arrows) |
| Drag the **gizmo centre square** | Move on the plane facing the camera |
| Drag a **cyan end marker** | Continue the path from that end |
| **Double-click** the centreline | Insert a control point at that spot |
| `Delete` / `Backspace` | Remove the selected point, or the whole road |
| `Esc` | Clear the selection |

The gizmo appears only for a selected control point. Selecting a whole road does
not show it, because moving a road is done by dragging its centreline.

Dragging the **Y** axis sets that point's `snap_mode` to `PIN_Y`, because road
height is otherwise derived from the terrain.

### Dock

The **Terrain3D Road** dock shows the road list and every per-road parameter.
Buttons: **Apply Road**, **Rebuild All Roads**, **Bake Roads**.

## How it works

### Sampling and stroke processing

Drawing is a stroke, not a series of clicks. The pipeline is:

```
drag samples (dedupe 0.25 m)
  -> Douglas-Peucker simplify (profile.simplify, default 1 m)
  -> Laplacian smooth (profile.smooth passes, point count preserved)
  -> Catmull-Rom curve (profile.tension, default 0.3)
  -> sample along the curve (step = vertex_spacing)
  -> curvature limit (profile.max_curvature)
  -> write height / control / color
```

While the mouse button is held, the raw stroke is drawn as a thin white
centreline so the line follows the cursor. On release it is simplified and
smoothed, and only then do the control points appear.

* **tension** controls how the curve connects points, not how many there are.
  0.3 keeps it close to the drawn stroke; higher values bulge past the points.
* **simplify** is the point density control. Douglas-Peucker keeps corners,
  unlike an arc-length filter which deletes exactly the points that define a
  bend.
* **smooth** removes hand jitter and never changes the point count.
  The earlier Chaikin implementation doubled the count per pass, which fought
  `simplify` and made long roads uneditable.

`vertex_spacing` is Terrain3D's terrain grid resolution, not a density setting.
It is used only as the lower bound for curve sampling, because writing pixels
finer than the terrain mesh is wasted work.

### Rasterisation

The road is filled with a signed distance field, not by sampling a point grid and
not by filling trapezoids between frames.

Every pixel inside the road's bounding box asks one question: how far is my
centre from the road's centreline? `_nearest_on_centerline()` returns that
distance plus the arc length of the projection. Those two values drive the whole
cross-section — height, width, relief scale, edge falloff and the UV tangent all
come from the projection rather than from a sampled frame, so nothing is
quantised to the sampling grid and the border is smooth at any resolution.

Two earlier approaches were replaced because of their borders:

* Point sampling floors every sample to a pixel. On a curve the lateral axes of
  neighbouring frames fan out, leaving wedge-shaped gaps that read as holes about
  the size of a control point.
* Trapezoid filling between consecutive frames removed the holes, but made the
  border depend on frame spacing, frame rotation and pixel alignment, which
  produced a visible repeating wave.

This is the same approach Godot Road Generator and Unreal's Landscape Spline use.

The lateral scan range comes from each frame's own extent, so a road whose points
override `width` is painted to its true edge instead of the profile default.

### Why the overlay is 2D

Godot's `EditorNode3DGizmoPlugin` only draws for nodes the editor has *selected*,
and roads are resources rather than scene nodes. Two approaches were tried before
settling on this one:

1. Gizmo plugins — never draw, because a road is not a selectable node.
2. `MeshInstance3D` inside the edited scene — depends on internal-node rendering,
   depth settings and a surface lift all agreeing. The terrain surface is
   interpolated between vertices `vertex_spacing` metres apart, so any lift small
   enough to look correct is also small enough to sink under the ground on a
   slope, and the overlay silently disappears.

The overlay now paints through the editor's own
`_forward_3d_draw_over_viewport` hook. That layer cannot be occluded, and every
size is in pixels, so a control point stays the same size at any zoom instead of
ballooning with camera distance.

All picking and dragging work in screen space too, using the same projections, so
what is drawn and what is clickable always agree.

`road_overlay_test.gd` asserts that the drawing path actually emits primitives.
That test exists because earlier versions were verified only by headless data
checks, which said "the layer was built" while nothing appeared on screen.

### Cross-section

`road_profile.gd` describes the width, shoulders, gutter, camber, edge margin
and falloff. `evaluate_profile()` is a pure function that returns, for a lateral
offset, the height delta, the road-mask weight and the falloff weight. Being
pure makes it unit testable and cheap to call per pixel.

### Elevation modes

| Mode | Behavior | Use for |
| --- | --- | --- |
| `FOLLOW_CURVE` | Use the curve's Y directly | Bridges, tunnels, pre-authored grades |
| `PROJECT_TERRAIN` | Follow the ground, flatten laterally | Rural paths that keep undulation |
| `PROJECT_SMOOTH` | Follow the ground, smooth along the arc, clamp grade | Default; most natural for winding roads |

`PROJECT_SMOOTH` also clamps the cut and fill depth so a road never digs a
canyon or floats on a berm.

### Texture and UV

The control map is a 32-bit bitfield. On the pavement the writer sets base and
overlay to the road texture and clears the blend. On the transition ring it keeps
the terrain's own texture in base and puts the road texture in overlay, carrying
the fade in the blend field. Both halves matter: the shader mixes base and overlay
by `blend`, so writing the road texture into both would mix it with itself and
produce no gradient - the edge would be a one-texel step. **UV rotation follows the
curve tangent**, so the road texture always runs along the road instead of smearing
across it.

The rotation field is 4 bits, so it quantizes to 16 buckets of 22.5 degrees. That
is a format limit; edge jitter and texture scale hide it in practice.

### Non-destructive rebuild

```
restore every baseline in reverse order   ->  terrain with no roads
replay every road in draw order           ->  correct stack
```

Because each road captured the pixels *underneath it at the time it was applied*,
restoring newest-first unwinds the stack cleanly. This is what makes deleting a
road in the middle of the list work: its neighbours are replayed afterwards.

`Bake Roads` is the escape hatch: it drops all baselines and re-applies, making
the current result permanent.

### Undo

`road_undo.gd` captures both the affected region images and a deep copy of the
road set, then registers a single `EditorUndoRedoManager` action. One `Ctrl+Z`
reverts the curve and the pixels together.

## Parameters

### Road tool defaults (bottom bar)

These seed newly created roads. Changing a default here never rewrites roads you
have already tuned; per-road values live in the Road dock.

| Setting | Meaning |
| --- | --- |
| Width | Default road width |
| Tension | Catmull-Rom tension, 0 = polyline, 1 = maximally smooth |
| Simplify | Douglas-Peucker tolerance in meters; this is the point density control |
| Smooth | Laplacian smoothing passes; point count is preserved |
| Max Curvature | Reciprocal of the minimum turn radius; 0 disables the limit |
| Elevation | 0 Follow Curve, 1 Project Terrain, 2 Project Smooth |
| Auto Apply | Re-bake automatically after the curve or a value changes |

### Per road (dock, saved to `road_NNN.res`)

Everything above plus:

| Setting | Meaning |
| --- | --- |
| Height Offset | Raise or sink the whole surface |
| Max Grade / Max Cut / Max Fill | Grade and cut/fill limits |
| Relief Texture | Surface undulation. Empty generates seamless cellular noise. |
| Relief Scale / Relief Angle | Feature size and rotation |
| Relief Min/Max Height | Maps the texture to meters |
| Relief Mode | Sample along the curve or in world space |
| Road Texture | Texture asset id painted on the surface |
| Blend Jitter | Randomize the edge so it does not read as a straight cut |
| Align UV | Rotate the texture to follow the tangent |
| Edge Margin / Edge Falloff | Flat margin then feather distance |
| Falloff Ease | `ease()` exponent, -1.5 matches Road Generator |
| Mark Navigation | Set the navigation bit |
| Carve Holes | Punch holes under the road |

### Per point

| Setting | Meaning |
| --- | --- |
| Width Override | Local width, 0 inherits the road |
| Corner Mode | `AUTO` / `STRAIGHT` (forced linear) / `FREE` (ignore curvature limit) |
| Snap Mode | `INHERIT` / `SNAP` (force to ground) / `PIN_Y` (bridges) |
| Height Offset Override | Local elevation offset |
| Relief Scale Override | Local relief amplitude |

## No hidden nodes

Roads create no `Node3D` hosts at all. Control points, end handles and the
translation gizmo are drawn and hit-tested in screen space by
`road_overlay_2d.gd`, so nothing needs to exist in the scene tree for them to
appear. That is why roads never show up in the Scene dock and never serialize
into `.tscn` files.

## Limitations

* **Vertex resolution bounds detail.** With the default `vertex_spacing = 1.0`,
  one pixel is one meter. Relief features smaller than about 3 m will alias.
  Keep relief amplitude within roughly ±0.2 m.
* **UV rotation has 16 buckets.** See the texture section above.
* **Road edges are quantised by the terrain grid.** The control map stores one texture
  id per vertex-spacing cell, so an edge can only land on cell boundaries. On a 1 m
  grid a diagonal edge therefore steps by up to 0.7 m, and a road narrower than about
  two cells cannot have a smooth border at all - its width visibly oscillates. This is a
  property of the data format, not of the rasteriser: increasing the feather distance
  cannot fix it, and reducing `vertex_spacing` is the only direct remedy. The dock warns
  when a road is thinner than two cells. Edge jitter is capped below half a cell so it
  dithers that staircase instead of making the outline swing further.
* **The drawn path is the baked centreline.** The overlay samples the same `Curve3D`
  the writer rasterises, rather than joining control points with straight chords. The
  chords used to sit up to 0.4 m away from the curve on a bend, which made the surface
  look off-centre from its own path.
* **Curvature limiting never moves the road.** `max_curvature` re-aims the tangent
  field only. An earlier implementation rebuilt every sample position from a clamped
  heading, which moved a hairpin's end by 19.9 m and desynchronised the surface, the
  control points and the overlay. Defaults to 0 (disabled).
* **Per-point overrides are placed by arc length.** A point's `width_override` takes
  effect at that point's measured offset along the curve, not at an even
  `t * (point_count - 1)` fraction, which assumed evenly spaced points and made widths
  pinch and swell.
* **Roads should be created in order.** A road's baseline records whatever was
  underneath it. `rebuild_all()` refreshes baselines after each rebuild, so the
  stack self-heals, but creating overlapping roads far out of order can still
  produce surprising results until the next rebuild.
* **No road meshes.** This bakes into the terrain, matching how Paint and Spray
  work. If you need raised asphalt geometry, use Godot Road Generator instead.

## Source layout

```
addons/terrain_3d/src/features/road/
├── road_const.gd           Tool id constant (no hard enum dependency)
├── road_manager.gd         Central controller: strokes, picking, gizmo, apply
├── road_set.gd             Terrain3DRoadSet: ordered collection
├── road_data.gd            Terrain3DRoad: curve + profile + baseline
├── road_profile.gd         Terrain3DRoadProfile: cross-section
├── road_sampler.gd         Pure geometry: sampling, Douglas-Peucker, smoothing
├── road_terrain_writer.gd  Pixel writer + control bitfield encoding
├── road_rebuild.gd         Layer emulation: restore + replay
├── road_undo.gd            Undo/redo snapshots
├── road_overlay_2d.gd      Screen-space drawing: path, points, handles, gizmo
├── road_tool.gd            Operation builder stub (input goes via manager)
└── road_dock.gd            Right-side dock
addons/terrain_3d/icons/
└── road.svg
addons/terrain_3d/src/locales/
├── terrain3d_road.pot
├── en.po
├── zh_CN.po
└── i18n.gd
```

## Tests

Headless tests live in `addons/terrain_3d/src/features/road/tests/`. Run them
from the project root with `--headless --script <res:// path>`; each one exits
non-zero on failure.

The two broadest are:

```bash
godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_smoke_test.gd
godot --headless --script res://addons/terrain_3d/src/features/road/tests/road_integration_test.gd
```

`road_smoke_test` covers the pure math: curve building, sampling, profile
evaluation, bitfield encoding, per-point overrides, curvature limiting.
`road_integration_test` builds a real `Terrain3D` with a region and verifies
height writes, texture writes, baseline capture, rebuild and multi-road
deletion.

The rest cover one concern each: `road_raster_test` (SDF fill has no holes),
`road_edge_test` (band width stays smooth along the curve), `road_centring_test`
(the surface is centred on the drawn path), `road_overlay_test` (the draw path
actually emits primitives), `road_interaction_test` (press/drag/release
routing), `road_overlap_test` and `road_accumulation_test` (stacking order),
`road_delete_test` and `road_ring_cleanup_test` (deletion removes pavement,
edge ring and files), `road_scrub_test`, `road_roundtrip_test` (save/load keeps
control points), `road_ui_test` (bottom-bar settings are registered and wired).
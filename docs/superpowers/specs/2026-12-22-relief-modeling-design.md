# Aspire-Style 3D Relief Modeling (Spec 1: Core, Parametric Generators, Component Tree & Mac UI)

**Date:** 2026-12-22
**Branch:** `feat/relief-modeling`
**Status:** Draft for spec debate

## 1. Purpose, Scope & Non-Goals

### Goal
Bring Vectric Aspire–class 2.5D/3D relief modeling natively into LoftLine so a router user can create, combine, shape, preview, and machine 3D reliefs directly inside `.loftline` documents without leaving for external modeling tools.

### In Scope (Spec 1)
1. **Unified 3D Component Tree (`CADCore`):** Non-destructive parametric `ReliefComponent`s grouped in `ReliefLevel`s on `Document`, unifying newly created shapes, two-rail sweeps, extrusions, grayscale depth maps, imported 3D meshes (`PlacedModel`), and baked heightfields (`.baked`).
2. **Parametric Relief Generators & Compositor (`CAMCore`):** Pure-Swift, cross-platform, parallel heightfield synthesis (`Create Shape`, `Two-Rail Sweep`, `Extrude`, `Depth-Map`, `Mesh`, `Baked`), non-destructive modifiers (`transform`, `shapeHeight`, `baseHeight`, `tilt`, `fade`, `smooth`), per-component caching, and bottom-up level/component compositing (`add`, `subtract`, `mergeHigh`, `mergeLow`, `zeroPlane`).
3. **Zero-Duplication CAM, Export & MCP Integration (`CAMCore`, `LoftLineKit`, `LoftLineMCP`):** Feed the composite relief directly into existing `Relief3DOperation` (roughing, finishing, rest machining, two-sided split), `ReliefProjection`, `PreflightChecks`, `UnitScaling`, binary STL export (`STLExporter`), and MCP assistant tools.
4. **Native Mac Modeling UI (`LoftLineApp`):** Modeling sidebar tab (Component Tree), live component/model inspector, creation sheets (`Create Shape`, `Two-Rail Sweep`, `Extrude`, `Import Depth Map`), unified 3D view (`Model | Simulation` mode), and optional 2D grayscale relief underlay on the design canvas.

### Explicitly Out of Scope (Deferred)
- **Interactive 3D sculpting brushes** (Smooth, Raise, Lower, Smudge) — **Spec 2**, building directly on Spec 1's `.baked` heightfield representation and `HeightfieldMesh.update(from:dirty:)`.
- **Cross-platform Tauri `desktop/` UI** — Spec 1 puts all core logic in `CADCore`/`CAMCore`/`LoftLineKit` so `loftline-cli`, `loftline-core`, and `loftline-mcp` fully read, calculate, and post relief-modeled documents; Tauri UI panels follow separately.
- **Parametric B-Rep solid modeling** (NURBS fillets, constraint-solved 3D sketches, multi-body assemblies, 5-axis toolpaths).

---

## 2. Data Model & File Format (`CADCore`)

### 2.1 Core Types (`Sources/CADCore/Model/ReliefModel.swift`)

Add an optional `public var reliefModel: ReliefModel?` field to `Document` (nil for pure 2D documents so 2D files stay minimal).

```swift
public enum ReliefCombineMode: String, Codable, Hashable, CaseIterable, Sendable {
    case add        // base + component (emboss onto underlying surface)
    case subtract   // base - component (carve recess into underlying surface)
    case mergeHigh  // max(base, component) (blend keeping higher surface)
    case mergeLow   // min(base, component) (blend keeping lower surface)
}

public enum ReliefModelingResolution: String, Codable, Hashable, CaseIterable, Sendable {
    case standard   // ~1,000,000 cells across job area
    case high       // ~2,000,000 cells
    case veryHigh   // ~4,000,000 cells

    public var targetCells: Int {
        switch self {
        case .standard: return 1_000_000
        case .high: return 2_000_000
        case .veryHigh: return 4_000_000
        }
    }
}

public struct ReliefZPlacement: Codable, Hashable, Sendable {
    /// Gap between the material top and the highest point of the composite relief (>= 0).
    public var gapAboveModel: Double = 0
    /// Optional explicit total thickness of the composite relief; nil uses natural composite height.
    public var targetThickness: Double? = nil
    /// Adds a zero-height plane across the full job area at the base of the composite relief
    /// so dished/subtracted recesses have a crisp rim and never drop off outside the dish.
    public var zeroPlane: Bool = false
}

public struct ReliefModel: Codable, Hashable, Sendable {
    public var levels: [ReliefLevel]
    public var resolution: ReliefModelingResolution = .standard
    public var zPlacement: ReliefZPlacement = ReliefZPlacement()
    /// Shared two-sided split settings for the composite relief (mirrors PlacedModel.reliefSplit).
    public var reliefSplit: ReliefSplit? = nil
}

public struct ReliefLevel: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var isVisible: Bool = true
    public var combineMode: ReliefCombineMode = .add
    public var components: [ReliefComponent] = []
}
```

### 2.2 `ReliefComponent`, `ReliefSource` & Non-Destructive Modifiers

```swift
public struct ReliefComponent: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var isVisible: Bool = true
    public var combineMode: ReliefCombineMode = .add
    public var source: ReliefSource

    // Non-destructive modifiers (applied in fixed order; see §3.3)
    public var transform: ReliefTransform = ReliefTransform()
    /// Overrides the natural height span of the evaluated source when non-nil (> 0).
    public var shapeHeight: Double? = nil
    /// Uniform vertical pedestal added under all masked cells of this component.
    public var baseHeight: Double = 0
    public var tilt: ReliefTilt? = nil
    public var fade: ReliefFade? = nil
    /// Separable Gaussian smooth strength in 0...1 (0 = off).
    public var smoothStrength: Double = 0
}

public struct ReliefTransform: Codable, Hashable, Sendable {
    public var offset: Vec2 = .zero
    public var scaleX: Double = 1
    public var scaleY: Double = 1
    public var rotationDegrees: Double = 0
    public var mirrorX: Bool = false
    public var mirrorY: Bool = false
}

public struct ReliefTilt: Codable, Hashable, Sendable {
    /// Material-frame anchor point (zero tilt offset).
    public var anchor: Vec2
    /// Material-frame direction point (positive tilt climbs from anchor toward directionPoint).
    public var directionPoint: Vec2
    /// Tilt angle in degrees (clamped to -45...45).
    public var angleDegrees: Double
}

public struct ReliefFade: Codable, Hashable, Sendable {
    /// Material-frame anchor point (100% height).
    public var anchor: Vec2
    /// Material-frame end point (height attenuated by `percent`).
    public var directionPoint: Vec2
    /// Percentage reduction at directionPoint (0...100; e.g. 80 leaves 20% height at end).
    public var percent: Double
}
```

#### `ReliefSource` Cases

```swift
public enum ReliefSource: Codable, Hashable, Sendable {
    case shape(ShapeRelief)
    case twoRailSweep(TwoRailSweepRelief)
    case extrude(ExtrudeRelief)
    case depthMap(DepthMapRelief)
    case mesh(PlacedModel)
    case baked(BakedRelief)
}

public struct ShapeRelief: Codable, Hashable, Sendable {
    public enum Profile: Codable, Hashable, Sendable {
        /// Circular-arc dome/dish rising at `angleDegrees` (1...89.5) from boundary.
        case curved(angleDegrees: Double)
        /// Constant-slope pyramid/prism rising at `angleDegrees` (1...89.5) from boundary.
        case angular(angleDegrees: Double)
        /// Flat uniform slab (natural profile height is 0; vertical thickness comes from `baseHeight`).
        case flat
    }
    public enum HeightLimit: Codable, Hashable, Sendable {
        case none               // natural height determined by angle and vector width
        case limit(Double)      // plateau cap at max height (flat-topped dome/pyramid)
        case scaleExact(Double) // scale entire profile uniformly to reach exact peak height
    }
    public var shapeIDs: [UUID]
    public var profile: Profile
    public var heightLimit: HeightLimit = .none
}

public struct TwoRailSweepRelief: Codable, Hashable, Sendable {
    public struct CrossSectionStation: Codable, Hashable, Sendable {
        public var shapeID: UUID
        /// Normalized position along rails in 0...1 (nil = evenly distributed).
        public var position: Double?
    }
    public var railAID: UUID
    public var railBID: UUID
    public var crossSections: [CrossSectionStation]
    /// Scales cross-section Z proportionally to local rail-to-rail width.
    public var scaleHeightWithWidth: Bool = true
    /// Maps corresponding Bézier/polyline spans between rails instead of pure arc-length.
    public var sweepBetweenSpans: Bool = false
    /// Fills the interior of closed nested rails with the inner edge height.
    public var fillCenter: Bool = false
}

public struct ExtrudeRelief: Codable, Hashable, Sendable {
    public var driveRailID: UUID
    public var crossSectionID: UUID
    /// Scales cross-section width to match drive rail offset or uses exact cross-section width.
    public var stretchToWidth: Double? = nil
    /// Miters sharp corners along the drive rail (using bisector plane) vs rounded corners.
    public var miterCorners: Bool = true
}

public struct DepthMapRelief: Codable, Hashable, Sendable {
    /// Original PNG bytes (8-bit or 16-bit grayscale, or RGB/RGBA converted via Rec. 709 luminance).
    public var png: Data
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// Material-frame placement rectangle.
    public var rect: Rect2
    /// When true, dark pixels are high and bright pixels are low (default false: white = high).
    public var invert: Bool = false
    /// Physical Z span represented by [0, 1] pixel range in document units.
    public var zHeight: Double
}

public struct BakedRelief: Codable, Hashable, Sendable {
    public var bounds: Rect2
    public var columns: Int
    public var rows: Int
    /// Physical height range mapped onto quantized UInt16 [0, 65535].
    public var minHeight: Double
    public var maxHeight: Double
    /// Lossless RGBA PNG of dimensions (columns x rows):
    /// R = UInt8(q >> 8), G = UInt8(q & 0xFF), B = 0, A = 255 (masked/valid) or 0 (unmasked; RGB=0).
    /// Because A is strictly 0 (with RGB=0) or 255, straight and premultiplied RGBA8 are bit-for-bit
    /// identical on macOS (`CGContext` `premultipliedLast`) and off-Mac (`CStb`), with zero new dependencies.
    public var png: Data
}
```

### 2.3 File Format Version 4, Legacy Bridging & Safety Caps

- **Format Version Bump (`3 → 4`):**
  - Bump `LoftLineFile.currentVersion = 4` and `LoftLineProject.currentFormatVersion = 4`.
  - Add migration `3: { _ in }` to `LoftLineFile.migrations` (all v1/v2/v3 files decode cleanly without changes; a v3 LoftLine refuses a v4 file with `"LoftLine file version 4 is newer than this app supports (3)"` rather than silently dropping `reliefModel`).
  - Regenerate `samples/*.loftline` and harness projects per `AGENTS.md`, and update `LoftLineProjectFormatTests` + `IOLoftLineFileTests`.
- **Legacy `Document.models` Unification:**
  - `Document.models: [PlacedModel]` remains on `Document` for backward compatibility with v1–v3 files.
  - Add `Document.effectiveReliefModel -> ReliefModel?`:
    - If `reliefModel` is non-nil, returns it (and any legacy `models` not yet in `reliefModel` are transparently migrated into `"Level 1"` on `LoftLineProject.decode` so there is only **one** source of truth in memory!).
    - Specifically: on decode (or when opening/mutating via the Modeling API), if `document.reliefModel == nil && !document.models.isEmpty`, legacy `models` remain readable through `Document.model(id:)` AND `Document.effectiveReliefModel` exposes them as `.mesh` components with their original `PlacedModel.id` preserved. The moment a user edits the Component Tree (or imports a new 3D model via the new flow), `document.ensureReliefModel()` promotes legacy `models` into `reliefModel.levels[0].components` (preserving every `UUID`) and clears `document.models`, while `Document.model(id:)` checks both `models` and `reliefModel` `.mesh` components!
    - Result: **zero breakage** to every existing `Relief3DOperation(modelID:)`, `ReliefProjection`, `SampleFilesTests`, and `LoftLineProjectFormatTests`.
- **Crafted-File Safety Caps (matching `#121`):**
  - `BakedRelief.init(from:)` validates `columns > 0`, `rows > 0`, `columns * rows <= 8_000_000`, finite `bounds` & `minHeight <= maxHeight`, and PNG header dimensions match `(columns, rows)` on decode/evaluation.
  - `DepthMapRelief.init(from:)` validates `pixelWidth > 0`, `pixelHeight > 0`, `pixelWidth * pixelHeight <= 16_000_000`, finite `zHeight >= 0`.
  - `ReliefTilt.angleDegrees` clamped to `[-45, 45]`; `ReliefFade.percent` clamped to `[0, 100]`; `smoothStrength` clamped to `[0, 1]`.
- **Unique IDs & Unit Scaling (`LoftLineKit`):**
  - `ProjectPost.duplicateIDError` checks `reliefModel.levels` and `reliefModel.components` IDs (rejecting duplicates across the document).
  - `Document.converted(to:)` in `UnitScaling.swift` scales every `ReliefModel` length field (`zPlacement`, `reliefSplit`, `ShapeRelief.heightLimit`, `ExtrudeRelief.stretchToWidth`, `DepthMapRelief.rect` & `zHeight`, `BakedRelief.bounds` & `minHeight`/`maxHeight`, `.mesh` `PlacedModel`, `transform.offset`, `shapeHeight`, `baseHeight`, `tilt` & `fade` anchor/direction points).

---

## 3. Heightfield Engine, Generators & Compositor (`CAMCore`)

### 3.1 `ReliefGrid` (`Sources/CAMCore/ReliefModeling/ReliefGrid.swift`)

Internal evaluation grid in **height-up** coordinates (positive = taller above base plane `z = 0`, matching sculpting intuition):
- `origin: Vec2`, `cellSize: Double`, `columns: Int`, `rows: Int`
- `heights: [Float]` (`columns * rows`, row-major)
- `mask: [UInt8]` (`columns * rows`, `1` = cell belongs to component, `0` = transparent/outside)

Keeping an explicit `mask` byte is essential for Aspire's combine semantics:
- **Unmasked cells (`mask == 0`) do NOT overwrite, flatten, or shift the underlying canvas** under `mergeHigh`, `mergeLow`, `add`, or `subtract`.
- Example: a dished recess (`subtract`) with `mask == 1` only inside the dish leaves everything outside untouched; a `mergeHigh` eagle over a dome only compares height inside the eagle's silhouette!

### 3.2 Parametric Generators (`Sources/CAMCore/ReliefModeling/Generators/`)

Every generator is a pure, deterministic `Sendable` function returning a `ReliefGrid` over a target `ReliefGridSpec` (or tightly bounded sub-grid over the component's active bbox for speed & memory efficiency!):

1. **Create Shape (`ShapeReliefGenerator.swift`):**
   - Flatten closed vector loops of `shapeIDs` with `Polygon2D.region(fromLoops:)` (handles islands/holes via even-odd fill rule, matching VCarve/Aspire!).
   - Compute exact **2D inside mask + Euclidean Distance Transform (EDT)** to the polygon boundary on the component's tight bounding grid:
     - Rasterize polygon fill via scanline even-odd parity (parallel across rows).
     - Compute exact squared Euclidean distance from every interior cell to the nearest boundary cell using the **Felzenszwalb–Huttenlocher separable 2-pass linear-time `O(N)` EDT** (parallel across rows, then columns — **< 2 ms** for 1000×1000 cells, exact Euclidean distance with zero bevel artifacts!).
     - Let `d(i, j)` be distance to boundary and `dMax = max(d)` across the shape.
   - Map `d` to height `h` according to `profile`:
     - `.flat`: `h = 0` (height comes from `baseHeight` or `shapeHeight`, or default `0.1"`/`2.5mm` if both are 0/nil — actually for `.flat`, `shapeHeight ?? 0` + `baseHeight` with clean UI default `baseHeight = 0.25"`).
     - `.angular(angle)`: `h = d * tan(angle)` (constant-slope pyramid/prism with crisp medial-axis ridge!).
     - `.curved(angle)`: circular-arc cross-section meeting the boundary at angle `α`:
       - Normalized distance `u = d / max(dMax, 1e-9) ∈ [0, 1]`.
       - For circular arc of half-chord `dMax` and edge slope `α` (`sin α` = half-chord / circle radius `R = dMax / sin(α)`):
         `h(d) = sqrt(R² - (dMax - d)²) - R * cos(α)`!
       - Check boundary behavior: at `d = 0`, `h = sqrt(R² - dMax²) - R*cos(α) = R*cos(α) - R*cos(α) = 0`, slope `dh/dd = dMax / sqrt(R² - dMax²) = tan(α)`! At `d = dMax`, `h = R * (1 - cos(α))` with horizontal tangent `dh/dd = 0`!
       - Exact, smooth, zero kink at the center, matches Aspire's "Curved Profile" angle slider 1:1!
   - Apply `heightLimit`:
     - `.none`: keep natural `h`.
     - `.limit(H)`: `h = min(h, H)` (flat-topped dome/bevel).
     - `.scaleExact(H)`: if `hMax > 1e-9`, `h *= H / hMax`.

2. **Two-Rail Sweep (`TwoRailSweepGenerator.swift`):**
   - Flatten rail A, rail B, and open cross-section vector(s) (`crossSections`). Each 2D cross-section polyline is mapped to `(v, z)` by `v = (p.x - minX) / (maxX - minX) ∈ [0, 1]` and `z = p.y - minY` (height above its lowest Y point, so an arch drawn upright in 2D sweeps as a positive Z arch; zero-width cross-sections are rejected). Where multiple points share the same `v`, the highest `z` wins (top-down heightfield envelope).
   - Parameterize rails A and B by normalized arc length `u ∈ [0, 1]` (or per-span matching when `sweepBetweenSpans == true` and segment counts match). Sample `N_u` steps along the rails (spaced `<= 0.5 * cellSize`) and `N_v` steps across the cross-section (`<= 0.5 * cellSize`).
   - At each `(u, v)`:
     - `pA = railA(u)`, `pB = railB(u)`, `width = dist(pA, pB)`
     - Interpolate cross-section height `z(u, v)` linearly between the bracketing stations (single cross-section = constant along `u`).
     - If `scaleHeightWithWidth`, scale `z` by `width / crossSectionNaturalWidth`.
     - World point `P(u, v) = Vec3(pA.lerp(to: pB, v), z: z)`.
   - Triangulate the `(N_u × N_v)` surface strip into a `Mesh3D` and rasterize onto the component's `ReliefGrid` using our fast zero-allocation exact triangle rasterizer (keeps **max height** on overlaps, zero holes or scanline aliasing even on tight U-turns!).
   - If `fillCenter` is true and both rails are closed nested loops, fill the interior of the inner rail with the inner cross-section endpoint height.

3. **Extrude (`ExtrudeReliefGenerator.swift`):**
   - Sample drive rail `R(u)` with unit tangent `T(u)` and left normal `N(u) = (-T.y, T.x)`.
   - At sharp corners (`angle > 5°`):
     - When `miterCorners == true`: sweep along the miter bisector vector (clamped to `3×` half-width to avoid extreme spikes on acute corners).
     - When `miterCorners == false`: insert a radial fan of steps around the corner vertex.
   - Map cross-section width `w` (or `stretchToWidth`) symmetrically across `[-w/2, +w/2]` along `N(u)`, triangulate the swept quad strip, and rasterize onto `ReliefGrid` keeping **max height** at self-intersections (clean mitered picture frames and mouldings!).

4. **Depth-Map (`DepthMapReliefGenerator.swift`):**
   - Add a cross-platform `RasterCodec.grayscale16(from: Data) -> (width: Int, height: Int, values: [UInt16], alpha: [UInt8])?` helper in `CADCore`:
     - On macOS (`ImageIO`/`CoreGraphics`): reads 16-bit PNG/TIFF directly at full 16-bit precision without 8-bit quantization (crucial for smooth, non-staircased 3D reliefs!), and converts 8-bit Gray/RGB/RGBA via Rec. 709 luminance.
     - Off macOS (`PortableImage`): decodes via `CStb` and scales 8-bit luminance to `[0, 65535]`.
   - Bilinearly resample onto the target `ReliefGrid` over `rect`, setting `mask = 1` where `alpha >= 128`, `height = (invert ? (1 - norm) : norm) * zHeight`.

5. **Mesh (`MeshReliefGenerator.swift`):**
   - Rasterize `PlacedModel` with our parallel exact triangle rasterizer (keeping **shallowest depth = highest surface** per cell, setting `mask = 1` only on cells actually covered by triangles) and convert depth to height-up (`height = model.depth - depth`).

6. **Baked (`BakedReliefGenerator.swift`):**
   - Decode `BakedRelief.png` via `RasterCodec`, validate `(columns, rows)`, unpack `q = (UInt16(r) << 8) | UInt16(g)` → `height = minHeight + (Double(q) / 65535.0) * (maxHeight - minHeight)`, `mask = a >= 128 ? 1 : 0`, and bilinearly resample if the target grid spec differs from `(bounds, columns, rows)`.

### 3.3 Non-Destructive Modifier Pipeline & Compositor (`ReliefCompositor.swift`)

For each visible component, apply modifiers in strict deterministic order:
1. **2D Transform (`transform`):** Apply inverse affine transform `(offset, scaleX, scaleY, rotationDegrees, mirrorX, mirrorY)` when sampling or mapping the component's local grid onto the composite job grid (bilinear interpolation over masked cells; identity transform is zero-copy!).
2. **`shapeHeight`:** If non-nil and natural `maxH - minH > 1e-9` (no-op for `.flat` whose natural span is 0 — flat height is controlled via `baseHeight`), rescale masked heights linearly so `span == shapeHeight`.
3. **`tilt`:** Along unit vector `dir = normalize(directionPoint - anchor)`, add `dot(p - anchor, dir) * tan(angleDegrees)` to every masked cell.
4. **`fade`:** Along `v = directionPoint - anchor` (`L = |v| > 1e-9`), compute `t = clamp(dot(p - anchor, v) / (L * L), 0, 1)` and multiply masked height by `1 - (percent / 100) * t`.
5. **`baseHeight`:** Add `baseHeight` to every masked cell.
6. **`smoothStrength > 0`:** Separable horizontal + vertical masked Gaussian blur (sigma proportional to `smoothStrength * maxSmoothRadius`, re-normalizing weights over `mask == 1` neighbors so edges never bleed toward zero!).

#### Per-Component Caching
`ReliefEvaluationCache` (an actor/value cache owned by `LoftLineDocument` / `ReliefPreviewModel`) caches each evaluated post-modifier component sub-grid keyed by `(componentHash, referencedShapesHash, gridSpec)`.
- Dragging a slider on one component re-evaluates **only that component** and re-runs the lightweight parallel compositing loop over visible components → **~2–5 ms per frame**!

#### Level & Component Compositing (`ReliefCombineMode`)
Start with an empty composite grid `C` (`heights = 0, mask = 0`):
- For each visible `level` in `levels`:
  - Evaluate level buffer `L` (`heights = 0, mask = 0`), combining each visible component `comp` onto `L`:
    - For every cell where `comp.mask == 1`:
      - If `L.mask == 0`:
        - `.subtract`: `L.h = -comp.h`, `L.mask = 1`
        - `.add`, `.mergeHigh`, `.mergeLow`: `L.h = comp.h`, `L.mask = 1`
      - Else (`L.mask == 1`):
        - `.add`: `L.h = L.h + comp.h`
        - `.subtract`: `L.h = L.h - comp.h`
        - `.mergeHigh`: `L.h = max(L.h, comp.h)`
        - `.mergeLow`: `L.h = min(L.h, comp.h)`
  - Combine `L` onto `C` using `level.combineMode` with the exact same rule!
- If `zPlacement.zeroPlane == true`: every unmasked cell (`C.mask == 0`) gets `C.h = 0, C.mask = 1`.

#### Conversion to Material-Frame `ReliefHeightmap` (Single Z-Placement Helper)
Let `hMax = max(C.h over masked cells)`, `hMin = min(C.h over masked cells)`, `naturalSpan = max(hMax - hMin, 0)`:
- `span = zPlacement.targetThickness ?? naturalSpan`
- `scaleZ = naturalSpan > 1e-9 ? span / naturalSpan : 1`
- For every masked cell: `depth = zPlacement.gapAboveModel + (hMax - C.h) * scaleZ`
- For unmasked cells: `depth = zPlacement.gapAboveModel + span` (the model's base plane, identical to `PlacedModel.depth`!).
- Clamp/warn in `PreflightChecks` and `Relief3DOperation` if `maxDepth > job.thickness + 1e-9`.

#### Baking (`ReliefBaker.swift`)
- **Bake Component:** Evaluates a single component (with all its modifiers applied) into a tight-bounded `BakedRelief` (quantizing `[minH, maxH]` to `UInt16`, encoding lossless RGBA PNG via `RasterCodec`), replacing the component's `source` with `.baked(...)` and resetting modifiers to identity — single undo step!
- **Bake Visible / Bake Level:** Composites all visible components (or one level) into a single `.baked` component.

---

## 4. CAM Integration, STL Export & MCP Support (`CAMCore`, `LoftLineKit`, `LoftLineMCP`)

### 4.1 `Relief3DOperation` & `ReliefProjection`
- Add `public var target: ReliefTarget?` to `Relief3DParameters` (default `nil` = legacy `modelID` + `additionalModelIDs`):
  ```swift
  public enum ReliefTarget: Codable, Hashable, Sendable {
      case compositeRelief            // machines Document.effectiveReliefModel
      case model(UUID)                // legacy single/multi PlacedModel
  }
  ```
- When `target == .compositeRelief` (or when `modelID` matches a `.mesh` component inside `reliefModel`):
  - `Relief3DOperation` calls `ReliefCompositor.heightmap(for: reliefModel, document: context.document, over: area, cellSize: cellSize)` and feeds the resulting `ReliefHeightmap` directly into `ReliefRoughing`, `ReliefRest`, `ReliefFinishing`, and `ReliefTwoSided`!
  - **Two-sided composite relief:** Top side machines down to `splitDepth`; bottom side mirrors the composite heightmap across `split.flip` and machines up to `splitDepth - web` (using the exact same `ReliefTwoSided` clamp & mirror helpers!).
- `ReliefProjection` also accepts projecting 2D toolpaths onto the composite relief (via `OperationSetup.projectOntoCompositeRelief: Bool?` or sentinel model target), dropping V-carve/profile/pocket toolpaths directly onto any sculpted sign or curved banner!
- `OperationFactory` defaults new `Relief3DOperation`s to `.compositeRelief` when `document.effectiveReliefModel != nil`.

### 4.2 Binary STL Export (`Sources/CADCore/IO/STLExporter.swift`)
- `STLExporter.binarySTL(from: Mesh3D) -> Data` (standard 80-byte header + UInt32 triangle count + 50-byte per-triangle records with outward unit normal + 3 Float32 vertices).
- `ReliefCompositor.exportMesh(for:document:cellSize:) -> Mesh3D` builds a watertight triangulated mesh (top relief surface + side walls + flat bottom) from the composite `ReliefGrid`, letting users export their sculpted relief as a clean `.stl` (File ▸ Export ▸ 3D Model (STL)…).

### 4.3 MCP & CLI Support (`LoftLineMCP`, `LoftLineKit`)
- `loftline-cli` and `loftline-core` automatically calculate & post v4 `.loftline` files with `reliefModel` via `CAMCore` (zero extra flags needed).
- Add MCP tools in `LoftLineMCP` (registered in `AssistantTools` and `LinkToolKind`):
  - `relief_summary` (read-only): lists levels, components, combine modes, bounds, and composite thickness.
  - `create_relief_shape` (edit): creates a `ShapeRelief` component from shape IDs + profile + height + combine mode.
  - `create_two_rail_sweep` (edit): creates a `TwoRailSweepRelief` component from rail & cross-section IDs.
  - `update_relief_component` (edit): modifies visibility, combine mode, height, base height, tilt, fade, smooth, or zPlacement.
  - `bake_relief` (edit): bakes a component or visible composite into `.baked`.

---

## 5. Native Mac UI (`LoftLineApp`)

### 5.1 Sidebar: `Modeling` Tab (`Sources/LoftLineApp/Panels/ModelingSidebarView.swift`)
- Extend `SidebarView` from two tabs (`Design | Toolpaths`) to three compact tabs: **`Design | Modeling | Toolpaths`**.
- The **Modeling** tab shows:
  - **Quick-create toolbar:** Create Shape, Two-Rail Sweep, Extrude, Import Depth Map, Import 3D Model, Add Level, Bake Visible, Export STL.
  - **Component Tree:** Collapsible `ReliefLevel` groups with `ReliefComponent` rows showing:
    - Eye visibility toggle
    - Combine mode icon badge (`+` Add, `−` Subtract, `⊓` Merge High, `⊔` Merge Low)
    - Source icon (dome, sweep, extrude, photo/depth-map, cube/STL, baked grid) + name
    - Context menu: Rename, Duplicate, Combine Mode submenu, Move Up/Down, Bake Component, Delete (every action is one undoable `document.perform(...)` step).
  - **Z Placement & Resolution summary** footer (Material Thickness vs Composite Height, Gap Above Model, Zero Plane toggle, Modeling Resolution picker).

### 5.2 Inspector (`Sources/LoftLineApp/Panels/ReliefComponentInspector.swift`)
- Selecting a component in the Modeling sidebar opens `ReliefComponentInspector` in the right inspector column:
  - Combine Mode segmented picker, Visibility toggle
  - Source-specific parameters (e.g., Profile + Angle + Height Limit for `ShapeRelief`; Scale with Width / Fill Center for `TwoRailSweepRelief`; Invert + Z Height for `DepthMapRelief`)
  - Modifiers: Shape Height, Base Height, Tilt (toggle + angle + anchor/dir), Fade (toggle + percent + anchor/dir), Smooth slider (0–100%), Transform (Offset X/Y, Scale X/Y, Rotation, Mirror X/Y)
  - Live drag feedback: sliders update the cached composite preview interactively at ~2–5 ms/frame and coalesce into a single undo step on release!

### 5.3 Creation Sheets (`Sources/LoftLineApp/Panels/ReliefCreationSheets.swift`)
- **Create Shape Sheet:** Uses current closed vector selection (with validation message if none selected), lets user pick Curved / Angular / Flat, Angle slider, Height Limit, Base Height, Combine Mode, and live-previews directly in the 3D view before pressing Apply/Create.
- **Two-Rail Sweep Sheet:** Pick Rail A, Rail B, and 1+ Cross-Sections (pre-populated from selection in click/order), toggles for Scale Height with Width / Sweep Between Spans / Fill Center, live 3D preview.
- **Extrude Relief Sheet:** Pick Drive Rail + Cross-Section, Miter Corners toggle, Width override, live 3D preview.
- **Import Depth Map Sheet:** Opens image picker (`RasterCodec.fileExtensions`), shows grayscale preview + pixel dimensions (noting 8-bit vs 16-bit), Invert toggle, Z Height, XY size/placement, Combine Mode.

### 5.4 Unified 3D View (`Preview3DHost.swift`, `SimulationPreviewView.swift`, `StockScene.swift`)
- Add a clean segmented switcher at the top of the 3D pane when a document has a 3D relief: **`3D Model | Toolpath Preview`** (defaults to `3D Model` when no toolpaths are calculated or while on the Modeling tab; `Toolpath Preview` shows the existing material-removal simulator).
- In **`3D Model`** mode:
  - `ReliefPreviewModel` (off-main-thread actor using `ReliefCompositor` + `ReliefEvaluationCache`) renders the composite `ReliefGrid` directly into `HeightfieldMesh` (reusing our parallel mesher and `StockScene`'s cached index buffer + material appearance!).
  - Supports the existing camera orbit/views/orthographic, Material Appearance picker, Measure tool, Vectors overlay, and PNG screenshot export — and is architecturally ready for Spec 2's Sculpt tool right in the same toolbar!

### 5.5 2D Canvas Relief Underlay (`CanvasDrawing.swift`, `LoftLineDocument.swift`)
- Add a `showReliefUnderlay: Bool` toggle (View menu ▸ Show 3D Relief in 2D, default `true` when `reliefModel != nil`).
- Renders a subtle shaded grayscale `CGImage` of the composite `ReliefGrid` behind the 2D vectors (matching `PlacedImage`'s drawing layer in `CanvasDrawing.swift`) so users can place V-carved text, cutouts, and boundaries accurately over sculpted features!

---

## 6. Error Handling & Edge Cases

- **Deleted or open vectors:** If a `ShapeRelief` references a deleted shape ID or an open vector, `ShapeReliefGenerator` skips missing/open curves gracefully and attaches a non-fatal diagnostic badge in the Modeling inspector (`"1 referenced vector is missing or open"`) instead of crashing or blanking other components.
- **Self-intersecting or degenerate rails:** `TwoRailSweepGenerator` and `ExtrudeReliefGenerator` reject zero-length rails with a clear validation message in the creation sheet and skip gracefully during compositing; sharp self-intersections resolve cleanly via max-height triangle rasterization.
- **Depth deeper than material thickness:** Flagged in `PreflightChecks.modelsDeeperThanStock`, in the Modeling footer (warning badge), and in `Relief3DOperation` metadata — never silently clipped in the design model, while `GCodeValidator` enforces machine safety on export.
- **Unit conversion (`inch ↔ mm`):** Switching document units rescales all relief heights, offsets, bounds, tilt/fade points, and Z placement consistently without distorting aspect ratio or angles.
- **Malformed `.loftline` files:** Strict dimension caps on `BakedRelief` and `DepthMapRelief`, non-finite float rejection, and duplicate-ID checks in `ProjectPost`.
- **Golden G-code preservation:** Zero changes to existing 2D or legacy 3D toolpath output; `scripts/check-samples.sh` must remain byte-for-byte green across all 48 programs.

---

## 7. Verification & Testing Strategy

1. **`CADCoreTests`:**
   - `ReliefModel` JSON round-trip, `formatVersion = 4` encoding, `v1/v2/v3 → v4` migration, `BakedRelief` lossless 16-bit RGBA-PNG encode/decode round-trip (verifying `< 1/65535` precision + exact mask preservation + crafted dimension rejection), `STLExporter` binary round-trip with `STLImporter`, `RasterCodec.grayscale16` 8-bit and 16-bit PNG tests.
2. **`CAMCoreTests`:**
   - `ShapeReliefGenerator`: analytical checks on circular disc (exact circular-arc height & slope at every radius, pyramid slope, flat slab, holes/donuts via even-odd fill, height limit & scale-exact).
   - `TwoRailSweepGenerator` & `ExtrudeReliefGenerator`: parallel rails with semicircular cross-section match exact cylinder height; tapering rails scale height proportionally when enabled; closed rectangular drive rail with mitered corners produces clean symmetric frame.
   - `DepthMapReliefGenerator`: gradient PNG produces linear ramp; invert flips it; transparent pixels stay unmasked.
   - `ReliefCompositor`: all 4 combine modes (`add`, `subtract`, `mergeHigh`, `mergeLow`) including unmasked transparency rules, level grouping, tilt angle slope check, fade attenuation check, masked Gaussian smooth preserves boundary sharpness, `zeroPlane` behavior, cache invalidation on single-component edit.
   - `Relief3DOperation` & `ReliefProjection`: roughing + finishing + rest + two-sided + 3D projection targeting `.compositeRelief` pass `GCodeValidator` and gouge checks (`< 0.004"`).
   - Performance ratchet: 1M-cell composite of 4 components (shape + sweep + depth map + mesh) evaluates in `< 150 ms` cold and `< 15 ms` on single-component slider tweak in release mode.
3. **`LoftLineKitTests` & `LoftLineMCPTests`:**
   - `UnitScaling` inch↔mm round-trip of full `ReliefModel`, `ProjectPost` duplicate-ID rejection on levels/components, `PreflightChecks` deeper-than-stock warning, MCP tool round-trips (`create_relief_shape`, `update_relief_component`, `bake_relief`, `relief_summary`).
4. **`LoftLineAppTests` & UI Harness:**
   - `ModelingSidebarView` + `ReliefComponentInspector` + `ReliefPreviewModel` smoke/render tests, undo/redo of create/modify/bake/delete, and a `harness/scenarios/relief-modeling.json` screenshot & `.ax.txt` verification in light & dark mode.

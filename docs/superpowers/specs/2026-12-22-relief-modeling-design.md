# Aspire-Style 3D Relief Modeling (Spec 1: Core, Parametric Generators, Component Tree & Mac UI)

**Date:** 2026-12-22 (Revision 2 — addresses Phase 0 debate findings)
**Branch:** `feat/relief-modeling`
**Status:** Revision 2 for spec debate re-verification

## 1. Purpose, Scope & Non-Goals

### Goal
Bring Vectric Aspire–class 2.5D/3D relief modeling natively into LoftLine so a router user can create, combine, shape, preview, export, and machine 3D reliefs directly inside `.loftline` documents without leaving for external modeling tools.

### In Scope (Spec 1)
1. **Unified 3D Component Tree (`CADCore`):** Non-destructive parametric `ReliefComponent`s grouped in `ReliefLevel`s on `Document`, unifying newly created shapes, two-rail sweeps, extrusions, 16-bit depth maps, imported 3D meshes (`MeshRelief`), and baked heightfields (`BakedRelief`).
2. **Parametric Relief Generators & Compositor (`CAMCore`):** Pure-Swift, bit-identical cross-platform, parallel heightfield synthesis (`Create Shape`, `Two-Rail Sweep`, `Extrude`, `Depth-Map`, `Mesh`, `Baked`), non-destructive modifiers (`transform`, `shapeHeight`, `baseHeight`, `tilt`, `fade`, `smooth`), bounded per-component caching, and bottom-up level/component compositing (`add`, `subtract`, `mergeHigh`, `mergeLow`, `zeroPlane`).
3. **Zero-Duplication CAM, Export, Shared Commands & MCP Integration (`CAMCore`, `LoftLineKit`, `LoftLineMCP`):** Single `LoftLineKit/ReliefCommands` layer; explicit composite targeting in `Relief3DOperation` & `ReliefProjection`; conservative cell-box pooling into `ReliefHeightmap` (preserving the no-gouge invariant); millimeter binary STL export (`STLExporter`); `PreflightChecks`; `UnitScaling`; and MCP assistant tools + `describe_project`/`DesignPreview` integration.
4. **Native Mac Modeling UI (`LoftLineApp`):** Modeling sidebar tab (Component Tree), live component/model inspector with transient `liveReliefEdit` coalescing, creation sheets (`Create Shape`, `Two-Rail Sweep`, `Extrude`, `Import Depth Map`), unified 3D view (`3D Model | Toolpath Preview` mode using a Z-up mask-aware `HeightfieldMesh` overload), and optional 2D grayscale relief underlay on the design canvas.

### Explicitly Out of Scope (Deferred)
- **Interactive 3D sculpting brushes** (Smooth, Raise, Lower, Smudge) — **Spec 2**, building directly on Spec 1's CoW `BakedRelief`, Z-up mask-aware `HeightfieldMesh.update(from: ReliefGrid, dirty:)`, and `liveReliefEdit` transient preview seam.
- **Two-sided composite relief modeling** — Spec 1 composite reliefs (`.compositeRelief`) are **single-sided (top-side) only** (see §4.1); legacy/imported 3D meshes retain full two-sided machining via `ReliefTwoSided.flipped`, and per-side modeling levels (`ReliefLevel.side`) are deferred to a future spec.
- **Cross-platform Tauri `desktop/` UI** — Spec 1 puts all model, compositing, and command logic in `CADCore`/`CAMCore`/`LoftLineKit` so `loftline-cli`, `loftline-core`, and `loftline-mcp` fully read, edit, calculate, and post relief-modeled documents; Tauri UI panels follow separately.
- **Parametric B-Rep solid modeling** (NURBS fillets, constraint-solved 3D sketches, multi-body assemblies, 5-axis toolpaths).

---

## 2. Data Model, Validation & File Format (`CADCore`)

### 2.1 Multi-Sheet Scoping & `Document` Fields

`Document` gains one optional field: `public var reliefModel: ReliefModel? = nil` (omitted from JSON when `nil` so pure 2D documents stay unchanged).

**Primary-sheet scoping:** On multi-sheet jobs (`Sources/CADCore/Model/MaterialSheet.swift`), `Document.reliefModel` is always scoped to `MaterialSheet.primaryID`:
- Compositing, preview, and CAM resolve the modeling bounds and `JobSetup` from the primary sheet (`document.job(ofSheet: MaterialSheet.primaryID)`) and look up referenced vector `shapeIDs` in the primary sheet's shape set, never silently dropping shapes or rescaling when another sheet is active during `switchToSheet` or `NestSheets.activeDocument`.

### 2.2 Core Types (`Sources/CADCore/Model/ReliefModel.swift`)

```swift
public enum ReliefCombineMode: String, Codable, Hashable, CaseIterable, Sendable {
    case add        // base + component (emboss onto underlying surface)
    case subtract   // base - component (carve recess into underlying surface)
    case mergeHigh  // max(base, component) (blend keeping higher surface)
    case mergeLow   // min(base, component) (blend keeping lower surface)
}

public enum ReliefModelingResolution: String, Codable, Hashable, CaseIterable, Sendable {
    case standard   // ~1,000,000 target cells across primary job bounds
    case high       // ~2,000,000 target cells
    case veryHigh   // ~4,000,000 target cells

    public var targetCells: Int {
        switch self {
        case .standard: return 1_000_000
        case .high: return 2_000_000
        case .veryHigh: return 4_000_000
        }
    }
}

public struct ReliefZPlacement: Codable, Hashable, Sendable {
    /// Gap between the material top and the highest point (refMax) of the composite relief (>= 0).
    public var gapAboveModel: Double = 0
    /// Optional explicit total thickness (> 0) for the composite relief span; nil uses natural span.
    public var targetThickness: Double? = nil
    /// When true, adds a zero-height plane (z = 0) across the full primary job bounds before Z mapping.
    public var zeroPlane: Bool = false
}

public struct ReliefModel: Codable, Hashable, Sendable {
    public var levels: [ReliefLevel]
    public var resolution: ReliefModelingResolution = .standard
    public var zPlacement: ReliefZPlacement = ReliefZPlacement()
}

public struct ReliefLevel: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var isVisible: Bool = true
    public var combineMode: ReliefCombineMode = .add
    public var components: [ReliefComponent] = []
}
```

*(Note: `ReliefModel` intentionally omits `reliefSplit` — two-sided splits belong strictly to `PlacedModel.reliefSplit` until per-side modeling levels are introduced, eliminating duplicate split ownership.)*

### 2.3 `ReliefComponent`, `RasterBlob`, `ReliefSource` & Non-Destructive Modifiers

```swift
/// Copy-on-write binary PNG payload tagged with an immutable content UUID so Equatable, Hashable,
/// Undo diffing, and ReliefEvaluationCache keying are O(1) instead of hashing multi-MB Data blobs.
public struct RasterBlob: Codable, Hashable, Sendable {
    private final class Storage: @unchecked Sendable {
        let data: Data
        let contentID: UUID
        init(data: Data, contentID: UUID) { self.data = data; self.contentID = contentID }
    }
    private var storage: Storage
    public var data: Data { storage.data }
    public var contentID: UUID { storage.contentID }
    public init(data: Data, contentID: UUID = UUID()) { self.storage = Storage(data: data, contentID: contentID) }
    // Codable encodes/decodes raw `data` (standard base64 JSON Data); deterministic contentID on decode via SHA/content digest or per-decode UUID with content-byte fallback only when IDs differ across distinct decodes.
    public static func == (lhs: RasterBlob, rhs: RasterBlob) -> Bool {
        lhs.storage === rhs.storage || lhs.contentID == rhs.contentID || lhs.data == rhs.data
    }
    public func hash(into hasher: inout Hasher) { hasher.combine(contentID) }
}
```
*(To guarantee `Equatable`/`Hashable` consistency: `contentID` is derived deterministically from a fast 128-bit content hash (e.g. SHA-256 truncated to 16 bytes) of `data` at `init(data:)` and `init(from:)`, so two `RasterBlob`s with identical bytes ALWAYS have identical `contentID`, making `lhs.contentID == rhs.contentID` both O(1) and mathematically equivalent to byte equality!)*

```swift
public struct ReliefComponent: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var isVisible: Bool = true
    public var combineMode: ReliefCombineMode = .add
    public var source: ReliefSource

    /// 2D affine transform applied ONLY to non-vector sources (`.depthMap`, `.mesh`, `.baked`),
    /// pivoted explicitly around the source's local bounding-box centre.
    /// Vector-driven sources (`.shape`, `.twoRailSweep`, `.extrude`) move with their 2D vectors
    /// and must keep identity transform so the 2D relief underlay stays aligned with the vectors.
    public var transform: ReliefTransform = ReliefTransform()
    /// Overrides the natural height span of the evaluated source when non-nil (> 0).
    /// Ignored when natural span <= 1e-9 (e.g. `.flat`, whose thickness is set via `baseHeight`).
    public var shapeHeight: Double? = nil
    /// Uniform vertical pedestal added under all masked cells of this component (default 0).
    public var baseHeight: Double = 0
    public var tilt: ReliefTilt? = nil
    public var fade: ReliefFade? = nil
    /// Separable Gaussian smooth strength in 0...1 (0 = off). Maps to physical sigma = smoothStrength * maxSmoothRadius.
    public var smoothStrength: Double = 0
}

public struct ReliefTransform: Codable, Hashable, Sendable {
    public var offset: Vec2 = .zero
    public var scaleX: Double = 1
    public var scaleY: Double = 1
    public var rotationDegrees: Double = 0
    public var mirrorX: Bool = false
    public var mirrorY: Bool = false
    public var isIdentity: Bool { ... }
}

/// Tilt stored in component-local normalized coordinates (0...1 across the component's local bbox)
/// so translating, scaling, or rotating a component carries its tilt cleanly without drifting.
public struct ReliefTilt: Codable, Hashable, Sendable {
    /// Local normalized anchor (0...1, 0...1) where tilt offset is 0.
    public var localAnchor: Vec2
    /// Local normalized direction point (0...1, 0...1) toward which positive tilt climbs.
    public var localDirectionPoint: Vec2
    /// Tilt angle in degrees, clamped/validated to -45...45.
    public var angleDegrees: Double
}

/// Fade stored in component-local normalized coordinates (0...1 across the component's local bbox).
public struct ReliefFade: Codable, Hashable, Sendable {
    /// Local normalized anchor (100% height).
    public var localAnchor: Vec2
    /// Local normalized end point (height attenuated by `percent`).
    public var localDirectionPoint: Vec2
    /// Percentage reduction at localDirectionPoint (0...100).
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
    case mesh(MeshRelief)
    case baked(BakedRelief)
}

public struct ShapeRelief: Codable, Hashable, Sendable {
    public enum Profile: Codable, Hashable, Sendable {
        /// Circular-arc dome rising at `angleDegrees` (1...89.5) from boundary.
        case curved(angleDegrees: Double)
        /// Constant-slope pyramid/prism rising at `angleDegrees` (1...89.5) from boundary.
        case angular(angleDegrees: Double)
        /// Flat uniform slab (natural profile height = 0; vertical thickness comes from `baseHeight`).
        case flat
    }
    public enum HeightLimit: Codable, Hashable, Sendable {
        case none               // natural height determined by angle and vector width
        case limit(Double)      // plateau cap at max height (> 0)
        case scaleExact(Double) // scale profile uniformly to reach exact peak height (> 0)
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
    /// Maps corresponding polyline spans between rails instead of pure arc-length.
    public var sweepBetweenSpans: Bool = false
    /// Reverses rail B's traversal direction (prevents bowtie twists when offsetting closed loops flips winding).
    public var reverseRailB: Bool = false
    /// Aligns closed rail B's start point to the point nearest rail A's start point.
    public var alignClosedRails: Bool = true
    /// Fills the interior of closed nested rails with the inner cross-section endpoint height.
    public var fillCenter: Bool = false
}

public struct ExtrudeRelief: Codable, Hashable, Sendable {
    public var driveRailID: UUID
    public var crossSectionID: UUID
    /// Optional width override (> 0) replacing the cross-section's natural XY width.
    public var stretchToWidth: Double? = nil
    /// Miters sharp corners along the drive rail (bisector plane, clamped to 3x half-width) vs rounded corners.
    public var miterCorners: Bool = true
    /// Flips cross-section left-to-right across the drive rail normal (for asymmetric mouldings).
    public var reverseCrossSection: Bool = false
}

public struct DepthMapRelief: Codable, Hashable, Sendable {
    /// Canonical lossless RG8+A8 PNG (columns = pixelWidth, rows = pixelHeight):
    /// R = UInt8(q >> 8), G = UInt8(q & 0xFF), B = 0, A = 255 (valid) or 0 (transparent; RGB = 0),
    /// transcoded ONCE at import time with un-color-managed 16-bit luminance so macOS, Linux, and
    /// Windows decode bit-identical 16-bit heights with zero gamma or color-profile drift.
    public var png: RasterBlob
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// Material-frame placement rectangle.
    public var rect: Rect2
    /// When true, 0 maps to zHeight and 65535 maps to 0 (default false: white = high).
    public var invert: Bool = false
    /// Physical Z span represented by [0, 1] pixel range in document units (>= 0).
    public var zHeight: Double
}

/// Raw imported 3D mesh inside the Component Tree (single XY/Z authority on ReliefComponent + ReliefModel).
public struct MeshRelief: Codable, Hashable, Sendable {
    public var mesh: Mesh3D
    /// Natural mesh footprint in material units prior to ReliefComponent.transform (computed/cached on init).
    public var baseRect: Rect2
    /// Original two-sided split settings if promoted from a legacy two-sided PlacedModel (used only when
    /// targeted individually by a legacy modelID operation).
    public var legacySplit: ReliefSplit? = nil
}

public struct BakedRelief: Codable, Hashable, Sendable {
    public var bounds: Rect2
    public var columns: Int
    public var rows: Int
    /// Physical height range mapped onto quantized UInt16 [0, 65535].
    public var minHeight: Double
    public var maxHeight: Double
    /// Canonical lossless RG8+A8 PNG (columns x rows):
    /// R = UInt8(q >> 8), G = UInt8(q & 0xFF), B = 0, A = 255 (valid) or 0 (unmasked; RGB = 0).
    /// Because A is strictly 0 (with RGB = 0) or 255, straight and premultiplied RGBA8 are bit-for-bit
    /// identical on macOS (`CGContext` `premultipliedLast`) and off-Mac (`CStb`), with zero new dependencies.
    public var png: RasterBlob
}
```

### 2.4 Canonical Cross-Platform PNG Codec & IHDR Bomb Guard (`RasterCodec.swift`, `CStb`)

`RasterCodec.png(width:height:samples:components:)` currently treats `components == 4` as **CMYK** on both platforms (`RasterCodec.swift:30-31, 73-77`). We do NOT overload that method. Instead, add three explicit APIs to `RasterCodec` on both macOS and off-Mac:
1. **`RasterCodec.pngHeaderDimensions(of data: Data) -> (width: Int, height: Int)?`**:
   - Pure Swift parser inspecting ONLY the first 24 bytes (8-byte PNG signature + big-endian length `13` + `"IHDR"` + UInt32 `width` + UInt32 `height`). Runs in `O(1)` with **zero allocation** BEFORE any pixel decoder (`ImageIO` or `CStb`) is ever invoked, stopping PNG bombs on both import and project decode.
2. **`RasterCodec.encodeRGBA8PNG(width: Int, height: Int, rgba: [UInt8]) -> Data?`** and **`RasterCodec.decodeRGBA8PNG(from data: Data, maxPixels: Int) -> (width: Int, height: Int, rgba: [UInt8])?`**:
   - `decodeRGBA8PNG` calls `pngHeaderDimensions(of:)` first, checks `width > 0`, `height > 0`, `width.multipliedReportingOverflow(by: height)` not overflowing and `<= maxPixels`, then decodes:
     - macOS: `CGImageSource` → `CGContext` (`CGColorSpaceCreateDeviceRGB()`, `CGImageAlphaInfo.premultipliedLast`, raw bytes). For our `A ∈ {0, 255}` (RGB=0 when A=0) canonical format, `premultipliedLast` is bit-for-bit identical to straight RGBA8.
     - Off-Mac: `PortableImage(data:)` (`CStb`) and `PortableImage(width:height:rgba:).png`.
3. **`RasterCodec.importDepthMap16(from data: Data, maxPixels: Int) -> (width: Int, height: Int, rgba16PNG: Data)?`**:
   - Validates dimensions first (IHDR check for PNG; `ImageIO` properties on macOS; `stbi_info_from_memory` in `CStb` off-Mac — rejecting images exceeding `maxPixels` BEFORE decoding pixels!).
   - macOS: reads raw un-color-managed 16-bit (or 8-bit expanded `v * 257`) pixel samples directly from `CGImage.dataProvider?.data` (avoiding `CGContext` sRGB/Gray-2.2 gamma conversion!) and computes exact arithmetic Rec. 709 luminance (`0.2126*R + 0.7152*G + 0.0722*B`).
   - Off-Mac: adds a 10-line `cstb_image_info` (`stbi_info_from_memory`) + `cstb_image_load_16` (`stbi_load_16_from_memory`, already in `Vendor/stb/stb_image.h`) wrapper in `Sources/CStb/stb.c` using the exact same arithmetic Rec. 709 formula.
   - Packs `(hi = q >> 8, lo = q & 0xFF, 0, alpha >= 32768 ? 255 : 0)` into a canonical lossless RGBA8 PNG via `encodeRGBA8PNG`. Result: **bit-identical 16-bit depth maps across macOS, Linux, and Windows** regardless of whether the user imported PNG, JPEG, TIFF, WebP, or HEIC!

### 2.5 Single Throwing `validate()`, Crafted-File Limits & Overflow Safety

Add `public func validate() throws` on `ReliefModel`, `ReliefLevel`, `ReliefComponent`, `BakedRelief`, and `DepthMapRelief`. Called in **four places** (never bypassable): `init(from:)` on decode, every `ReliefCommands` mutation (UI & MCP), preflight validation, and immediately before `ReliefCompositor` evaluation.

Hard invariants enforced by `validate()`:
- **Collection caps:** `levels.count <= 64`, total `components <= 256`, `crossSections.count <= 32` per sweep, total decoded raster pixels across all `BakedRelief` + `DepthMapRelief` components `<= 64_000_000` (256 MB uncompressed Float32 ceiling).
- **Overflow-safe pixel caps:** All `width * height` checks use `multipliedReportingOverflow(by:)`:
  - `BakedRelief`: `columns > 0`, `rows > 0`, `columns <= 16_384`, `rows <= 16_384`, `columns * rows <= 8_000_000`, `pngHeaderDimensions(of: png.data) == (columns, rows)`, finite `bounds` (`width > 0, height > 0`), finite `minHeight <= maxHeight`.
  - `DepthMapRelief`: `pixelWidth > 0`, `pixelHeight > 0`, `pixelWidth <= 16_384`, `pixelHeight <= 16_384`, `pixelWidth * pixelHeight <= 16_000_000`, `pngHeaderDimensions(of: png.data) == (pixelWidth, pixelHeight)`, finite `rect` (`width > 0, height > 0`), finite `zHeight >= 0`.
- **Finite magnitude bounds (preventing `Int(floor(...))` traps and `NaN` propagation):**
  - All lengths, coordinates, offsets, heights, bounds must be finite with `abs(x) <= 1e6`.
  - `zPlacement.gapAboveModel >= 0`; `zPlacement.targetThickness` (if non-nil) `> 0`.
  - `shapeHeight` (if non-nil) `> 0`; `smoothStrength ∈ [0, 1]`.
  - `ShapeRelief.Profile`: `.curved(angle)` and `.angular(angle)` require `angle ∈ [1.0, 89.5]`; `HeightLimit.limit(h)` and `.scaleExact(h)` require `h > 0`.
  - `ReliefTransform`: `abs(scaleX) >= 1e-4 && abs(scaleX) <= 1e4`, `abs(scaleY) >= 1e-4 && abs(scaleY) <= 1e4`, finite `rotationDegrees`.
  - `ReliefTilt`: `angleDegrees ∈ [-45, 45]`, `localAnchor`/`localDirectionPoint` finite in `[-10, 10]`, `dist(anchor, dir) > 1e-6`.
  - `ReliefFade`: `percent ∈ [0, 100]`, `dist(anchor, dir) > 1e-6`.
  - `TwoRailSweepRelief.CrossSectionStation.position` (if non-nil) `∈ [0, 1]`; `ExtrudeRelief.stretchToWidth` (if non-nil) `> 0`.

### 2.6 File Format Version 4 & Legacy `Document.models` Coexistence / Promotion

- **Format Version Bump (`3 → 4`):**
  - Bump `LoftLineFile.currentVersion = 4` and `LoftLineProject.currentFormatVersion = 4`.
  - Register `3: { _ in }` in `LoftLineFile.migrations` (v1/v2/v3 files migrate cleanly without modifying legacy `Document.models` or `ReliefUpgrade.swift:72`; a v3 app refuses v4 files cleanly).
  - Bump `ToolpathTemplate.currentFormatVersion` from `2 → 3` (adding `2: { _ in }` migration) so v2 apps refuse templates containing `.compositeRelief` targets or composite projection rather than silently dropping them.
  - Regenerate `samples/*.loftline` and harness projects per `AGENTS.md` and update `LoftLineProjectFormatTests` + `IOLoftLineFileTests`.
- **Single Clear Ownership Rule for Legacy `Document.models` (no dual-state):**
  - **On decode (`LoftLineProject.decode` / `DocumentFile.decode`):** Legacy `Document.models` stay untouched in `document.models`. No implicit mutation happens on decode.
  - **A file carrying BOTH `document.models` (non-empty) and `document.reliefModel` (non-nil):** Valid only if their IDs are strictly disjoint (`ProjectPost.rejectDuplicateIDs(in:)` checks ONE combined ID set across `document.models`, `reliefModel.levels`, and `reliefModel.components`).
  - **Explicit promotion (`ReliefCommands.promoteLegacyModels(in:)`):** Called once on the first Modeling mutation (or when the user clicks "Edit in Modeling" on a legacy model). Converts every `m` in `document.models` into a `.mesh(MeshRelief(mesh: m.mesh, baseRect: naturalBounds, legacySplit: m.reliefSplit))` component in `"Level 1"` **preserving exact physical XY and Z**:
    - Let `D = document.models.map(\.depth).max()!` and `T = document.models.map(\.zTop).min()!`.
    - Set `zPlacement.gapAboveModel = T`, `zPlacement.targetThickness = nil`, `zPlacement.zeroPlane = false`.
    - For each legacy model `m`:
      - `id = m.id`, `name = m.name`, `combineMode = .mergeHigh` (exact shallowest-wins union matching `ReliefHeightmap.rasterize([PlacedModel])`!)
      - `shapeHeight = max(m.depth - m.zTop, 0)` (exact Z span of `m`)
      - `baseHeight = D - m.depth` (lifts `m` so its top sits at `D - m.zTop`, hence `depth = T + (D - T) - (D - m.zTop) = m.zTop` and bottom at `m.depth` — **mathematically identical heightmap before and after promotion!**)
      - `transform`: maps `Mesh3D` natural XY center to `m.footprint.center` with `scaleX = m.scale, scaleY = m.scale`.
    - Clears `document.models = []`.
  - **Unified `Document` 3D Facade:** Every existing `document.models` caller (`LoftLineDocument.applyPlacement`, `ImportService.importMesh`, `OperationFactory`, `OperationEditor`, `RestDependency+Document`, `TemplateService`, `ToolpathTemplate`, `SidebarView`, `CanvasDrawing`, `PreflightChecks`) uses `Document`'s unified facade (`has3DContent`, `placedModel(id:)` synthesizing a `PlacedModel` view for legacy/single-mesh ops, `all3DModelSummaries`) so clearing `document.models` after promotion breaks **zero** call sites!
- **Unit Scaling (`Sources/LoftLineKit/UnitScaling.swift`):**
  - `Document.converted(to:)` scales `reliefModel` by factor `f`: `zPlacement.gapAboveModel`, `zPlacement.targetThickness`, `ShapeRelief.heightLimit`, `ExtrudeRelief.stretchToWidth`, `DepthMapRelief.rect` & `zHeight`, `BakedRelief.bounds` & `minHeight`/`maxHeight`, `MeshRelief.mesh` vertices & `baseRect` & `legacySplit`, `transform.offset`, `shapeHeight`, `baseHeight`. Angles (`angleDegrees`, `rotationDegrees`), `fade.percent`, `smoothStrength`, and component-local `localAnchor`/`localDirectionPoint` are dimensionless and stay invariant!

---

## 3. Heightfield Engine, Generators & Compositor (`CAMCore`)

### 3.1 `ReliefGrid` & Safe Grid Allocation (`Sources/CAMCore/ReliefModeling/ReliefGrid.swift`)

Internal evaluation grid in **height-up** coordinates (positive = taller above `z = 0`):
- `origin: Vec2`, `cellSize: Double`, `columns: Int`, `rows: Int`
- `heights: [Float]` (`columns * rows`, row-major)
- `mask: [UInt8]` (`columns * rows`, `1` = masked/valid, `0` = transparent/unmasked)
- **Safe `ReliefGridSpec.canonical(for job: JobSetup, resolution: ReliefModelingResolution)`:**
  - Computes `cellSize` from `job.width`, `job.height`, and `resolution.targetCells`, then enforces hard axis and product caps (`columns <= 16_384`, `rows <= 16_384`, `columns * rows <= 8_000_000` via `multipliedReportingOverflow`) by coarsening `cellSize` if extreme aspect ratios (e.g., `1e6 × 1e-3`) would otherwise overflow either dimension!
- **Shared Triangle Rasterizer (`Sources/CAMCore/Ops3D/TriangleRasterizer.swift`):**
  - Extract the zero-allocation exact triangle-box rasterizer (`PreparedTriangle` + Liang–Barsky clip) from `ReliefHeightmap.swift` into an internal reusable `TriangleRasterizer` supporting both:
    - depth-min mode (for `ReliefHeightmap.rasterize`)
    - height-max + mask mode (for `MeshReliefGenerator`, `TwoRailSweepGenerator`, and `ExtrudeReliefGenerator`, writing directly into a `ReliefGrid` strip-by-strip!).

### 3.2 Parametric Generators (`Sources/CAMCore/ReliefModeling/Generators/`)

Every generator is a pure `Sendable` function accepting `(source, document, gridSpec, strictForCAM: Bool) throws -> ReliefGrid`:
- When `strictForCAM == true`: ANY missing/deleted/open/degenerate/undecodable input throws `CAMError.invalidParameter(...)` (**fail-closed machine safety**).
- When `strictForCAM == false` (interactive preview): invalid inputs return an empty grid plus a structured `ReliefDiagnostic` badge for the Modeling inspector.

1. **Create Shape (`ShapeReliefGenerator.swift`):**
   - Resolve `shapeIDs` from primary-sheet shapes; require closed loops (in `strictForCAM`, missing or open shapes throw!). Normalize via `Polygon2D.region(fromLoops:)` (even-odd fill rule for islands/holes).
   - Compute tight sub-grid over polygon bounds (padded by 2 cells).
   - **Exact sub-pixel seeded Felzenszwalb–Huttenlocher `O(N)` EDT:**
     - Scanline-fill exact interior mask (`mask = 1` where cell center is inside polygon).
     - For every boundary-adjacent cell (within ±1 cell of any polygon edge), compute the **exact squared Euclidean distance `d²`** from cell center to the continuous polygon boundary segments (via edge grid binning so each edge visits only its adjacent cells).
     - Run the exact 2-pass separable Felzenszwalb–Huttenlocher lower-envelope transform (`min_q ((p - q)² + f(q))`) seeded with those sub-pixel boundary squared distances (parallel across rows, then columns). Result: exact sub-pixel Euclidean distance with **zero pixel staircasing**, even at `89.5°` steep bevels!
   - Profile mapping (`dMax = max(d)` across masked cells):
     - `.flat`: `h = 0` (thickness comes from `baseHeight`).
     - `.angular(angle)`: `h = d * tan(angle)`.
     - `.curved(angle)`: `R = dMax / sin(angle)`, `h = sqrt(max(R² - (dMax - d)², 0)) - R * cos(angle)`.
   - `heightLimit`: `.none` unchanged; `.limit(H)` → `min(h, H)`; `.scaleExact(H)` → `h * (H / hMax)` when `hMax > 1e-9`.

2. **Two-Rail Sweep (`TwoRailSweepGenerator.swift`):**
   - Resolve `railAID`, `railBID`, and `crossSections` (1...32 stations). Reject zero-length rails or zero-width cross-sections.
   - Each 2D cross-section polyline maps to `(v, z)` via `v = (p.x - minX) / (maxX - minX) ∈ [0, 1]` and `z = p.y - minY` (highest `z` wins if multiple points share `v`).
   - Apply `reverseRailB` and (when both rails are closed and `alignClosedRails == true`) rotate rail B's start vertex to minimize distance to rail A's start vertex.
   - Parameterize rails A & B by arc length `u ∈ [0, 1]` (or span-by-span when `sweepBetweenSpans == true` and span counts match).
   - **Bounded streaming strip rasterization (zero giant `Mesh3D` allocation!):**
     - Compute `N_u = min(4_096, max(2, Int(ceil(maxRailLength / (0.75 * cellSize)))))` and `N_v = min(2_048, max(2, Int(ceil(maxCrossWidth / (0.75 * cellSize)))))`.
     - Enforce checked product cap `N_u * N_v <= 2_000_000` (if exceeded, coarsen `N_u`/`N_v` proportionally down to `<= 2_000_000`, and reject degenerate folded rails exceeding `10_000 * max(job.width, job.height)` total length with `CAMError.invalidParameter`).
     - Stream ONE strip `(u_k, u_{k+1})` at a time (keeping only two `N_v`-element vertex rows in stack/scratch memory, `< 100 KB`), triangulating each quad into 2 triangles and rasterizing directly into `ReliefGrid` via `TriangleRasterizer` (max-height + mask).
   - If `fillCenter == true` and both rails are closed nested loops, scanline-fill the inner rail's interior with the inner cross-section endpoint height (keeping max height where already set).

3. **Extrude (`ExtrudeReliefGenerator.swift`):**
   - Resolve `driveRailID` and `crossSectionID` (optional `reverseCrossSection` mirrors `v → 1 - v`).
   - Sample drive rail `R(u)` with unit tangent `T(u)` and left normal `N(u) = (-T.y, T.x)`; miter sharp corners (`> 5°`) via bisector clamped to `3×` half-width when `miterCorners == true`, or fan around the vertex when `false`.
   - Stream quad strips directly into `ReliefGrid` via `TriangleRasterizer` with the exact same `N_u / N_v` work caps (`<= 2_000_000` quads, `< 100 KB` scratch memory).

4. **Depth-Map (`DepthMapReliefGenerator.swift`):**
   - Decode canonical 16-bit RG8+A8 PNG via `RasterCodec.decodeRGBA8PNG(from: png.data, maxPixels: 16_000_000)` (IHDR-checked first!).
   - Unpack `q = (UInt16(r) << 8) | UInt16(g)`, `norm = Float(q) / 65535.0`, `h = (invert ? (1 - norm) : norm) * Float(zHeight)`, `valid = a >= 128`.
   - Resample onto target sub-grid over `rect` using **mask-renormalized bilinear interpolation** (`sum(w * m * h) / sum(w * m)` when `sum(w * m) >= 0.5`, else unmasked).

5. **Mesh (`MeshReliefGenerator.swift`):**
   - Compute `MeshRelief`'s natural XY bounds and Z span `[zMin, zMax]`; rasterize triangles directly into a tight `ReliefGrid` via `TriangleRasterizer` (height = `v.z - zMin`, `mask = 1` on covered cells).

6. **Baked (`BakedReliefGenerator.swift`):**
   - Decode `BakedRelief.png` via `RasterCodec.decodeRGBA8PNG(from: png.data, maxPixels: 8_000_000)` (IHDR-checked against `(columns, rows)` first!).
   - Unpack `height = minHeight + (Double(q) / 65535.0) * (maxHeight - minHeight)`, `mask = a >= 128 ? 1 : 0`; resample via mask-renormalized bilinear interpolation if target grid differs from `(bounds, columns, rows)`.

### 3.3 Modifier Pipeline, Caching & Compositor (`ReliefCompositor.swift`)

For each visible component, apply modifiers in fixed deterministic order:
1. **2D Transform (non-vector sources only):** Pivot around the component's local bbox center; apply inverse affine transform `(offset, scaleX, scaleY, rotationDegrees, mirrorX, mirrorY)` with mask-renormalized bilinear sampling (identity transform is zero-copy).
2. **`shapeHeight`:** If non-nil and natural `maxH - minH > 1e-9`, linearly rescale masked heights so `(maxH - minH) == shapeHeight`.
3. **`tilt`:** Using component-local normalized `localAnchor` and `localDirectionPoint` mapped onto the component's transformed bbox, compute unit direction `dir` and add `dot(p - anchorWorld, dir) * tan(angleDegrees)` to masked cells.
4. **`fade`:** Map `localAnchor` and `localDirectionPoint` onto the transformed bbox (`v = endWorld - anchorWorld`), `t = clamp(dot(p - anchorWorld, v) / |v|², 0, 1)`, multiply masked heights by `1 - (percent / 100) * t`.
5. **`baseHeight`:** Add `baseHeight` to all masked cells.
6. **`smoothStrength > 0`:** Separable horizontal + vertical masked Gaussian blur with physical sigma `sigmaUnits = smoothStrength * maxSmoothRadius` (`maxSmoothRadius = 0.25"` / `6.35 mm`, so `sigmaCells = sigmaUnits / grid.cellSize`, clamped to `<= 32` cells), re-normalizing weights over `mask == 1` neighbors so silhouettes never bleed toward 0.

#### Bounded Per-Component Cache (`ReliefEvaluationCache`)
- Keyed by `(component.id, componentContentHash, referencedShapesHash, gridSpec)` — `O(1)` for `.baked`/`.depthMap` thanks to `RasterBlob.contentID`.
- Hard memory ceiling: **128 MB** total cached sub-grids with LRU eviction and cooperative `Task.isCancelled` checks.
- Supports bbox-scoped re-compositing (`dirtyRect: Heightfield.CellRect?`) for interactive single-component edits and Spec 2 brush strokes.

#### Level & Component Compositing (`ReliefCombineMode`)
Start with an empty composite grid `C` (`heights = 0, mask = 0`) on the canonical primary-sheet grid:
- For each visible `level`, composite its visible components into level buffer `L` (`heights = 0, mask = 0`), then composite `L` onto `C` using `level.combineMode`:
  - Where `src.mask == 1`:
    - If `dst.mask == 0`: `dst.h = (mode == .subtract ? -src.h : src.h)`, `dst.mask = 1`
    - Else (`dst.mask == 1`):
      - `.add`: `dst.h += src.h`
      - `.subtract`: `dst.h -= src.h`
      - `.mergeHigh`: `dst.h = max(dst.h, src.h)`
      - `.mergeLow`: `dst.h = min(dst.h, src.h)`
- If `zPlacement.zeroPlane == true`: every unmasked cell (`C.mask == 0`) gets `C.h = 0, C.mask = 1`.
- Validate all finite heights before returning (reject any `NaN`/`Inf` with `CAMError.invalidParameter`).

#### Canonical Z-Datum Mapping & Conservative `ReliefHeightmap` Transfer (No-Gouge Guarantee)
1. **Full-design extrema (anchored at `z = 0`):**
   - Over the **entire canonical composite grid `C`** (NEVER cropped to an operation window!):
     - Require at least one masked cell (else throw `CAMError.noGeometry`).
     - Let `hMax = max(C.h where mask == 1)` and `hMin = min(C.h where mask == 1)`.
     - Anchor unmasked space at `z = 0`: `refMax = max(hMax, 0)`, `refMin = min(hMin, 0)`, `naturalSpan = refMax - refMin`.
     - `span = zPlacement.targetThickness ?? naturalSpan`; `scaleZ = naturalSpan > 1e-9 ? span / naturalSpan : 1.0`.
     - Depth function for any height `h`: `depth(h) = zPlacement.gapAboveModel + (refMax - h) * scaleZ`.
     - Unmasked base depth: `baseDepth = depth(0) = zPlacement.gapAboveModel + refMax * scaleZ`.
   - *(Guarantees: a lone `+0.25"` flat slab cuts at `gap` inside and `gap + 0.25"` outside; a lone `-0.25"` subtracted dish cuts down to `gap + 0.25"` inside and stays untouched at `gap` outside; overlapping cropped operation windows share the exact same depth at every XY point!)*
2. **Conservative Cell-Box Pooling into `ReliefHeightmap(over: area, cellSize: camCS)`:**
   - Every CAM heightmap cell `(i, j)` covers `[cx - camCS/2, cx + camCS/2] × [cy - camCS/2, cy + camCS/2]`.
   - Find ALL canonical modeling cells `(mi, mj)` whose cell square overlaps that CAM cell's square (inclusive overlap range), compute `hCellMax = max` over overlapping modeling cells (treating unmasked cells as `0`), and set `heightmap[i, j] = depth(hCellMax)`!
   - When `camCS < modelingCellSize` (CAM finer than preview modeling grid), evaluate the canonical modeling grid at `min(modelingCellSize, camCS)` (within the 8M-cell cap) before pooling.
   - Result: **preserves `ReliefHeightmap`'s exact shallowest-in-cell-square no-gouge guarantee** — a sub-cell raised rib can NEVER vanish between CAM sample centers!

#### Baking (`ReliefBaker.swift`)
- `ReliefBaker.bakeComponent(...)` / `ReliefBaker.bakeComposite(...)`: evaluates the target into a tight-bounded `ReliefGrid`, quantizes `[minH, maxH]` to `UInt16`, encodes canonical RG8+A8 PNG via `RasterCodec.encodeRGBA8PNG`, and returns a `BakedRelief` with `RasterBlob` — single undoable step via `ReliefCommands`.

---

## 4. CAM, STL Export, Shared Commands & MCP Integration

### 4.1 `Relief3DOperation` & `ReliefProjection` (`CAMCore`)
- Add `public enum ReliefTarget: Codable, Hashable, Sendable { case compositeRelief; case model(UUID) }` and `public var target: ReliefTarget? = nil` on `Relief3DParameters`.
  - Add a constant `public static let compositeSentinelID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!` so `Relief3DParameters.modelID` remains non-optional (setting `modelID = compositeSentinelID` when `target == .compositeRelief`).
  - `params.effectiveTarget` returns `target ?? .model(modelID)`.
  - **No silent retargeting:** When `effectiveTarget == .model(id)`, `Relief3DOperation` evaluates **only** `id` (plus `additionalModelIDs`) — whether stored in legacy `document.models` OR as `.mesh` component(s) in `reliefModel` — NEVER expanding to the whole composite!
  - When `effectiveTarget == .compositeRelief`:
    - If `params.twoSided != nil`: throw `CAMError.invalidParameter("Two-sided machining is not supported on composite reliefs yet; use an imported 3D mesh or flip and machine each side as its own relief.")`.
    - Evaluate `ReliefCompositor.heightmap(for: reliefModel, document: context.document, over: area, cellSize: cellSize, strictForCAM: true)` and feed into `ReliefRoughing`, `ReliefRest`, and `ReliefFinishing` unchanged!
  - **Rest machining guard (`Relief3DOperation.swift:177` & `OperationEditor.swift:339`):** Compare `source.params.effectiveTarget == params.effectiveTarget` (plus matching side), refusing any composite-vs-single-model mismatch!
  - **Two-sided `side(of:)` fix (`Sources/LoftLineKit/TwoSidedSupport.swift:11-14`):** Return `r.params.twoSided?.side ?? .top` for `.relief3D` operations so bottom-side 3D relief operations are never dropped when posting.
  - **3D Projection (`ReliefProjection.swift`):** When `setup.projectOntoModelID == Relief3DParameters.compositeSentinelID`, project onto `ReliefCompositor.heightmap(..., strictForCAM: true)`. Update all `projectOntoModelID` checks (`AnyOperation.swift:84`, `OperationWarnings.swift:35,75,145`, `ToolpathTemplate.swift:227`) to recognize `compositeSentinelID` cleanly!
- **Preflight Checks (`Sources/LoftLineKit/PreflightChecks.swift`):**
  - `modelsDeeperThanStock(_ doc: Document)` checks BOTH legacy `doc.models` AND the evaluated composite relief `maxDepth` (never clamping!) against `doc.job.thickness + tol` in both `.materialTop` and `.spoilboard` modes.

### 4.2 Binary STL Export (`Sources/CADCore/IO/STLExporter.swift`)
- `STLExporter.binarySTL(from mesh: Mesh3D, units: LengthUnit) -> Data`: converts vertices to **millimeters** (`units.convert(v, to: .millimeter)` so `STLImporter(sourceUnits: .millimeter)` round-trips inch and mm documents at exact 1:1 scale!), writes standard 80-byte header + UInt32 triangle count + 50-byte per-triangle records with outward unit normals.
- `ReliefCompositor.exportMesh(for:document:cellSize:) -> Mesh3D`: builds a watertight triangulated mesh (top surface + side walls + flat bottom) from the canonical composite `ReliefGrid`.

### 4.3 Shared Command Layer (`Sources/LoftLineKit/ReliefCommands.swift`)
All relief tree mutations live in one pure, testable `LoftLineKit` module shared by `LoftLineApp`, `LoftLineMCP`, and `CoreService`:
- `promoteLegacyModels(in: inout Document)`
- `addLevel` / `removeLevel` / `reorderLevels` / `updateLevel`
- `addComponent` / `updateComponent` / `removeComponent` / `duplicateComponent` / `moveComponent`
- `updateZPlacement` / `updateResolution`
- `bakeComponent` / `bakeVisible`
- `diagnostics(for: Document)` (non-fatal preview warnings for missing/open vectors, depth > stock)
- Every mutation validates via `reliefModel.validate()` before returning!

### 4.4 MCP & CLI Integration (`LoftLineMCP`, `LoftLineKit`)
- `loftline-cli` and `loftline-core` automatically calculate & post v4 `.loftline` files with `reliefModel`.
- Update `describe_project` (`Sources/LoftLineMCP/ProjectTools.swift`) to include a `reliefModel` summary (levels, components, bounds, composite thickness, diagnostics) and `DesignPreview` (`Sources/LoftLineMCP/DesignPreview.swift`) to optionally render the grayscale relief underlay.
- Add 7 MCP tools (registered in `AssistantTools.swift`, `LinkToolKind.table`, and updating `HelpToolTests.swift` tool count):
  - `relief_summary` (read)
  - `create_relief_shape` (edit)
  - `create_two_rail_sweep` (edit)
  - `create_relief_extrude` (edit)
  - `manage_relief_level` (edit: add/rename/visibility/combineMode/reorder/delete)
  - `update_relief_component` (edit: visibility/combineMode/height/baseHeight/tilt/fade/smooth/transform/zPlacement)
  - `bake_relief` (edit: bake component or visible composite)
  *(Note: no tool takes an arbitrary filesystem path in Spec 1; if a future MCP depth-map import / STL export tool is added, it must enforce `AssistantAccess`.)*

---

## 5. Native Mac UI (`LoftLineApp`)

### 5.1 Z-Up Mask-Aware `HeightfieldMesh` & Live-Edit Seam
- Add a Z-up, mask-aware overload on `HeightfieldMesh` (`Sources/CAMCore/Simulation/HeightfieldMesh.swift`):
  `mutating func update(from grid: ReliefGrid, thickness: Double, zPlacement: ReliefZPlacement, dirty: Heightfield.CellRect?, maxVertices: Int, appearance: StockAppearance, unitsPerInch: Double) -> Bool`
  - Unmasked cells render cleanly at the stock base plane (`depth(0)`); masked cells render at their relief surface height; static indices & X/Y coordinates are reused across incremental `dirty` updates!
- Add `LoftLineDocument.liveReliefEdit: ReliefModel?` (mirroring `liveOperationEdit` at `LoftLineDocument.swift:222`):
  - Slider drags in `ReliefComponentInspector` mutate `liveReliefEdit` (driving only `ReliefPreviewModel` off the main thread without firing `perform`, `VariableLinks.reconcile`, or full Undo snapshots at 60 Hz!).
  - On slider release, commit one clean undoable `document.perform("Edit <name>") { ... }` step, clear `liveReliefEdit`, and refresh the 2D canvas underlay!

### 5.2 Modeling Sidebar Tab (`Sources/LoftLineApp/Panels/ModelingSidebarView.swift`)
- Extend `SidebarTab` (`LoftLineDocument.swift:16-18`) to `.design`, `.modeling`, `.toolpaths` (and update `UIHarness.swift:320` to route `"modeling"` to `.modeling`).
- **Modeling** tab shows:
  - Action bar: Create Shape, Two-Rail Sweep, Extrude, Import Depth Map, Import 3D Model, Add Level, Bake Visible.
  - Collapsible `ReliefLevel` / `ReliefComponent` tree with eye visibility toggle, combine mode icon badge (`+`, `−`, `⊓`, `⊔`), source icon, diagnostic badge (when preview warns of missing/open vectors), drag/menu reorder, Duplicate, Bake, Delete.
  - Footer: Composite Height vs Material Thickness (with deeper-than-stock warning badge), Gap Above Model, Target Thickness, Zero Plane toggle, Modeling Resolution picker.
- Flat menu item `File ▸ Export 3D Model (STL)…` added to `LoftLineCommands.swift` (matching existing flat export items).

### 5.3 Inspector & Creation Sheets (`ReliefComponentInspector.swift`, `ReliefCreationSheets.swift`)
- `InspectorView.swift:23` dispatches to `ReliefComponentInspector` when a relief component is selected (showing Combine Mode, Source parameters, Shape Height, Base Height, Tilt, Fade, Smooth, and Transform for raster/mesh sources).
- Creation sheets (`CreateShapeSheet`, `TwoRailSweepSheet`, `ExtrudeReliefSheet`, `ImportDepthMapSheet`) validate inputs live, preview in the unified 3D view via `liveReliefEdit`, and commit via `ReliefCommands` in one undo step.

### 5.4 Unified 3D View & 2D Canvas Relief Underlay
- `Preview3DHost` / `SimulationPreviewView` adds a clean segmented switcher **`3D Model | Toolpath Preview`** when `document.has3DContent` is true (defaulting to `3D Model` when on the Modeling tab or before toolpaths exist).
- **`3D Model`** mode uses `ReliefPreviewModel` (actor owning `ReliefEvaluationCache` + cached `HeightfieldMesh`) rendered through the same `StockScene` (camera orbit/views/orthographic, Material Appearance, Measure, Vectors overlay, PNG export).
- **2D Canvas (`CanvasDrawing.swift`):** `View ▸ Show 3D Relief in 2D` toggle (`showReliefUnderlay`, default `true` when `reliefModel != nil`) renders a shaded grayscale `CGImage` of the composite `ReliefGrid` behind vectors so users can align text, cutouts, and boundaries directly over sculpted features.

---

## 6. Verification & Testing Strategy

1. **`CADCoreTests`:**
   - `ReliefModel` JSON round-trip, `formatVersion = 4` encoding, `v1/v2/v3 → v4` migration, `ToolpathTemplate` v2 → v3 migration.
   - `RasterCodec`: `pngHeaderDimensions` IHDR bomb test (declared 1×1 vs giant PNG, overflow `columns * rows`, non-PNG rejected BEFORE decode); `encodeRGBA8PNG` / `decodeRGBA8PNG` round-trip; `importDepthMap16` 8-bit & 16-bit precision + bit-parity check.
   - `ReliefModel.validate()`: rejects `1e308`, `NaN`, `Inf`, negative `targetThickness`, zero `scaleX/Y`, `angle = 0` or `90`, `columns = 4611686018427387904, rows = 4` overflow.
   - `STLExporter`: binary STL round-trip through `STLImporter` in **both inches and millimeters** (exact 1:1 dimensions).
2. **`CAMCoreTests`:**
   - `ShapeReliefGenerator`: analytical circular-disc height & slope at 30°/60°/85° (verifying zero sub-pixel staircasing), angular pyramid slope, `.flat` slab contrast with `zeroPlane == false`, donut/hole even-odd fill, `limit` and `scaleExact`.
   - `TwoRailSweepGenerator` & `ExtrudeReliefGenerator`: cylinder match, tapering width scaling, `reverseRailB` untwisting opposite-wound closed loops, mitered rectangular frame symmetry, bounded folded-rail stress test (proving bounded memory/work and rejection of absurd lengths).
   - `DepthMapReliefGenerator`: 16-bit gradient ramp linearity, invert, transparent cutout mask.
   - `ReliefCompositor`: all 4 combine modes + unmasked transparency; `.subtract`-only dish with `zeroPlane == false` leaves outside at `depth(0) = gap` (zero volcano inversion); full-design extrema produces identical depths in overlapping cropped windows; tilt/fade/baseHeight/masked-Gaussian-smooth checks; legacy multi-model promotion equality test (exact heightmap parity before and after promotion, preserving `zTop`, `depth`, and `.mergeHigh`); single-component cache hit check.
   - `Relief3DOperation` & `ReliefProjection`:
     - Dedicated pinned 3D relief golden/gouge tests (NOT relying on 2D `samples/expected/`): composite roughing + finishing + rest + 3D projection pass `GCodeValidator` and gouge check (`< 0.004"`) in **both `.materialTop` and `.spoilboard` Z-zero modes**.
     - Sub-cell raised rib test proving conservative cell-box pooling never drops a narrow ridge between CAM sample centers.
     - Deleted/open vector on a visible component throws `CAMError` on CAM calculation and CLI export (fail-closed).
     - Legacy single-model `modelID: A` operation produces unchanged G-code after promoting `A + B` and reloading.
     - Composite rest pass rejects a single-model finish source; composite two-sided throws clear error; `side(of:)` returns `.bottom` for bottom-side `.relief3D`.
   - Release performance ratchet: 1M-cell composite of 4 components evaluates `< 150 ms` cold and `< 15 ms` on single-component edit.
3. **`LoftLineKitTests` & `LoftLineMCPTests`:**
   - `UnitScaling` inch↔mm round-trip of full `ReliefModel` (verifying heights/bounds scale and angles/local tilt-fade stay invariant).
   - `ProjectPost.rejectDuplicateIDs(in:)` rejects duplicate IDs across `models`, `levels`, and `components`.
   - `PreflightChecks.modelsDeeperThanStock` warns on deeper-than-stock composite reliefs in both Z-zero modes.
   - MCP round-trips (`relief_summary`, `create_relief_shape`, `create_two_rail_sweep`, `create_relief_extrude`, `manage_relief_level`, `update_relief_component`, `bake_relief`, `describe_project`) + `HelpToolTests` updated tool count.
4. **`LoftLineAppTests` & UI Harness:**
   - `ModelingSidebarView`, `ReliefComponentInspector`, `ReliefPreviewModel`, `liveReliefEdit` undo coalescing, and `harness/scenarios/relief-modeling.json` screenshot & `.ax.txt` verification in light & dark mode.

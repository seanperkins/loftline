# Aspire-Style 3D Relief Modeling (Spec 1: Core, Parametric Generators, Component Tree & Mac UI)

**Date:** 2026-12-22 (Revision 3 — closes all remaining Phase 0 debate findings)
**Branch:** `feat/relief-modeling`
**Status:** Revision 3 for spec debate re-verification

## 1. Purpose, Scope & Non-Goals

### Goal
Bring Vectric Aspire–class 2.5D/3D relief modeling natively into LoftLine so a router user can create, combine, shape, preview, export, and machine 3D reliefs directly inside `.loftline` documents without leaving for external modeling tools.

### In Scope (Spec 1)
1. **3D Component Tree (`CADCore`):** Non-destructive parametric `ReliefComponent`s grouped in `ReliefLevel`s on `Document` (`Document.reliefModel: ReliefModel?`), unifying created shapes, two-rail sweeps, extrusions, canonical 16-bit depth maps, imported 3D meshes (`MeshRelief`), and baked heightfields (`BakedRelief`) — while leaving legacy `Document.models` untouched and 100% backward-compatible.
2. **Parametric Relief Generators & Compositor (`CAMCore`):** Pure-Swift, bit-identical cross-platform, parallel heightfield synthesis (`Create Shape`, `Two-Rail Sweep`, `Extrude`, `Depth-Map`, `Mesh`, `Baked`), non-destructive modifiers (`transform`, `shapeHeight`, `baseHeight`, `tilt`, `fade`, `smooth`), bounded per-component caching, and bottom-up level/component compositing (`add`, `subtract`, `mergeHigh`, `mergeLow`, `zeroPlane`).
3. **Zero-Duplication CAM, Export, Shared Commands & MCP Integration (`CAMCore`, `LoftLineKit`, `LoftLineMCP`):** Single `LoftLineKit/ReliefCommands` layer; explicit composite targeting in `Relief3DOperation` & `ReliefProjection`; conservative cell-square coverage & no-gouge CAM transfer into `ReliefHeightmap`; unified two-sided `side(of:)` + `machiningJob(for:)`; millimeter binary STL export (`STLExporter`); `PreflightChecks`; `UnitScaling`; and MCP assistant tools + `describe_project`/`DesignPreview` integration.
4. **Native Mac Modeling UI (`LoftLineApp`):** Modeling sidebar tab (Component Tree), live component/model inspector with a new transient `liveReliefEdit` preview/coalescing seam, creation sheets (`Create Shape`, `Two-Rail Sweep`, `Extrude`, `Import Depth Map`), unified 3D view (`3D Model | Toolpath Preview` mode using a Z-up mask-aware `HeightfieldMesh` overload), and optional 2D grayscale relief underlay on the design canvas.

### Explicitly Out of Scope (Deferred)
- **Interactive 3D sculpting brushes** (Smooth, Raise, Lower, Smudge) — **Spec 2**, building directly on Spec 1's CoW `BakedRelief`, Z-up mask-aware `HeightfieldMesh.update(from: ReliefGrid, dirty:)`, and `liveReliefEdit` transient preview seam.
- **Two-sided composite relief modeling** — Spec 1 composite reliefs (`.compositeRelief`) are **single-sided (top-side) only** (see §4.1); standalone `Document.models` (`PlacedModel`) retain full two-sided machining via `ReliefTwoSided.flipped`, and per-side modeling levels (`ReliefLevel.side`) are deferred to a future spec.
- **Cross-platform Tauri `desktop/` UI** — Spec 1 puts all model, compositing, and command logic in `CADCore`/`CAMCore`/`LoftLineKit` so `loftline-cli`, `loftline-core`, and `loftline-mcp` fully read, edit, calculate, and post relief-modeled documents; Tauri UI panels follow separately.
- **Parametric B-Rep solid modeling** (NURBS fillets, constraint-solved 3D sketches, multi-body assemblies, 5-axis toolpaths).

---

## 2. Data Model, Validation & File Format (`CADCore`)

### 2.1 Primary-Sheet Scoping & Legacy `Document.models` Coexistence

`Document` gains one optional field: `public var reliefModel: ReliefModel? = nil` (omitted from JSON when `nil` so pure 2D documents stay minimal).

**Clean separation from legacy `Document.models` (zero dual-state, zero regression):**
- `Document.models: [PlacedModel]` remains the authoritative store for standalone imported 3D models targeted by legacy single/multi-model `Relief3DOperation(modelID:)` and two-sided mesh machining. Existing `document.models` readers/writers (`LoftLineDocument.applyPlacement`, `ImportService.importFile`, `RestDependency+Document`, `TemplateService`, `ToolpathTemplate.resolve`, `SidebarView`, `CanvasDrawing`, `PreflightChecks`) continue working untouched and legacy single-model G-code never changes.
- `Document.reliefModel: ReliefModel?` is the authoritative store for the Modeling Component Tree.
  - Importing a 3D model from the **Modeling** tab creates a `.mesh(MeshRelief)` component directly in `reliefModel`.
  - Any standalone `PlacedModel` in `Document.models` can be copied into `reliefModel` via one-click **"Add to Relief"** (`ReliefCommands.copyPlacedModelIntoRelief(id:in:)`), which creates a new `ReliefComponent` with a fresh `UUID` (leaving the original `PlacedModel` intact unless the user deletes it, preserving exact Z elevation via full vertex Z bounds, and NEVER overwriting an existing `reliefModel.zPlacement` if components already exist).
  - `ProjectPost.rejectDuplicateIDs(in:)` validates one combined ID set across `document.models`, `reliefModel.levels`, and `reliefModel.components`, and rejects `Relief3DParameters.compositeSentinelID`.

**Primary-sheet scoping (`MaterialSheet.primaryID`):**
- `Document.reliefModel` belongs strictly to `MaterialSheet.primaryID` (`document.job(ofSheet: MaterialSheet.primaryID)` and primary-sheet shapes).
- In `ToolpathCalculator` (`Sources/LoftLineKit/ToolpathCalculator.swift`), operations targeting `.compositeRelief` or projecting onto `compositeSentinelID` validate that the operation runs on the primary sheet (throwing `CAMError.invalidParameter("Composite 3D reliefs are only supported on the primary material sheet.")` if assigned to a parked/overflow sheet where `NestSheets.activeDocument` strips non-active-sheet shapes).
- `PreflightChecks.modelsDeeperThanStock(_ doc: Document)` compares the composite relief `maxDepth` against `doc.job(ofSheet: MaterialSheet.primaryID).thickness + tol` (never the currently displayed secondary sheet's thickness).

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

### 2.3 `RasterBlob`, `ReliefComponent`, `ReliefSource` & Non-Destructive Modifiers

```swift
/// Copy-on-write binary PNG payload with a deterministic 256-bit content digest computed in pure Swift
/// inside `CADCore` (zero external dependencies) at `init(data:)` and `init(from:)`.
/// `contentDigest` is never caller-supplied, so it can never disagree with `data`.
public struct RasterBlob: Codable, Hashable, Sendable {
    private final class Storage: @unchecked Sendable {
        let data: Data
        let digest: (UInt64, UInt64, UInt64, UInt64) // pure-Swift SHA-256 of `data`
        init(data: Data) {
            self.data = data
            self.digest = Self.sha256Words(data)
        }
    }
    private var storage: Storage
    public var data: Data { storage.data }
    public var digestHex: String { ... } // O(1) cache key component

    public init(data: Data) { self.storage = Storage(data: data) }
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        self.storage = Storage(data: try c.decode(Data.self))
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(storage.data)
    }
    public static func == (lhs: RasterBlob, rhs: RasterBlob) -> Bool {
        if lhs.storage === rhs.storage { return true }
        guard lhs.storage.digest == rhs.storage.digest else { return false }
        return lhs.storage.data == rhs.storage.data
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(storage.digest.0)
        hasher.combine(storage.digest.1)
    }
}
```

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
    /// and enforce identity transform so the 2D relief underlay stays aligned with the vectors.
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

/// Tilt stored in component-local normalized coordinates (0...1 across the component's local bbox).
public struct ReliefTilt: Codable, Hashable, Sendable {
    public var localAnchor: Vec2
    public var localDirectionPoint: Vec2
    /// Tilt angle in degrees, validated in -45...45.
    public var angleDegrees: Double
}

/// Fade stored in component-local normalized coordinates (0...1 across the component's local bbox).
public struct ReliefFade: Codable, Hashable, Sendable {
    public var localAnchor: Vec2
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
    public var scaleHeightWithWidth: Bool = true
    public var sweepBetweenSpans: Bool = false
    public var reverseRailB: Bool = false
    public var alignClosedRails: Bool = true
    public var fillCenter: Bool = false
}

public struct ExtrudeRelief: Codable, Hashable, Sendable {
    public var driveRailID: UUID
    public var crossSectionID: UUID
    public var stretchToWidth: Double? = nil
    public var miterCorners: Bool = true
    public var reverseCrossSection: Bool = false
}

public struct DepthMapRelief: Codable, Hashable, Sendable {
    /// Canonical lossless RG8+A8 PNG (columns = pixelWidth, rows = pixelHeight):
    /// R = UInt8(q >> 8), G = UInt8(q & 0xFF), B = 0, A = 255 (valid) or 0 (transparent; RGB = 0),
    /// transcoded ONCE at import time with un-color-managed 16-bit luminance.
    /// Once stored in `.loftline`, evaluation is bit-identical across macOS, Linux, and Windows.
    public var png: RasterBlob
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var rect: Rect2
    public var invert: Bool = false
    public var zHeight: Double
}

/// Imported 3D mesh component inside the Modeling Component Tree.
public struct MeshRelief: Codable, Hashable, Sendable {
    public var mesh: Mesh3D
    /// Material-frame placement rectangle before ReliefComponent.transform (aspect preserved on import).
    public var baseRect: Rect2
    /// Target physical Z height mapped across the mesh's FULL vertex Z bounds `[meshZMin, meshZMax]`
    /// BEFORE rasterization (for a planar mesh with `meshZMax - meshZMin <= 1e-12`, all mesh vertices
    /// map to `baseHeightZ`, preserving flat-top thickness accurately).
    public var baseHeightZ: Double
}

public struct BakedRelief: Codable, Hashable, Sendable {
    public var bounds: Rect2
    public var columns: Int
    public var rows: Int
    public var minHeight: Double
    public var maxHeight: Double
    /// Canonical lossless RG8+A8 PNG (columns x rows):
    /// R = UInt8(q >> 8), G = UInt8(q & 0xFF), B = 0, A = 255 (valid) or 0 (unmasked; RGB = 0).
    public var png: RasterBlob
}
```

### 2.4 Canonical Cross-Platform PNG Codec & Compressed/Inflated Bomb Guard (`RasterCodec.swift`, `CStb`)

`RasterCodec.png(width:height:samples:components:)` currently treats `components == 4` as **CMYK** (`RasterCodec.swift:30-31, 73-77`) and is left untouched. Add three explicit APIs to `RasterCodec` on both macOS and off-Mac:
1. **`RasterCodec.validatePNGStructure(_ data: Data, maxPixels: Int, maxBytes: Int = 64_000_000) -> (width: Int, height: Int)?`**:
   - Pure-Swift zero-allocation structural parser run BEFORE any pixel decoder (`ImageIO` or `CStb`) on BOTH import and project decode:
     - Checks `data.count <= maxBytes`, 8-byte PNG signature, first chunk is `IHDR` (length 13), reads big-endian UInt32 `width` and `height`.
     - Checks `width > 0`, `height > 0`, `width <= 16_384`, `height <= 16_384`, `width.multipliedReportingOverflow(by: height)` not overflowing and `<= maxPixels`.
     - Walks all subsequent PNG chunk headers (8 bytes/chunk, verifying length bounds and `IEND` termination), accumulating total `IDAT` compressed byte count and rejecting any file where `totalIDAT > max(65_536, width * height * 8)` (stopping 1×1 zlib bombs!).
2. **`RasterCodec.encodeRGBA8PNG(width: Int, height: Int, rgba: [UInt8]) -> Data?`** and **`RasterCodec.decodeRGBA8PNG(from data: Data, maxPixels: Int) -> (width: Int, height: Int, rgba: [UInt8])?`**:
   - `decodeRGBA8PNG` calls `validatePNGStructure` first, then decodes:
     - macOS: reads raw pixel bytes from `CGImage.dataProvider?.data` when the decoded `CGImage` is already 8-bit RGBA (no color-profile conversion!), falling back to `CGContext(CGColorSpaceCreateDeviceRGB(), premultipliedLast)` only for indexed/other PNG layouts. (Pinned by a cross-platform Mac/Linux fixture test verifying bit-identical bytes for profile-tagged canonical PNGs.)
     - Off-Mac: `Sources/CStb/stb.c` adds a bounded decoder `cstb_image_load_rgba_bounded(buf, len, maxPixels, &w, &h)` that calls `stbi_info_from_memory` first, verifies `w * h <= maxPixels`, and caps zlib expansion at `expectedRawBytes = h * (1 + w * 8)` (modifying only our thin `stb.c` wrapper / passing strict `max_output` check before allocation, never editing `Vendor/` directly; if `stbi` rejects or size exceeds cap, returns NULL).
3. **`RasterCodec.importDepthMap16(from data: Data, maxPixels: Int) -> (width: Int, height: Int, rgba16PNG: Data)?`**:
   - Accepts platform-supported source formats (`RasterCodec.fileExtensions`: `png/jpg/jpeg/bmp/tif/tiff/gif/webp/heic` on macOS; `png/jpg/jpeg/bmp/gif` off-Mac).
   - Validates image header dimensions + compressed byte cap (`<= 64 MB`) BEFORE decoding pixels (`validatePNGStructure` for PNG; `ImageIO` properties on macOS; `cstb_image_info` via `stbi_info_from_memory` off-Mac).
   - macOS: reads raw un-color-managed 16-bit (or 8-bit expanded `v * 257`) pixel samples directly from `CGImage.dataProvider?.data` and computes arithmetic Rec. 709 luminance (`0.2126*R + 0.7152*G + 0.0722*B`).
   - Off-Mac: adds `cstb_image_info` + `cstb_image_load_16` (`stbi_load_16_from_memory`, already in `Vendor/stb/stb_image.h`) in `Sources/CStb/stb.c` with the exact same arithmetic Rec. 709 luminance formula.
   - Packs `(hi = q >> 8, lo = q & 0xFF, 0, alpha >= 32768 ? 255 : 0)` into a canonical lossless RGBA8 PNG via `encodeRGBA8PNG`. Once stored in `.loftline`, evaluation is **100% bit-identical across macOS, Linux, and Windows**.

### 2.5 Single Throwing `validate()` & Crafted-File Limits

Add `public func validate() throws` on `ReliefModel`, `ReliefLevel`, `ReliefComponent`, `MeshRelief`, `BakedRelief`, and `DepthMapRelief`. Called in **four places** (never bypassable): `init(from:)` on decode, every `ReliefCommands` mutation (UI & MCP), preflight validation, and immediately before `ReliefCompositor` evaluation.

Hard invariants enforced by `validate()`:
- **Reserved IDs & uniqueness:** Rejects any `ReliefLevel` or `ReliefComponent` whose `id == Relief3DParameters.compositeSentinelID`. `ProjectPost.rejectDuplicateIDs(in:)` validates one combined UUID set across `document.models`, `reliefModel.levels`, and `reliefModel.components`.
- **Collection & memory caps:** `levels.count <= 64`, total `components <= 256`, `crossSections.count <= 32` per sweep, total decoded raster pixels across all `BakedRelief` + `DepthMapRelief` components `<= 64_000_000` (overflow-checked).
- **Overflow-safe raster & PNG bomb caps:** All `width * height` checks use `multipliedReportingOverflow(by:)`:
  - `BakedRelief`: `columns > 0`, `rows > 0`, `columns <= 16_384`, `rows <= 16_384`, `columns * rows <= 8_000_000`, `validatePNGStructure(png.data, maxPixels: 8_000_000) == (columns, rows)`, finite bounded `bounds` (`width > 0, height > 0`), finite `minHeight <= maxHeight`.
  - `DepthMapRelief`: `pixelWidth > 0`, `pixelHeight > 0`, `pixelWidth <= 16_384`, `pixelHeight <= 16_384`, `pixelWidth * pixelHeight <= 16_000_000`, `validatePNGStructure(png.data, maxPixels: 16_000_000) == (pixelWidth, pixelHeight)`, finite bounded `rect` (`width > 0, height > 0`), finite `zHeight >= 0`.
  - `MeshRelief`: finite bounded vertices (`|coord| <= 1e6`), valid indices `< vertices.count`, `mesh.triangleCount <= 2_000_000`, finite bounded `baseRect` (`width > 0, height > 0`), finite `baseHeightZ >= 0`.
- **Finite magnitude bounds:** All lengths/coordinates/offsets/heights finite with `|x| <= 1e6`; `gapAboveModel >= 0`; `targetThickness > 0`; `shapeHeight > 0`; `smoothStrength ∈ [0, 1]`; `ShapeRelief` angles `∈ [1.0, 89.5]` and `HeightLimit` values `> 0`; `ReliefTransform` `abs(scaleX/Y) ∈ [1e-4, 1e4]` and identity required for vector sources; `ReliefTilt` `angleDegrees ∈ [-45, 45]` and `dist(localAnchor, localDirectionPoint) > 1e-6`; `ReliefFade` `percent ∈ [0, 100]` and `dist > 1e-6`; `CrossSectionStation.position ∈ [0, 1]`; `stretchToWidth > 0`.
- **`Relief3DParameters` consistency:** If `target == .model(x)`, require `x == modelID` (reject mismatching IDs from JSON/MCP patches).

### 2.6 File Format Version 4 & `ToolpathTemplate` Version 3

- **Project format (`3 → 4`):** Bump `LoftLineFile.currentVersion = 4` and `LoftLineProject.currentFormatVersion = 4`; add `3: { _ in }` to `LoftLineFile.migrations`. Regenerate `samples/*.loftline` and harness projects per `AGENTS.md`; update `LoftLineProjectFormatTests` and `IOLoftLineFileTests`.
- **Template format (`2 → 3`):** Bump `ToolpathTemplate.currentFormatVersion = 3` (`Sources/CAMCore/Templates/ToolpathTemplate.swift:47`), extend `decode` (`:155-161`) to upgrade v1 → v2 → v3 cleanly, and update `ToolpathTemplate.resolve` (`:127-128`) so `.compositeRelief` entries check `document.reliefModel != nil` instead of skipping or overwriting `modelID` with `models.first`! (Note `detachedFromDesign` at `:227` already clears `projectOntoModelID = nil`.)
- **Unit Scaling (`Sources/LoftLineKit/UnitScaling.swift`):** `Document.converted(to:)` scales all physical length fields of `reliefModel` by `f` (`zPlacement.gapAboveModel`, `targetThickness`, `ShapeRelief.heightLimit`, `ExtrudeRelief.stretchToWidth`, `DepthMapRelief.rect` & `zHeight`, `BakedRelief.bounds` & `minHeight`/`maxHeight`, `MeshRelief.mesh` & `baseRect` & `baseHeightZ`, `transform.offset`, `shapeHeight`, `baseHeight`); dimensionless fields (angles, `fade.percent`, `smoothStrength`, `localAnchor`/`localDirectionPoint`) stay unchanged.

---

## 3. Heightfield Engine, Generators & Compositor (`CAMCore`)

### 3.1 `ReliefGrid`, Safe Allocation & Shared `TriangleRasterizer`

`ReliefGrid` (`Sources/CAMCore/ReliefModeling/ReliefGrid.swift`):
- `origin: Vec2`, `cellSize: Double`, `columns: Int`, `rows: Int`
- `heights: [Float]` (`columns * rows`, row-major, positive = up above `z = 0`)
- `mask: [UInt8]` (`columns * rows`, `1` = valid, `0` = transparent/unmasked)
- **Safe `ReliefGridSpec.make(bounds: Rect2, targetCells: Int, maxCells: Int = 8_000_000)`:** Computes `cellSize` and enforces `columns <= 16_384`, `rows <= 16_384`, and overflow-checked `columns * rows <= maxCells` by coarsening `cellSize` when needed.
- **Extracted `TriangleRasterizer` (`Sources/CAMCore/Ops3D/TriangleRasterizer.swift`):** Extracts the zero-allocation exact triangle-box minimum/maximum rasterizer from `ReliefHeightmap.swift` for reuse by `ReliefHeightmap.rasterize`, `MeshReliefGenerator`, `TwoRailSweepGenerator`, and `ExtrudeReliefGenerator`.

### 3.2 Parametric Generators (`Sources/CAMCore/ReliefModeling/Generators/`)

Every generator accepts `(source, document, gridSpec, strictForCAM: Bool) throws -> (grid: ReliefGrid, diagnostics: [ReliefDiagnostic])`:
- `strictForCAM == true`: ANY missing, deleted, open (where closed required), degenerate, or undecodable input throws `CAMError.invalidParameter(...)` (**fail-closed**).
- `strictForCAM == false` (preview): returns empty grid + structured `ReliefDiagnostic` for the Modeling inspector.

1. **Create Shape (`ShapeReliefGenerator.swift`):**
   - Resolve `shapeIDs` from primary-sheet shapes; require closed loops. Normalize via `Polygon2D.region(fromLoops:)` (even-odd fill rule).
   - **Conservative cell-square coverage (no sub-cell rib loss!):** A cell `(i, j)` with square `B = [cx - cs/2, cx + cs/2] × [cy - cs/2, cy + cs/2]` gets `mask = 1` iff the polygon overlaps **any point** of `B` (cell center inside polygon OR any polygon edge intersects `B` OR any polygon vertex lies in `B`). In `strictForCAM`, if a non-empty closed polygon produces zero masked cells, throw `CAMError.invalidParameter`.
   - **Exact 2D Continuous Nearest-Boundary-Point EDT (Danielsson 8-SSED vector propagation — zero FH cross-term error!):**
     - For every boundary-band cell (within ±1 cell of any polygon edge), compute the exact closest point `B_nearest = (bx, by)` on all adjacent polygon segments (binned by grid cell).
     - Propagate `(bx, by)` inward across all interior cells using exact 2-pass 8-SSED vector-coordinate propagation (evaluating true Euclidean distance `d² = (cx - bx)² + (cy - by)²`, NOT scalar `d²` addition!). For a straight edge at `x = 0` and sample `p = 2.5`, `bx = 0.0` yields `d² = 6.25` exact to `< 1e-6`!
     - When `strictForCAM == true`, compute conservative upper-bound distance across each masked cell square: `d_cell = min(dMax, d_center + 0.70710678 * cs)` for interior cells (and exact max over square corners inside polygon for boundary cells), guaranteeing the profile height in `ReliefHeightmap` never under-reads the continuous surface!
   - Profile mapping (`dMax = max(d)` across masked cells):
     - `.flat`: `h = 0` (thickness from `baseHeight`).
     - `.angular(angle)`: `h = d * tan(angle)`.
     - `.curved(angle)`: `R = dMax / sin(angle)`, `h = sqrt(max(R² - (dMax - d)², 0)) - R * cos(angle)`.
   - `heightLimit`: `.none` unchanged; `.limit(H)` → `min(h, H)`; `.scaleExact(H)` → `h * (H / hMax)` when `hMax > 1e-9`.

2. **Two-Rail Sweep (`TwoRailSweepGenerator.swift`):**
   - Resolve `railAID`, `railBID`, and `crossSections` (1...32 stations). Reject zero-length rails, zero-width cross-sections, or folded rails exceeding `500 * max(job.width, job.height)` total length.
   - Each 2D cross-section maps to `(v, z)` via `v = (p.x - minX) / (maxX - minX) ∈ [0, 1]` and `z = p.y - minY` (highest `z` wins at duplicate `v`).
   - Apply `reverseRailB` and (when both rails are closed and `alignClosedRails == true`) rotate rail B's start vertex nearest rail A's start.
   - **Bounded streaming strip rasterization:**
     - Compute `N_u = min(4_096, max(2, Int(ceil(maxRailLength / (0.75 * cellSize)))))`, `N_v = min(2_048, max(2, Int(ceil(maxCrossWidth / (0.75 * cellSize)))))`.
     - Check `N_u * N_v <= 2_000_000`: if exceeded, in `strictForCAM == true` throw `CAMError.invalidParameter` if coarsening would exceed `2 * cellSize` step (prevents silently losing corners on huge folded rails); in preview, coarsen proportionally to stay within `2_000_000`.
     - Stream ONE strip `(u_k, u_{k+1})` at a time (checking `Task.isCancelled` per strip, `< 100 KB` scratch memory), rasterizing each quad's 2 triangles directly into `ReliefGrid` via exact cell-square `TriangleRasterizer` (max-height + mask).
   - If `fillCenter == true` and both rails are closed nested loops, fill inner-rail interior with inner cross-section endpoint height (keeping max height).

3. **Extrude (`ExtrudeReliefGenerator.swift`):**
   - Resolve `driveRailID` and `crossSectionID` (`reverseCrossSection` mirrors `v → 1 - v`).
   - Sweep along `R(u)` with left normal `N(u) = (-T.y, T.x)`; miter corners (`> 5°`, clamped to `3×` half-width) or fan; stream quad strips into `ReliefGrid` via `TriangleRasterizer` under the exact same `<= 2_000_000` quad cap and strict coarsening guard.

4. **Depth-Map (`DepthMapReliefGenerator.swift`):**
   - Decode canonical RG8+A8 PNG via `RasterCodec.decodeRGBA8PNG(from: png.data, maxPixels: 16_000_000)` (pre-validated by `validatePNGStructure`).
   - Unpack `q = (UInt16(r) << 8) | UInt16(g)`, `norm = Float(q) / 65535.0`, `h = (invert ? (1 - norm) : norm) * Float(zHeight)`, `valid = a >= 128`.
   - Resample onto target sub-grid over `rect` via mask-renormalized bilinear interpolation (`sum(w*m*h) / sum(w*m)`).

5. **Mesh (`MeshReliefGenerator.swift`):**
   - Read full vertex Z bounds `[zMin, zMax]` of `mesh` BEFORE rasterization (`zSpan = zMax - zMin`).
   - Map every vertex Z: if `zSpan > 1e-12`, `h = (v.z - zMin) / zSpan * baseHeightZ`; if planar (`zSpan <= 1e-12`), `h = baseHeightZ`!
   - Rasterize directly into tight `ReliefGrid` via exact cell-square `TriangleRasterizer` (max-height + mask).

6. **Baked (`BakedReliefGenerator.swift`):**
   - Decode `BakedRelief.png` via `RasterCodec.decodeRGBA8PNG(from: png.data, maxPixels: 8_000_000)` (verifying IHDR `(columns, rows)` match first).
   - Unpack `height = minHeight + (Double(q) / 65535.0) * (maxHeight - minHeight)`, `mask = a >= 128 ? 1 : 0`; resample via mask-renormalized bilinear interpolation when grid spec differs.

### 3.3 Modifier Pipeline, Isolated Cache & Conservative CAM Transfer (`ReliefCompositor.swift`)

Modifiers apply per component in fixed deterministic order:
1. **2D Transform (non-vector sources only):** Pivot around source local bbox center; inverse affine transform with mask-renormalized bilinear sampling (identity is zero-copy).
2. **`shapeHeight`:** If non-nil and natural `maxH - minH > 1e-9`, linearly rescale masked heights so `(maxH - minH) == shapeHeight`.
3. **`tilt`:** Map component-local normalized `localAnchor`/`localDirectionPoint` onto transformed bbox, add `dot(p - anchorWorld, dir) * tan(angleDegrees)` to masked cells.
4. **`fade`:** Map `localAnchor`/`localDirectionPoint` onto transformed bbox, `t = clamp(dot(p - anchorWorld, v) / |v|², 0, 1)`, multiply masked heights by `1 - (percent / 100) * t`.
5. **`baseHeight`:** Add `baseHeight` to masked cells.
6. **`smoothStrength > 0`:** Separable horizontal + vertical masked Gaussian blur with physical `sigmaUnits = smoothStrength * 0.25"` (`6.35 mm`), `sigmaCells = min(32, sigmaUnits / grid.cellSize)`, re-normalizing weights over `mask == 1` neighbors.

#### Cache Isolation (`ReliefEvaluationCache`)
- Keyed by `(component.id, componentContentHash, referencedShapesHash, gridSpec)` — `O(1)` for `.baked`/`.depthMap` via `RasterBlob.digestHex`.
- Hard memory limit: **128 MB** with LRU eviction and `Task.isCancelled` checks.
- **Fail-closed guarantee:** Results carrying any `ReliefDiagnostic` are **NEVER cached**, and `strictForCAM == true` evaluates fresh (never reusing non-strict preview cache entries!).

#### Level & Component Compositing (`ReliefCombineMode`)
Composite visible levels bottom-to-top onto `C` (`heights = 0, mask = 0`):
- For each visible component/level where `src.mask == 1`:
  - If `dst.mask == 0`: `dst.h = (mode == .subtract ? -src.h : src.h)`, `dst.mask = 1`
  - Else (`dst.mask == 1`): `.add` (`+=`), `.subtract` (`-=`), `.mergeHigh` (`max`), `.mergeLow` (`min`).
- If `zPlacement.zeroPlane == true`: set unmasked cells to `C.h = 0, C.mask = 1`.
- Validate all finite heights (throw `CAMError.invalidParameter` on any `NaN`/`Inf`).

#### Single Physical Z-Datum & Conservative Operation-Area CAM Evaluation
1. **Full-design physical datum (`computeDatum`):**
   - Evaluate the canonical primary-sheet composite grid `C_full` at `reliefModel.resolution` (requiring at least one masked cell, else throw `CAMError.noGeometry`).
   - Anchor unmasked space at `z = 0`: `refMax = max(hMax, 0)`, `refMin = min(hMin, 0)`, `naturalSpan = refMax - refMin`.
   - `span = zPlacement.targetThickness ?? naturalSpan`; `scaleZ = naturalSpan > 1e-9 ? span / naturalSpan : 1.0`.
   - `depth(h) = zPlacement.gapAboveModel + (refMax - h) * scaleZ`; `baseDepth = depth(0)`.
   - *(This single physical datum `(refMax, scaleZ, baseDepth)` is pinned for the whole design and shared across roughing, finishing, rest machining, and overlapping cropped windows!)*
2. **Operation-area evaluation at `camCellSize` (no 60"×96" coarsening, conservative no-gouge bound!):**
   - For `ReliefCompositor.heightmap(for:document:over area:cellSize camCS:strictForCAM: true)`:
     - Step 1: Compute the full-design datum `(refMax, scaleZ, baseDepth)` on `C_full` (validating all visible components fail-closed!).
     - Step 2: Evaluate the composite grid **directly over `area` (padded by 1 cell) at `camCS`** (so a 10"×10" carving on a 60"×96" sheet runs at full `0.01"` CAM resolution!).
     - Step 3: For every CAM cell `(i, j)`, compute `hConservative`:
       - For components using exact cell-square coverage (`ShapeRelief` conservative upper bound, `MeshRelief`/`TwoRailSweep`/`Extrude` exact `TriangleRasterizer`), each cell already bounds its square!
       - For raster/transformed/smoothed components (`.depthMap`, `.baked`, non-identity transform, `smoothStrength > 0`), apply a **3×3 1-cell conservative max-height dilation** (max over the 4 surrounding pixel corners overlapping the cell square) before combining, so continuous bilinear slopes can never under-read by `0.5 * cs * slope`!
     - Step 4: Set `heightmap[i, j] = depth(hConservative)` (or `baseDepth` where unmasked).

---

## 4. CAM, STL Export, Shared Commands & MCP Integration

### 4.1 `Relief3DOperation`, Two-Sided Unification & `ReliefProjection`
- Add `public enum ReliefTarget: Codable, Hashable, Sendable { case compositeRelief; case model(UUID) }`, `public var target: ReliefTarget? = nil`, and `public static let compositeSentinelID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!` on `Relief3DParameters`.
  - `params.effectiveTarget` returns `target ?? .model(modelID)`.
  - `effectiveTarget == .model(id)` reads strictly from `document.models` (zero change to legacy single/multi-model and two-sided mesh behavior).
  - `effectiveTarget == .compositeRelief` requires `document.reliefModel != nil`, rejects `params.twoSided != nil` with `CAMError.invalidParameter`, rejects non-primary sheets, and calls `ReliefCompositor.heightmap(..., strictForCAM: true)`.
  - `Relief3DOperation.restSource` (`:177`) and `OperationEditor.restCandidates` (`:339`) compare `params.effectiveTarget` (preventing composite/single-model rest mismatch).
- **Unified Two-Sided Side & Z-Zero Resolution (`Sources/LoftLineKit/TwoSidedSupport.swift`):**
  - Update `side(of op: AnyOperation) -> JobSide` to map `r.params.twoSided?.side` (`TwoSidedSettings.Side.top → .top`, `.bottom → .bottom`, `nil → .top`) when `document.job.isTwoSided == true`.
  - Update `machiningJob(for op: AnyOperation)` (`:18-25`) to call `side(of: op)` instead of `document.side(ofShapes:)` so `ToolpathCalculator` and `sideProject(.bottom)` ALWAYS use the exact same side and Z-zero mode!
- **3D Projection (`ReliefProjection.swift`):**
  - When `setup.projectOntoModelID == Relief3DParameters.compositeSentinelID`: reject bottom-side or non-primary-sheet toolpaths with `CAMError.invalidParameter`, and project onto `ReliefCompositor.heightmap(..., strictForCAM: true)`. Update `AnyOperation.swift:84` and `OperationWarnings.swift:35,75,145` to recognize `compositeSentinelID`.
- **Preflight Checks (`Sources/LoftLineKit/PreflightChecks.swift`):**
  - `modelsDeeperThanStock(_ doc: Document)` checks both `doc.models` AND the composite relief `maxDepth` (never clamping!) against `doc.job(ofSheet: MaterialSheet.primaryID).thickness + tol` in both `.materialTop` and `.spoilboard` modes.

### 4.2 Binary STL Export (`Sources/CADCore/IO/STLExporter.swift`)
- `STLExporter.binarySTL(from mesh: Mesh3D, units: LengthUnit) -> Data`: converts vertices to **millimeters** (`units.convert(..., to: .millimeter)`) so `STLImporter(sourceUnits: .millimeter)` round-trips inch and mm documents at exact 1:1 scale.
- `ReliefCompositor.exportMesh(for:document:cellSize:) -> Mesh3D`: builds a watertight triangulated mesh (top surface + side walls + flat bottom) from the canonical composite `ReliefGrid`.

### 4.3 Shared Command Layer (`Sources/LoftLineKit/ReliefCommands.swift`)
All relief tree mutations live in one pure, testable `LoftLineKit` module shared by `LoftLineApp`, `LoftLineMCP`, and `CoreService`:
- `ensureReliefModel(in:)` / `copyPlacedModelIntoRelief(id:in:)`
- `addLevel` / `removeLevel` / `reorderLevels` / `updateLevel`
- `addComponent` / `updateComponent` / `removeComponent` / `duplicateComponent` / `moveComponent`
- `updateZPlacement` / `updateResolution`
- `bakeComponent` / `bakeVisible`
- `diagnostics(for: Document)`
- Every mutation validates via `reliefModel.validate()` before committing.

### 4.4 MCP & CLI Integration (`LoftLineMCP`, `LoftLineKit`)
- `loftline-cli` and `loftline-core` calculate & post v4 `.loftline` files with `reliefModel` automatically.
- Update `describe_project` (`Sources/LoftLineMCP/ProjectTools.swift`) to include `reliefModel` summary (levels, components, bounds, composite thickness, diagnostics) and `DesignPreview` (`Sources/LoftLineMCP/DesignPreview.swift`) to optionally render the 2D grayscale underlay.
- Add 7 MCP tools registered in `AssistantTools.swift` and `LinkToolKind.table` (updating `HelpToolTests.swift` tool count from 22 → 29):
  - `relief_summary` (read)
  - `create_relief_shape` (edit)
  - `create_two_rail_sweep` (edit)
  - `create_relief_extrude` (edit)
  - `manage_relief_level` (edit)
  - `update_relief_component` (edit)
  - `bake_relief` (edit)

---

## 5. Native Mac UI (`LoftLineApp`)

### 5.1 Z-Up Mask-Aware `HeightfieldMesh` & Transient `liveReliefEdit` Seam
- Add a Z-up, mask-aware overload on `HeightfieldMesh` (`Sources/CAMCore/Simulation/HeightfieldMesh.swift`):
  `mutating func update(from grid: ReliefGrid, thickness: Double, zPlacement: ReliefZPlacement, datum: ReliefDatum, dirty: Heightfield.CellRect?, maxVertices: Int, appearance: StockAppearance, unitsPerInch: Double) -> Bool`
- Add a new transient draft property `LoftLineDocument.liveReliefEdit: ReliefModel?` (distinct from `liveOperationEdit` at `:222` which is an undo-merge marker): slider drags in `ReliefComponentInspector` mutate `liveReliefEdit` to drive off-main-thread `ReliefPreviewModel` without firing `document.perform`, `VariableLinks.reconcile`, or undo snapshots at 60 Hz; gesture end commits one clean undoable `document.perform` step, clears `liveReliefEdit`, and refreshes the 2D underlay.

### 5.2 Modeling Sidebar Tab, Inspector, Creation Sheets, Unified 3D View & 2D Underlay
- Extend `SidebarTab` (`LoftLineDocument.swift:16-18`) to `.design`, `.modeling`, `.toolpaths` and update `UIHarness.swift:320` to map `"modeling"` to `.modeling`.
- `ModelingSidebarView.swift`: action bar (Create Shape, Two-Rail Sweep, Extrude, Import Depth Map, Import 3D Model, Add Level, Bake Visible), collapsible Level/Component tree (visibility toggle, combine-mode badge, source icon, diagnostic badge, context menu, reorder), "Imported Models" bridge section with "Add to Relief", and Z Placement / Resolution footer (with deeper-than-stock warning).
- Flat menu item `File ▸ Export 3D Model (STL)…` in `LoftLineCommands.swift` (matching existing flat export items).
- `InspectorView.swift:23`: dispatches to `ReliefComponentInspector` when a relief component is selected.
- Creation sheets (`ReliefCreationSheets.swift`): `CreateShapeSheet`, `TwoRailSweepSheet`, `ExtrudeReliefSheet`, `ImportDepthMapSheet` with live 3D preview via `liveReliefEdit` and single-step undoable commit via `ReliefCommands`.
- Unified 3D view (`Preview3DHost.swift` / `SimulationPreviewView.swift`): segmented switcher **`3D Model | Toolpath Preview`** when the document has 3D content; `3D Model` mode drives `StockScene` via off-main-thread `ReliefPreviewModel`.
- 2D Canvas (`CanvasDrawing.swift`): `View ▸ Show 3D Relief in 2D` toggle (`showReliefUnderlay`) draws the shaded grayscale composite relief behind vectors.

---

## 6. Verification & Testing Strategy

1. **`CADCoreTests`:**
   - `ReliefModel` JSON round-trip, `formatVersion = 4` encoding, `v1/v2/v3 → v4` migration, `ToolpathTemplate` v2 → v3 migration & `.compositeRelief` resolve.
   - `RasterCodec`: `validatePNGStructure` rejects `1×1` PNG zlib bomb, declared-vs-IHDR mismatch, `columns = 4611686018427387904, rows = 4` overflow, and non-PNG data BEFORE decode; `encodeRGBA8PNG`/`decodeRGBA8PNG` bit-exact round-trip (including profile-tagged PNG fixture); `importDepthMap16` 8-bit & 16-bit luminance accuracy.
   - `ReliefModel.validate()`: rejects `1e308`, `NaN`, `Inf`, negative `targetThickness`, zero `scaleX/Y`, `angle = 0` or `90`, `compositeSentinelID`, conflicting `target`/`modelID`, and invalid `MeshRelief` indices/triangle caps.
   - `STLExporter`: binary STL round-trip through `STLImporter` in **both inches and millimeters** (exact 1:1 scale).
2. **`CAMCoreTests`:**
   - `ShapeReliefGenerator`: straight-edge `x = 0` exact vector-EDT check (`d²(2.5) == 6.25` exact to `< 1e-6`), circular-disc height & slope at 30°/60°/85°, angular pyramid, `.flat` slab contrast with `zeroPlane == false`, donut/hole even-odd fill, `limit` and `scaleExact`.
   - `TwoRailSweepGenerator` & `ExtrudeReliefGenerator`: cylinder match, tapering width scaling, `reverseRailB` untwisting opposite-wound closed loops, mitered rectangular frame, folded-rail strict coarsening error + bounded memory test.
   - `DepthMapReliefGenerator` & `MeshReliefGenerator`: 16-bit gradient linearity, invert, alpha mask; solid-backed STL and planar mesh Z mapping preserving exact top/bottom heights.
   - `ReliefCompositor`: all 4 combine modes + unmasked transparency; `.subtract`-only dish with `zeroPlane == false` leaves outside at `depth(0) = gap`; full-design datum produces identical depths in overlapping cropped windows; tilt/fade/baseHeight/physical-sigma Gaussian smooth; cache never serves diagnostic results to `strictForCAM`.
   - `Relief3DOperation` & `ReliefProjection`:
     - Dedicated pinned 3D relief gouge & `GCodeValidator` tests in **both `.materialTop` and `.spoilboard` Z-zero modes** (NOT relying on 2D `samples/expected/`).
     - Sub-cell raised rib test on a 60"×96" sheet (rib narrower than modeling cell, offset between centers) proving conservative cell-square coverage & CAM-area evaluation never gouge the rib.
     - Deleting a vector after successful calculation fails closed with `CAMError` through both `ToolpathCalculator` and `loftline-cli export`.
     - Legacy `modelID: A` operation produces bit-for-bit unchanged G-code after copying `A` or `B` into `reliefModel` or deleting `B`.
     - Composite rest pass rejects single-model finish source; composite two-sided throws; bottom-side composite projection throws; non-primary-sheet composite op/projection throws; bottom-side legacy mesh `calculate + post` with `top = materialTop, bottom = spoilboard` (and reverse) uses matching Z-zero via unified `side(of:)` + `machiningJob(for:)`.
   - Release performance ratchet: 1M-cell composite of 4 components evaluates `< 150 ms` cold and `< 15 ms` on single-component edit.
3. **`LoftLineKitTests` & `LoftLineMCPTests`:**
   - `UnitScaling` inch↔mm round-trip of full `ReliefModel`.
   - `ProjectPost.rejectDuplicateIDs(in:)` rejects duplicates across `models`, `levels`, and `components`, and rejects `compositeSentinelID`.
   - `PreflightChecks.modelsDeeperThanStock` warns against primary-sheet thickness in both Z-zero modes even when a secondary sheet is active.
   - MCP round-trips (`relief_summary`, `create_relief_shape`, `create_two_rail_sweep`, `create_relief_extrude`, `manage_relief_level`, `update_relief_component`, `bake_relief`, `describe_project`) + `HelpToolTests` updated count (29).
4. **`LoftLineAppTests` & UI Harness:**
   - `ModelingSidebarView`, `ReliefComponentInspector`, `ReliefPreviewModel`, `liveReliefEdit` undo coalescing, and `harness/scenarios/relief-modeling.json` screenshot & `.ax.txt` check in light & dark mode.

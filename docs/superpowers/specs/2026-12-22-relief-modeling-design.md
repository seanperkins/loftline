# Aspire-Style 3D Relief Modeling (Spec 1: Core, Parametric Generators, Component Tree & Mac UI)

**Date:** 2026-12-22 (Revision 4 — closes all Phase 0 debate findings)
**Branch:** `feat/relief-modeling`
**Status:** Revision 4 for final spec debate verification

## 1. Purpose, Scope & Non-Goals

### Goal
Bring Vectric Aspire–class 2.5D/3D relief modeling natively into LoftLine so a router user can create, combine, shape, preview, export, and machine 3D reliefs directly inside `.loftline` documents without leaving for external modeling tools.

### In Scope (Spec 1)
1. **3D Component Tree (`CADCore`):** Non-destructive parametric `ReliefComponent`s grouped in `ReliefLevel`s on `Document` (`Document.reliefModel: ReliefModel?`), unifying created shapes, two-rail sweeps, extrusions, canonical 16-bit depth maps, imported 3D meshes (`MeshRelief`), and baked heightfields (`BakedRelief`) — while leaving standalone `Document.models` untouched and backward-compatible.
2. **Parametric Relief Generators & Compositor (`CAMCore`):** Pure-Swift, bit-identical cross-platform, parallel heightfield synthesis (`Create Shape`, `Two-Rail Sweep`, `Extrude`, `Depth-Map`, `Mesh`, `Baked`), non-destructive modifiers (`transform`, `shapeHeight`, `baseHeight`, `tilt`, `fade`, `smooth`), bounded per-component caching, and bottom-up level/component compositing (`add`, `subtract`, `mergeHigh`, `mergeLow`, `zeroPlane`).
3. **Zero-Duplication CAM, Export, Shared Commands & MCP Integration (`CAMCore`, `LoftLineKit`, `LoftLineMCP`):** Single `LoftLineKit/ReliefCommands` layer; explicit composite targeting across `OperationFactory`, `OperationEditor`, `Relief3DOperation`, `ReliefProjection`, and `ToolpathTemplate`; exact post-combine triangulated surface transfer into `ReliefHeightmap` (preserving the no-gouge invariant across all 4 combine modes); sheet-scoped two-sided `side(of:in:)` + `machiningJob(for:)`; millimeter binary STL export (`STLExporter`); `PreflightChecks`; `UnitScaling`; and MCP assistant tools + `describe_project`/`DesignPreview` integration.
4. **Native Mac Modeling UI (`LoftLineApp`):** Modeling sidebar tab (Component Tree), live component/model inspector with a new transient `liveReliefEdit` preview/coalescing seam, creation sheets (`Create Shape`, `Two-Rail Sweep`, `Extrude`, `Import Depth Map`), unified 3D view (`3D Model | Toolpath Preview` mode using a Z-up mask-aware `HeightfieldMesh` overload), and optional 2D grayscale relief underlay on the design canvas.

### Explicitly Out of Scope (Deferred)
- **Interactive 3D sculpting brushes** (Smooth, Raise, Lower, Smudge) — **Spec 2**, building directly on Spec 1's CoW `BakedRelief`, Z-up mask-aware `HeightfieldMesh.update(from: ReliefGrid, dirty:)`, and `liveReliefEdit` transient preview seam.
- **Two-sided composite relief modeling** — Spec 1 composite reliefs (`.compositeRelief`) are **single-sided (top-side) only** (see §4.1); standalone `Document.models` (`PlacedModel`) retain full two-sided machining via `ReliefTwoSided.flipped`, and per-side modeling levels (`ReliefLevel.side`) are deferred to a future spec.
- **Cross-platform Tauri `desktop/` UI** — Spec 1 puts all model, compositing, and command logic in `CADCore`/`CAMCore`/`LoftLineKit` so `loftline-cli`, `loftline-core`, and `loftline-mcp` fully read, edit, calculate, and post relief-modeled documents; Tauri UI panels follow separately.
- **Parametric B-Rep solid modeling** (NURBS fillets, constraint-solved 3D sketches, multi-body assemblies, 5-axis toolpaths).

---

## 2. Data Model, Validation & File Format (`CADCore`)

### 2.1 Primary-Sheet Scoping & Legacy `Document.models` Coexistence

`Document` gains one optional field: `public var reliefModel: ReliefModel? = nil` (omitted from JSON when `nil` so pure 2D documents stay minimal), plus computed `public var has3DContent: Bool { !models.isEmpty || (reliefModel?.hasComponents ?? false) }`.

**Clean separation from standalone `Document.models` (zero dual-state, zero legacy regression):**
- `Document.models: [PlacedModel]` remains the authoritative store for standalone imported 3D models targeted by `Relief3DOperation(modelID:)` and two-sided mesh machining. Existing `document.models` readers/writers (`LoftLineDocument.applyPlacement`, `ImportService.importFile`, `RestDependency+Document`, `TemplateService`, `SidebarView`, `CanvasDrawing`) continue working untouched and legacy single-model G-code never changes (note: bottom-side two-sided legacy mesh operations intentionally move into the bottom-side program with `bottomZZero` via the unified `TwoSidedSupport` fix in §4.1).
- `Document.reliefModel: ReliefModel?` is the authoritative store for the Modeling Component Tree.
  - Importing a 3D model from the **Modeling** tab creates a `.mesh(MeshRelief)` component directly in `reliefModel`.
  - Any standalone `PlacedModel` `m` in `Document.models` can be copied into `reliefModel` via one-click **"Add to Relief"** (`ReliefCommands.copyPlacedModelIntoRelief(id:in:)`):
    - Creates a new `ReliefComponent` with a fresh `UUID`, `combineMode = .mergeHigh`, and `MeshRelief(mesh: m.mesh, baseRect: m.footprint, baseHeightZ: max(m.depth - m.zTop, 0))` (leaving the original `PlacedModel` intact unless the user deletes it).
    - If `reliefModel` previously had zero components, initializes `zPlacement.gapAboveModel = m.zTop` (matching `m`'s top depth); if `reliefModel` already has components, leaves `zPlacement` unchanged so existing components do not shift.
  - `ProjectPost.rejectDuplicateIDs(in:)` validates one combined UUID set across `document.models`, `reliefModel.levels`, and `reliefModel.components`, and rejects `ReliefModel.compositeSentinelID`.

**Primary-sheet & non-parked-layer scoping:**
- `Document.reliefModel` belongs strictly to `MaterialSheet.primaryID` (`document.job(ofSheet: MaterialSheet.primaryID)`).
- Vectors referenced by `reliefModel` components must live on active, non-keep-out primary-sheet layers: `ReliefCommands.diagnostics` flags any component referencing a vector on a parked `NestSheets` layer, a clamp/keep-out layer (`NestSheets.swift:74`), or a secondary sheet (so preview and CAM agree), and `strictForCAM == true` throws `CAMError.invalidParameter` naming the component and missing/parked/keep-out vector.
- `ToolpathCalculator` rejects `.compositeRelief` operations or composite projections assigned to a non-primary sheet.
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
    /// Reserved sentinel UUID living in `CADCore` (no CAMCore dependency cycle) used by
    /// `Relief3DParameters.modelID` and `OperationSetup.projectOntoModelID` when targeting the composite relief.
    public static let compositeSentinelID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    public var levels: [ReliefLevel]
    public var resolution: ReliefModelingResolution = .standard
    public var zPlacement: ReliefZPlacement = ReliefZPlacement()

    public var hasComponents: Bool { levels.contains { !$0.components.isEmpty } }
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
/// Copy-on-write binary PNG payload with a deterministic 256-bit SHA-256 content digest computed in
/// pure Swift inside `CADCore` (zero external dependencies) at `init(data:)` and `init(from:)`.
public struct RasterBlob: Codable, Hashable, Sendable {
    private final class Storage: @unchecked Sendable {
        let data: Data
        let digest: (UInt64, UInt64, UInt64, UInt64)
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
    /// Vector-driven sources (`.shape`, `.twoRailSweep`, `.extrude`) enforce identity transform.
    public var transform: ReliefTransform = ReliefTransform()
    /// Overrides the natural height span of the evaluated source when non-nil (> 0).
    /// Ignored when natural span <= 1e-9 (e.g. `.flat`, whose thickness is set via `baseHeight`).
    public var shapeHeight: Double? = nil
    /// Uniform vertical pedestal added under all masked cells of this component (default 0).
    public var baseHeight: Double = 0
    public var tilt: ReliefTilt? = nil
    public var fade: ReliefFade? = nil
    /// Separable Gaussian smooth strength in 0...1 (0 = off). Maps to physical sigma = smoothStrength * 0.25 in (6.35 mm).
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

public struct ReliefTilt: Codable, Hashable, Sendable {
    public var localAnchor: Vec2
    public var localDirectionPoint: Vec2
    /// Tilt angle in degrees, validated in -45...45.
    public var angleDegrees: Double
}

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
        case curved(angleDegrees: Double)  // circular-arc dome rising at 1...89.5 deg
        case angular(angleDegrees: Double) // constant-slope pyramid/prism rising at 1...89.5 deg
        case flat                          // natural profile height = 0; thickness from `baseHeight`
    }
    public enum HeightLimit: Codable, Hashable, Sendable {
        case none
        case limit(Double)      // plateau cap > 0
        case scaleExact(Double) // uniform scale to exact peak height > 0
    }
    public var shapeIDs: [UUID]
    public var profile: Profile
    public var heightLimit: HeightLimit = .none
}

public struct TwoRailSweepRelief: Codable, Hashable, Sendable {
    public struct CrossSectionStation: Codable, Hashable, Sendable {
        public var shapeID: UUID
        public var position: Double? // normalized 0...1 (nil = evenly distributed)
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
    public var png: RasterBlob
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var rect: Rect2
    public var invert: Bool = false
    public var zHeight: Double
}

public struct MeshRelief: Codable, Hashable, Sendable {
    public var mesh: Mesh3D
    public var baseRect: Rect2
    /// Target physical Z height mapped across the mesh's FULL vertex Z bounds `[meshZMin, meshZMax]`
    /// BEFORE rasterization (planar mesh `zSpan <= 1e-12` maps all mesh vertices to `baseHeightZ`).
    public var baseHeightZ: Double
}

public struct BakedRelief: Codable, Hashable, Sendable {
    public var bounds: Rect2
    public var columns: Int
    public var rows: Int
    public var minHeight: Double
    public var maxHeight: Double
    /// Canonical lossless RG8+A8 PNG (columns x rows).
    public var png: RasterBlob
}
```

### 2.4 Canonical Cross-Platform PNG Codec & Compressed + Inflated Bomb Guard (`RasterCodec.swift`, `CStb`)

`RasterCodec.png(width:height:samples:components:)` keeps its existing CMYK `components == 4` behavior untouched. Add three explicit APIs to `RasterCodec` on both macOS and off-Mac:
1. **`RasterCodec.validatePNGStructure(_ data: Data, maxPixels: Int, maxBytes: Int = 64_000_000) -> (width: Int, height: Int)?`**:
   - Pure-Swift pre-decode guard run BEFORE `ImageIO` or `CStb` on BOTH import and project decode:
     - Checks `data.count <= maxBytes`, 8-byte PNG signature, first chunk `IHDR` (length 13), reads UInt32 `width` and `height`.
     - Checks `width > 0`, `height > 0`, `width <= 16_384`, `height <= 16_384`, overflow-checked `width * height <= maxPixels`.
     - Walks PNG chunk headers verifying bounds, `IEND` termination, and total `IDAT` compressed bytes `<= max(65_536, width * height * 8)`.
     - **Inflated-byte bomb guard on macOS:** strips the 2-byte zlib header (validating CMF/FLG check bits) from the **concatenated** `IDAT` stream (since the 2-byte header may span chunks), streams the raw DEFLATE payload through Apple `Compression` (`compression_stream`, `COMPRESSION_ZLIB`) into a fixed 32 KB scratch buffer, and rejects immediately on any decoder error status or if total inflated output exceeds `expectedRawBytes = height * (1 + width * 8) + 64` bytes (stopping `1×1` multi-GB zlib bombs with zero large allocation!).
2. **`RasterCodec.encodeRGBA8PNG(width: Int, height: Int, rgba: [UInt8]) -> Data?`** and **`RasterCodec.decodeRGBA8PNG(from data: Data, maxPixels: Int) -> (width: Int, height: Int, rgba: [UInt8])?`**:
   - `decodeRGBA8PNG` calls `validatePNGStructure` first, then decodes:
     - macOS: reads raw pixel bytes directly from `CGImage.dataProvider?.data` when 8-bit RGBA (bypassing color-profile conversion), falling back to `CGContext(CGColorSpaceCreateDeviceRGB(), premultipliedLast)` only for indexed/other layouts (pinned by a profile-tagged PNG fixture test).
     - Off-Mac (`Sources/CStb/stb.c`): defines thread-local allocation-budgeted `STBI_MALLOC`, `STBI_REALLOC_SIZED`, and `STBI_FREE` macros BEFORE `#include "stb_image.h"` (leaving `Vendor/` completely unedited!) enforcing a strict per-decode cumulative live-byte budget `maxAlloc = max(512_000, width * height * 32)` (covering peak 16-bit RGBA live buffers without rejecting valid noisy 16-bit PNGs, tracking sizes without altering the returned pointer so `cstb_free` remains plain `free()`, and resetting the thread-local budget on every exit including errors) across BOTH `cstb_image_load_rgba_bounded` (8-bit) and `cstb_image_load_16_bounded` (16-bit), stopping `stbi__zexpand` zlib bombs deterministically!
3. **`RasterCodec.importDepthMap16(from data: Data, maxPixels: Int) -> (width: Int, height: Int, rgba16PNG: Data)?`**:
   - Accepts platform-supported source formats (`png/jpg/jpeg/bmp/tif/tiff/gif/webp/heic` on macOS; `png/jpg/jpeg/bmp/gif` off-Mac).
   - Validates headers + compressed/inflated caps BEFORE decoding (`validatePNGStructure` for PNG; `ImageIO` properties on macOS; `cstb_image_info` via `stbi_info_from_memory` off-Mac).
   - Reads un-color-managed 16-bit (or 8-bit `v * 257`) pixel samples and computes exact arithmetic Rec. 709 luminance (`0.2126*R + 0.7152*G + 0.0722*B`), packing into canonical RG8+A8 lossless PNG via `encodeRGBA8PNG`. Once stored in `.loftline`, evaluation is bit-identical across macOS, Linux, and Windows.

### 2.5 Single Throwing `validate()` & Crafted-File Limits

Add `public func validate() throws` on `ReliefModel`, `ReliefLevel`, `ReliefComponent`, `MeshRelief`, `BakedRelief`, and `DepthMapRelief`, called on `init(from:)`, every `ReliefCommands` mutation (UI & MCP), preflight validation, and before `ReliefCompositor` evaluation:
- **Reserved IDs & uniqueness:** Rejects `ReliefModel.compositeSentinelID` on any model, level, or component; `ProjectPost.rejectDuplicateIDs(in:)` checks one combined UUID set across `document.models`, `reliefModel.levels`, and `reliefModel.components`.
- **Collection & memory caps:** `levels.count <= 64`, total `components <= 256`, `crossSections.count <= 32`, total decoded raster pixels across all `BakedRelief` + `DepthMapRelief` components `<= 64_000_000` (overflow-checked).
- **Overflow-safe raster & mesh caps:** `multipliedReportingOverflow(by:)` on `columns * rows <= 8_000_000` (`BakedRelief`), `pixelWidth * pixelHeight <= 16_000_000` (`DepthMapRelief`), `validatePNGStructure` dimensions matching declared fields; `MeshRelief` finite bounded vertices (`|coord| <= 1e6`), valid indices `< vertices.count`, `triangleCount <= 4_500_000` (so a Standard 1M-cell exported STL cleanly re-imports), `baseRect` positive finite, `baseHeightZ >= 0`.
- **Finite magnitude bounds:** All lengths/coordinates/offsets/heights finite with `|x| <= 1e6`; `gapAboveModel >= 0`; `targetThickness > 0`; `shapeHeight > 0`; `smoothStrength ∈ [0, 1]`; `ShapeRelief` angles `∈ [1.0, 89.5]` and `HeightLimit > 0`; `ReliefTransform` `abs(scaleX/Y) ∈ [1e-4, 1e4]` and identity required for vector sources; `ReliefTilt` `angleDegrees ∈ [-45, 45]` and `dist > 1e-6`; `ReliefFade` `percent ∈ [0, 100]` and `dist > 1e-6`; `CrossSectionStation.position ∈ [0, 1]`; `stretchToWidth > 0`.
- **`Relief3DParameters` consistency:** If `target == .model(x)`, require `x == modelID`.

### 2.6 File Format Version 4 & `ToolpathTemplate` Version 3

- **Project format (`3 → 4`):** Bump `LoftLineFile.currentVersion = 4` and `LoftLineProject.currentFormatVersion = 4`; add `3: { _ in }` to `LoftLineFile.migrations`. Regenerate `samples/*.loftline` and harness projects per `AGENTS.md`; update `LoftLineProjectFormatTests` and `IOLoftLineFileTests`.
- **Template format (`2 → 3`):** Bump `ToolpathTemplate.currentFormatVersion = 3` (`Sources/CAMCore/Templates/ToolpathTemplate.swift:47`), extend `decode` (`:155-161`) to upgrade v1 → v2 → v3 cleanly, and update `ToolpathTemplate.resolve` (`:127-128`) so `.compositeRelief` entries check `document.reliefModel != nil` instead of skipping or overwriting `modelID` with `models.first`.
- **Unit Scaling (`Sources/LoftLineKit/UnitScaling.swift`):** `Document.converted(to:)` scales all physical length fields of `reliefModel` by `f`; dimensionless fields (angles, `fade.percent`, `smoothStrength`, `localAnchor`/`localDirectionPoint`) stay invariant.

---

## 3. Canonical Heightfield Engine, Generators & Compositor (`CAMCore`)

### 3.1 Single Canonical Modeled Surface (`ReliefGrid` + `TriangleRasterizer`)

**Fundamental design invariant (matching Vectric Aspire):**
The composite relief is **ALWAYS evaluated globally on the primary sheet's canonical modeling grid `C_full`** (`primaryJob.materialBounds` at `ReliefModel.resolution`: 1M / 2M / 4M target cells, hard cap `columns <= 16_384`, `rows <= 16_384`, overflow-checked `columns * rows <= 8_000_000`). The modeled 3D surface IS the continuous piecewise-linear triangulated surface of `C_full` (each `2×2` cell quad split into 2 triangles, unmasked cells at `z = 0`).
- **3D Model View, STL Export, and CAM (`Relief3DOperation` & `ReliefProjection`) all consume this exact same `C_full` surface!**
- Consequence: cropping to any `boundaryShapeIDs` or `ReliefProjection` window **NEVER** changes `dMax`, `hMax`, `shapeHeight`, `tilt`/`fade` bbox, Gaussian `smooth` halo, or Z datum — two overlapping operations always see the exact same Z height at every XY point!
- **Extracted `TriangleRasterizer` (`Sources/CAMCore/Ops3D/TriangleRasterizer.swift`):** Extracts the zero-allocation exact triangle-box rasterizer from `ReliefHeightmap.swift` for reuse by `ReliefHeightmap.rasterize`, `MeshReliefGenerator`, `TwoRailSweepGenerator`, `ExtrudeReliefGenerator`, and `ReliefCompositor`'s exact surface-to-heightmap transfer.

### 3.2 Parametric Generators (`Sources/CAMCore/ReliefModeling/Generators/`)

Every generator accepts `(source, document, gridSpec, strictForCAM: Bool) throws -> (grid: ReliefGrid, diagnostics: [ReliefDiagnostic])`:
- `strictForCAM == true`: ANY missing, deleted, parked-layer, open (where closed required), degenerate, undecodable, or zero-coverage (non-empty polygon covering zero grid cells at the modeling resolution) input throws `CAMError.invalidParameter(...)` (**fail-closed**).
- `strictForCAM == false` (preview): returns empty grid + structured `ReliefDiagnostic` for the Modeling inspector.

1. **Create Shape (`ShapeReliefGenerator.swift`):**
   - Resolve `shapeIDs` from non-parked primary-sheet shapes; require closed loops; normalize via `Polygon2D.region(fromLoops:)` (even-odd fill rule).
   - Scanline-fill interior cells (`mask = 1` where cell center is inside polygon; if non-empty polygon produces 0 masked cells on `C_full`, `strictForCAM` throws suggesting higher modeling resolution).
   - **Exact Continuous Nearest-Segment Distance Transform (8-SSED upper bound + spatial-grid certification):**
     - Flatten polygon loops into an indexed array of boundary segments `[Segment2]` binned into a 2D spatial grid (plus a compact BVH over the segments).
     - Seed boundary-band cells (within ±1 cell of any segment) with the index of their nearest polygon segment, then run 2-pass 8-SSED segment-ID propagation (re-projecting `pointToSegmentDistSq(cellCenter, segments[s])`) to obtain a tight upper-bound distance `dUpper` at every masked cell.
     - Certify exactness against the segment BVH using `dUpper` as the pruning radius (a ~3-node BVH check that visits only segments strictly closer than `dUpper` — recovering even tiny inward kinks like `(2.49, 0.498) → (2.5, 0.501) → (2.51, 0.502)` that no boundary-band cell center projected onto!).
     - On `y = x/5` with sample `p = (0, 13)`, exact closest point is `(2.5, 0.5)` and `d² = 2.5² + 12.5² = 162.5` (and on `x = 0, p = 2.5`, exact `d² = 6.25`)!
   - Profile mapping (`dMax = max(d)` across full component's masked cells):
     - `.flat`: `h = 0` (thickness from `baseHeight`).
     - `.angular(angle)`: `h = d * tan(angle)`.
     - `.curved(angle)`: `R = dMax / sin(angle)`, `h = sqrt(max(R² - (dMax - d)², 0)) - R * cos(angle)`.
   - `heightLimit`: `.none` unchanged; `.limit(H)` → `min(h, H)`; `.scaleExact(H)` → `h * (H / hMax)` when `hMax > 1e-9`.

2. **Two-Rail Sweep (`TwoRailSweepGenerator.swift`):**
   - Resolve `railAID`, `railBID`, and `crossSections` (1...32 stations). Reject zero-length rails or zero-width cross-sections.
   - Each 2D cross-section maps to `(v, z)` via `v = (p.x - minX) / (maxX - minX) ∈ [0, 1]` and `z = p.y - minY` (highest `z` wins at duplicate `v`).
   - Apply `reverseRailB` and (when both rails are closed and `alignClosedRails == true`) rotate rail B's start vertex nearest rail A's start.
   - **Bounded streaming strip rasterization with post-cap spacing verification:**
     - Compute `N_u = min(16_384, max(2, Int(ceil(maxRailLength / (0.75 * cellSize)))))`, `N_v = min(4_096, max(2, Int(ceil(maxCrossWidth / (0.75 * cellSize)))))`.
     - If `N_u * N_v > 16_000_000`, scale `N_u` and `N_v` proportionally down so `N_u * N_v <= 16_000_000`.
     - **Post-cap spacing check (runs AFTER both per-axis and product caps!):** compute actual `stepU = maxRailLength / Double(N_u)` and `stepV = maxCrossWidth / Double(N_v)`. In `strictForCAM == true`, if `stepU > 2.0 * cellSize || stepV > 2.0 * cellSize`, throw `CAMError.invalidParameter("Sweep rail exceeds sampling budget for accurate relief; simplify or split the rail.")`.
     - Stream ONE strip `(u_k, u_{k+1})` at a time (checking `Task.isCancelled` per strip, `< 128 KB` scratch memory), rasterizing each quad's 2 triangles directly into `ReliefGrid` via `TriangleRasterizer` (max-height + mask).
   - If `fillCenter == true` and both rails are closed nested loops, fill inner-rail interior with inner cross-section endpoint height (keeping max height).

3. **Extrude (`ExtrudeReliefGenerator.swift`):**
   - Resolve `driveRailID` and `crossSectionID` (`reverseCrossSection` mirrors `v → 1 - v`).
   - Sweep along `R(u)` with left normal `N(u) = (-T.y, T.x)`; miter corners (`> 5°`, clamped to `3×` half-width) or fan; stream quad strips via `TriangleRasterizer` under the exact same `<= 16_000_000` quad cap and post-cap spacing check.

4. **Depth-Map (`DepthMapReliefGenerator.swift`):**
   - Decode canonical RG8+A8 PNG via `RasterCodec.decodeRGBA8PNG(from: png.data, maxPixels: 16_000_000)`.
   - Unpack `q = (UInt16(r) << 8) | UInt16(g)`, `norm = Float(q) / 65535.0`, `h = (invert ? (1 - norm) : norm) * Float(zHeight)`, `valid = a >= 128`; resample onto `C_full` over `rect` via mask-renormalized bilinear interpolation (`sum(w*m*h) / sum(w*m)`).

5. **Mesh (`MeshReliefGenerator.swift`):**
   - Read full vertex Z bounds `[zMin, zMax]` of `mesh` BEFORE rasterization (`zSpan = zMax - zMin`).
   - Map every vertex Z: if `zSpan > 1e-12`, `h = (v.z - zMin) / zSpan * baseHeightZ`; if planar (`zSpan <= 1e-12`), `h = baseHeightZ`.
   - Rasterize directly into tight sub-grid via `TriangleRasterizer` (max-height + mask).

6. **Baked (`BakedReliefGenerator.swift`):**
   - Decode `BakedRelief.png` via `RasterCodec.decodeRGBA8PNG(from: png.data, maxPixels: 8_000_000)` (verifying IHDR `(columns, rows)` match first).
   - Unpack `height = minHeight + (Double(q) / 65535.0) * (maxHeight - minHeight)`, `mask = a >= 128 ? 1 : 0`; resample via mask-renormalized bilinear interpolation when grid spec differs.

### 3.3 Modifier Pipeline, Isolated Cache & Exact Post-Combine CAM Transfer (`ReliefCompositor.swift`)

Modifiers apply per component on its full canonical domain in fixed deterministic order:
1. **2D Transform (non-vector sources only):** Pivot around source local bbox center; inverse affine transform with mask-renormalized bilinear sampling (identity is zero-copy).
2. **`shapeHeight`:** If non-nil and natural `maxH - minH > 1e-9`, linearly rescale masked heights so `(maxH - minH) == shapeHeight`.
3. **`tilt`:** Map component-local normalized `localAnchor`/`localDirectionPoint` onto transformed bbox, add `dot(p - anchorWorld, dir) * tan(angleDegrees)` to masked cells.
4. **`fade`:** Map `localAnchor`/`localDirectionPoint` onto transformed bbox, `t = clamp(dot(p - anchorWorld, v) / |v|², 0, 1)`, multiply masked heights by `1 - (percent / 100) * t`.
5. **`baseHeight`:** Add `baseHeight` to masked cells.
6. **`smoothStrength > 0`:** Separable horizontal + vertical masked Gaussian blur with physical `sigmaUnits = smoothStrength * 0.25"` (`6.35 mm`), `sigmaCells = min(32, sigmaUnits / grid.cellSize)`, re-normalizing weights over `mask == 1` neighbors.

#### Cache Isolation (`ReliefEvaluationCache`)
- Keyed by `(component.id, componentContentHash, referencedShapesHash, gridSpec)` (`O(1)` via `RasterBlob.digestHex`).
- Hard ceiling: **128 MB** with LRU eviction and cooperative `Task.isCancelled` checks.
- **Fail-closed guarantee:** Results carrying any `ReliefDiagnostic` are **NEVER cached**, and `strictForCAM == true` evaluates fresh without reading non-strict preview cache entries.

#### Level & Component Compositing (`ReliefCombineMode`)
Composite visible levels bottom-to-top onto `C_full` (`heights = 0, mask = 0`):
- Where `src.mask == 1`:
  - If `dst.mask == 0`: `dst.h = (mode == .subtract ? -src.h : src.h)`, `dst.mask = 1`
  - Else (`dst.mask == 1`): `.add` (`+=`), `.subtract` (`-=`), `.mergeHigh` (`max`), `.mergeLow` (`min`).
- If `zPlacement.zeroPlane == true`: set unmasked cells to `C_full.h = 0, C_full.mask = 1`.
- Validate all finite heights (throw `CAMError.invalidParameter` on any `NaN`/`Inf`).

#### Global Datum & Exact Post-Combine Surface Transfer into `ReliefHeightmap`
1. **Global datum (`ReliefDatum`):**
   - Over `C_full`: require at least one masked cell (else throw `CAMError.noGeometry`).
   - Record `activeMaskedBounds: Rect2` (bounding rectangle of masked cells in `C_full`, or `primaryJob.materialBounds` if `zeroPlane == true`).
   - Anchor unmasked space at `z = 0`: `refMax = max(hMax, 0)`, `refMin = min(hMin, 0)`, `naturalSpan = refMax - refMin`.
   - `span = zPlacement.targetThickness ?? naturalSpan`; `scaleZ = naturalSpan > 1e-9 ? span / naturalSpan : 1.0`.
   - `depth(h) = zPlacement.gapAboveModel + (refMax - h) * scaleZ`; `baseDepth = depth(0)`.
2. **Exact post-combine surface transfer into `ReliefHeightmap(over: area, cellSize: camCS)`:**
   - **Accumulator separation (critical for `.subtract` dishes!):** Initialize the `ReliefHeightmap` depth accumulator array to **`+Double.infinity`** (NOT `baseDepth = depth(0)`, which would block any subtracted dish deeper than `depth(0)` from ever being written!).
   - Stream row-band by row-band ONLY the modeling quads `(mi, mj) .. (mi+1, mj+1)` of `C_full` overlapping `area` (padded by 1 modeling cell, extending edge cells to `primaryJob.materialBounds` so no half-cell edge strip is left uncovered), without allocating a full-board `[PreparedTriangle]` buffer.
   - Convert the 4 quad corners to material depths `d = depth(mask == 1 ? h : 0)`, split into 2 triangles (same diagonal as `exportMesh`), and rasterize directly into the `+infinity`-initialized accumulator via exact cell-square `TriangleRasterizer` (minimum depth anywhere inside each CAM cell square, respecting `Relief3DOperation.cellSize`'s 15M CAM cell budget).
   - After rasterizing all overlapping quads, replace every remaining untouched `+infinity` cell with `baseDepth = depth(0)` (leaving zero infinities for `DropCutter`).
   - **Properties guaranteed:**
     - **Sign-correct across all 4 combine modes** (`.add`, `.subtract`, `.mergeHigh`, `.mergeLow` and level-level `.subtract` all happen on `C_full` before triangulation, and `+infinity` initialization ensures subtracted dishes cut to their true floor `depth(hMin)`!).
     - **Exact zero-gouge against the modeled `C_full` surface** (matching `STLExporter` to machine epsilon, and `HeightfieldMesh` up to its display decimation, even when a narrow modeled rib falls between CAM cell centers!).
     - **100% crop-invariant:** overlapping cropped windows and roughing/finishing/rest operations always read the exact same surface heights!

---

## 4. CAM, STL Export, Shared Commands & MCP Integration

### 4.1 `Relief3DOperation`, Two-Sided Unification, `OperationFactory`/`OperationEditor` & `ReliefProjection`
- Add `public enum ReliefTarget: Codable, Hashable, Sendable { case compositeRelief; case model(UUID) }` and `public var target: ReliefTarget? = nil` on `Relief3DParameters`.
  - `params.effectiveTarget` returns `target ?? .model(modelID)`.
  - `effectiveTarget == .model(id)` reads strictly from `document.models`.
  - `effectiveTarget == .compositeRelief` uses `modelID = ReliefModel.compositeSentinelID`, requires `document.reliefModel != nil`, rejects `params.twoSided != nil` with `CAMError.invalidParameter`, rejects non-primary sheets, defaults machining `region` (when `boundaryShapeIDs` is empty) to `[ReliefRegion.rectangle(activeMaskedBounds)]`, and calls `ReliefCompositor.heightmap(..., strictForCAM: true)`.
  - `Relief3DOperation.restSource` (`:177`) and `OperationEditor.restCandidates` (`:339`) compare `params.effectiveTarget`.
- **Operation Creation & Editor Wiring:**
  - `OperationFactory.make(kind: .relief3D, project:library:shapeIDs:)` (`Sources/LoftLineKit/OperationFactory.swift:132,197`, shared by App, MCP `ToolpathTools.swift:58`, and `CoreService.swift:444`): when `doc.reliefModel?.hasComponents == true`, defaults to `Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief)`; otherwise falls back to `doc.models.first`. `Relief3DParameters.init(from:)` normalizes `modelID = ReliefModel.compositeSentinelID` when `target == .compositeRelief` (and sets `target = .compositeRelief` when `modelID == ReliefModel.compositeSentinelID && target == nil`) so MCP JSON patches setting `target` alone never trip `validate()`.
  - `OperationEditor.swift:53` ("Project onto 3D" picker): visible whenever `doc.has3DContent || setup.projectOntoModelID != nil`, offering `"Composite Relief"` (`ReliefModel.compositeSentinelID`) alongside `doc.models`.
  - `OperationEditor.swift:193` (`Relief3DForm` model picker): offers `"Composite Relief"` (`.compositeRelief`) alongside `doc.models`; hides `"Combine with"` (`additionalModelIDs`) and `"Two-Sided"` controls when `.compositeRelief` is active.
- **Sheet-Scoped Two-Sided Unification (`Sources/LoftLineKit/TwoSidedSupport.swift`):**
  - Add `func side(of op: AnyOperation, in doc: Document) -> JobSide?`:
    - Guard `doc.job.isTwoSided` (else return `.top`).
    - If `case .relief3D(let r) = op`: map `r.params.twoSided?.side` (`.top → .top`, `.bottom → .bottom`, `nil → .top`).
    - Otherwise: return `doc.side(ofShapes: op.setup.shapeIDs)` (preserving `nil` for mixed-side 2D vectors and `.sides` refusal!).
  - `side(of op: AnyOperation) -> JobSide?` calls `side(of: op, in: document)`.
  - `machiningJob(for op: AnyOperation)` (`:18-26`) copies `document`, sets `d.job = document.job(ofSheet: sheetID)`, and calls `side(of: op, in: d)` — guaranteeing bottom-side ops on a two-sided sheet always get `.bottom` and `bottomZZero` even when a single-sided sheet is currently displayed!
- **3D Projection (`ReliefProjection.swift`):**
  - When `setup.projectOntoModelID == ReliefModel.compositeSentinelID`: reject bottom-side or non-primary-sheet toolpaths with `CAMError.invalidParameter`, and project onto `ReliefCompositor.heightmap(..., strictForCAM: true)`. Update `AnyOperation.swift:84` and `OperationWarnings.swift:35,75,145` to recognize `ReliefModel.compositeSentinelID`.
- **Preflight Checks (`Sources/LoftLineKit/PreflightChecks.swift`):**
  - `modelsDeeperThanStock(_ doc: Document)` checks both `doc.models` AND the composite relief `maxDepth` (never clamping!) against `doc.job(ofSheet: MaterialSheet.primaryID).thickness + tol` in both `.materialTop` and `.spoilboard` modes.

### 4.2 Binary STL Export (`Sources/CADCore/IO/STLExporter.swift`)
- `STLExporter.binarySTL(from mesh: Mesh3D, units: LengthUnit) -> Data`: converts vertices to **millimeters** (`units.convert(..., to: .millimeter)`) so `STLImporter(sourceUnits: .millimeter)` round-trips inch and mm documents at exact 1:1 scale.
- `ReliefCompositor.exportMesh(for:document:) -> Mesh3D`: builds a watertight triangulated mesh (top surface + side walls + flat bottom) directly from `C_full`.

### 4.3 Shared Command Layer (`Sources/LoftLineKit/ReliefCommands.swift`)
All relief tree mutations live in `Sources/LoftLineKit/ReliefCommands.swift` (shared by `LoftLineApp`, `LoftLineMCP`, and `CoreService`):
- `ensureReliefModel(in:)` / `copyPlacedModelIntoRelief(id:in:)`
- `addLevel` / `removeLevel` / `reorderLevels` / `updateLevel`
- `addComponent` / `updateComponent` / `removeComponent` / `duplicateComponent` / `moveComponent`
- `updateZPlacement` / `updateResolution`
- `bakeComponent` / `bakeVisible`
- `diagnostics(for: Document)`
- Every mutation validates via `reliefModel.validate()` before returning.

### 4.4 MCP & CLI Integration (`LoftLineMCP`, `LoftLineKit`)
- `loftline-cli` and `loftline-core` calculate & post v4 `.loftline` files with `reliefModel` automatically.
- Update `describe_project` (`Sources/LoftLineMCP/ProjectTools.swift`) to include `reliefModel` summary (levels, components, bounds, composite thickness, modeling cell size, diagnostics) and `DesignPreview` (`Sources/LoftLineMCP/DesignPreview.swift`) to optionally render the 2D grayscale underlay.
- Add 7 MCP tools registered in `AssistantTools.swift` and `LinkToolKind.table` (updating `HelpToolTests.swift` tool count from 22 → 29):
  `relief_summary`, `create_relief_shape`, `create_two_rail_sweep`, `create_relief_extrude`, `manage_relief_level`, `update_relief_component`, `bake_relief`.

---

## 5. Native Mac UI (`LoftLineApp`)

### 5.1 Z-Up Mask-Aware `HeightfieldMesh` & Transient `liveReliefEdit` Seam
- Add a Z-up, mask-aware overload on `HeightfieldMesh` (`Sources/CAMCore/Simulation/HeightfieldMesh.swift`):
  `mutating func update(from grid: ReliefGrid, thickness: Double, zPlacement: ReliefZPlacement, datum: ReliefDatum, dirty: Heightfield.CellRect?, maxVertices: Int, appearance: StockAppearance, unitsPerInch: Double) -> Bool`
- Add a new transient draft property `LoftLineDocument.liveReliefEdit: ReliefModel?` (distinct from `liveOperationEdit` at `:222` which is an undo-merge marker): slider drags mutate `liveReliefEdit` to drive off-main-thread `ReliefPreviewModel` without firing `document.perform`, `VariableLinks.reconcile`, or undo snapshots at 60 Hz; gesture end commits one clean undoable `document.perform` step, clears `liveReliefEdit`, and refreshes the 2D underlay.

### 5.2 Modeling Sidebar Tab, Inspector, Creation Sheets, Unified 3D View & 2D Underlay
- Extend `SidebarTab` (`LoftLineDocument.swift:16-18`) to `.design`, `.modeling`, `.toolpaths` and update `UIHarness.swift:320` to map `"modeling"` to `.modeling`.
- `ModelingSidebarView.swift`: action bar (Create Shape, Two-Rail Sweep, Extrude, Import Depth Map, Import 3D Model, Add Level, Bake Visible), collapsible Level/Component tree (visibility toggle, combine-mode badge, source icon, diagnostic badge, context menu, reorder), "Imported Models" section with one-click "Add to Relief", and Z Placement / Resolution footer (showing exact modeling cell size and deeper-than-stock warning).
- Flat menu item `File ▸ Export 3D Model (STL)…` in `LoftLineCommands.swift`.
- `InspectorView.swift:23`: dispatches to `ReliefComponentInspector` when a relief component is selected.
- Creation sheets (`ReliefCreationSheets.swift`): `CreateShapeSheet`, `TwoRailSweepSheet`, `ExtrudeReliefSheet`, `ImportDepthMapSheet` with live 3D preview via `liveReliefEdit` and single-step undoable commit via `ReliefCommands`.
- Unified 3D view (`Preview3DHost.swift` / `SimulationPreviewView.swift`): segmented switcher **`3D Model | Toolpath Preview`** when `document.has3DContent` is true; `3D Model` mode drives `StockScene` via off-main-thread `ReliefPreviewModel`.
- 2D Canvas (`CanvasDrawing.swift`): `View ▸ Show 3D Relief in 2D` toggle (`showReliefUnderlay`) draws the shaded grayscale composite relief behind vectors.

---

## 6. Verification & Testing Strategy

1. **`CADCoreTests`:**
   - `ReliefModel` JSON round-trip, `formatVersion = 4` encoding, `v1/v2/v3 → v4` migration, `ToolpathTemplate` v2 → v3 migration & `.compositeRelief` resolve.
   - `RasterCodec`: `validatePNGStructure` rejects `1×1` PNG zlib bomb (on BOTH macOS stream-inflate AND off-Mac `STBI_MALLOC` cap), declared-vs-IHDR mismatch, `columns = 4611686018427387904, rows = 4` overflow, and non-PNG data BEFORE pixel decode; `encodeRGBA8PNG`/`decodeRGBA8PNG` bit-exact round-trip (including profile-tagged PNG fixture); `importDepthMap16` 8-bit & 16-bit luminance accuracy.
   - `ReliefModel.validate()`: rejects `1e308`, `NaN`, `Inf`, negative `targetThickness`, zero `scaleX/Y`, `angle = 0` or `90`, `ReliefModel.compositeSentinelID`, conflicting `target`/`modelID`, and invalid `MeshRelief` indices/triangle caps.
   - `STLExporter`: binary STL round-trip through `STLImporter` in **both inches and millimeters** (exact 1:1 scale).
2. **`CAMCoreTests`:**
   - `ShapeReliefGenerator`: exact nearest-segment EDT checks vs brute force on straight edge `x = 0` (`d²(2.5) == 6.25`), slanted edge `y = x/5` at `p = (0, 13)` (`closest = (2.5, 0.5)`, `d² == 162.5` within `1e-5`), AND the shallow inward kink fixture `(2.49, 0.498) → (2.5, 0.501) → (2.51, 0.502)` at `(0, 13)`; circular-disc height & slope at 30°/60°/85°; angular pyramid; `.flat` slab contrast with `zeroPlane == false`; donut/hole even-odd fill; `limit` and `scaleExact`; sub-resolution zero-coverage polygon throws in `strictForCAM`.
   - `TwoRailSweepGenerator` & `ExtrudeReliefGenerator`: cylinder match, tapering width scaling, `reverseRailB` untwisting opposite-wound closed loops, mitered rectangular frame, folded-rail post-cap spacing rejection test (40,960-cell rail with 3-cell width triggers strict spacing error after `N_u` cap).
   - `DepthMapReliefGenerator` & `MeshReliefGenerator`: 16-bit gradient linearity, invert, alpha mask; solid-backed STL and planar mesh Z mapping preserving exact top/bottom heights.
   - `ReliefCompositor`: all 4 combine modes + unmasked transparency + level-level `.subtract`; `.subtract`-only dish with `zeroPlane == false` leaves outside at `depth(0) = gap`; cropped boundary window vs full composite gives identical depths (with off-window peaks, `shapeHeight`, and `smoothStrength > 0`); tilt/fade/baseHeight/physical-sigma Gaussian smooth; cache never serves diagnostic results to `strictForCAM`.
   - `Relief3DOperation` & `ReliefProjection`:
     - Dedicated pinned 3D relief gouge & `GCodeValidator` tests in **both `.materialTop` and `.spoilboard` Z-zero modes** across `.add`, `.subtract`, `.mergeHigh`, and `.mergeLow` — explicitly asserting that a broad `.subtract`-only `0.25"` dish reaches `depth == 0.25"` at its floor and `depth == 0` outside through the finished CAM `ReliefHeightmap` and toolpath (proving the `+infinity` accumulator works and a flat no-op cannot pass!).
     - Sub-CAM-cell raised rib present on `C_full` (narrower than `camCS`) is preserved by exact triangle-box transfer into `ReliefHeightmap`.
     - Deleting a vector after successful calculation fails closed with `CAMError` through both `ToolpathCalculator` and `loftline-cli export`.
     - Legacy `modelID: A` operation produces bit-for-bit unchanged G-code after copying `A` or `B` into `reliefModel` or deleting `B`.
     - Composite rest pass rejects single-model finish source; composite two-sided throws; bottom-side composite projection throws; non-primary-sheet composite op/projection throws.
     - Sheet-scoped `TwoSidedSupport`: bottom-side op on a two-sided sheet calculated & posted while a single-sided sheet is active uses `bottomZZero` (testing both `top = materialTop, bottom = spoilboard` and reverse); mixed-side 2D vectors still refuse with `.sides`.
   - Release performance ratchet: 1M-cell composite of 4 components evaluates `< 150 ms` cold and `< 15 ms` on single-component edit.
3. **`LoftLineKitTests` & `LoftLineMCPTests`:**
   - `OperationFactory.make(kind: .relief3D, ...)` returns `.compositeRelief` when `reliefModel` has components and `models` is empty.
   - `UnitScaling` inch↔mm round-trip of full `ReliefModel`.
   - `ProjectPost.rejectDuplicateIDs(in:)` rejects duplicates across `models`, `levels`, and `components`, and rejects `ReliefModel.compositeSentinelID`.
   - `PreflightChecks.modelsDeeperThanStock` warns against primary-sheet thickness in both Z-zero modes even when a secondary sheet is active.
   - MCP round-trips (`relief_summary`, `create_relief_shape`, `create_two_rail_sweep`, `create_relief_extrude`, `manage_relief_level`, `update_relief_component`, `bake_relief`, `describe_project`) + `HelpToolTests` updated count (29).
4. **`LoftLineAppTests` & UI Harness:**
   - `ModelingSidebarView`, `ReliefComponentInspector`, `OperationEditor` composite pickers, `ReliefPreviewModel`, `liveReliefEdit` undo coalescing, and `harness/scenarios/relief-modeling.json` screenshot & `.ax.txt` check in light & dark mode.

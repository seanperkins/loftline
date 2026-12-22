# Aspire-Style 3D Relief Modeling (Spec 1) Implementation Plan

> **For agentic workers:** Execute track by track using TDD (`swift-testing` via `scripts/test.sh`). Follow the locked spec at `docs/superpowers/specs/2026-12-22-relief-modeling-design.md` (commit `30926d0`, unanimous 4/4 Phase 0 PASS).

**Goal:** Implement Aspire-style non-destructive 3D relief modeling in LoftLine — `CADCore` model/codecs/STL export, `CAMCore` parametric generators/compositor/exact CAM transfer, `LoftLineKit` shared commands/preflight/two-sided unification, `LoftLineMCP` tools, and native macOS `LoftLineApp` modeling UI & harness.

**Architecture:** `Document.reliefModel: ReliefModel?` owns a tree of `ReliefLevel`s and parametric/baked `ReliefComponent`s strictly on `MaterialSheet.primaryID`, leaving standalone `Document.models` untouched. `ReliefCompositor` evaluates a single canonical global heightfield `C_full`, applies modifiers and combine modes globally, and feeds 3D preview (`HeightfieldMesh` Z-up overload), millimeter binary STL export (`STLExporter`), and zero-gouge CAM (`ReliefHeightmap` via row-band streamed `TriangleRasterizer` with `+Double.infinity` accumulator).

**Tech Stack:** Swift 6.0 (SwiftPM-only, macOS 14+, Apple Silicon), `swift-testing` (`import Testing`, `@Test`, `#expect`), Apple `Compression`/`ImageIO` on macOS, `CStb` off-Mac (never edit `Vendor/`), SceneKit/SwiftUI/AppKit for `LoftLineApp`.

**Spec:** `docs/superpowers/specs/2026-12-22-relief-modeling-design.md` (pinned at `30926d0`)

---

## Global Constraints

- **SwiftPM & Build/Test Scripts:** Always build via `scripts/build.sh` and test via `scripts/test.sh` (never bare `swift build`/`swift test`, never write a source file and run tests in the same shell command). Inside a sandboxed shell, set `CLANG_MODULE_CACHE_PATH="$PWD/.tmp/cache" SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.tmp/cache" TMPDIR="$PWD/.tmp/tmp"`.
- **Never edit `Vendor/`.** All `stb` changes go in `Sources/CStb/stb.c` and `Sources/CStb/include/CStb.h`.
- **Machine Safety:** Every Z-related CAM/preflight test covers both `.materialTop` and `.spoilboard` Z-zero modes and passes `GCodeValidator` without weakening checks. `scripts/check-samples.sh` must remain byte-for-byte green on all 48 `.tap` files.
- **No silent regressions:** `Document.models` stays backward-compatible; `RasterCodec.png(..., components: 4)` keeps its existing CMYK behavior untouched.
- **Conventional commits:** One logical commit per task/milestone, green build + tests before committing.

## Review Focus

- Verify `.subtract`-only dishes reach their true floor (`depth(hMin)`) in `ReliefHeightmap` (never blocked by `baseDepth = depth(0)` initialization).
- Verify exact EDT on both slanted edges (`y = x/5` at `(0, 13)` -> `d² = 162.5`) and shallow inward kinks (`(2.49, 0.498) -> (2.5, 0.501) -> (2.51, 0.502)`).
- Verify PNG bomb guards reject `1×1` zlib bombs before pixel allocation on macOS (concatenated IDAT + 2-byte zlib header strip + Adam7 interlace inflate bound) and off-Mac (`STBI_MALLOC` live-byte budget with `malloc_usable_size`/`_msize`).
- Verify MCP `ToolpathTools.patched()` clears `target` when a patch explicitly sets a non-sentinel `modelID` without `target`.
- Verify sheet-scoped `TwoSidedSupport.machiningJob(for:)` uses `bottomZZero` for bottom-side ops on a two-sided sheet even while a single-sided sheet is displayed.

## Tracks

- **Track 1 (`cad-core`):** `CADCore` relief model, `RasterBlob` (pure-Swift SHA-256), `validate()`, `RasterCodec` RGBA8/16-bit PNG & bomb guards, `CStb` bounded loader, `STLExporter`, `LoftLineFile` v4, and `CADCoreTests`.
- **Track 2 (`cam-core`, after: `cad-core`):** `TriangleRasterizer`, `ReliefGrid`, `ReliefBaker`, all 6 parametric generators (`Shape` w/ 8-SSED+BVH, `TwoRailSweep`, `Extrude`, `DepthMap`, `Mesh`, `Baked`), `ReliefCompositor` + bounded LRU cache + exact `+inf` CAM transfer, Z-up `HeightfieldMesh` overload, `Relief3DOperation` & `ReliefProjection` composite targeting, `LoftLineProject` v4, `ToolpathTemplate` v3, and `CAMCoreTests`.
- **Track 3 (`kit-core`, after: `cam-core`):** `LoftLineKit/ReliefCommands`, unified `TwoSidedSupport.side(of:in:)`, `OperationFactory`, `PreflightChecks`, `UnitScaling`, `ProjectPost.rejectDuplicateIDs`, `ToolpathCalculator`, `CoreService`, and `LoftLineKitTests`.
- **Track 4A (`mcp-tools`, after: `kit-core`):** 7 new MCP tools (`relief_summary`, `create_relief_shape`, `create_two_rail_sweep`, `create_relief_extrude`, `manage_relief_level`, `update_relief_component`, `bake_relief`), `ToolpathTools.patched()` retarget fix, `describe_project`, `DesignPreview` relief underlay, `AssistantTools`/`LinkToolKind`, `HelpToolTests` (22 -> 29), and `LoftLineMCPTests`.
- **Track 4B (`mac-ui`, after: `kit-core`):** `LoftLineDocument` (`SidebarTab.modeling`, `liveReliefEdit`, `showReliefUnderlay`), `LoftLineCommands` (Export STL, Show 3D Relief in 2D), `ReliefPreviewModel`, `Preview3DHost`/`SimulationPreviewView` (`3D Model | Toolpath Preview`), `CanvasDrawing` 2D underlay, `ModelingSidebarView`, `ReliefComponentInspector`, `ReliefCreationSheets`, `SidebarView`/`InspectorView`/`OperationEditor`/`OperationForms`, `UIHarness` + `harness/scenarios/relief-modeling.json`, `LoftLineAppTests`, regenerated `samples/` & harness projects, and `docs/PARITY.md` + `docs/DECISIONS.md`.

---

## Track 1: `cad-core` (`CADCore`, `CStb`, `CADCoreTests`)

### Task 1.1: `ReliefModel`, `RasterBlob`, `validate()`, and `Document` integration
**Files:**
- Create: `Sources/CADCore/Model/ReliefModel.swift`
- Modify: `Sources/CADCore/Model/Document.swift`
- Modify: `Sources/CADCore/Persistence/LoftLineFile.swift`
- Create: `Tests/CADCoreTests/ReliefModelTests.swift`
- Modify: `Tests/CADCoreTests/IOLoftLineFileTests.swift`

**Produces:** `ReliefCombineMode`, `ReliefModelingResolution`, `ReliefZPlacement`, `ReliefModel` (including `compositeSentinelID`), `ReliefLevel`, `RasterBlob` (pure-Swift SHA-256 `digestHex`), `ReliefComponent`, `ReliefTransform`, `ReliefTilt`, `ReliefFade`, `ReliefSource` (`ShapeRelief`, `TwoRailSweepRelief`, `ExtrudeRelief`, `DepthMapRelief`, `MeshRelief`, `BakedRelief`), `validate() throws`, `Document.reliefModel`, `Document.has3DContent`, `LoftLineFile.currentVersion = 4` with `3: { _ in }`.

**Steps (TDD):**
1. Write failing tests in `Tests/CADCoreTests/ReliefModelTests.swift` covering: JSON round-trip of all 6 `ReliefSource` cases; `Document.has3DContent` and omitting `reliefModel` when `nil`; `RasterBlob` CoW equality + deterministic SHA-256 `digestHex`; `validate()` rejecting `compositeSentinelID`, `1e308`/`NaN`/`Inf`, negative `targetThickness`/`baseHeightZ`, zero/extreme `scaleX`/`scaleY`, angles outside `[1.0, 89.5]` or `[-45, 45]`, non-identity transform on vector sources, `columns * rows` overflow (`4611686018427387904 * 4`), collection caps (`>64` levels, `>256` components, `>32` cross-sections, `>64M` total raster pixels), and invalid `MeshRelief` indices / `>4_500_000` triangles; `LoftLineFile` v1/v2/v3 -> v4 migration.
2. Run `scripts/test.sh --filter ReliefModelTests` — Expected: fail (types missing).
3. Implement `Sources/CADCore/Model/ReliefModel.swift` (including pure-Swift FIPS 180-4 SHA-256 inside `RasterBlob.Storage` so `CADCore` has zero new dependencies), wire `Document.reliefModel` & `Document.has3DContent` in `Document.swift`, and bump `LoftLineFile.currentVersion = 4` + `3: { _ in }` migration in `LoftLineFile.swift`.
4. Update `Tests/CADCoreTests/IOLoftLineFileTests.swift` for v4.
5. Run `scripts/test.sh --filter CADCoreTests` — Expected: all tests pass.
6. Commit: `feat(cad): add ReliefModel data model, RasterBlob SHA-256, validation, and format v4`.

### Task 1.2: Cross-Platform PNG Codec, Bomb Guards (`RasterCodec`, `CStb`), and Binary `STLExporter`
**Files:**
- Modify: `Sources/CStb/include/CStb.h`
- Modify: `Sources/CStb/stb.c`
- Modify: `Sources/CADCore/IO/RasterCodec.swift`
- Create: `Sources/CADCore/IO/STLExporter.swift`
- Create: `Tests/CADCoreTests/ReliefCodecAndSTLTests.swift`

**Produces:**
- `RasterCodec.validatePNGStructure(_:maxPixels:maxBytes:) -> (width: Int, height: Int)?`
- `RasterCodec.encodeRGBA8PNG(width:height:rgba:) -> Data?`
- `RasterCodec.decodeRGBA8PNG(from:maxPixels:) -> (width: Int, height: Int, rgba: [UInt8])?`
- `RasterCodec.importDepthMap16(from:maxPixels:) -> (width: Int, height: Int, rgba16PNG: Data)?`
- `cstb_image_info`, `cstb_image_load_rgba_bounded`, `cstb_image_load_16_bounded` in `CStb`
- `STLExporter.binarySTL(from:units:) -> Data`

**Details to enforce:**
- Preserve `RasterCodec.png(width:height:samples:components:)` CMYK behavior untouched.
- In `validatePNGStructure`: verify 8-byte PNG signature, `IHDR` length 13, `1...16_384` dims, overflow-checked `width * height <= maxPixels`, chunk walking to `IEND`, total `IDAT` compressed bytes `<= max(65_536, width * height * 8)`. On macOS (`#if canImport(Compression)`), concatenate `IDAT` payloads (bounded by the compressed cap), validate and strip the 2-byte zlib header (`(CMF * 256 + FLG) % 31 == 0`, compression method `CMF & 0x0F == 8`, reject FDICT `FLG & 0x20 != 0` or skip 4-byte dict ID — rejecting FDICT is safest since valid PNGs never set FDICT), stream raw DEFLATE through `compression_stream` (`COMPRESSION_ZLIB`) into a 32 KB scratch buffer, rejecting on `COMPRESSION_STATUS_ERROR` or inflated total exceeding `height * (1 + width * 8) + (interlace == 1 ? height : 0) + 64`.
- In `Sources/CStb/stb.c`: define `_Thread_local` live-byte budget with `STBI_MALLOC`, `STBI_REALLOC_SIZED`, `STBI_FREE` BEFORE `#include "stb_image.h"` using `malloc_usable_size` (Linux) / `_msize` (Windows) / `malloc_size` (Apple if compiled) so returned pointers stay untouched and `cstb_free` remains plain `free()`. Cap = `max(512_000, w * h * 32)`. Reset budget on every exit.
- In `decodeRGBA8PNG` on macOS: read raw pixel bytes from `CGImage.dataProvider?.data` directly when 8-bit 4-channel RGBA (matching exact bytes without ColorSync drift), falling back to `CGContext(CGColorSpaceCreateDeviceRGB(), premultipliedLast)` only for non-RGBA layouts.
- In `STLExporter.binarySTL(from:units:)`: convert vertex coordinates from `units` to `.millimeter`, write standard 80-byte header + UInt32 triangle count + 50-byte little-endian triangle records (computed outward facet normal + 3 Float32 vertices + 2-byte zero attr).

**Steps (TDD):**
1. Write failing tests in `Tests/CADCoreTests/ReliefCodecAndSTLTests.swift`:
   - `validatePNGStructure` rejects `1×1` PNG zlib bomb (craft a real zlib-compressed `1×1` PNG whose IDAT inflates to >1 MB!), declared-vs-IHDR mismatch, `width * height` overflow, truncated/garbage bytes.
   - `encodeRGBA8PNG`/`decodeRGBA8PNG` bit-exact round-trip for RG8+A8 16-bit depth payloads, including a PNG carrying an embedded non-sRGB ICC/gAMA/cHRM profile chunk (proving zero ColorSync corruption).
   - `importDepthMap16` 8-bit and 16-bit gradient luminance accuracy + alpha mask preservation + Adam7 interlaced PNG support.
   - `STLExporter.binarySTL` round-trip through `STLImporter` in BOTH `.inch` and `.millimeter` verifying exact 1:1 bounding box & vertex preservation.
2. Run `scripts/test.sh --filter ReliefCodecAndSTLTests` — Expected: fail.
3. Implement `CStb.h`, `stb.c`, `RasterCodec.swift`, and `STLExporter.swift`, plus wire `validatePNGStructure` dimension check into `BakedRelief.validate()` and `DepthMapRelief.validate()`.
4. Run `scripts/test.sh --filter CADCoreTests` — Expected: all tests pass.
5. Commit: `feat(cad): add cross-platform RGBA8/16-bit PNG codec, bomb guards, and mm STLExporter`.

---

## Track 2: `cam-core` (`CAMCore`, `CAMCoreTests`)

### Task 2.1: Extract `TriangleRasterizer` & Implement `ReliefGrid` + `ReliefBaker`
**Files:**
- Create: `Sources/CAMCore/Ops3D/TriangleRasterizer.swift`
- Modify: `Sources/CAMCore/Ops3D/ReliefHeightmap.swift`
- Create: `Sources/CAMCore/ReliefModeling/ReliefGrid.swift`
- Create: `Sources/CAMCore/ReliefModeling/ReliefBaker.swift`
- Create: `Tests/CAMCoreTests/ReliefGridAndBakerTests.swift`

**Produces:**
- `TriangleRasterizer` (`PreparedTriangle` supporting both min-depth CAM mode and max-height modeling mode, plus row-band streaming helpers).
- `ReliefGridSpec` (derived from `primaryJob.materialBounds` & `ReliefModelingResolution`, overflow-checked `<= 8M` cells), `ReliefGrid` (`heights: [Float]`, `mask: [UInt8]`, `spec`), `ReliefDatum`, `ReliefDiagnostic`.
- `ReliefBaker.bake(_ grid: ReliefGrid) throws -> BakedRelief` & `ReliefBaker.decode(_ baked: BakedRelief) throws -> ReliefGrid`.

**Steps (TDD):**
1. Write failing tests in `Tests/CAMCoreTests/ReliefGridAndBakerTests.swift`: `ReliefGridSpec` resolution sizing & 8M cap; `ReliefBaker` round-trip accuracy (`<= 1/65535` of height span) + exact mask preservation + flat-height (`min == max`) handling + empty-mask handling.
2. Extract `TriangleRasterizer` from `ReliefHeightmap.swift` without altering `ReliefHeightmap` behavior; implement `ReliefGrid.swift` and `ReliefBaker.swift`.
3. Run `scripts/test.sh --filter "ReliefGridAndBakerTests|ReliefHeightmapTests"` — Expected: pass.
4. Commit: `feat(cam): extract TriangleRasterizer and add ReliefGrid + ReliefBaker`.

### Task 2.2: All 6 Parametric Generators (`Shape`, `TwoRailSweep`, `Extrude`, `DepthMap`, `Mesh`, `Baked`)
**Files:**
- Create: `Sources/CAMCore/ReliefModeling/Generators/ReliefGenerator.swift`
- Create: `Sources/CAMCore/ReliefModeling/Generators/ExactPolygonEDT.swift`
- Create: `Sources/CAMCore/ReliefModeling/Generators/ShapeReliefGenerator.swift`
- Create: `Sources/CAMCore/ReliefModeling/Generators/TwoRailSweepGenerator.swift`
- Create: `Sources/CAMCore/ReliefModeling/Generators/ExtrudeReliefGenerator.swift`
- Create: `Sources/CAMCore/ReliefModeling/Generators/DepthMapReliefGenerator.swift`
- Create: `Sources/CAMCore/ReliefModeling/Generators/MeshReliefGenerator.swift`
- Create: `Sources/CAMCore/ReliefModeling/Generators/BakedReliefGenerator.swift`
- Create: `Tests/CAMCoreTests/ReliefGeneratorsTests.swift`

**Produces:** All 6 generators implementing `(source, document, gridSpec, strictForCAM: Bool) throws -> (grid: ReliefGrid, diagnostics: [ReliefDiagnostic])`.

**Details to enforce:**
- `ExactPolygonEDT`: 8-SSED nearest-segment-ID propagation + compact segment BVH certification pruned by `dUpper` (exact on straight edges, slanted `y = x/5` at `(0, 13)` -> `d² = 162.5`, and shallow inward kink `(2.49, 0.498) -> (2.5, 0.501) -> (2.51, 0.502)`).
- `ShapeReliefGenerator`: active non-parked primary-sheet closed vectors only; even-odd region fill; `.curved` (`R = dMax / sin(a)`), `.angular` (`d * tan(a)`), `.flat` (`h = 0`); `.none`/`.limit`/`.scaleExact`; sub-resolution zero-coverage polygon throws `CAMError.invalidParameter` in `strictForCAM == true`.
- `TwoRailSweepGenerator` & `ExtrudeReliefGenerator`: bounded streaming 1-strip-at-a-time rasterization (`N_u <= 16_384`, `N_v <= 4_096`, proportional cap `N_u * N_v <= 16_000_000`), post-cap spacing check (`stepU > 2*cellSize || stepV > 2*cellSize` throws in `strictForCAM`), cooperative `Task.isCancelled` per strip, `reverseRailB`, `alignClosedRails`, `fillCenter`, `scaleHeightWithWidth`, `sweepBetweenSpans`, `miterCorners` (clamp `3×` half-width), `reverseCrossSection`.
- `DepthMapReliefGenerator`, `MeshReliefGenerator` (maps full vertex Z bounds `[zMin, zMax]` before rasterization; planar `zSpan <= 1e-12` -> `baseHeightZ`), `BakedReliefGenerator` (mask-renormalized bilinear resample).

**Steps (TDD):**
1. Write comprehensive failing tests in `Tests/CAMCoreTests/ReliefGeneratorsTests.swift` covering every generator case listed in Spec §6 (including exact EDT brute-force checks on `x = 0`, `y = x/5` at `(0, 13)` -> `d² = 162.5`, kink fixture, 30°/60°/85° circular discs, angular pyramid, flat slab, donut hole, zero-coverage error, cylinder sweep, tapered sweep, `reverseRailB` closed-loop untwist, mitered rectangular extrude, folded 40,960-cell rail post-cap spacing rejection, 16-bit depth map gradient/invert/alpha, solid-backed & planar mesh Z mapping).
2. Run `scripts/test.sh --filter ReliefGeneratorsTests` — Expected: fail.
3. Implement all generator files.
4. Run `scripts/test.sh --filter ReliefGeneratorsTests` — Expected: all pass.
5. Commit: `feat(cam): implement 6 parametric relief generators and exact BVH-certified EDT`.

### Task 2.3: `ReliefCompositor`, Modifiers, Isolated LRU Cache, `HeightfieldMesh` Z-Up Overload & `exportMesh`
**Files:**
- Create: `Sources/CAMCore/ReliefModeling/ReliefModifiers.swift`
- Create: `Sources/CAMCore/ReliefModeling/ReliefEvaluationCache.swift`
- Create: `Sources/CAMCore/ReliefModeling/ReliefCompositor.swift`
- Modify: `Sources/CAMCore/Simulation/HeightfieldMesh.swift`
- Create: `Tests/CAMCoreTests/ReliefCompositorTests.swift`

**Produces:**
- `ReliefCompositor.evaluate(model:document:cache:strictForCAM:) throws -> ReliefCompositeResult` (contains `grid: ReliefGrid`, `datum: ReliefDatum`, `activeMaskedBounds: Rect2`, `diagnostics: [ReliefDiagnostic]`).
- `ReliefCompositor.heightmap(for:document:over:cellSize:strictForCAM:) throws -> ReliefHeightmap` (row-band streamed triangulated transfer of `C_full` quads — extending edge cells to `primaryJob.materialBounds` — into a `+Double.infinity`-initialized accumulator, backfilling remaining `+infinity` cells with `baseDepth = depth(0)`).
- `ReliefCompositor.exportMesh(for:document:) throws -> Mesh3D` (watertight top + walls + flat bottom from `C_full`).
- `HeightfieldMesh.update(from grid: ReliefGrid, thickness: Double, zPlacement: ReliefZPlacement, datum: ReliefDatum, dirty: Heightfield.CellRect?, maxVertices: Int, appearance: StockAppearance, unitsPerInch: Double) -> Bool`.

**Steps (TDD):**
1. Write failing tests in `Tests/CAMCoreTests/ReliefCompositorTests.swift`:
   - All 4 combine modes (`add`, `subtract`, `mergeHigh`, `mergeLow`), unmasked transparency, level-level `.subtract`.
   - `.subtract`-only `0.25"` dish with `zeroPlane == false`: `ReliefHeightmap` reaches `depth == 0.25"` at floor and `depth == 0` outside!
   - Cropped window vs full composite gives identical depths even with off-window peaks, `shapeHeight`, `tilt`, `fade`, and `smoothStrength > 0`.
   - Sub-CAM-cell narrow raised rib on `C_full` preserved in `ReliefHeightmap` via exact triangle-box transfer.
   - Modifier order (`transform` -> `shapeHeight` -> `tilt` -> `fade` -> `baseHeight` -> physical-sigma `smoothStrength`).
   - Cache isolation: diagnostic preview result never cached or served to `strictForCAM == true`; LRU eviction respects 128 MB cap.
   - `HeightfieldMesh.update(from: ReliefGrid, ...)` builds valid finite Z-up mesh + incremental dirty rect update; `exportMesh` builds watertight `Mesh3D`.
   - Performance test: 1M-cell composite of 4 components (assert correctness; verify release speed `< 150 ms` cold / `< 15 ms` incremental edit in release check).
2. Run `scripts/test.sh --filter ReliefCompositorTests` — Expected: fail.
3. Implement `ReliefModifiers.swift`, `ReliefEvaluationCache.swift`, `ReliefCompositor.swift`, and Z-up overload in `HeightfieldMesh.swift`.
4. Run `scripts/test.sh --filter ReliefCompositorTests` — Expected: all pass.
5. Commit: `feat(cam): implement ReliefCompositor, modifiers, LRU cache, exact CAM transfer, and Z-up HeightfieldMesh`.

### Task 2.4: `ReliefTarget`, `Relief3DOperation`, `ReliefProjection`, `LoftLineProject` v4 & `ToolpathTemplate` v3
**Files:**
- Modify: `Sources/CAMCore/Model/Parameters/Parameters3D.swift`
- Modify: `Sources/CAMCore/Ops3D/Relief3DOperation.swift`
- Modify: `Sources/CAMCore/Ops3D/ReliefProjection.swift`
- Modify: `Sources/CAMCore/Model/AnyOperation.swift`
- Modify: `Sources/CAMCore/Model/LoftLineProject.swift`
- Modify: `Sources/CAMCore/Templates/ToolpathTemplate.swift`
- Create: `Tests/CAMCoreTests/ReliefCompositeCAMTests.swift`
- Modify: `Tests/CAMCoreTests/LoftLineProjectFormatTests.swift`

**Produces:**
- `ReliefTarget` enum (`.compositeRelief`, `.model(UUID)`), `Relief3DParameters.target: ReliefTarget?`, `effectiveTarget`, decode normalization in `Relief3DParameters.init(from:)`, `validate()` consistency check.
- `Relief3DOperation` composite targeting (rejects `twoSided != nil`, defaults boundary to `activeMaskedBounds`, compares `effectiveTarget` in `restSource`).
- `ReliefProjection` composite targeting (`ReliefModel.compositeSentinelID`).
- `LoftLineProject.currentFormatVersion = 4`.
- `ToolpathTemplate.currentFormatVersion = 3` (upgrades v1 -> v2 -> v3, preserves `.compositeRelief` in `resolve()` when `document.reliefModel != nil`).

**Steps (TDD):**
1. Write failing tests in `Tests/CAMCoreTests/ReliefCompositeCAMTests.swift`:
   - Full roughing + finishing + rest + `GCodeValidator` tests in BOTH `.materialTop` and `.spoilboard` Z-zero modes across `.add`, `.subtract`, `.mergeHigh`, `.mergeLow`.
   - Broad `.subtract`-only `0.25"` dish toolpath reaches `depth == 0.25"` at floor and `depth == 0` outside (verified in both Z-zero modes through `GCodeValidator`).
   - Deleting a referenced vector fails closed with `CAMError`.
   - Composite rest pass rejects single-model finish source; composite `twoSided != nil` throws; `ReliefProjection` onto composite works and rejects missing `reliefModel`.
   - Legacy `modelID: A` operation produces bit-for-bit identical G-code after adding/deleting `reliefModel` components.
   - `ToolpathTemplate` v2 -> v3 decode + `.compositeRelief` `resolve()`.
2. Update `Tests/CAMCoreTests/LoftLineProjectFormatTests.swift` for v4.
3. Implement changes in `Parameters3D.swift`, `Relief3DOperation.swift`, `ReliefProjection.swift`, `AnyOperation.swift`, `LoftLineProject.swift`, and `ToolpathTemplate.swift`.
4. Run `scripts/test.sh --filter CAMCoreTests` — Expected: all pass.
5. Commit: `feat(cam): wire composite relief into Relief3DOperation, ReliefProjection, format v4, and ToolpathTemplate v3`.

---

## Track 3: `kit-core` (`LoftLineKit`, `LoftLineKitTests`)

### Task 3.1: `ReliefCommands`, Sheet-Scoped `TwoSidedSupport`, `OperationFactory`, `PreflightChecks`, `UnitScaling`, `ProjectPost`, `ToolpathCalculator`, `OperationWarnings` & `CoreService`
**Files:**
- Create: `Sources/LoftLineKit/ReliefCommands.swift`
- Modify: `Sources/LoftLineKit/TwoSidedSupport.swift`
- Modify: `Sources/LoftLineKit/OperationFactory.swift`
- Modify: `Sources/LoftLineKit/PreflightChecks.swift`
- Modify: `Sources/LoftLineKit/UnitScaling.swift`
- Modify: `Sources/LoftLineKit/ProjectPost.swift`
- Modify: `Sources/LoftLineKit/ToolpathCalculator.swift`
- Modify: `Sources/LoftLineKit/OperationWarnings.swift` (check actual path under `Sources/LoftLineKit/` or `Sources/LoftLineApp/`)
- Modify: `Sources/LoftLineKit/CoreService.swift`
- Create: `Tests/LoftLineKitTests/ReliefKitTests.swift`

**Produces:**
- Complete `ReliefCommands` CRUD + `copyPlacedModelIntoRelief` + `bakeComponent`/`bakeVisible` + `diagnostics(for:)` (all validating via `reliefModel.validate()`).
- `LoftLineProject.side(of op: AnyOperation, in doc: Document) -> JobSide?` + fixed `machiningJob(for:)` using op's own sheet-scoped `d`.
- `OperationFactory.make(kind: .relief3D, ...)` defaulting to `.compositeRelief` when `doc.reliefModel?.hasComponents == true`.
- `PreflightChecks.modelsDeeperThanStock` checking composite relief `maxDepth` against `doc.job(ofSheet: MaterialSheet.primaryID).thickness + tol` in both Z-zero modes even when a secondary sheet is active.
- `UnitScaling` converting all physical length fields of `ReliefModel` on inch↔mm switch.
- `ProjectPost.rejectDuplicateIDs(in:)` checking one combined UUID set across `models`, `reliefModel.levels`, and `reliefModel.components`, and rejecting `ReliefModel.compositeSentinelID`.
- `ToolpathCalculator` rejecting `.compositeRelief` operations or composite projections on non-primary sheets or bottom side.

**Steps (TDD):**
1. Write failing tests in `Tests/LoftLineKitTests/ReliefKitTests.swift` covering:
   - All `ReliefCommands` mutations + `copyPlacedModelIntoRelief` (zTop initialization on empty vs non-empty `reliefModel`) + `bakeComponent`/`bakeVisible` + `diagnostics` for missing/parked/keep-out vectors.
   - `OperationFactory.make(kind: .relief3D, ...)` returning `.compositeRelief` when `reliefModel` has components and `models` is empty.
   - `UnitScaling` inch↔mm round-trip of full `ReliefModel`.
   - `ProjectPost.rejectDuplicateIDs` rejecting duplicates across `models`/`levels`/`components` and rejecting `compositeSentinelID`.
   - `PreflightChecks.modelsDeeperThanStock` warning against primary-sheet thickness while a secondary sheet is active (both `.materialTop` and `.spoilboard`).
   - Sheet-scoped `TwoSidedSupport`: bottom-side op on two-sided sheet calculated/posted while single-sided sheet is active uses `bottomZZero` (both `top=materialTop, bottom=spoilboard` and reverse); mixed-side 2D vectors still refuse with `.sides`; bottom-side composite projection throws; non-primary-sheet composite op throws.
2. Run `scripts/test.sh --filter ReliefKitTests` — Expected: fail.
3. Implement all `LoftLineKit` files cleanly.
4. Run `scripts/test.sh --filter LoftLineKitTests` — Expected: all pass.
5. Commit: `feat(kit): add ReliefCommands, sheet-scoped TwoSidedSupport, preflight, scaling, and composite validation`.

---

## Track 4A: `mcp-tools` (`LoftLineMCP`, `LoftLineMCPTests`)

### Task 4A.1: 7 Relief MCP Tools, `patched()` Retarget Fix, `describe_project`, `DesignPreview` & Tests
**Files:**
- Create: `Sources/LoftLineMCP/ReliefTools.swift`
- Modify: `Sources/LoftLineMCP/ToolpathTools.swift`
- Modify: `Sources/LoftLineMCP/ProjectTools.swift`
- Modify: `Sources/LoftLineMCP/DesignPreview.swift`
- Modify: `Sources/LoftLineMCP/AssistantTools.swift`
- Modify: `Sources/LoftLineKit/LinkToolKind.swift` (or wherever `LinkToolKind.table` lives)
- Modify: `Tests/LoftLineMCPTests/HelpToolTests.swift` (tool count 22 -> 29)
- Create: `Tests/LoftLineMCPTests/ReliefToolsTests.swift`

**Details to enforce:**
- `ToolpathTools.patched()`: when `op` is `.relief3D`, if `patch["params"]` explicitly supplies a non-sentinel `modelID` without supplying `target`, remove `target` from `inner["params"]` before decoding so retargeting a composite op to a standalone model succeeds instead of being silently overwritten back to `compositeSentinelID`.
- Register all 7 new tools: `relief_summary`, `create_relief_shape`, `create_two_rail_sweep`, `create_relief_extrude`, `manage_relief_level`, `update_relief_component`, `bake_relief`.
- `describe_project` includes `reliefModel` summary (levels, components, bounds, composite thickness, modeling cell size, diagnostics).
- `DesignPreview` optionally renders 2D grayscale relief underlay when `document.reliefModel?.hasComponents == true`.

**Steps (TDD):**
1. Write failing tests in `Tests/LoftLineMCPTests/ReliefToolsTests.swift` testing all 7 MCP tools end-to-end, `describe_project` relief summary, `update_toolpath` retargeting a composite op to a standalone `modelID` without passing `target`, and `HelpToolTests` count = 29.
2. Implement `ReliefTools.swift` and wire into `ToolpathTools.swift`, `ProjectTools.swift`, `DesignPreview.swift`, `AssistantTools.swift`, `LinkToolKind`.
3. Run `scripts/test.sh --filter LoftLineMCPTests` (note: AF_UNIX socket tests require `BypassSandbox: true` if any fail inside sandbox) — Expected: all pass.
4. Commit: `feat(mcp): add 7 relief modeling MCP tools, describe_project summary, and patched retarget fix`.

---

## Track 4B: `mac-ui` (`LoftLineApp`, `LoftLineAppTests`, `harness/`, `samples/`, `docs/`)

### Task 4B.1: `LoftLineDocument` State, `ReliefPreviewModel`, Unified 3D View & 2D Underlay
**Files:**
- Modify: `Sources/LoftLineApp/App/LoftLineDocument.swift`
- Modify: `Sources/LoftLineApp/App/LoftLineCommands.swift`
- Create: `Sources/LoftLineApp/Preview/ReliefPreviewModel.swift`
- Modify: `Sources/LoftLineApp/App/Preview3DHost.swift`
- Modify: `Sources/LoftLineApp/Preview/SimulationPreviewView.swift`
- Modify: `Sources/LoftLineApp/Canvas/CanvasDrawing.swift`

**Produces:**
- `SidebarTab.modeling`, `selectedReliefComponentID: UUID?`, `selectedReliefLevelID: UUID?`, `liveReliefEdit: ReliefModel?` (transient draft separate from `liveOperationEdit`, coalescing slider drags into one undo step on commit), `showReliefUnderlay: Bool`, `exportCompositeSTL()` (using `STLExporter.binarySTL` via `NSSavePanel`), and `File ▸ Export 3D Model (STL)…` + `View ▸ Show 3D Relief in 2D` menu items.
- Off-main-thread `ReliefPreviewModel` evaluating `ReliefCompositor` with `ReliefEvaluationCache`, updating Z-up `HeightfieldMesh` and 2D grayscale `CGImage` underlay.
- Unified 3D view segmented switcher (`3D Model | Toolpath Preview`) shown when `document.has3DContent`.

### Task 4B.2: Modeling Sidebar, Inspector, Creation Sheets, `OperationEditor` & UI Harness
**Files:**
- Create: `Sources/LoftLineApp/Panels/ModelingSidebarView.swift`
- Create: `Sources/LoftLineApp/Panels/ReliefComponentInspector.swift`
- Create: `Sources/LoftLineApp/Panels/ReliefCreationSheets.swift`
- Modify: `Sources/LoftLineApp/Panels/SidebarView.swift`
- Modify: `Sources/LoftLineApp/Panels/InspectorView.swift`
- Modify: `Sources/LoftLineApp/Panels/OperationEditor.swift`
- Modify: `Sources/LoftLineApp/Panels/OperationForms.swift`
- Modify: `Sources/LoftLineApp/Harness/UIHarness.swift`
- Create: `harness/scenarios/relief-modeling.json`
- Create: `Tests/LoftLineAppTests/ReliefModelingUITests.swift`

**Steps (TDD):**
1. Write tests in `Tests/LoftLineAppTests/ReliefModelingUITests.swift` covering `liveReliefEdit` undo coalescing (multiple transient slider updates produce 0 undo steps, final commit produces exactly 1 undo step), `ModelingSidebarView` / `ReliefComponentInspector` / `OperationEditor` composite picker wiring, `ReliefPreviewModel` off-main-thread evaluation & 2D underlay image generation, and `UIHarness` `"modeling"` tab parsing.
2. Implement Task 4B.1 and Task 4B.2 files.
3. Run `scripts/build.sh` and `scripts/test.sh --filter ReliefModelingUITests` — Expected: pass.
4. Run `scripts/ui.sh relief-modeling --light` and `scripts/ui.sh relief-modeling --dark`, visually inspect PNGs and `.ax.txt` trees.
5. Commit: `feat(app): add Modeling tab, inspector, creation sheets, unified 3D view, 2D underlay, and STL export`.

### Task 4B.3: Regenerate Samples/Harness Projects & Update Docs
**Files:**
- Update: `samples/*.loftline`, `harness/*.loftline` (via `LOFTLINE_WRITE_SAMPLES=1`)
- Modify: `docs/PARITY.md`
- Modify: `docs/DECISIONS.md`

**Steps:**
1. Run `LOFTLINE_WRITE_SAMPLES=1 scripts/test.sh --filter SampleFiles`.
2. In a separate run: `LOFTLINE_WRITE_SAMPLES=1 scripts/test.sh --filter HarnessProjects`.
3. Run `scripts/check-samples.sh` — Expected: all 48 `.tap` files match byte-for-byte!
4. Update `docs/PARITY.md` (3D relief modeling parity entries) and `docs/DECISIONS.md` (canonical global `C_full` surface, `+inf` CAM accumulator, pure-Swift SHA-256 `RasterBlob`, cross-platform RG8+A8 PNG).
5. Commit: `chore: regenerate v4 samples/harness projects and update PARITY.md + DECISIONS.md`.

---

## Final Verification Gate

1. Cold cross-vendor Phase 2 diff panel via `thebees panel spawn --base origin/main --invariants .tmp/briefs/plan-invariants.md`.
2. Fix any Critical/Important findings with TDD, re-verify via `thebees panel reverify` until `thebees verdicts --sha <head>` exits `0`, then retire panel with `thebees done`.
3. Run `scripts/build.sh`, full `scripts/test.sh`, `scripts/check-samples.sh`, release performance check (`scripts/test.sh -c release --filter ReliefCompositorTests`), and `scripts/ui.sh relief-modeling --light` & `--dark`.
4. Clean up `.tmp/` scratch files and report results + commit SHAs.

import Foundation

/// How a relief component or level combines with the relief surface beneath it.
public enum ReliefCombineMode: String, Codable, Hashable, CaseIterable, Sendable {
    /// Emboss onto the underlying surface (`base + component`).
    case add
    /// Carve recess into the underlying surface (`base - component`).
    case subtract
    /// Blend keeping the higher surface (`max(base, component)`).
    case mergeHigh
    /// Blend keeping the lower surface (`min(base, component)`).
    case mergeLow

    public var displayName: String {
        switch self {
        case .add: return "Add (+)"
        case .subtract: return "Subtract (−)"
        case .mergeHigh: return "Merge High"
        case .mergeLow: return "Merge Low"
        }
    }
}

/// Modeling grid resolution across the primary sheet's material bounds.
public enum ReliefModelingResolution: String, Codable, Hashable, CaseIterable, Sendable {
    case standard   // ~1,000,000 target cells
    case high       // ~2,000,000 target cells
    case veryHigh   // ~4,000,000 target cells

    public var targetCells: Int {
        switch self {
        case .standard: return 1_000_000
        case .high: return 2_000_000
        case .veryHigh: return 4_000_000
        }
    }

    public var displayName: String {
        switch self {
        case .standard: return "Standard (~1M cells)"
        case .high: return "High (~2M cells)"
        case .veryHigh: return "Very High (~4M cells)"
        }
    }
}

/// Vertical placement of the composite relief inside the primary sheet's stock thickness.
public struct ReliefZPlacement: Codable, Hashable, Sendable {
    /// Gap between the material top and the highest point (`refMax`) of the composite relief (`>= 0`).
    public var gapAboveModel: Double = 0
    /// Optional explicit total thickness (`> 0`) for the composite relief span; `nil` uses natural span.
    public var targetThickness: Double? = nil
    /// When true, adds a zero-height plane (`z = 0`) across the full primary job bounds before Z mapping.
    public var zeroPlane: Bool = false

    public init(gapAboveModel: Double = 0, targetThickness: Double? = nil, zeroPlane: Bool = false) {
        self.gapAboveModel = gapAboveModel
        self.targetThickness = targetThickness
        self.zeroPlane = zeroPlane
    }
}

/// Copy-on-write binary PNG payload with a deterministic 256-bit SHA-256 content digest computed
/// in pure Swift inside `CADCore` (zero external dependencies) at `init(data:)` and `init(from:)`.
public struct RasterBlob: Codable, Hashable, Sendable {
    private final class Storage: @unchecked Sendable {
        let data: Data
        let digest: (UInt64, UInt64, UInt64, UInt64)
        let digestHex: String

        init(data: Data) {
            self.data = data
            let words = Self.sha256Words(data)
            self.digest = words
            self.digestHex = Self.formatHex(words)
        }

        private static let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
        ]

        @inline(__always)
        private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

        /// Pure-Swift FIPS 180-4 SHA-256 returning 4 big-endian UInt64 words.
        static func sha256Words(_ data: Data) -> (UInt64, UInt64, UInt64, UInt64) {
            var h0: UInt32 = 0x6a09e667
            var h1: UInt32 = 0xbb67ae85
            var h2: UInt32 = 0x3c6ef372
            var h3: UInt32 = 0xa54ff53a
            var h4: UInt32 = 0x510e527f
            var h5: UInt32 = 0x9b05688c
            var h6: UInt32 = 0x1f83d9ab
            var h7: UInt32 = 0x5be0cd19

            var w = [UInt32](repeating: 0, count: 64)

            func processBlock(_ ptr: UnsafePointer<UInt8>) {
                for i in 0..<16 {
                    let o = i * 4
                    w[i] = (UInt32(ptr[o]) << 24)
                        | (UInt32(ptr[o + 1]) << 16)
                        | (UInt32(ptr[o + 2]) << 8)
                        | UInt32(ptr[o + 3])
                }
                for i in 16..<64 {
                    let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                    let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                    w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
                }

                var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7
                for i in 0..<64 {
                    let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                    let ch = (e & f) ^ ((~e) & g)
                    let t1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
                    let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                    let maj = (a & b) ^ (a & c) ^ (b & c)
                    let t2 = s0 &+ maj

                    h = g; g = f; f = e
                    e = d &+ t1
                    d = c; c = b; b = a
                    a = t1 &+ t2
                }
                h0 = h0 &+ a; h1 = h1 &+ b; h2 = h2 &+ c; h3 = h3 &+ d
                h4 = h4 &+ e; h5 = h5 &+ f; h6 = h6 &+ g; h7 = h7 &+ h
            }

            let count = data.count
            let fullBlocks = count / 64
            let rem = count - fullBlocks * 64

            data.withUnsafeBytes { raw in
                let base = raw.bindMemory(to: UInt8.self).baseAddress
                if let base {
                    for b in 0..<fullBlocks {
                        processBlock(base.advanced(by: b * 64))
                    }
                }
                var tail = [UInt8](repeating: 0, count: 128)
                if let base, rem > 0 {
                    for i in 0..<rem { tail[i] = base[fullBlocks * 64 + i] }
                }
                tail[rem] = 0x80
                let tailBlocks = rem < 56 ? 1 : 2
                let bitLen = UInt64(count) &* 8
                let lenOffset = tailBlocks * 64 - 8
                for i in 0..<8 {
                    tail[lenOffset + i] = UInt8((bitLen >> UInt64((7 - i) * 8)) & 0xFF)
                }
                tail.withUnsafeBufferPointer { buf in
                    guard let p = buf.baseAddress else { return }
                    processBlock(p)
                    if tailBlocks == 2 { processBlock(p.advanced(by: 64)) }
                }
            }

            return (
                (UInt64(h0) << 32) | UInt64(h1),
                (UInt64(h2) << 32) | UInt64(h3),
                (UInt64(h4) << 32) | UInt64(h5),
                (UInt64(h6) << 32) | UInt64(h7)
            )
        }

        private static func formatHex(_ w: (UInt64, UInt64, UInt64, UInt64)) -> String {
            let hexChars = Array("0123456789abcdef".utf8)
            var out = [UInt8](repeating: 0, count: 64)
            let words = [w.0, w.1, w.2, w.3]
            for (wi, word) in words.enumerated() {
                for nibble in 0..<16 {
                    let shift = UInt64((15 - nibble) * 4)
                    out[wi * 16 + nibble] = hexChars[Int((word >> shift) & 0xF)]
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    private var storage: Storage

    public var data: Data { storage.data }
    public var digestHex: String { storage.digestHex }

    public init(data: Data) {
        self.storage = Storage(data: data)
    }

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

/// 2D affine transform applied to non-vector relief sources (`.depthMap`, `.mesh`, `.baked`),
/// pivoted around the source's local bounding-box center.
public struct ReliefTransform: Codable, Hashable, Sendable {
    public var offset: Vec2 = .zero
    public var scaleX: Double = 1
    public var scaleY: Double = 1
    public var rotationDegrees: Double = 0
    public var mirrorX: Bool = false
    public var mirrorY: Bool = false

    public init(offset: Vec2 = .zero, scaleX: Double = 1, scaleY: Double = 1,
                rotationDegrees: Double = 0, mirrorX: Bool = false, mirrorY: Bool = false) {
        self.offset = offset
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.rotationDegrees = rotationDegrees
        self.mirrorX = mirrorX
        self.mirrorY = mirrorY
    }

    public var isIdentity: Bool {
        offset == .zero && scaleX == 1 && scaleY == 1 && rotationDegrees == 0 && !mirrorX && !mirrorY
    }
}

/// Linear plane tilt applied to a component's masked cells in component-local normalized coordinates.
public struct ReliefTilt: Codable, Hashable, Sendable {
    public var localAnchor: Vec2
    public var localDirectionPoint: Vec2
    /// Tilt angle in degrees, validated in `-45...45`.
    public var angleDegrees: Double

    public init(localAnchor: Vec2, localDirectionPoint: Vec2, angleDegrees: Double) {
        self.localAnchor = localAnchor
        self.localDirectionPoint = localDirectionPoint
        self.angleDegrees = angleDegrees
    }
}

/// Linear height fade applied to a component's masked cells in component-local normalized coordinates.
public struct ReliefFade: Codable, Hashable, Sendable {
    public var localAnchor: Vec2
    public var localDirectionPoint: Vec2
    /// Percentage reduction at `localDirectionPoint` (`0...100`).
    public var percent: Double

    public init(localAnchor: Vec2, localDirectionPoint: Vec2, percent: Double) {
        self.localAnchor = localAnchor
        self.localDirectionPoint = localDirectionPoint
        self.percent = percent
    }
}

/// Parametric vector-driven relief created from closed 2D vectors ("Create Shape").
public struct ShapeRelief: Codable, Hashable, Sendable {
    public enum Profile: Codable, Hashable, Sendable {
        /// Circular-arc dome rising from the boundary at `angleDegrees` (`1...89.5`).
        case curved(angleDegrees: Double)
        /// Constant-slope pyramid/prism rising at `angleDegrees` (`1...89.5`).
        case angular(angleDegrees: Double)
        /// Flat profile (`h = 0`; slab thickness comes from `baseHeight`).
        case flat
    }

    public enum HeightLimit: Codable, Hashable, Sendable {
        case none
        case limit(Double)      // plateau cap > 0
        case scaleExact(Double) // uniform scale to exact peak height > 0
    }

    public var shapeIDs: [UUID]
    public var profile: Profile
    public var heightLimit: HeightLimit = .none

    public init(shapeIDs: [UUID], profile: Profile, heightLimit: HeightLimit = .none) {
        self.shapeIDs = shapeIDs
        self.profile = profile
        self.heightLimit = heightLimit
    }
}

/// Two-rail sweep parametric relief.
public struct TwoRailSweepRelief: Codable, Hashable, Sendable {
    public struct CrossSectionStation: Codable, Hashable, Sendable {
        public var shapeID: UUID
        /// Normalized position along the rails (`0...1`), or `nil` for even distribution.
        public var position: Double?

        public init(shapeID: UUID, position: Double? = nil) {
            self.shapeID = shapeID
            self.position = position
        }
    }

    public var railAID: UUID
    public var railBID: UUID
    public var crossSections: [CrossSectionStation]
    public var scaleHeightWithWidth: Bool = true
    public var reverseRailB: Bool = false
    public var alignClosedRails: Bool = true
    public var fillCenter: Bool = false

    public init(railAID: UUID, railBID: UUID, crossSections: [CrossSectionStation],
                scaleHeightWithWidth: Bool = true,
                reverseRailB: Bool = false, alignClosedRails: Bool = true, fillCenter: Bool = false) {
        self.railAID = railAID
        self.railBID = railBID
        self.crossSections = crossSections
        self.scaleHeightWithWidth = scaleHeightWithWidth
        self.reverseRailB = reverseRailB
        self.alignClosedRails = alignClosedRails
        self.fillCenter = fillCenter
    }
}

/// Single-rail profile extrusion relief.
public struct ExtrudeRelief: Codable, Hashable, Sendable {
    public var driveRailID: UUID
    public var crossSectionID: UUID
    public var stretchToWidth: Double? = nil
    public var miterCorners: Bool = true
    public var reverseCrossSection: Bool = false

    public init(driveRailID: UUID, crossSectionID: UUID, stretchToWidth: Double? = nil,
                miterCorners: Bool = true, reverseCrossSection: Bool = false) {
        self.driveRailID = driveRailID
        self.crossSectionID = crossSectionID
        self.stretchToWidth = stretchToWidth
        self.miterCorners = miterCorners
        self.reverseCrossSection = reverseCrossSection
    }
}

/// Canonical 16-bit depth-map relief stored as lossless RG8+A8 PNG.
public struct DepthMapRelief: Codable, Hashable, Sendable {
    public var png: RasterBlob
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var rect: Rect2
    public var invert: Bool = false
    public var zHeight: Double

    public init(png: RasterBlob, pixelWidth: Int, pixelHeight: Int, rect: Rect2,
                invert: Bool = false, zHeight: Double) {
        self.png = png
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.rect = rect
        self.invert = invert
        self.zHeight = zHeight
    }
}

/// Imported 3D mesh relief rasterized onto the modeling grid.
public struct MeshRelief: Codable, Hashable, Sendable {
    public var mesh: Mesh3D
    public var baseRect: Rect2
    /// Target physical Z height mapped across the mesh's full vertex Z bounds `[meshZMin, meshZMax]`
    /// before rasterization (planar mesh `zSpan <= 1e-12` maps all vertices to `baseHeightZ`).
    public var baseHeightZ: Double

    public init(mesh: Mesh3D, baseRect: Rect2, baseHeightZ: Double) {
        self.mesh = mesh
        self.baseRect = baseRect
        self.baseHeightZ = baseHeightZ
    }
}

/// Baked 16-bit quantized heightfield stored as canonical lossless RG8+A8 PNG.
public struct BakedRelief: Codable, Hashable, Sendable {
    public var bounds: Rect2
    public var columns: Int
    public var rows: Int
    public var minHeight: Double
    public var maxHeight: Double
    public var png: RasterBlob

    public init(bounds: Rect2, columns: Int, rows: Int, minHeight: Double, maxHeight: Double, png: RasterBlob) {
        self.bounds = bounds
        self.columns = columns
        self.rows = rows
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.png = png
    }
}

/// Source geometry or raster payload for a `ReliefComponent`.
public enum ReliefSource: Codable, Hashable, Sendable {
    case shape(ShapeRelief)
    case twoRailSweep(TwoRailSweepRelief)
    case extrude(ExtrudeRelief)
    case depthMap(DepthMapRelief)
    case mesh(MeshRelief)
    case baked(BakedRelief)

    public var isVectorDriven: Bool {
        switch self {
        case .shape, .twoRailSweep, .extrude: return true
        case .depthMap, .mesh, .baked: return false
        }
    }

    /// All 2D vector shape IDs referenced by this source.
    public var referencedShapeIDs: [UUID] {
        switch self {
        case .shape(let s): return s.shapeIDs
        case .twoRailSweep(let s): return [s.railAID, s.railBID] + s.crossSections.map(\.shapeID)
        case .extrude(let e): return [e.driveRailID, e.crossSectionID]
        case .depthMap, .mesh, .baked: return []
        }
    }
}

/// One component in the 3D relief component tree.
public struct ReliefComponent: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var isVisible: Bool = true
    public var combineMode: ReliefCombineMode = .add
    public var source: ReliefSource
    public var transform: ReliefTransform = ReliefTransform()
    public var shapeHeight: Double? = nil
    public var baseHeight: Double = 0
    public var tilt: ReliefTilt? = nil
    public var fade: ReliefFade? = nil
    /// Separable Gaussian smooth strength in `0...1` (0 = off). Maps to physical `sigma = smoothStrength * 0.25"` (6.35 mm).
    public var smoothStrength: Double = 0

    public init(id: UUID = UUID(), name: String, isVisible: Bool = true,
                combineMode: ReliefCombineMode = .add, source: ReliefSource,
                transform: ReliefTransform = ReliefTransform(), shapeHeight: Double? = nil,
                baseHeight: Double = 0, tilt: ReliefTilt? = nil, fade: ReliefFade? = nil,
                smoothStrength: Double = 0) {
        self.id = id
        self.name = name
        self.isVisible = isVisible
        self.combineMode = combineMode
        self.source = source
        self.transform = transform
        self.shapeHeight = shapeHeight
        self.baseHeight = baseHeight
        self.tilt = tilt
        self.fade = fade
        self.smoothStrength = smoothStrength
    }
}

/// A grouping level in the 3D relief component tree.
public struct ReliefLevel: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var isVisible: Bool = true
    public var combineMode: ReliefCombineMode = .add
    public var components: [ReliefComponent] = []

    public init(id: UUID = UUID(), name: String, isVisible: Bool = true,
                combineMode: ReliefCombineMode = .add, components: [ReliefComponent] = []) {
        self.id = id
        self.name = name
        self.isVisible = isVisible
        self.combineMode = combineMode
        self.components = components
    }
}

/// Authoritative 3D Relief Component Tree stored on `Document.reliefModel` (primary sheet only).
public struct ReliefModel: Codable, Hashable, Sendable {
    /// Reserved sentinel UUID in `CADCore` used by `Relief3DParameters.modelID` and
    /// `OperationSetup.projectOntoModelID` when targeting the composite relief.
    public static let compositeSentinelID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    public static let maxLevels = 64
    public static let maxComponents = 256
    public static let maxCrossSections = 32
    public static let maxTotalRasterPixels = 64_000_000
    public static let maxBakedPixels = 8_000_000
    public static let maxDepthMapPixels = 16_000_000
    public static let maxMeshTriangles = 4_500_000
    public static let maxMagnitude = 1e6

    public var levels: [ReliefLevel]
    public var resolution: ReliefModelingResolution = .standard
    public var zPlacement: ReliefZPlacement = ReliefZPlacement()

    public var hasComponents: Bool { levels.contains { !$0.components.isEmpty } }

    public var allComponents: [ReliefComponent] { levels.flatMap(\.components) }

    public init(levels: [ReliefLevel] = [ReliefLevel(name: "Level 1")],
                resolution: ReliefModelingResolution = .standard,
                zPlacement: ReliefZPlacement = ReliefZPlacement()) {
        self.levels = levels
        self.resolution = resolution
        self.zPlacement = zPlacement
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.levels = try c.decode([ReliefLevel].self, forKey: .levels)
        self.resolution = try c.decodeIfPresent(ReliefModelingResolution.self, forKey: .resolution) ?? .standard
        self.zPlacement = try c.decodeIfPresent(ReliefZPlacement.self, forKey: .zPlacement) ?? ReliefZPlacement()
        try validate()
    }
}

// MARK: - Validation

private func requireFiniteBound(_ value: Double, name: String, maxMag: Double = ReliefModel.maxMagnitude) throws {
    guard value.isFinite, abs(value) <= maxMag else {
        throw LoftLineIOError.malformed("Relief \(name) must be finite and within ±\(maxMag).")
    }
}

private func requirePositiveRect(_ rect: Rect2, name: String) throws {
    try requireFiniteBound(rect.min.x, name: "\(name).min.x")
    try requireFiniteBound(rect.min.y, name: "\(name).min.y")
    try requireFiniteBound(rect.max.x, name: "\(name).max.x")
    try requireFiniteBound(rect.max.y, name: "\(name).max.y")
    guard rect.width > 1e-9, rect.height > 1e-9 else {
        throw LoftLineIOError.malformed("Relief \(name) must have positive finite width and height.")
    }
}

extension DepthMapRelief {
    public func validate() throws {
        guard pixelWidth > 0, pixelHeight > 0, pixelWidth <= 16_384, pixelHeight <= 16_384 else {
            throw LoftLineIOError.malformed("Depth-map dimensions (\(pixelWidth)x\(pixelHeight)) out of range.")
        }
        let (pixels, overflow) = pixelWidth.multipliedReportingOverflow(by: pixelHeight)
        guard !overflow, pixels <= ReliefModel.maxDepthMapPixels else {
            throw LoftLineIOError.malformed("Depth-map pixel count exceeds \(ReliefModel.maxDepthMapPixels).")
        }
        try requirePositiveRect(rect, name: "depthMap.rect")
        try requireFiniteBound(zHeight, name: "depthMap.zHeight")
        guard zHeight > 0 else {
            throw LoftLineIOError.malformed("Depth-map zHeight must be > 0.")
        }
        guard let dims = RasterCodec.validatePNGStructure(png.data, maxPixels: ReliefModel.maxDepthMapPixels),
              dims.width == pixelWidth, dims.height == pixelHeight else {
            throw LoftLineIOError.malformed("Depth-map PNG is invalid or does not match declared \(pixelWidth)x\(pixelHeight) dimensions.")
        }
    }
}

extension MeshRelief {
    public func validate() throws {
        try requirePositiveRect(baseRect, name: "mesh.baseRect")
        try requireFiniteBound(baseHeightZ, name: "mesh.baseHeightZ")
        guard baseHeightZ >= 0 else {
            throw LoftLineIOError.malformed("MeshRelief baseHeightZ must be >= 0.")
        }
        guard mesh.indices.count % 3 == 0 else {
            throw LoftLineIOError.malformed("MeshRelief indices count must be a multiple of 3.")
        }
        guard mesh.triangleCount <= ReliefModel.maxMeshTriangles else {
            throw LoftLineIOError.malformed("MeshRelief triangle count (\(mesh.triangleCount)) exceeds \(ReliefModel.maxMeshTriangles).")
        }
        let vCount = mesh.vertices.count
        for v in mesh.vertices {
            guard v.x.isFinite, v.y.isFinite, v.z.isFinite,
                  abs(v.x) <= ReliefModel.maxMagnitude,
                  abs(v.y) <= ReliefModel.maxMagnitude,
                  abs(v.z) <= ReliefModel.maxMagnitude else {
                throw LoftLineIOError.malformed("MeshRelief contains a non-finite or out-of-bounds vertex.")
            }
        }
        for idx in mesh.indices {
            guard Int(idx) < vCount else {
                throw LoftLineIOError.malformed("MeshRelief index \(idx) out of bounds for \(vCount) vertices.")
            }
        }
    }
}

extension BakedRelief {
    public func validate() throws {
        guard columns > 0, rows > 0, columns <= 16_384, rows <= 16_384 else {
            throw LoftLineIOError.malformed("BakedRelief dimensions (\(columns)x\(rows)) out of range.")
        }
        let (pixels, overflow) = columns.multipliedReportingOverflow(by: rows)
        guard !overflow, pixels <= ReliefModel.maxBakedPixels else {
            throw LoftLineIOError.malformed("BakedRelief pixel count exceeds \(ReliefModel.maxBakedPixels).")
        }
        try requirePositiveRect(bounds, name: "baked.bounds")
        try requireFiniteBound(minHeight, name: "baked.minHeight")
        try requireFiniteBound(maxHeight, name: "baked.maxHeight")
        guard maxHeight >= minHeight else {
            throw LoftLineIOError.malformed("BakedRelief maxHeight must be >= minHeight.")
        }
        guard let dims = RasterCodec.validatePNGStructure(png.data, maxPixels: ReliefModel.maxBakedPixels),
              dims.width == columns, dims.height == rows else {
            throw LoftLineIOError.malformed("BakedRelief PNG is invalid or does not match declared \(columns)x\(rows) dimensions.")
        }
    }
}

extension ReliefComponent {
    public func validate() throws {
        guard id != ReliefModel.compositeSentinelID else {
            throw LoftLineIOError.malformed("ReliefComponent uses reserved compositeSentinelID.")
        }
        try requireFiniteBound(baseHeight, name: "baseHeight")
        if let sh = shapeHeight {
            try requireFiniteBound(sh, name: "shapeHeight")
            guard sh > 0 else { throw LoftLineIOError.malformed("Relief shapeHeight must be > 0.") }
        }
        guard smoothStrength.isFinite, smoothStrength >= 0, smoothStrength <= 1 else {
            throw LoftLineIOError.malformed("Relief smoothStrength must be in 0...1.")
        }
        try requireFiniteBound(transform.offset.x, name: "transform.offset.x")
        try requireFiniteBound(transform.offset.y, name: "transform.offset.y")
        try requireFiniteBound(transform.rotationDegrees, name: "transform.rotationDegrees")
        guard transform.scaleX.isFinite, abs(transform.scaleX) >= 1e-4, abs(transform.scaleX) <= 1e4,
              transform.scaleY.isFinite, abs(transform.scaleY) >= 1e-4, abs(transform.scaleY) <= 1e4 else {
            throw LoftLineIOError.malformed("Relief transform scale must be in 1e-4...1e4.")
        }
        if source.isVectorDriven, !transform.isIdentity {
            throw LoftLineIOError.malformed("Vector-driven relief components must have an identity transform.")
        }
        if let tilt {
            try requireFiniteBound(tilt.localAnchor.x, name: "tilt.localAnchor.x")
            try requireFiniteBound(tilt.localAnchor.y, name: "tilt.localAnchor.y")
            try requireFiniteBound(tilt.localDirectionPoint.x, name: "tilt.localDirectionPoint.x")
            try requireFiniteBound(tilt.localDirectionPoint.y, name: "tilt.localDirectionPoint.y")
            guard tilt.angleDegrees.isFinite, tilt.angleDegrees >= -45, tilt.angleDegrees <= 45 else {
                throw LoftLineIOError.malformed("Relief tilt angleDegrees must be in -45...45.")
            }
            guard tilt.localAnchor.distance(to: tilt.localDirectionPoint) > 1e-6 else {
                throw LoftLineIOError.malformed("Relief tilt anchor and direction point must be distinct.")
            }
        }
        if let fade {
            try requireFiniteBound(fade.localAnchor.x, name: "fade.localAnchor.x")
            try requireFiniteBound(fade.localAnchor.y, name: "fade.localAnchor.y")
            try requireFiniteBound(fade.localDirectionPoint.x, name: "fade.localDirectionPoint.x")
            try requireFiniteBound(fade.localDirectionPoint.y, name: "fade.localDirectionPoint.y")
            guard fade.percent.isFinite, fade.percent >= 0, fade.percent <= 100 else {
                throw LoftLineIOError.malformed("Relief fade percent must be in 0...100.")
            }
            guard fade.localAnchor.distance(to: fade.localDirectionPoint) > 1e-6 else {
                throw LoftLineIOError.malformed("Relief fade anchor and direction point must be distinct.")
            }
        }
        switch source {
        case .shape(let s):
            switch s.profile {
            case .curved(let deg), .angular(let deg):
                guard deg.isFinite, deg >= 1.0, deg <= 89.5 else {
                    throw LoftLineIOError.malformed("ShapeRelief profile angle must be in 1.0...89.5 degrees.")
                }
            case .flat:
                break
            }
            switch s.heightLimit {
            case .none: break
            case .limit(let h), .scaleExact(let h):
                try requireFiniteBound(h, name: "shape.heightLimit")
                guard h > 0 else {
                    throw LoftLineIOError.malformed("ShapeRelief heightLimit must be > 0.")
                }
            }
        case .twoRailSweep(let s):
            guard s.crossSections.count <= ReliefModel.maxCrossSections else {
                throw LoftLineIOError.malformed("TwoRailSweep crossSections exceeds \(ReliefModel.maxCrossSections).")
            }
            for st in s.crossSections {
                if let pos = st.position {
                    guard pos.isFinite, pos >= 0, pos <= 1 else {
                        throw LoftLineIOError.malformed("TwoRailSweep station position must be in 0...1.")
                    }
                }
            }
        case .extrude(let e):
            if let w = e.stretchToWidth {
                try requireFiniteBound(w, name: "extrude.stretchToWidth")
                guard w > 0 else {
                    throw LoftLineIOError.malformed("ExtrudeRelief stretchToWidth must be > 0.")
                }
            }
        case .depthMap(let d):
            try d.validate()
        case .mesh(let m):
            try m.validate()
        case .baked(let b):
            try b.validate()
        }
    }
}

extension ReliefLevel {
    public func validate() throws {
        guard id != ReliefModel.compositeSentinelID else {
            throw LoftLineIOError.malformed("ReliefLevel uses reserved compositeSentinelID.")
        }
        for comp in components {
            try comp.validate()
        }
    }
}

extension ReliefModel {
    public func validate() throws {
        guard levels.count <= Self.maxLevels else {
            throw LoftLineIOError.malformed("ReliefModel exceeds maximum of \(Self.maxLevels) levels.")
        }
        try requireFiniteBound(zPlacement.gapAboveModel, name: "zPlacement.gapAboveModel")
        guard zPlacement.gapAboveModel >= 0 else {
            throw LoftLineIOError.malformed("Relief zPlacement.gapAboveModel must be >= 0.")
        }
        if let t = zPlacement.targetThickness {
            try requireFiniteBound(t, name: "zPlacement.targetThickness")
            guard t > 0 else {
                throw LoftLineIOError.malformed("Relief zPlacement.targetThickness must be > 0.")
            }
        }
        var totalComponents = 0
        var totalRasterPixels = 0
        var seenIDs = Set<UUID>()
        for level in levels {
            guard seenIDs.insert(level.id).inserted else {
                throw LoftLineIOError.malformed("Duplicate relief level ID \(level.id.uuidString).")
            }
            try level.validate()
            totalComponents += level.components.count
            guard totalComponents <= Self.maxComponents else {
                throw LoftLineIOError.malformed("ReliefModel exceeds maximum of \(Self.maxComponents) components.")
            }
            for comp in level.components {
                guard seenIDs.insert(comp.id).inserted else {
                    throw LoftLineIOError.malformed("Duplicate relief component ID \(comp.id.uuidString).")
                }
                let px: Int
                switch comp.source {
                case .baked(let b): px = b.columns * b.rows
                case .depthMap(let d): px = d.pixelWidth * d.pixelHeight
                default: px = 0
                }
                let (sum, ov) = totalRasterPixels.addingReportingOverflow(px)
                guard !ov, sum <= Self.maxTotalRasterPixels else {
                    throw LoftLineIOError.malformed("ReliefModel total raster pixels exceed \(Self.maxTotalRasterPixels).")
                }
                totalRasterPixels = sum
            }
        }
    }
}

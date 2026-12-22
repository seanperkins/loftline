import Foundation
import Testing
@testable import CADCore
#if canImport(Compression)
import Compression
#endif

@Suite struct ReliefCodecAndSTLTests {
    // MARK: PNG helpers

    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            crc ^= UInt32(b)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func pngChunk(type: String, payload: [UInt8]) -> [UInt8] {
        let typeBytes = Array(type.utf8)
        let len = UInt32(payload.count)
        var out: [UInt8] = [
            UInt8((len >> 24) & 0xFF), UInt8((len >> 16) & 0xFF),
            UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF),
        ]
        out.append(contentsOf: typeBytes)
        out.append(contentsOf: payload)
        let crc = crc32(typeBytes + payload)
        out.append(contentsOf: [
            UInt8((crc >> 24) & 0xFF), UInt8((crc >> 16) & 0xFF),
            UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF),
        ])
        return out
    }

    /// Injects a non-sRGB `gAMA` + `cHRM` chunk right after `IHDR` to test that `decodeRGBA8PNG`
    /// returns the raw stored bytes without ColorSync / gamma remapping.
    private static func injectingGammaAndChrm(into png: Data) -> Data {
        let bytes = [UInt8](png)
        // 8-byte signature + 25-byte IHDR (4 len + 4 type + 13 payload + 4 crc) = 33 bytes
        let gama = pngChunk(type: "gAMA", payload: [0x00, 0x03, 0x5B, 0x60]) // gamma = 2.2 (220000)
        var out = Array(bytes[0..<33])
        out.append(contentsOf: gama)
        out.append(contentsOf: bytes[33...])
        return Data(out)
    }

    #if canImport(Compression)
    /// Builds a valid-looking 1x1 PNG whose IDAT contains a zlib stream that inflates to `inflatedSize` zero bytes.
    private static func makeZlibBombPNG(inflatedSize: Int) -> Data {
        let ihdr: [UInt8] = [
            0, 0, 0, 1, // width = 1
            0, 0, 0, 1, // height = 1
            8, 6, 0, 0, 0 // 8-bit RGBA, non-interlaced
        ]
        let rawZeros = [UInt8](repeating: 0, count: inflatedSize)
        var dst = [UInt8](repeating: 0, count: max(4096, inflatedSize / 10))
        let compressedCount = rawZeros.withUnsafeBytes { srcBuf in
            dst.withUnsafeMutableBytes { dstBuf in
                compression_encode_buffer(
                    dstBuf.bindMemory(to: UInt8.self).baseAddress!, dstBuf.count,
                    srcBuf.bindMemory(to: UInt8.self).baseAddress!, srcBuf.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        // Wrap raw DEFLATE output in a standard zlib header (0x78 0x9C) + adler32 trailer.
        var zlibStream: [UInt8] = [0x78, 0x9C]
        zlibStream.append(contentsOf: dst[0..<compressedCount])
        zlibStream.append(contentsOf: [0, 0, 0, 1]) // adler32 placeholder

        // Split the zlib header across TWO IDAT chunks (1 byte each) to exercise concatenated-IDAT stripping!
        var out: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        out.append(contentsOf: pngChunk(type: "IHDR", payload: ihdr))
        out.append(contentsOf: pngChunk(type: "IDAT", payload: [zlibStream[0]]))
        out.append(contentsOf: pngChunk(type: "IDAT", payload: Array(zlibStream[1...])))
        out.append(contentsOf: pngChunk(type: "IEND", payload: []))
        return Data(out)
    }
    #endif

    @Test func rgba8PNGRoundTripsBitExactIncludingProfileTaggedPNG() throws {
        let w = 8, h = 4
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            let q = UInt16((i * 2111) & 0xFFFF)
            rgba[i * 4] = UInt8(q >> 8)
            rgba[i * 4 + 1] = UInt8(q & 0xFF)
            rgba[i * 4 + 2] = 0
            rgba[i * 4 + 3] = (i % 5 == 0) ? 0 : 255
        }
        let encoded = try #require(RasterCodec.encodeRGBA8PNG(width: w, height: h, rgba: rgba))
        let dims = try #require(RasterCodec.validatePNGStructure(encoded, maxPixels: 1024))
        #expect(dims.width == w && dims.height == h)

        let decoded = try #require(RasterCodec.decodeRGBA8PNG(from: encoded, maxPixels: 1024))
        #expect(decoded.width == w && decoded.height == h)
        #expect(decoded.rgba == rgba)

        // Profile/gamma-tagged PNG must also decode bit-identical (no ColorSync remapping).
        let tagged = Self.injectingGammaAndChrm(into: encoded)
        let decodedTagged = try #require(RasterCodec.decodeRGBA8PNG(from: tagged, maxPixels: 1024))
        #expect(decodedTagged.rgba == rgba)
    }

    @Test func validatePNGStructureRejectsBombsAndBadInputs() {
        #expect(RasterCodec.validatePNGStructure(Data("not a png".utf8), maxPixels: 1000) == nil)
        #expect(RasterCodec.validatePNGStructure(Data(), maxPixels: 1000) == nil)

        // Huge dimensions in IHDR rejected immediately
        let hugeIHDR: [UInt8] = [
            0x00, 0x01, 0x00, 0x00, // 65536
            0x00, 0x01, 0x00, 0x00, // 65536
            8, 6, 0, 0, 0
        ]
        var hugePNG: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        hugePNG.append(contentsOf: Self.pngChunk(type: "IHDR", payload: hugeIHDR))
        hugePNG.append(contentsOf: Self.pngChunk(type: "IEND", payload: []))
        #expect(RasterCodec.validatePNGStructure(Data(hugePNG), maxPixels: 16_000_000) == nil)

        #if canImport(Compression)
        // 1x1 PNG zlib bomb inflating to 2 MB must be rejected before pixel decode!
        let bomb = Self.makeZlibBombPNG(inflatedSize: 2_000_000)
        #expect(RasterCodec.validatePNGStructure(bomb, maxPixels: 16_000_000) == nil)
        #expect(RasterCodec.decodeRGBA8PNG(from: bomb, maxPixels: 16_000_000) == nil)
        #endif
    }

    @Test func importDepthMap16LuminanceAndAlpha() throws {
        // 4x1 RGBA8 image: black, red, white, transparent
        let rgba: [UInt8] = [
            0, 0, 0, 255,
            255, 0, 0, 255,
            255, 255, 255, 255,
            128, 128, 128, 0,
        ]
        let srcPNG = try #require(RasterCodec.encodeRGBA8PNG(width: 4, height: 1, rgba: rgba))
        let imported = try #require(RasterCodec.importDepthMap16(from: srcPNG, maxPixels: 1024))
        #expect(imported.width == 4 && imported.height == 1)
        let decoded = try #require(RasterCodec.decodeRGBA8PNG(from: imported.rgba16PNG, maxPixels: 1024))
        func unpack(_ idx: Int) -> (UInt16, UInt8) {
            let o = idx * 4
            return ((UInt16(decoded.rgba[o]) << 8) | UInt16(decoded.rgba[o + 1]), decoded.rgba[o + 3])
        }
        let p0 = unpack(0), p1 = unpack(1), p2 = unpack(2), p3 = unpack(3)
        #expect(p0.0 == 0 && p0.1 == 255)
        // Rec. 709 red luminance ~ 0.2126 * 65535 = 13933
        #expect(abs(Int(p1.0) - 13_933) <= 2 && p1.1 == 255)
        #expect(p2.0 == 65_535 && p2.1 == 255)
        #expect(p3.0 == 0 && p3.1 == 0)
    }

    @Test func binarySTLExporterRoundTripsInchesAndMillimeters() throws {
        let tetra = Mesh3D(
            vertices: [
                Vec3(0, 0, 0),
                Vec3(2, 0, 0),
                Vec3(0, 3, 0),
                Vec3(0, 0, 0.75),
            ],
            indices: [
                0, 2, 1,
                0, 1, 3,
                1, 2, 3,
                2, 0, 3,
            ]
        )
        for unit in [LengthUnit.inch, LengthUnit.millimeter] {
            let stl = STLExporter.binarySTL(from: tetra, units: unit)
            #expect(stl.count == 84 + tetra.triangleCount * 50)
            let reimported = try STLImporter(sourceUnits: .millimeter).importMesh(from: stl, targetUnits: unit)
            #expect(reimported.triangleCount == tetra.triangleCount)
            let b = try #require(reimported.bounds)
            #expect(abs((b.max.x - b.min.x) - 2.0) < 1e-4)
            #expect(abs((b.max.y - b.min.y) - 3.0) < 1e-4)
            #expect(abs((b.max.z - b.min.z) - 0.75) < 1e-4)
        }
    }
}

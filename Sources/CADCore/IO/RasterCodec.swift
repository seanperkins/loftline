import Foundation
#if canImport(Compression)
import Compression
#endif
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#else
import CStb
#endif

/// Raster image helpers. Existing `png(width:height:samples:components:)` preserves CMYK behavior
/// for `components == 4`; relief heightfields/depth maps use the explicit RGBA8/16-bit helpers below.
public enum RasterCodec {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let maxDimension = 16_384

    /// Pure-Swift pre-decode PNG structure and bomb guard. Validates PNG signature, `IHDR` dimensions,
    /// overflow-checked pixel count, chunk framing through `IEND`, total compressed `IDAT` cap, and
    /// (on macOS) bounded raw-DEFLATE stream inflation after stripping the 2-byte zlib header from the
    /// concatenated `IDAT` stream.
    public static func validatePNGStructure(_ data: Data, maxPixels: Int,
                                            maxBytes: Int = 64_000_000) -> (width: Int, height: Int)? {
        guard maxPixels > 0, data.count >= 33, data.count <= maxBytes else { return nil }
        let bytes = [UInt8](data)
        for i in 0..<8 {
            if bytes[i] != pngSignature[i] { return nil }
        }

        func readUInt32BE(_ offset: Int) -> UInt32 {
            (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
        }

        var offset = 8
        var width = 0
        var height = 0
        var interlace: UInt8 = 0
        var seenIHDR = false
        var seenIEND = false
        var maxCompressedIDAT = 0
        var totalCompressedIDAT = 0
        #if canImport(Compression)
        var idatConcat: [UInt8] = []
        #endif

        while offset + 12 <= bytes.count {
            let chunkLenU32 = readUInt32BE(offset)
            guard chunkLenU32 <= 0x7FFF_FFFF else { return nil }
            let chunkLen = Int(chunkLenU32)
            let (payloadEnd, ov1) = (offset + 8).addingReportingOverflow(chunkLen)
            let (nextOffset, ov2) = payloadEnd.addingReportingOverflow(4)
            guard !ov1, !ov2, nextOffset <= bytes.count else { return nil }

            let t0 = bytes[offset + 4], t1 = bytes[offset + 5], t2 = bytes[offset + 6], t3 = bytes[offset + 7]
            let payloadStart = offset + 8

            if !seenIHDR {
                // First chunk MUST be IHDR (length 13).
                guard t0 == 0x49, t1 == 0x48, t2 == 0x44, t3 == 0x52, chunkLen == 13 else { return nil }
                let wU32 = readUInt32BE(payloadStart)
                let hU32 = readUInt32BE(payloadStart + 4)
                guard wU32 > 0, hU32 > 0, wU32 <= UInt32(maxDimension), hU32 <= UInt32(maxDimension) else { return nil }
                width = Int(wU32)
                height = Int(hU32)
                let (pixels, ovPx) = width.multipliedReportingOverflow(by: height)
                guard !ovPx, pixels <= maxPixels else { return nil }
                let compression = bytes[payloadStart + 10]
                let filter = bytes[payloadStart + 11]
                interlace = bytes[payloadStart + 12]
                guard compression == 0, filter == 0, (interlace == 0 || interlace == 1) else { return nil }
                let (cap, ovCap) = pixels.multipliedReportingOverflow(by: 8)
                guard !ovCap else { return nil }
                maxCompressedIDAT = max(65_536, cap)
                seenIHDR = true
            } else if t0 == 0x49 && t1 == 0x44 && t2 == 0x41 && t3 == 0x54 { // IDAT
                let (newTotal, ovTot) = totalCompressedIDAT.addingReportingOverflow(chunkLen)
                guard !ovTot, newTotal <= maxCompressedIDAT else { return nil }
                totalCompressedIDAT = newTotal
                #if canImport(Compression)
                if chunkLen > 0 {
                    idatConcat.append(contentsOf: bytes[payloadStart..<payloadEnd])
                }
                #endif
            } else if t0 == 0x49 && t1 == 0x45 && t2 == 0x4E && t3 == 0x44 { // IEND
                guard chunkLen == 0 else { return nil }
                seenIEND = true
                offset = nextOffset
                break
            }
            offset = nextOffset
        }

        guard seenIHDR, seenIEND, totalCompressedIDAT > 0 else { return nil }

        #if canImport(Compression)
        // Strip the 2-byte zlib header from the concatenated IDAT stream (may span chunks), validate
        // CMF/FLG, and stream raw DEFLATE into a fixed 32 KB buffer to reject zlib bombs with O(1) RAM.
        guard idatConcat.count >= 2 else { return nil }
        let cmf = idatConcat[0]
        let flg = idatConcat[1]
        guard (cmf & 0x0F) == 8, (cmf >> 4) <= 7,
              ((Int(cmf) << 8) + Int(flg)) % 31 == 0,
              (flg & 0x20) == 0 else { return nil }

        let (maxRowBytes, ovR) = width.multipliedReportingOverflow(by: 8)
        guard !ovR else { return nil }
        let (baseRaw, ovB) = height.multipliedReportingOverflow(by: maxRowBytes + 1)
        guard !ovB else { return nil }
        // Adam7 interlace adds at most ~2x height extra filter bytes across its 7 passes.
        let adam7Extra = interlace == 1 ? (height * 2 + 16) : 0
        let (expectedRawBytes, ovE) = baseRaw.addingReportingOverflow(adam7Extra + 64)
        guard !ovE else { return nil }

        var scratch = [UInt8](repeating: 0, count: 32_768)
        var totalInflated = 0
        let ok: Bool = idatConcat.withUnsafeBufferPointer { srcBuf in
            scratch.withUnsafeMutableBufferPointer { dstBuf in
                guard let srcBase = srcBuf.baseAddress, let dstBase = dstBuf.baseAddress else { return false }
                var stream = compression_stream(
                    dst_ptr: dstBase, dst_size: dstBuf.count,
                    src_ptr: srcBase.advanced(by: 2), src_size: idatConcat.count - 2,
                    state: nil
                )
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                    return false
                }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = srcBase.advanced(by: 2)
                stream.src_size = idatConcat.count - 2
                while true {
                    stream.dst_ptr = dstBase
                    stream.dst_size = dstBuf.count
                    let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                    let status = compression_stream_process(&stream, flags)
                    let produced = dstBuf.count - stream.dst_size
                    totalInflated += produced
                    if totalInflated > expectedRawBytes { return false }
                    switch status {
                    case COMPRESSION_STATUS_END:
                        return true
                    case COMPRESSION_STATUS_OK:
                        if produced == 0 && stream.src_size == 0 { return false }
                        continue
                    default:
                        return false
                    }
                }
            }
        }
        guard ok else { return nil }
        #endif

        return (width, height)
    }

    /// Packs 16-bit quantized luminance + binary alpha into canonical RG8+A8 lossless PNG.
    fileprivate static func packDepthMapRGBA(width: Int, height: Int,
                                             sampleAt: (_ index: Int) -> (r: Double, g: Double, b: Double, a: Double)) -> Data? {
        let count = width * height
        var rgba = [UInt8](repeating: 0, count: count * 4)
        for i in 0..<count {
            let s = sampleAt(i)
            let o = i * 4
            if s.a < 0.5 {
                rgba[o] = 0; rgba[o + 1] = 0; rgba[o + 2] = 0; rgba[o + 3] = 0
            } else {
                let lum = 0.2126 * s.r + 0.7152 * s.g + 0.0722 * s.b
                let q = UInt16(max(0, min(65_535, Int((lum * 65_535.0).rounded()))))
                rgba[o] = UInt8(q >> 8)
                rgba[o + 1] = UInt8(q & 0xFF)
                rgba[o + 2] = 0
                rgba[o + 3] = 255
            }
        }
        return encodeRGBA8PNG(width: width, height: height, rgba: rgba)
    }
}

#if canImport(ImageIO)
extension RasterCodec {
    public static let fileExtensions = ["png", "jpg", "jpeg", "bmp", "tif", "tiff", "gif", "webp", "heic"]

    public static func cgImage(from data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0 else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    public static func png(from image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// 8-bit Gray, RGB or CMYK samples → PNG (preserves existing CMYK behavior for `components == 4`).
    public static func png(width: Int, height: Int, samples: [UInt8], components: Int) -> Data? {
        let space: CGColorSpace = components == 1 ? CGColorSpaceCreateDeviceGray()
            : components == 4 ? CGColorSpaceCreateDeviceCMYK() : CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(samples) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8 * components, bytesPerRow: width * components,
                                  space: space, bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else { return nil }
        return png(from: image)
    }

    /// Lossless straight-alpha RGBA8 → PNG (bit-exact for RG8+A8 16-bit depth/baked payloads).
    public static func encodeRGBA8PNG(width: Int, height: Int, rgba: [UInt8]) -> Data? {
        guard width > 0, height > 0, rgba.count == width * height * 4 else { return nil }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(
                  width: width, height: height,
                  bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { return nil }
        return png(from: image)
    }

    /// Decodes a PNG into raw straight-alpha RGBA8 bytes, bypassing ColorSync when already 8-bit RGBA.
    public static func decodeRGBA8PNG(from data: Data, maxPixels: Int) -> (width: Int, height: Int, rgba: [UInt8])? {
        guard let dims = validatePNGStructure(data, maxPixels: maxPixels) else { return nil }
        guard let img = cgImage(from: data), img.width == dims.width, img.height == dims.height else { return nil }
        let w = img.width, h = img.height
        let alpha = img.alphaInfo

        // Direct raw byte copy when image is 8-bit 4-channel RGBA/RGBX (bypasses ICC/gAMA color conversion!).
        if img.bitsPerComponent == 8, img.bitsPerPixel == 32,
           img.colorSpace?.model == .rgb,
           (alpha == .last || alpha == .noneSkipLast),
           let rawCF = img.dataProvider?.data {
            let rawLen = CFDataGetLength(rawCF)
            let bpr = img.bytesPerRow
            if let ptr = CFDataGetBytePtr(rawCF), rawLen >= (h - 1) * bpr + w * 4 {
                var out = [UInt8](repeating: 0, count: w * h * 4)
                for y in 0..<h {
                    let rowStart = y * bpr
                    let dstStart = y * w * 4
                    for x in 0..<(w * 4) {
                        out[dstStart + x] = ptr[rowStart + x]
                    }
                    if alpha == .noneSkipLast {
                        for x in 0..<w { out[dstStart + x * 4 + 3] = 255 }
                    }
                }
                return (w, h, out)
            }
        }

        // Fallback for indexed / gray / non-RGBA layouts.
        var out = [UInt8](repeating: 0, count: w * h * 4)
        let ok = out.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        // Un-premultiply if needed.
        for i in 0..<(w * h) {
            let o = i * 4
            let a = Int(out[o + 3])
            if a > 0 && a < 255 {
                out[o] = UInt8(min(255, (Int(out[o]) * 255 + a / 2) / a))
                out[o + 1] = UInt8(min(255, (Int(out[o + 1]) * 255 + a / 2) / a))
                out[o + 2] = UInt8(min(255, (Int(out[o + 2]) * 255 + a / 2) / a))
            }
        }
        return (w, h, out)
    }

    /// Imports an image (8-bit or 16-bit) as canonical un-color-managed 16-bit luminance RG8+A8 PNG.
    public static func importDepthMap16(from data: Data, maxPixels: Int) -> (width: Int, height: Int, rgba16PNG: Data)? {
        if data.count >= 8, [UInt8](data.prefix(8)) == pngSignature {
            guard validatePNGStructure(data, maxPixels: maxPixels) != nil else { return nil }
        }
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= maxDimension, h <= maxDimension else { return nil }
        let (pixels, ov) = w.multipliedReportingOverflow(by: h)
        guard !ov, pixels <= maxPixels else { return nil }
        guard let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
              img.width == w, img.height == h else { return nil }

        // Direct un-color-managed read for 8-bit and 16-bit Gray/GrayA/RGB/RGBA data providers.
        let bpc = img.bitsPerComponent
        let bpp = img.bitsPerPixel
        let channels = bpc > 0 ? (bpp / bpc) : 0
        let model = img.colorSpace?.model
        let isFloat = img.bitmapInfo.contains(.floatComponents)
        let alpha = img.alphaInfo
        let isAlphaFirst = (alpha == .first || alpha == .premultipliedFirst || alpha == .noneSkipFirst)
        let isPremul = (alpha == .premultipliedLast || alpha == .premultipliedFirst)
        let hasAlpha = (alpha == .last || alpha == .first || alpha == .premultipliedLast || alpha == .premultipliedFirst)

        if !isFloat, (bpc == 8 || bpc == 16), (model == .monochrome || model == .rgb),
           (channels == 1 || channels == 2 || channels == 3 || channels == 4),
           let rawCF = img.dataProvider?.data, let ptr = CFDataGetBytePtr(rawCF) {
            let bytesPerSample = bpc / 8
            let bytesPerPixel = channels * bytesPerSample
            let bpr = img.bytesPerRow
            if CFDataGetLength(rawCF) >= (h - 1) * bpr + w * bytesPerPixel {
                let little16 = img.bitmapInfo.contains(.byteOrder16Little)
                let big16 = img.bitmapInfo.contains(.byteOrder16Big)
                // Default 16-bit byte order in CoreGraphics when neither flag is set is host-endian (little on arm64)
                // unless .byteOrder16Big is set; PNG 16-bit via ImageIO sets .byteOrder16Big.
                let isBigEndian16 = big16 && !little16
                let scale = bpc == 16 ? (1.0 / 65_535.0) : (1.0 / 255.0)

                @inline(__always)
                func readSample(_ offset: Int) -> Double {
                    if bpc == 8 {
                        return Double(ptr[offset]) * scale
                    }
                    let b0 = UInt16(ptr[offset]), b1 = UInt16(ptr[offset + 1])
                    let val = isBigEndian16 ? ((b0 << 8) | b1) : ((b1 << 8) | b0)
                    return Double(val) * scale
                }

                if let encoded = packDepthMapRGBA(width: w, height: h, sampleAt: { idx in
                    let y = idx / w, x = idx - y * w
                    let pOff = y * bpr + x * bytesPerPixel
                    var r = 0.0, g = 0.0, b = 0.0, a = 1.0
                    if model == .monochrome {
                        if channels == 1 {
                            let v = readSample(pOff)
                            r = v; g = v; b = v; a = 1.0
                        } else {
                            let vIdx = isAlphaFirst ? 1 : 0
                            let aIdx = isAlphaFirst ? 0 : 1
                            let v = readSample(pOff + vIdx * bytesPerSample)
                            r = v; g = v; b = v
                            a = hasAlpha ? readSample(pOff + aIdx * bytesPerSample) : 1.0
                        }
                    } else {
                        let baseC = (channels == 4 && isAlphaFirst) ? 1 : 0
                        r = readSample(pOff + baseC * bytesPerSample)
                        g = readSample(pOff + (baseC + 1) * bytesPerSample)
                        b = readSample(pOff + (baseC + 2) * bytesPerSample)
                        if channels == 4 && hasAlpha {
                            let aC = isAlphaFirst ? 0 : 3
                            a = readSample(pOff + aC * bytesPerSample)
                        }
                    }
                    if isPremul && a > 1e-6 {
                        r = min(1.0, r / a); g = min(1.0, g / a); b = min(1.0, b / a)
                    }
                    return (r, g, b, a)
                }) {
                    return (w, h, encoded)
                }
            }
        }

        // Fallback: render into 8-bit RGBA device context.
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok, let encoded = packDepthMapRGBA(width: w, height: h, sampleAt: { idx in
            let o = idx * 4
            let a = Double(rgba[o + 3]) / 255.0
            if a <= 1e-6 { return (0, 0, 0, 0) }
            let inv = 1.0 / (255.0 * a)
            return (min(1.0, Double(rgba[o]) * inv), min(1.0, Double(rgba[o + 1]) * inv), min(1.0, Double(rgba[o + 2]) * inv), a)
        }) else { return nil }
        return (w, h, encoded)
    }

    /// Any readable image → PNG (nil when ImageIO cannot decode it).
    public static func png(fromEncoded data: Data) -> Data? {
        cgImage(from: data).flatMap(png(from:))
    }

    /// Pixel size and, when the file records it, the physical size in inches (from its DPI).
    public static func info(of data: Data) -> (pixels: (width: Int, height: Int), inches: (width: Double, height: Double)?)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        var inches: (Double, Double)?
        if let dx = props[kCGImagePropertyDPIWidth] as? Double, let dy = props[kCGImagePropertyDPIHeight] as? Double,
           dx > 0, dy > 0, abs(dx - 72) > 0.5 || abs(dy - 72) > 0.5 {
            inches = (Double(w) / dx, Double(h) / dy)
        }
        return ((w, h), inches)
    }
}
#else
extension RasterCodec {
    public static let fileExtensions = ["png", "jpg", "jpeg", "bmp", "gif"]

    /// Any readable image → PNG (nil when it cannot be decoded).
    public static func png(fromEncoded data: Data) -> Data? { PortableImage(data: data)?.png }

    /// 8-bit Gray, RGB or CMYK samples → PNG (preserves existing CMYK behavior for `components == 4`).
    public static func png(width: Int, height: Int, samples: [UInt8], components: Int) -> Data? {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            let s = i * components, o = i * 4
            switch components {
            case 1: rgba[o] = samples[s]; rgba[o + 1] = samples[s]; rgba[o + 2] = samples[s]
            case 4:
                let k = 255 - Int(samples[s + 3])
                rgba[o] = UInt8((255 - Int(samples[s])) * k / 255)
                rgba[o + 1] = UInt8((255 - Int(samples[s + 1])) * k / 255)
                rgba[o + 2] = UInt8((255 - Int(samples[s + 2])) * k / 255)
            default: rgba[o] = samples[s]; rgba[o + 1] = samples[s + 1]; rgba[o + 2] = samples[s + 2]
            }
        }
        return PortableImage(width: width, height: height, rgba: rgba).png
    }

    public static func encodeRGBA8PNG(width: Int, height: Int, rgba: [UInt8]) -> Data? {
        guard width > 0, height > 0, rgba.count == width * height * 4 else { return nil }
        return PortableImage(width: width, height: height, rgba: rgba).png
    }

    public static func decodeRGBA8PNG(from data: Data, maxPixels: Int) -> (width: Int, height: Int, rgba: [UInt8])? {
        guard let dims = validatePNGStructure(data, maxPixels: maxPixels) else { return nil }
        let (pixels, ov1) = dims.width.multipliedReportingOverflow(by: dims.height)
        guard !ov1 else { return nil }
        let (cap, ov2) = pixels.multipliedReportingOverflow(by: 32)
        guard !ov2 else { return nil }
        let budget = max(512_000, cap)
        var w: Int32 = 0, h: Int32 = 0
        let decoded: UnsafeMutablePointer<UInt8>? = data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count <= Int(Int32.max) else { return nil }
            return cstb_image_load_rgba_bounded(base, Int32(raw.count), &w, &h, budget)
        }
        guard let decoded, Int(w) == dims.width, Int(h) == dims.height else {
            if let decoded { cstb_free(decoded) }
            return nil
        }
        defer { cstb_free(decoded) }
        return (dims.width, dims.height, Array(UnsafeBufferPointer(start: decoded, count: pixels * 4)))
    }

    public static func importDepthMap16(from data: Data, maxPixels: Int) -> (width: Int, height: Int, rgba16PNG: Data)? {
        if data.count >= 8, [UInt8](data.prefix(8)) == pngSignature {
            guard validatePNGStructure(data, maxPixels: maxPixels) != nil else { return nil }
        }
        var iw: Int32 = 0, ih: Int32 = 0, ich: Int32 = 0
        let okInfo: Int32 = data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count <= Int(Int32.max) else { return 0 }
            return cstb_image_info(base, Int32(raw.count), &iw, &ih, &ich)
        }
        guard okInfo != 0, iw > 0, ih > 0, Int(iw) <= maxDimension, Int(ih) <= maxDimension else { return nil }
        let w = Int(iw), h = Int(ih)
        let (pixels, ov1) = w.multipliedReportingOverflow(by: h)
        guard !ov1, pixels <= maxPixels else { return nil }
        let (cap, ov2) = pixels.multipliedReportingOverflow(by: 32)
        guard !ov2 else { return nil }
        let budget = max(512_000, cap)
        var dw: Int32 = 0, dh: Int32 = 0
        let decoded: UnsafeMutablePointer<UInt16>? = data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count <= Int(Int32.max) else { return nil }
            return cstb_image_load_16_bounded(base, Int32(raw.count), &dw, &dh, budget)
        }
        guard let decoded, Int(dw) == w, Int(dh) == h else {
            if let decoded { cstb_free(decoded) }
            return nil
        }
        defer { cstb_free(decoded) }
        let scale = 1.0 / 65_535.0
        guard let encoded = packDepthMapRGBA(width: w, height: h, sampleAt: { idx in
            let o = idx * 4
            return (
                Double(decoded[o]) * scale,
                Double(decoded[o + 1]) * scale,
                Double(decoded[o + 2]) * scale,
                Double(decoded[o + 3]) * scale
            )
        }) else { return nil }
        return (w, h, encoded)
    }

    /// Pixel size and, when the file records it, the physical size in inches (from its DPI).
    public static func info(of data: Data) -> (pixels: (width: Int, height: Int), inches: (width: Double, height: Double)?)? {
        guard let image = PortableImage(data: data) else { return nil }
        var inches: (Double, Double)?
        if let (dx, dy) = PortableImage.dpi(of: data), dx > 0, dy > 0, abs(dx - 72) > 0.5 || abs(dy - 72) > 0.5 {
            inches = (Double(image.width) / dx, Double(image.height) / dy)
        }
        return ((image.width, image.height), inches)
    }
}
#endif

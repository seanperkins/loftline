import Foundation

/// Binary STL exporter converting document-unit `Mesh3D` coordinates to millimeters
/// so `STLImporter(sourceUnits: .millimeter)` round-trips both inch and mm documents at 1:1 scale.
public enum STLExporter {
    public static func binarySTL(from mesh: Mesh3D, units: LengthUnit) -> Data {
        let triCount = mesh.triangleCount
        let scale = units.factor(to: .millimeter)
        var data = Data(count: 84 + triCount * 50)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let header = Array("LoftLine Binary STL (mm)".utf8)
            for i in 0..<min(header.count, 80) { base[i] = header[i] }

            @inline(__always)
            func writeUInt32LE(_ value: UInt32, at offset: Int) {
                var le = value.littleEndian
                withUnsafeBytes(of: &le) { src in
                    for k in 0..<4 { base[offset + k] = src[k] }
                }
            }

            @inline(__always)
            func writeFloatLE(_ value: Double, at offset: Int) {
                let f = Float(value)
                writeUInt32LE(f.bitPattern, at: offset)
            }

            writeUInt32LE(UInt32(triCount), at: 80)

            let verts = mesh.vertices
            let indices = mesh.indices
            for t in 0..<triCount {
                let i0 = Int(indices[t * 3])
                let i1 = Int(indices[t * 3 + 1])
                let i2 = Int(indices[t * 3 + 2])
                let a = verts[i0], b = verts[i1], c = verts[i2]
                let ax = a.x * scale, ay = a.y * scale, az = a.z * scale
                let bx = b.x * scale, by = b.y * scale, bz = b.z * scale
                let cx = c.x * scale, cy = c.y * scale, cz = c.z * scale

                let e1x = bx - ax, e1y = by - ay, e1z = bz - az
                let e2x = cx - ax, e2y = cy - ay, e2z = cz - az
                let nx = e1y * e2z - e1z * e2y
                let ny = e1z * e2x - e1x * e2z
                let nz = e1x * e2y - e1y * e2x
                let len = (nx * nx + ny * ny + nz * nz).squareRoot()
                let inv = len > 1e-18 ? 1.0 / len : 0.0

                let off = 84 + t * 50
                writeFloatLE(nx * inv, at: off)
                writeFloatLE(ny * inv, at: off + 4)
                writeFloatLE(nz * inv, at: off + 8)
                writeFloatLE(ax, at: off + 12)
                writeFloatLE(ay, at: off + 16)
                writeFloatLE(az, at: off + 20)
                writeFloatLE(bx, at: off + 24)
                writeFloatLE(by, at: off + 28)
                writeFloatLE(bz, at: off + 32)
                writeFloatLE(cx, at: off + 36)
                writeFloatLE(cy, at: off + 40)
                writeFloatLE(cz, at: off + 44)
                // Attribute byte count = 0 (already zeroed).
            }
        }
        return data
    }
}

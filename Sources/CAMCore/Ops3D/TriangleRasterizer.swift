import CADCore
import Foundation

/// Zero-allocation exact triangle rasterizer shared by `ReliefHeightmap` (CAM min-depth over cell squares)
/// and `CAMCore/ReliefModeling` generators (exact cell-center max-height sampling).
enum TriangleRasterizer {
    struct PreparedTriangle: Sendable {
        let v0: Vec3, v1: Vec3, v2: Vec3
        let minX: Double, maxX: Double, minY: Double, maxY: Double
        let triMin: Double, triMax: Double
        let i0: Int, i1: Int, j0: Int, j1: Int
        let isPlanar: Bool
        // Plane z(x, y) = dzdx * x + dzdy * y + zConst (when isPlanar).
        let dzdx: Double, dzdy: Double, zConst: Double
        // Oriented (CCW) unit-length-normalised edge equations: ea*x + eb*y + ec >= 0 inside.
        let e0a: Double, e0b: Double, e0c: Double
        let e1a: Double, e1b: Double, e1c: Double
        let e2a: Double, e2b: Double, e2c: Double

        @inline(__always)
        init?(a: Vec3, b: Vec3, c: Vec3, origin: Vec2, invCS: Double, cols: Int, rows: Int) {
            guard a.isFinite, b.isFinite, c.isFinite else { return nil }
            let minX = min(a.x, min(b.x, c.x))
            let maxX = max(a.x, max(b.x, c.x))
            let minY = min(a.y, min(b.y, c.y))
            let maxY = max(a.y, max(b.y, c.y))
            let fi0 = (minX - origin.x) * invCS + 0.5
            let fi1 = (maxX - origin.x) * invCS + 0.5
            let fj0 = (minY - origin.y) * invCS + 0.5
            let fj1 = (maxY - origin.y) * invCS + 0.5
            if fi1 < 0 || fi0 > Double(cols - 1) || fj1 < 0 || fj0 > Double(rows - 1) { return nil }
            let i0 = SafeInt.clampedFloor(fi0, min: 0, max: cols - 1)
            let i1 = SafeInt.clampedFloor(fi1, min: 0, max: cols - 1)
            let j0 = SafeInt.clampedFloor(fj0, min: 0, max: rows - 1)
            let j1 = SafeInt.clampedFloor(fj1, min: 0, max: rows - 1)
            guard i0 <= i1, j0 <= j1 else { return nil }

            let rawArea2 = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
            let p0 = a
            let p1 = rawArea2 < 0 ? c : b
            let p2 = rawArea2 < 0 ? b : c
            let area2 = abs(rawArea2)

            self.v0 = p0; self.v1 = p1; self.v2 = p2
            self.minX = minX; self.maxX = maxX; self.minY = minY; self.maxY = maxY
            self.triMin = min(p0.z, min(p1.z, p2.z))
            self.triMax = max(p0.z, max(p1.z, p2.z))
            self.i0 = i0; self.i1 = i1; self.j0 = j0; self.j1 = j1

            if area2 > 1e-18 {
                self.isPlanar = true
                let invArea = 1.0 / area2
                let e1x = p1.x - p0.x, e1y = p1.y - p0.y, e1z = p1.z - p0.z
                let e2x = p2.x - p0.x, e2y = p2.y - p0.y, e2z = p2.z - p0.z
                let dzdx = (e1z * e2y - e2z * e1y) * invArea
                let dzdy = (e2z * e1x - e1z * e2x) * invArea
                self.dzdx = dzdx
                self.dzdy = dzdy
                self.zConst = p0.z - dzdx * p0.x - dzdy * p0.y

                // Edge p -> q for CCW triangle has inward normal (p.y - q.y, q.x - p.x).
                @inline(__always)
                func edgeEq(_ p: Vec3, _ q: Vec3) -> (Double, Double, Double) {
                    let ea = p.y - q.y
                    let eb = q.x - p.x
                    let len = (ea * ea + eb * eb).squareRoot()
                    let inv = len > 1e-18 ? 1.0 / len : 1.0
                    let na = ea * inv, nb = eb * inv
                    return (na, nb, -(na * p.x + nb * p.y))
                }
                (self.e0a, self.e0b, self.e0c) = edgeEq(p0, p1)
                (self.e1a, self.e1b, self.e1c) = edgeEq(p1, p2)
                (self.e2a, self.e2b, self.e2c) = edgeEq(p2, p0)
            } else {
                self.isPlanar = false
                self.dzdx = 0; self.dzdy = 0; self.zConst = 0
                self.e0a = 0; self.e0b = 0; self.e0c = 0
                self.e1a = 0; self.e1b = 0; self.e1c = 0
                self.e2a = 0; self.e2b = 0; self.e2c = 0
            }
        }

        /// Exact minimum Z of this triangle clipped to `[bx0, bx1] x [by0, by1]`, or nil if disjoint.
        @inline(__always)
        func minDepthInBox(_ bx0: Double, _ bx1: Double, _ by0: Double, _ by1: Double) -> Double? {
            if minX >= bx0 && maxX <= bx1 && minY >= by0 && maxY <= by1 {
                return triMin
            }
            if isPlanar {
                let eps = 1e-12
                let e0xMin = e0a >= 0 ? e0a * bx0 : e0a * bx1
                let e0xMax = e0a >= 0 ? e0a * bx1 : e0a * bx0
                let e0yMin = e0b >= 0 ? e0b * by0 : e0b * by1
                let e0yMax = e0b >= 0 ? e0b * by1 : e0b * by0
                if e0xMax + e0yMax + e0c < -eps { return nil }

                let e1xMin = e1a >= 0 ? e1a * bx0 : e1a * bx1
                let e1xMax = e1a >= 0 ? e1a * bx1 : e1a * bx0
                let e1yMin = e1b >= 0 ? e1b * by0 : e1b * by1
                let e1yMax = e1b >= 0 ? e1b * by1 : e1b * by0
                if e1xMax + e1yMax + e1c < -eps { return nil }

                let e2xMin = e2a >= 0 ? e2a * bx0 : e2a * bx1
                let e2xMax = e2a >= 0 ? e2a * bx1 : e2a * bx0
                let e2yMin = e2b >= 0 ? e2b * by0 : e2b * by1
                let e2yMax = e2b >= 0 ? e2b * by1 : e2b * by0
                if e2xMax + e2yMax + e2c < -eps { return nil }

                if e0xMin + e0yMin + e0c >= 0 && e1xMin + e1yMin + e1c >= 0 && e2xMin + e2yMin + e2c >= 0 {
                    let x = dzdx >= 0 ? bx0 : bx1
                    let y = dzdy >= 0 ? by0 : by1
                    return min(max(dzdx * x + dzdy * y + zConst, triMin), triMax)
                }

                var best = Double.infinity

                if v0.x >= bx0 && v0.x <= bx1 && v0.y >= by0 && v0.y <= by1 { best = min(best, v0.z) }
                if v1.x >= bx0 && v1.x <= bx1 && v1.y >= by0 && v1.y <= by1 { best = min(best, v1.z) }
                if v2.x >= bx0 && v2.x <= bx1 && v2.y >= by0 && v2.y <= by1 { best = min(best, v2.z) }

                @inline(__always)
                func testCorner(_ x: Double, _ y: Double) {
                    if e0a * x + e0b * y + e0c >= -eps &&
                       e1a * x + e1b * y + e1c >= -eps &&
                       e2a * x + e2b * y + e2c >= -eps {
                        let z = min(max(dzdx * x + dzdy * y + zConst, triMin), triMax)
                        if z < best { best = z }
                    }
                }
                testCorner(bx0, by0)
                testCorner(bx1, by0)
                testCorner(bx0, by1)
                testCorner(bx1, by1)

                if let z = Self.clipEdgeMinZ(v0, v1, bx0, bx1, by0, by1), z < best { best = z }
                if let z = Self.clipEdgeMinZ(v1, v2, bx0, bx1, by0, by1), z < best { best = z }
                if let z = Self.clipEdgeMinZ(v2, v0, bx0, bx1, by0, by1), z < best { best = z }

                return best.isFinite ? best : nil
            } else {
                var best = Double.infinity
                if let z = Self.clipEdgeMinZ(v0, v1, bx0, bx1, by0, by1), z < best { best = z }
                if let z = Self.clipEdgeMinZ(v1, v2, bx0, bx1, by0, by1), z < best { best = z }
                if let z = Self.clipEdgeMinZ(v2, v0, bx0, bx1, by0, by1), z < best { best = z }
                return best.isFinite ? best : nil
            }
        }

        /// Exact surface Z at sample point `(x, y)` if inside this planar triangle (within `eps`), else nil.
        @inline(__always)
        func heightAtPoint(_ x: Double, _ y: Double, eps: Double = 1e-9) -> Double? {
            guard isPlanar else { return nil }
            if e0a * x + e0b * y + e0c >= -eps &&
               e1a * x + e1b * y + e1c >= -eps &&
               e2a * x + e2b * y + e2c >= -eps {
                return min(max(dzdx * x + dzdy * y + zConst, triMin), triMax)
            }
            return nil
        }

        /// Rasterizes this triangle into a modeling grid (`heights` + `mask`), keeping max height per cell center.
        @inline(__always)
        func rasterizeMaxHeight(into heights: UnsafeMutablePointer<Float>, mask: UnsafeMutablePointer<UInt8>,
                                originX: Double, originY: Double, cellSize: Double, cols: Int) {
            guard isPlanar else { return }
            let eps = max(1e-9, cellSize * 1e-6)
            for j in j0...j1 {
                let cy = originY + Double(j) * cellSize
                let rowBase = j * cols
                for i in i0...i1 {
                    let cx = originX + Double(i) * cellSize
                    if let h = heightAtPoint(cx, cy, eps: eps) {
                        let k = rowBase + i
                        let hf = Float(h)
                        if mask[k] == 0 || hf > heights[k] {
                            heights[k] = hf
                            mask[k] = 1
                        }
                    }
                }
            }
        }

        @inline(__always)
        private static func clipEdgeMinZ(_ p: Vec3, _ q: Vec3, _ bx0: Double, _ bx1: Double,
                                         _ by0: Double, _ by1: Double) -> Double? {
            let dx = q.x - p.x
            let dy = q.y - p.y
            let eps = 1e-12
            var t0 = 0.0
            var t1 = 1.0

            @inline(__always)
            func clipSlab(_ denom: Double, _ numer: Double) -> Bool {
                if denom == 0 {
                    return numer >= -eps
                }
                let t = numer / denom
                if denom < 0 {
                    if t > t1 + eps { return false }
                    if t > t0 { t0 = t }
                } else {
                    if t < t0 - eps { return false }
                    if t < t1 { t1 = t }
                }
                return true
            }

            guard clipSlab(-dx, p.x - bx0),
                  clipSlab(dx, bx1 - p.x),
                  clipSlab(-dy, p.y - by0),
                  clipSlab(dy, by1 - p.y) else { return nil }
            let ct0 = min(max(t0, 0.0), 1.0)
            let ct1 = min(max(t1, 0.0), 1.0)
            let dz = q.z - p.z
            let z0 = p.z + dz * ct0
            let z1 = p.z + dz * ct1
            return z0 < z1 ? z0 : z1
        }
    }
}

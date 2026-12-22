import CADCore
import Foundation

/// Non-destructive per-component modifier pipeline in fixed deterministic order:
/// 1. 2D affine transform (non-vector sources only, pivoted around active masked bbox center)
/// 2. `shapeHeight` rescale (when natural height span > 1e-9)
/// 3. `tilt` plane
/// 4. `fade` linear attenuation
/// 5. `baseHeight` uniform pedestal
/// 6. `smoothStrength` separable masked Gaussian blur (physical sigma = smoothStrength * 0.25" / 6.35 mm)
enum ReliefModifiers {
    static func apply(component: ReliefComponent, to grid: inout ReliefGrid, units: LengthUnit) {
        // 1. 2D Transform (non-vector sources only).
        if !component.source.isVectorDriven, !component.transform.isIdentity {
            applyTransform(component.transform, to: &grid)
        }

        // 2. shapeHeight rescale.
        if let targetHeight = component.shapeHeight,
           let mm = grid.minMaxMaskedHeight() {
            let span = mm.max - mm.min
            if span > 1e-9 {
                let scale = targetHeight / span
                let minH = mm.min
                for k in grid.mask.indices where grid.mask[k] != 0 {
                    grid.heights[k] = Float(minH + (Double(grid.heights[k]) - minH) * scale)
                }
            }
        }

        // Compute transformed active masked bbox once if tilt or fade is present.
        if component.tilt != nil || component.fade != nil, let bbox = grid.activeMaskedBounds() {
            let cols = grid.columns, rows = grid.rows
            let ox = grid.spec.origin.x, oy = grid.spec.origin.y
            let cs = grid.spec.cellSize

            // 3. Tilt
            if let tilt = component.tilt {
                let anchor = Vec2(bbox.min.x + tilt.localAnchor.x * bbox.width,
                                  bbox.min.y + tilt.localAnchor.y * bbox.height)
                let dirPt = Vec2(bbox.min.x + tilt.localDirectionPoint.x * bbox.width,
                                 bbox.min.y + tilt.localDirectionPoint.y * bbox.height)
                let d = dirPt - anchor
                let len = d.length
                if len > 1e-9 {
                    let ux = d.x / len, uy = d.y / len
                    let slope = tan(tilt.angleDegrees * .pi / 180.0)
                    for j in 0..<rows {
                        let py = oy + Double(j) * cs - anchor.y
                        let rowBase = j * cols
                        for i in 0..<cols {
                            let k = rowBase + i
                            if grid.mask[k] == 0 { continue }
                            let px = ox + Double(i) * cs - anchor.x
                            let proj = px * ux + py * uy
                            grid.heights[k] += Float(proj * slope)
                        }
                    }
                }
            }

            // 4. Fade
            if let fade = component.fade, fade.percent > 0 {
                let anchor = Vec2(bbox.min.x + fade.localAnchor.x * bbox.width,
                                  bbox.min.y + fade.localAnchor.y * bbox.height)
                let dirPt = Vec2(bbox.min.x + fade.localDirectionPoint.x * bbox.width,
                                 bbox.min.y + fade.localDirectionPoint.y * bbox.height)
                let v = dirPt - anchor
                let lenSq = v.x * v.x + v.y * v.y
                if lenSq > 1e-12 {
                    let invLenSq = 1.0 / lenSq
                    let frac = fade.percent / 100.0
                    for j in 0..<rows {
                        let py = oy + Double(j) * cs - anchor.y
                        let rowBase = j * cols
                        for i in 0..<cols {
                            let k = rowBase + i
                            if grid.mask[k] == 0 { continue }
                            let px = ox + Double(i) * cs - anchor.x
                            let t = min(1.0, max(0.0, (px * v.x + py * v.y) * invLenSq))
                            grid.heights[k] *= Float(1.0 - frac * t)
                        }
                    }
                }
            }
        }

        // 5. baseHeight uniform pedestal.
        if abs(component.baseHeight) > 1e-12 {
            let bh = Float(component.baseHeight)
            for k in grid.mask.indices where grid.mask[k] != 0 {
                grid.heights[k] += bh
            }
        }

        // 6. Separable masked Gaussian smooth.
        if component.smoothStrength > 1e-9 {
            applyGaussianSmooth(strength: component.smoothStrength, units: units, to: &grid)
        }
    }

    private static func applyTransform(_ tr: ReliefTransform, to grid: inout ReliefGrid) {
        guard let bbox = grid.activeMaskedBounds() else { return }
        let pivot = Vec2(0.5 * (bbox.min.x + bbox.max.x), 0.5 * (bbox.min.y + bbox.max.y))
        let sx = (tr.mirrorX ? -1.0 : 1.0) * tr.scaleX
        let sy = (tr.mirrorY ? -1.0 : 1.0) * tr.scaleY
        guard abs(sx) > 1e-9, abs(sy) > 1e-9 else { return }
        let invSX = 1.0 / sx
        let invSY = 1.0 / sy
        let rad = -tr.rotationDegrees * .pi / 180.0
        let cosR = cos(rad), sinR = sin(rad)
        let src = grid

        var out = ReliefGrid(spec: grid.spec)
        let cols = grid.columns, rows = grid.rows
        let ox = grid.spec.origin.x, oy = grid.spec.origin.y
        let cs = grid.spec.cellSize
        let tx = pivot.x + tr.offset.x
        let ty = pivot.y + tr.offset.y

        let bandCount = rows >= 64 ? min(16, max(1, rows / 32)) : 1
        let rowsPerBand = (rows + bandCount - 1) / bandCount
        out.heights.withUnsafeMutableBufferPointer { hBuf in
            out.mask.withUnsafeMutableBufferPointer { mBuf in
                let hPtr = SendableMutablePointer(hBuf.baseAddress!)
                let mPtr = SendableMutablePointer(mBuf.baseAddress!)
                parallelFor(bandCount) { band in
                    let jStart = band * rowsPerBand
                    let jEnd = min(rows, jStart + rowsPerBand)
                    for j in jStart..<jEnd {
                        let wy = oy + Double(j) * cs - ty
                        let rowBase = j * cols
                        for i in 0..<cols {
                            let wx = ox + Double(i) * cs - tx
                            // Inverse of: translate(pivot + offset) * rotate(deg) * scale(sx, sy) * translate(-pivot)
                            let rx = (wx * cosR - wy * sinR) * invSX + pivot.x
                            let ry = (wx * sinR + wy * cosR) * invSY + pivot.y
                            let s = src.sampleBilinear(x: rx, y: ry)
                            if s.valid {
                                let k = rowBase + i
                                hPtr[k] = Float(s.height)
                                mPtr[k] = 1
                            }
                        }
                    }
                }
            }
        }
        grid = out
    }

    private static func applyGaussianSmooth(strength: Double, units: LengthUnit, to grid: inout ReliefGrid) {
        let maxSigmaUnits = units == .inch ? 0.25 : 6.35
        let sigmaUnits = strength * maxSigmaUnits
        let sigmaCells = min(32.0, sigmaUnits / max(grid.cellSize, 1e-9))
        guard sigmaCells >= 0.25 else { return }
        let radius = max(1, min(96, Int(ceil(3.0 * sigmaCells))))
        var kernel = [Float](repeating: 0, count: radius + 1)
        let inv2Sig2 = 1.0 / (2.0 * sigmaCells * sigmaCells)
        for r in 0...radius {
            kernel[r] = Float(exp(-Double(r * r) * inv2Sig2))
        }

        let cols = grid.columns, rows = grid.rows
        var temp = [Float](repeating: 0, count: cols * rows)
        let bandCount = rows >= 64 ? min(16, max(1, rows / 32)) : 1
        let rowsPerBand = (rows + bandCount - 1) / bandCount
        let kArr = kernel

        // Horizontal pass (masked renormalization).
        grid.heights.withUnsafeBufferPointer { srcBuf in
            grid.mask.withUnsafeBufferPointer { maskBuf in
                temp.withUnsafeMutableBufferPointer { dstBuf in
                    let sPtr = SendablePointer(srcBuf.baseAddress!)
                    let mPtr = SendablePointer(maskBuf.baseAddress!)
                    let dPtr = SendableMutablePointer(dstBuf.baseAddress!)
                    parallelFor(bandCount) { band in
                        let jStart = band * rowsPerBand
                        let jEnd = min(rows, jStart + rowsPerBand)
                        for j in jStart..<jEnd {
                            let row = j * cols
                            for i in 0..<cols {
                                let k = row + i
                                if mPtr[k] == 0 { continue }
                                var sum = sPtr[k] * kArr[0]
                                var wSum = kArr[0]
                                let rMin = max(0, i - radius)
                                let rMax = min(cols - 1, i + radius)
                                if rMin < i {
                                    for x in rMin..<i {
                                        let idx = row + x
                                        if mPtr[idx] != 0 {
                                            let w = kArr[i - x]
                                            sum += sPtr[idx] * w
                                            wSum += w
                                        }
                                    }
                                }
                                if i < rMax {
                                    for x in (i + 1)...rMax {
                                        let idx = row + x
                                        if mPtr[idx] != 0 {
                                            let w = kArr[x - i]
                                            sum += sPtr[idx] * w
                                            wSum += w
                                        }
                                    }
                                }
                                dPtr[k] = sum / wSum
                            }
                        }
                    }
                }
            }
        }

        // Vertical pass (masked renormalization).
        temp.withUnsafeBufferPointer { srcBuf in
            grid.mask.withUnsafeBufferPointer { maskBuf in
                grid.heights.withUnsafeMutableBufferPointer { dstBuf in
                    let sPtr = SendablePointer(srcBuf.baseAddress!)
                    let mPtr = SendablePointer(maskBuf.baseAddress!)
                    let dPtr = SendableMutablePointer(dstBuf.baseAddress!)
                    parallelFor(bandCount) { band in
                        let jStart = band * rowsPerBand
                        let jEnd = min(rows, jStart + rowsPerBand)
                        for j in jStart..<jEnd {
                            let row = j * cols
                            let yMin = max(0, j - radius)
                            let yMax = min(rows - 1, j + radius)
                            for i in 0..<cols {
                                let k = row + i
                                if mPtr[k] == 0 { continue }
                                var sum = sPtr[k] * kArr[0]
                                var wSum = kArr[0]
                                if yMin < j {
                                    for y in yMin..<j {
                                        let idx = y * cols + i
                                        if mPtr[idx] != 0 {
                                            let w = kArr[j - y]
                                            sum += sPtr[idx] * w
                                            wSum += w
                                        }
                                    }
                                }
                                if j < yMax {
                                    for y in (j + 1)...yMax {
                                        let idx = y * cols + i
                                        if mPtr[idx] != 0 {
                                            let w = kArr[y - j]
                                            sum += sPtr[idx] * w
                                            wSum += w
                                        }
                                    }
                                }
                                dPtr[k] = sum / wSum
                            }
                        }
                    }
                }
            }
        }
    }
}

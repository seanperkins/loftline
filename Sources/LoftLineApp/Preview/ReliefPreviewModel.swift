import AppKit
import CADCore
import CAMCore
import CoreGraphics
import Foundation
import SceneKit
import SwiftUI
import LoftLineKit

/// Evaluates `ReliefModel` off the main thread with a bounded LRU `ReliefEvaluationCache`,
/// driving both the 3D `StockScene` (`HeightfieldMesh` Z-up overload) and the 2D shaded grayscale underlay.
@MainActor
final class ReliefPreviewModel: ObservableObject {
    let stockScene = StockScene()
    private let cache = ReliefEvaluationCache()
    private var mesh = HeightfieldMesh()
    private var evalTask: Task<Void, Never>?
    private var lastJob: JobSetup?

    @Published var isEvaluating = false
    @Published var diagnostics: [ReliefDiagnostic] = []
    @Published var activeBounds: Rect2? = nil
    @Published var compositeThickness: Double = 0
    @Published var maxDepth: Double = 0
    @Published var cellSize: Double = 0
    @Published var errorMessage: String? = nil
    @Published var underlayImage: CGImage? = nil

    func cancel() {
        evalTask?.cancel()
        evalTask = nil
    }

    /// Triggers an asynchronous, cancellable off-main-thread relief evaluation and updates `stockScene` + `underlayImage`.
    func refresh(document: Document, reliefModel: ReliefModel?, appearance: StockAppearance = .default,
                 onUpdated: ((CGImage?, Double?) -> Void)? = nil) {
        evalTask?.cancel()
        let primaryJob = document.job(ofSheet: MaterialSheet.primaryID) ?? document.job
        if lastJob != primaryJob {
            stockScene.configure(job: primaryJob)
            lastJob = primaryJob
        }
        guard let reliefModel, reliefModel.hasComponents else {
            isEvaluating = false
            diagnostics = []
            activeBounds = nil
            compositeThickness = 0
            maxDepth = 0
            cellSize = 0
            errorMessage = nil
            underlayImage = nil
            onUpdated?(nil, nil)
            return
        }

        isEvaluating = true
        errorMessage = nil
        let docSnapshot = document
        let modelSnapshot = reliefModel
        let cacheRef = cache
        let currentMesh = mesh
        let unitsPerInch = document.units == .inch ? 1.0 : 25.4
        let thickness = primaryJob.thickness

        evalTask = Task.detached(priority: .userInitiated) {
            do {
                let result = try ReliefCompositor.evaluate(
                    model: modelSnapshot, document: docSnapshot, cache: cacheRef, strictForCAM: false
                )
                if Task.isCancelled { return }
                var updatedMesh = currentMesh
                updatedMesh.update(
                    from: result.grid, thickness: thickness,
                    datum: result.datum, dirty: nil, maxVertices: 200_000,
                    appearance: appearance, unitsPerInch: unitsPerInch
                )
                if Task.isCancelled { return }
                let finalMesh = updatedMesh
                let underlay = Self.makeUnderlayImage(from: result.grid)
                if Task.isCancelled { return }

                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.mesh = finalMesh
                    self.stockScene.updateStock(finalMesh)
                    self.diagnostics = result.diagnostics
                    self.activeBounds = result.hasMaskedCells ? result.activeMaskedBounds : nil
                    self.compositeThickness = result.datum.span
                    self.maxDepth = result.datum.maxDepth
                    self.cellSize = result.grid.cellSize
                    self.underlayImage = underlay
                    self.isEvaluating = false
                    onUpdated?(underlay, result.hasMaskedCells ? result.datum.maxDepth : nil)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.errorMessage = ToolpathCalculator.describe(error)
                    self.isEvaluating = false
                }
            }
        }
    }

    /// Generates a shaded grayscale `CGImage` (Y-flipped for CoreGraphics drawing in material bounds)
    /// from `grid` for the 2D canvas underlay.
    nonisolated static func makeUnderlayImage(from grid: ReliefGrid, maxSide: Int = 512) -> CGImage? {
        guard let mm = grid.minMaxMaskedHeight() else { return nil }
        let cols = grid.columns, rows = grid.rows
        let scale = min(1.0, Double(maxSide) / Double(max(cols, rows)))
        let w = max(2, Int((Double(cols) * scale).rounded()))
        let h = max(2, Int((Double(rows) * scale).rounded()))
        let span = max(mm.max - mm.min, 1e-9)

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for py in 0..<h {
            // CoreGraphics CGImage row 0 is top of image -> world max Y (row = rows - 1).
            let srcJ = min(rows - 1, max(0, Int(Double(h - 1 - py) / Double(h - 1) * Double(rows - 1))))
            let rowBase = srcJ * cols
            for px in 0..<w {
                let srcI = min(cols - 1, max(0, Int(Double(px) / Double(w - 1) * Double(cols - 1))))
                let k = rowBase + srcI
                guard grid.mask[k] != 0 else { continue }
                let norm = min(1.0, max(0.0, (Double(grid.heights[k]) - mm.min) / span))
                // Subtle directional hillshade from top-left for crisp visual depth on 2D canvas.
                let left = srcI > 0 && grid.mask[k - 1] != 0 ? Double(grid.heights[k - 1]) : Double(grid.heights[k])
                let right = srcI + 1 < cols && grid.mask[k + 1] != 0 ? Double(grid.heights[k + 1]) : Double(grid.heights[k])
                let down = srcJ > 0 && grid.mask[k - cols] != 0 ? Double(grid.heights[k - cols]) : Double(grid.heights[k])
                let up = srcJ + 1 < rows && grid.mask[k + cols] != 0 ? Double(grid.heights[k + cols]) : Double(grid.heights[k])
                let dx = (right - left) / max(2.0 * grid.cellSize, 1e-6)
                let dy = (up - down) / max(2.0 * grid.cellSize, 1e-6)
                let nx = -dx, ny = -dy, nz = 1.0
                let invLen = 1.0 / (nx * nx + ny * ny + nz * nz).squareRoot()
                let light = max(0.25, min(1.0, (-0.45 * nx + 0.45 * ny + 0.77 * nz) * invLen))
                let shade = 0.45 * norm + 0.55 * light
                let v = UInt8(max(0, min(255, Int((70.0 + shade * 175.0).rounded()))))
                let o = (py * w + px) * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 210
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

/// Interactive 3D relief model view inside `Preview3DHost`'s `3D Model` mode.
struct ReliefModelPreviewView: View {
    @ObservedObject var document: LoftLineDocument
    @StateObject private var model = ReliefPreviewModel()

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                StockSceneView(stockScene: model.stockScene)
                HStack(spacing: 8) {
                    if model.isEvaluating {
                        ProgressView().controlSize(.small)
                        Text("Updating relief…").font(.caption)
                    } else if let err = model.errorMessage {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    } else if model.activeBounds != nil {
                        let u = document.units.abbreviation
                        Text("Height: \(RulerTicks.label(model.compositeThickness)) \(u) · Depth: \(RulerTicks.label(model.maxDepth)) \(u) · Cell: \(RulerTicks.label(model.cellSize)) \(u)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        Button("Top") { model.stockScene.setView(.top) }
                        Button("Front") { model.stockScene.setView(.front) }
                        Button("Iso") { model.stockScene.setView(.threeQuarter) }
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.ultraThinMaterial)
            }
        }
        .onAppear { triggerRefresh() }
        .onChange(of: document.effectiveReliefModel) { _, _ in triggerRefresh() }
        .onChange(of: document.designRevision) { _, _ in triggerRefresh() }
        .onDisappear { model.cancel() }
    }

    private func triggerRefresh() {
        model.refresh(document: document.document, reliefModel: document.effectiveReliefModel) { img, maxD in
            document.reliefUnderlayImage = img
            document.reliefMaxDepth = maxD
        }
    }
}

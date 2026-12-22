import AppKit
import CADCore
import CAMCore
import SwiftUI
import UniformTypeIdentifiers
import LoftLineKit

enum ReliefSheetKind: String, Identifiable, Equatable {
    case createShape
    case twoRailSweep
    case extrude
    case importDepthMap

    var id: String { rawValue }
}

struct ReliefSheetHost: View {
    @ObservedObject var document: LoftLineDocument
    var kind: ReliefSheetKind

    var body: some View {
        switch kind {
        case .createShape: CreateShapeSheet(document: document)
        case .twoRailSweep: TwoRailSweepSheet(document: document)
        case .extrude: ExtrudeReliefSheet(document: document)
        case .importDepthMap: ImportDepthMapSheet(document: document)
        }
    }
}

// MARK: Create Shape

struct CreateShapeSheet: View {
    @ObservedObject var document: LoftLineDocument
    @Environment(\.dismiss) private var dismiss

    enum ProfileChoice: String, CaseIterable { case curved = "Curved", angular = "Angular", flat = "Flat" }
    enum LimitChoice: String, CaseIterable { case none = "No Limit", limit = "Limit to Height", scaleExact = "Scale to Exact Height" }

    @State private var name = "Shape Relief"
    @State private var profile: ProfileChoice = .curved
    @State private var angleDegrees: Double = 45
    @State private var limitChoice: LimitChoice = .none
    @State private var limitHeight: Double = 0.25
    @State private var baseHeight: Double = 0
    @State private var combineMode: ReliefCombineMode = .add

    private var selectedClosedIDs: [UUID] {
        document.selectedShapes.filter { $0.paths.contains(where: \.isClosed) }.map(\.id)
    }

    var body: some View {
        let u = document.units.abbreviation
        VStack(alignment: .leading, spacing: 12) {
            Text("Create 3D Shape").font(.headline)
            Text(selectedClosedIDs.isEmpty
                 ? "Select one or more closed vectors on the 2D canvas first."
                 : "Using \(selectedClosedIDs.count) selected closed vector(s).")
                .font(.caption).foregroundStyle(selectedClosedIDs.isEmpty ? .orange : .secondary)

            Form {
                TextField("Name", text: $name)
                Picker("Profile", selection: $profile) {
                    ForEach(ProfileChoice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                if profile != .flat {
                    HStack {
                        Text("Angle")
                        Slider(value: $angleDegrees, in: 1...89.5)
                        Text(String(format: "%.1f°", angleDegrees)).frame(width: 44, alignment: .trailing)
                    }
                    Picker("Height", selection: $limitChoice) {
                        ForEach(LimitChoice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if limitChoice != .none {
                        HStack {
                            Text("Target height")
                            TextField("0.25", value: $limitHeight, format: .number.precision(.fractionLength(0...4)))
                                .frame(width: 80)
                            Text(u).foregroundStyle(.secondary)
                        }
                    }
                }

                HStack {
                    Text("Base height")
                    TextField("0", value: $baseHeight, format: .number.precision(.fractionLength(0...4)))
                        .frame(width: 80)
                    Text(u).foregroundStyle(.secondary)
                }

                Picker("Combine mode", selection: $combineMode) {
                    Text("Add (+)").tag(ReliefCombineMode.add)
                    Text("Subtract (−)").tag(ReliefCombineMode.subtract)
                    Text("Merge High").tag(ReliefCombineMode.mergeHigh)
                    Text("Merge Low").tag(ReliefCombineMode.mergeLow)
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Cancel") { document.cancelLiveReliefEdit(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Apply") { applyAndClose() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedClosedIDs.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear {
            if document.units == .millimeter { limitHeight = 6.0 }
            updateLivePreview()
        }
        .onChange(of: profile) { _, _ in updateLivePreview() }
        .onChange(of: angleDegrees) { _, _ in updateLivePreview() }
        .onChange(of: limitChoice) { _, _ in updateLivePreview() }
        .onChange(of: limitHeight) { _, _ in updateLivePreview() }
        .onChange(of: baseHeight) { _, _ in updateLivePreview() }
        .onChange(of: combineMode) { _, _ in updateLivePreview() }
    }

    private func buildComponent() -> ReliefComponent {
        let prof: ShapeRelief.Profile
        switch profile {
        case .curved: prof = .curved(angleDegrees: angleDegrees)
        case .angular: prof = .angular(angleDegrees: angleDegrees)
        case .flat: prof = .flat
        }
        let lim: ShapeRelief.HeightLimit
        switch limitChoice {
        case .none: lim = .none
        case .limit: lim = .limit(max(0.001, limitHeight))
        case .scaleExact: lim = .scaleExact(max(0.001, limitHeight))
        }
        return ReliefComponent(
            name: name.isEmpty ? "Shape Relief" : name,
            combineMode: combineMode,
            source: .shape(ShapeRelief(shapeIDs: selectedClosedIDs, profile: prof, heightLimit: lim)),
            baseHeight: baseHeight
        )
    }

    private func updateLivePreview() {
        guard !selectedClosedIDs.isEmpty else { return }
        let comp = buildComponent()
        document.beginOrUpdateLiveReliefEdit { model in
            if model.levels.isEmpty { model.levels = [ReliefLevel(name: "Level 1")] }
            model.levels[0].components.append(comp)
        }
    }

    private func applyAndClose() {
        document.cancelLiveReliefEdit()
        let comp = buildComponent()
        document.performRelief("Create 3D Shape") { doc in
            try ReliefCommands.addComponent(comp, in: &doc)
            document.selectedReliefComponentID = comp.id
        }
        dismiss()
    }
}

// MARK: Two-Rail Sweep

struct TwoRailSweepSheet: View {
    @ObservedObject var document: LoftLineDocument
    @Environment(\.dismiss) private var dismiss

    @State private var name = "Two-Rail Sweep"
    @State private var railAID: UUID?
    @State private var railBID: UUID?
    @State private var crossSectionID: UUID?
    @State private var scaleHeightWithWidth = true
    @State private var reverseRailB = false
    @State private var fillCenter = false
    @State private var combineMode: ReliefCombineMode = .add

    var body: some View {
        let shapes = document.document.shapes
        VStack(alignment: .leading, spacing: 12) {
            Text("Two-Rail Sweep").font(.headline)
            Form {
                TextField("Name", text: $name)
                Picker("Drive Rail A", selection: $railAID) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(shapes) { s in Text(s.name.isEmpty ? "Vector" : s.name).tag(Optional(s.id)) }
                }
                Picker("Drive Rail B", selection: $railBID) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(shapes) { s in Text(s.name.isEmpty ? "Vector" : s.name).tag(Optional(s.id)) }
                }
                Picker("Cross-Section", selection: $crossSectionID) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(shapes) { s in Text(s.name.isEmpty ? "Vector" : s.name).tag(Optional(s.id)) }
                }
                Toggle("Scale height with width", isOn: $scaleHeightWithWidth)
                Toggle("Reverse Rail B", isOn: $reverseRailB)
                Toggle("Fill center of nested closed rails", isOn: $fillCenter)
                Picker("Combine mode", selection: $combineMode) {
                    Text("Add (+)").tag(ReliefCombineMode.add)
                    Text("Subtract (−)").tag(ReliefCombineMode.subtract)
                    Text("Merge High").tag(ReliefCombineMode.mergeHigh)
                    Text("Merge Low").tag(ReliefCombineMode.mergeLow)
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Apply") {
                    guard let a = railAID, let b = railBID, let cs = crossSectionID else { return }
                    let comp = ReliefComponent(
                        name: name.isEmpty ? "Two-Rail Sweep" : name,
                        combineMode: combineMode,
                        source: .twoRailSweep(TwoRailSweepRelief(
                            railAID: a, railBID: b, crossSections: [.init(shapeID: cs)],
                            scaleHeightWithWidth: scaleHeightWithWidth, reverseRailB: reverseRailB, fillCenter: fillCenter
                        ))
                    )
                    document.performRelief("Create Two-Rail Sweep") { doc in
                        try ReliefCommands.addComponent(comp, in: &doc)
                        document.selectedReliefComponentID = comp.id
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(railAID == nil || railBID == nil || crossSectionID == nil)
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear {
            let sel = document.selectedShapes.map(\.id)
            if sel.count >= 1 { railAID = sel[0] }
            if sel.count >= 2 { railBID = sel[1] }
            if sel.count >= 3 { crossSectionID = sel[2] }
        }
    }
}

// MARK: Extrude Relief

struct ExtrudeReliefSheet: View {
    @ObservedObject var document: LoftLineDocument
    @Environment(\.dismiss) private var dismiss

    @State private var name = "Extrude Relief"
    @State private var driveRailID: UUID?
    @State private var crossSectionID: UUID?
    @State private var useCustomWidth = false
    @State private var customWidth: Double = 1.0
    @State private var miterCorners = true
    @State private var reverseCrossSection = false
    @State private var combineMode: ReliefCombineMode = .add

    var body: some View {
        let shapes = document.document.shapes
        let u = document.units.abbreviation
        VStack(alignment: .leading, spacing: 12) {
            Text("Extrude Along Vector").font(.headline)
            Form {
                TextField("Name", text: $name)
                Picker("Drive Rail", selection: $driveRailID) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(shapes) { s in Text(s.name.isEmpty ? "Vector" : s.name).tag(Optional(s.id)) }
                }
                Picker("Cross-Section", selection: $crossSectionID) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(shapes) { s in Text(s.name.isEmpty ? "Vector" : s.name).tag(Optional(s.id)) }
                }
                Toggle("Stretch to width", isOn: $useCustomWidth)
                if useCustomWidth {
                    HStack {
                        Text("Width")
                        TextField("1.0", value: $customWidth, format: .number.precision(.fractionLength(0...4)))
                            .frame(width: 80)
                        Text(u).foregroundStyle(.secondary)
                    }
                }
                Toggle("Miter sharp corners", isOn: $miterCorners)
                Toggle("Reverse cross-section", isOn: $reverseCrossSection)
                Picker("Combine mode", selection: $combineMode) {
                    Text("Add (+)").tag(ReliefCombineMode.add)
                    Text("Subtract (−)").tag(ReliefCombineMode.subtract)
                    Text("Merge High").tag(ReliefCombineMode.mergeHigh)
                    Text("Merge Low").tag(ReliefCombineMode.mergeLow)
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Apply") {
                    guard let r = driveRailID, let cs = crossSectionID else { return }
                    let comp = ReliefComponent(
                        name: name.isEmpty ? "Extrude Relief" : name,
                        combineMode: combineMode,
                        source: .extrude(ExtrudeRelief(
                            driveRailID: r, crossSectionID: cs,
                            stretchToWidth: useCustomWidth ? max(0.001, customWidth) : nil,
                            miterCorners: miterCorners, reverseCrossSection: reverseCrossSection
                        ))
                    )
                    document.performRelief("Create Extrude Relief") { doc in
                        try ReliefCommands.addComponent(comp, in: &doc)
                        document.selectedReliefComponentID = comp.id
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(driveRailID == nil || crossSectionID == nil)
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear {
            if document.units == .millimeter { customWidth = 25.0 }
            let sel = document.selectedShapes.map(\.id)
            if sel.count >= 1 { driveRailID = sel[0] }
            if sel.count >= 2 { crossSectionID = sel[1] }
        }
    }
}

// MARK: Import Depth Map

struct ImportDepthMapSheet: View {
    @ObservedObject var document: LoftLineDocument
    @Environment(\.dismiss) private var dismiss

    @State private var name = "Depth Map"
    @State private var imported: (width: Int, height: Int, rgba16PNG: Data)?
    @State private var zHeight: Double = 0.25
    @State private var invert = false
    @State private var combineMode: ReliefCombineMode = .add
    @State private var loadError: String?

    var body: some View {
        let u = document.units.abbreviation
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Depth Map").font(.headline)
            Form {
                HStack {
                    Button("Choose Image…") { pickImage() }
                    if let imported {
                        Text("\(imported.width)×\(imported.height) px").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("PNG, TIFF, JPEG, WebP, HEIC").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let loadError {
                    Text(loadError).font(.caption).foregroundStyle(.red)
                }
                TextField("Name", text: $name)
                HStack {
                    Text("Relief height")
                    TextField("0.25", value: $zHeight, format: .number.precision(.fractionLength(0...4)))
                        .frame(width: 80)
                    Text(u).foregroundStyle(.secondary)
                }
                Toggle("Invert height (black = high)", isOn: $invert)
                Picker("Combine mode", selection: $combineMode) {
                    Text("Add (+)").tag(ReliefCombineMode.add)
                    Text("Subtract (−)").tag(ReliefCombineMode.subtract)
                    Text("Merge High").tag(ReliefCombineMode.mergeHigh)
                    Text("Merge Low").tag(ReliefCombineMode.mergeLow)
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Import") {
                    guard let imported else { return }
                    let job = document.document.job(ofSheet: MaterialSheet.primaryID) ?? document.document.job
                    let aspect = Double(imported.width) / Double(max(1, imported.height))
                    let w = min(job.width * 0.8, job.height * 0.8 * aspect)
                    let h = w / max(aspect, 1e-6)
                    let rect = Rect2(x: (job.width - w) * 0.5, y: (job.height - h) * 0.5, width: w, height: h)
                    let comp = ReliefComponent(
                        name: name.isEmpty ? "Depth Map" : name,
                        combineMode: combineMode,
                        source: .depthMap(DepthMapRelief(
                            png: RasterBlob(data: imported.rgba16PNG),
                            pixelWidth: imported.width, pixelHeight: imported.height,
                            rect: rect, invert: invert, zHeight: max(0.001, zHeight)
                        ))
                    )
                    document.performRelief("Import Depth Map") { doc in
                        try ReliefCommands.addComponent(comp, in: &doc)
                        document.selectedReliefComponentID = comp.id
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(imported == nil)
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear {
            if document.units == .millimeter { zHeight = 6.0 }
        }
    }

    private func pickImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = RasterCodec.fileExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let raw = try Data(contentsOf: url)
            guard let res = RasterCodec.importDepthMap16(from: raw, maxPixels: ReliefModel.maxDepthMapPixels) else {
                loadError = "Could not decode image (or image exceeds 16M pixel limit)."
                return
            }
            imported = res
            name = url.deletingPathExtension().lastPathComponent
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }
}

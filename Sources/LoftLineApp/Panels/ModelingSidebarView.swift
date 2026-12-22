import CADCore
import CAMCore
import SwiftUI
import LoftLineKit

/// Modeling sidebar tab: parametric creation tools, collapsible Level/Component tree,
/// standalone Imported Models section with one-click "Add to Relief", and Z Placement / Resolution footer.
struct ModelingSidebarView: View {
    @ObservedObject var document: LoftLineDocument

    private var reliefModel: ReliefModel? { document.effectiveReliefModel }
    private var diagnosticsByComponent: [UUID: [ReliefDiagnostic]] {
        Dictionary(grouping: ReliefCommands.diagnostics(for: document.document), by: \.componentID)
    }

    var body: some View {
        VStack(spacing: 0) {
            actionBar
            Divider()
            componentTree
            Divider()
            placementFooter
        }
    }

    // MARK: Action Bar

    private var actionBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    document.sheet = .reliefSheet(.createShape)
                } label: {
                    Label("Shape", systemImage: "capsule.portrait")
                }
                .help("Create 3D relief shape from selected closed vectors")

                Button {
                    document.sheet = .reliefSheet(.twoRailSweep)
                } label: {
                    Label("Sweep", systemImage: "wave.3.right")
                }
                .help("Create two-rail sweep relief")

                Button {
                    document.sheet = .reliefSheet(.extrude)
                } label: {
                    Label("Extrude", systemImage: "arrow.up.right.and.arrow.down.left.rectangle")
                }
                .help("Extrude a cross-section along a drive rail")
            }
            .controlSize(.small)

            HStack(spacing: 6) {
                Button {
                    document.sheet = .reliefSheet(.importDepthMap)
                } label: {
                    Label("Depth Map", systemImage: "photo")
                }
                .help("Import grayscale heightmap image as a 3D relief component")

                Button {
                    document.importReliefMeshPanel()
                } label: {
                    Label("3D Model", systemImage: "cube.transparent")
                }
                .help("Import STL/OBJ/DAE mesh into the relief component tree")

                Spacer()

                Menu {
                    Button("Add Level") {
                        let count = (document.document.reliefModel?.levels.count ?? 0) + 1
                        document.performRelief("Add Relief Level") { doc in
                            _ = try ReliefCommands.addLevel(named: "Level \(count)", in: &doc)
                        }
                    }
                    Button("Bake Visible Composite") {
                        document.performRelief("Bake Visible Relief") { doc in
                            let baked = try ReliefCommands.bakeVisible(in: &doc)
                            document.selectedReliefComponentID = baked.id
                        }
                    }
                    .disabled(!(document.document.reliefModel?.hasComponents ?? false))
                    Divider()
                    Button("Export 3D Model (STL)…") {
                        document.exportCompositeSTL()
                    }
                    .disabled(!(document.document.reliefModel?.hasComponents ?? false))
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("More modeling actions")
            }
            .controlSize(.small)
        }
        .padding(8)
    }

    // MARK: Component Tree

    private var componentTree: some View {
        let levels = reliefModel?.levels ?? []
        let hasAny = reliefModel?.hasComponents ?? false
        let diagMap = diagnosticsByComponent

        return List(selection: $document.selectedReliefComponentID) {
            if !levels.isEmpty {
                ForEach(levels) { level in
                    Section {
                        ForEach(level.components) { comp in
                            componentRow(comp, level: level, diagnostics: diagMap[comp.id] ?? [])
                                .tag(Optional(comp.id))
                        }
                    } header: {
                        levelHeader(level)
                    }
                }
            }

            if !document.document.models.isEmpty {
                Section("Imported Models") {
                    ForEach(document.document.models) { m in
                        HStack(spacing: 6) {
                            Image(systemName: "cube").foregroundStyle(.secondary)
                            Text(m.name).lineLimit(1)
                            Spacer()
                            Button("Add to Relief") {
                                document.performRelief("Add Model to Relief") { doc in
                                    let created = try ReliefCommands.copyPlacedModelIntoRelief(id: m.id, in: &doc)
                                    document.selectedReliefComponentID = created.id
                                }
                            }
                            .controlSize(.mini)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if !hasAny && document.document.models.isEmpty {
                ContentUnavailableView {
                    Label("No 3D Components", systemImage: "cube.transparent")
                } description: {
                    Text("Select closed vectors and choose Shape, Sweep, Extrude, or import a Depth Map.")
                }
            }
        }
    }

    private func levelHeader(_ level: ReliefLevel) -> some View {
        HStack(spacing: 6) {
            Button {
                document.performRelief("Toggle Level Visibility") { doc in
                    try ReliefCommands.updateLevel(id: level.id, isVisible: !level.isVisible, in: &doc)
                }
            } label: {
                Image(systemName: level.isVisible ? "eye" : "eye.slash")
            }
            .buttonStyle(.icon)
            .accessibilityLabel(level.isVisible ? "Hide level \(level.name)" : "Show level \(level.name)")

            Text(level.name).font(.headline).lineLimit(1)
            Spacer()
            Text(combineBadge(level.combineMode))
                .font(.caption2.monospaced())
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(.quaternary, in: Capsule())
        }
        .contextMenu {
            Menu("Combine Mode") {
                ForEach(ReliefCombineMode.allCases, id: \.self) { mode in
                    Button(modeLabel(mode)) {
                        document.performRelief("Set Level Combine Mode") { doc in
                            try ReliefCommands.updateLevel(id: level.id, combineMode: mode, in: &doc)
                        }
                    }
                }
            }
            Divider()
            Button("Delete Level", role: .destructive) {
                document.performRelief("Delete Relief Level") { doc in
                    try ReliefCommands.removeLevel(id: level.id, in: &doc)
                }
            }
        }
    }

    private func componentRow(_ comp: ReliefComponent, level: ReliefLevel, diagnostics: [ReliefDiagnostic]) -> some View {
        HStack(spacing: 6) {
            Button {
                var updated = comp
                updated.isVisible.toggle()
                document.performRelief("Toggle Component Visibility") { doc in
                    try ReliefCommands.updateComponent(updated, in: &doc)
                }
            } label: {
                Image(systemName: comp.isVisible ? "eye" : "eye.slash")
            }
            .buttonStyle(.icon)
            .accessibilityLabel(comp.isVisible ? "Hide \(comp.name)" : "Show \(comp.name)")

            Image(systemName: sourceIcon(comp.source)).foregroundStyle(.secondary).frame(width: 14)
            Text(comp.name).lineLimit(1)
            Spacer()
            if !diagnostics.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(diagnostics.map(\.message).joined(separator: "\n"))
            }
            Text(combineBadge(comp.combineMode))
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
        .opacity(comp.isVisible && level.isVisible ? 1 : 0.5)
        .contextMenu {
            Menu("Combine Mode") {
                ForEach(ReliefCombineMode.allCases, id: \.self) { mode in
                    Button(modeLabel(mode)) {
                        var updated = comp; updated.combineMode = mode
                        document.performRelief("Change Combine Mode") { doc in
                            try ReliefCommands.updateComponent(updated, in: &doc)
                        }
                    }
                }
            }
            Button("Duplicate") {
                document.performRelief("Duplicate Component") { doc in
                    let copy = try ReliefCommands.duplicateComponent(id: comp.id, in: &doc)
                    document.selectedReliefComponentID = copy.id
                }
            }
            Button("Bake Component") {
                document.performRelief("Bake Component") { doc in
                    _ = try ReliefCommands.bakeComponent(id: comp.id, in: &doc)
                }
            }
            Divider()
            Button("Delete", role: .destructive) {
                document.performRelief("Delete Component") { doc in
                    try ReliefCommands.removeComponent(id: comp.id, in: &doc)
                }
                if document.selectedReliefComponentID == comp.id { document.selectedReliefComponentID = nil }
            }
        }
    }

    // MARK: Placement & Resolution Footer

    private var placementFooter: some View {
        let model = reliefModel ?? ReliefModel()
        let primaryJob = document.document.job(ofSheet: MaterialSheet.primaryID) ?? document.document.job
        let spec = try? ReliefGridSpec(bounds: primaryJob.materialBounds, resolution: model.resolution)
        let u = document.units.abbreviation
        let deeperIssues = PreflightChecks.modelsDeeperThanStock(document.document)
            .filter { $0.message.contains("Composite 3D relief") }

        return VStack(alignment: .leading, spacing: 6) {
            Picker("Resolution", selection: Binding(
                get: { model.resolution },
                set: { res in
                    document.performRelief("Change Modeling Resolution") { doc in
                        try ReliefCommands.updateResolution(res, in: &doc)
                    }
                }
            )) {
                ForEach(ReliefModelingResolution.allCases, id: \.self) { res in
                    Text(res.displayName).tag(res)
                }
            }
            .controlSize(.small)

            if let spec {
                Text("Grid: \(spec.columns)×\(spec.rows) (\(RulerTicks.label(spec.cellSize)) \(u)/cell)")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            HStack {
                Text("Gap below top").font(.caption)
                Spacer()
                TextField("0", value: Binding(
                    get: { model.zPlacement.gapAboveModel },
                    set: { val in
                        var zp = model.zPlacement; zp.gapAboveModel = max(0, val)
                        document.performRelief("Update Relief Gap") { doc in
                            try ReliefCommands.updateZPlacement(zp, in: &doc)
                        }
                    }
                ), format: .number.precision(.fractionLength(0...4)))
                .textFieldStyle(.roundedBorder)
                .frame(width: 72)
                Text(u).font(.caption).foregroundStyle(.secondary)
            }

            Toggle("Zero Plane", isOn: Binding(
                get: { model.zPlacement.zeroPlane },
                set: { on in
                    var zp = model.zPlacement; zp.zeroPlane = on
                    document.performRelief("Toggle Zero Plane") { doc in
                        try ReliefCommands.updateZPlacement(zp, in: &doc)
                    }
                }
            ))
            .controlSize(.small)

            Toggle("Show 3D Relief in 2D", isOn: $document.showReliefUnderlay)
                .controlSize(.small)

            if let warn = deeperIssues.first {
                Label(warn.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
    }

    private func combineBadge(_ mode: ReliefCombineMode) -> String {
        switch mode {
        case .add: return "+"
        case .subtract: return "−"
        case .mergeHigh: return "Max"
        case .mergeLow: return "Min"
        }
    }

    private func modeLabel(_ mode: ReliefCombineMode) -> String {
        switch mode {
        case .add: return "Add (+)"
        case .subtract: return "Subtract (−)"
        case .mergeHigh: return "Merge High (Max)"
        case .mergeLow: return "Merge Low (Min)"
        }
    }

    private func sourceIcon(_ source: ReliefSource) -> String {
        switch source {
        case .shape: return "capsule.portrait"
        case .twoRailSweep: return "wave.3.right"
        case .extrude: return "arrow.up.right.and.arrow.down.left.rectangle"
        case .depthMap: return "photo"
        case .mesh: return "cube"
        case .baked: return "square.grid.3x3.fill"
        }
    }
}

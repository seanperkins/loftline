import CADCore
import CAMCore
import SwiftUI
import LoftLineKit

/// Inspector for a selected `ReliefComponent`, driving live 3D preview via transient `liveReliefEdit`
/// during slider drags and committing a single undoable step on release.
struct ReliefComponentInspector: View {
    @ObservedObject var document: LoftLineDocument
    var componentID: UUID

    private var component: ReliefComponent? {
        document.effectiveReliefModel?.allComponents.first(where: { $0.id == componentID })
    }

    var body: some View {
        if let comp = component {
            let units = document.units
            let u = units.abbreviation
            let diags = ReliefCommands.diagnostics(for: document.document).filter { $0.componentID == comp.id }

            VStack(alignment: .leading, spacing: 12) {
                InspectorSection(title: "3D Component") {
                    TextField("Name", text: commitBinding(comp.name) { $0.name = $1 })
                        .textFieldStyle(.roundedBorder)

                    Picker("Combine", selection: commitBinding(comp.combineMode) { $0.combineMode = $1 }) {
                        Text("Add (+)").tag(ReliefCombineMode.add)
                        Text("Subtract (−)").tag(ReliefCombineMode.subtract)
                        Text("Merge High").tag(ReliefCombineMode.mergeHigh)
                        Text("Merge Low").tag(ReliefCombineMode.mergeLow)
                    }

                    Toggle("Visible", isOn: commitBinding(comp.isVisible) { $0.isVisible = $1 })

                    if !diags.isEmpty {
                        ForEach(diags, id: \.self) { d in
                            Label(d.message, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                Divider()

                InspectorSection(title: "Height & Smoothing") {
                    HStack {
                        Text("Base height").font(.caption)
                        Spacer()
                        TextField("0", value: commitBinding(comp.baseHeight) { $0.baseHeight = $1 },
                                  format: .number.precision(.fractionLength(0...4)))
                            .textFieldStyle(.roundedBorder).frame(width: 76)
                        Text(u).font(.caption).foregroundStyle(.secondary)
                    }

                    Toggle("Override shape height", isOn: Binding(
                        get: { comp.shapeHeight != nil },
                        set: { on in
                            commitMutation("Toggle Shape Height") { c in
                                c.shapeHeight = on ? (units == .inch ? 0.25 : 6.0) : nil
                            }
                        }
                    ))

                    if let sh = comp.shapeHeight {
                        HStack {
                            Text("Shape height").font(.caption)
                            Spacer()
                            TextField("0.25", value: commitBinding(sh) { $0.shapeHeight = max(0.001, $1) },
                                      format: .number.precision(.fractionLength(0...4)))
                                .textFieldStyle(.roundedBorder).frame(width: 76)
                            Text(u).font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Smooth").font(.caption)
                            Spacer()
                            Text("\(Int((comp.smoothStrength * 100).rounded()))%")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Slider(
                            value: liveBinding(comp.smoothStrength) { $0.smoothStrength = $1 },
                            in: 0...1,
                            onEditingChanged: { editing in
                                if !editing { document.commitLiveReliefEdit(actionName: "Smooth Relief Component") }
                            }
                        )
                        .accessibilityLabel("Smooth strength")
                    }
                }

                Divider()

                InspectorSection(title: "Tilt & Fade") {
                    Toggle("Tilt", isOn: Binding(
                        get: { comp.tilt != nil },
                        set: { on in
                            commitMutation("Toggle Relief Tilt") { c in
                                c.tilt = on ? ReliefTilt(localAnchor: Vec2(0, 0.5), localDirectionPoint: Vec2(1, 0.5), angleDegrees: 5) : nil
                            }
                        }
                    ))
                    if let tilt = comp.tilt {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Tilt angle").font(.caption)
                                Spacer()
                                Text(String(format: "%.1f°", tilt.angleDegrees))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Slider(
                                value: liveBinding(tilt.angleDegrees) { $0.tilt?.angleDegrees = $1 },
                                in: -45...45,
                                onEditingChanged: { editing in
                                    if !editing { document.commitLiveReliefEdit(actionName: "Tilt Relief Component") }
                                }
                            )
                        }
                    }

                    Toggle("Fade", isOn: Binding(
                        get: { comp.fade != nil },
                        set: { on in
                            commitMutation("Toggle Relief Fade") { c in
                                c.fade = on ? ReliefFade(localAnchor: Vec2(0, 0.5), localDirectionPoint: Vec2(1, 0.5), percent: 35) : nil
                            }
                        }
                    ))
                    if let fade = comp.fade {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Fade amount").font(.caption)
                                Spacer()
                                Text("\(Int(fade.percent.rounded()))%")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Slider(
                                value: liveBinding(fade.percent) { $0.fade?.percent = $1 },
                                in: 0...100,
                                onEditingChanged: { editing in
                                    if !editing { document.commitLiveReliefEdit(actionName: "Fade Relief Component") }
                                }
                            )
                        }
                    }
                }

                if !comp.source.isVectorDriven {
                    Divider()
                    InspectorSection(title: "2D Transform") {
                        HStack {
                            Text("Offset X / Y").font(.caption)
                            Spacer()
                            TextField("X", value: commitBinding(comp.transform.offset.x) { $0.transform.offset.x = $1 },
                                      format: .number.precision(.fractionLength(0...3)))
                                .textFieldStyle(.roundedBorder).frame(width: 60)
                            TextField("Y", value: commitBinding(comp.transform.offset.y) { $0.transform.offset.y = $1 },
                                      format: .number.precision(.fractionLength(0...3)))
                                .textFieldStyle(.roundedBorder).frame(width: 60)
                        }
                        HStack {
                            Text("Scale X / Y").font(.caption)
                            Spacer()
                            TextField("1", value: commitBinding(comp.transform.scaleX) { $0.transform.scaleX = max(0.01, $1) },
                                      format: .number.precision(.fractionLength(0...3)))
                                .textFieldStyle(.roundedBorder).frame(width: 60)
                            TextField("1", value: commitBinding(comp.transform.scaleY) { $0.transform.scaleY = max(0.01, $1) },
                                      format: .number.precision(.fractionLength(0...3)))
                                .textFieldStyle(.roundedBorder).frame(width: 60)
                        }
                        HStack {
                            Text("Rotation").font(.caption)
                            Spacer()
                            TextField("0", value: commitBinding(comp.transform.rotationDegrees) { $0.transform.rotationDegrees = $1 },
                                      format: .number.precision(.fractionLength(0...1)))
                                .textFieldStyle(.roundedBorder).frame(width: 64)
                            Text("°").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                Divider()

                HStack {
                    Button("Bake") {
                        document.performRelief("Bake Component") { doc in
                            _ = try ReliefCommands.bakeComponent(id: comp.id, in: &doc)
                        }
                    }
                    Spacer()
                    Button("Delete", role: .destructive) {
                        document.performRelief("Delete Component") { doc in
                            try ReliefCommands.removeComponent(id: comp.id, in: &doc)
                        }
                        document.selectedReliefComponentID = nil
                    }
                }
            }
        } else {
            Text("Select a 3D component in the Modeling sidebar.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func liveBinding<T>(_ value: T, mutate: @escaping (inout ReliefComponent, T) -> Void) -> Binding<T> {
        Binding(
            get: { value },
            set: { newVal in
                document.beginOrUpdateLiveReliefEdit { model in
                    for li in model.levels.indices {
                        if let ci = model.levels[li].components.firstIndex(where: { $0.id == componentID }) {
                            mutate(&model.levels[li].components[ci], newVal)
                            return
                        }
                    }
                }
            }
        )
    }

    private func commitBinding<T>(_ value: T, mutate: @escaping (inout ReliefComponent, T) -> Void) -> Binding<T> {
        Binding(
            get: { value },
            set: { newVal in
                commitMutation("Edit Relief Component") { c in mutate(&c, newVal) }
            }
        )
    }

    private func commitMutation(_ actionName: String, _ mutate: (inout ReliefComponent) -> Void) {
        guard var comp = document.document.reliefModel?.allComponents.first(where: { $0.id == componentID }) else { return }
        mutate(&comp)
        document.performRelief(actionName) { doc in
            try ReliefCommands.updateComponent(comp, in: &doc)
        }
    }
}

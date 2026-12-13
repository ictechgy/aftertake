import SwiftUI

struct AutomationLaneView: View {
    @ObservedObject var beat: BeatModel
    @State private var selectedLane: String?
    @State private var selectedPoint: String?
    @State private var draftTarget = "master"
    @State private var draftParam = AutomationParameter.gain_db
    @State private var draftCurve = AutomationCurve.linear
    @State private var pointCurve = AutomationCurve.linear

    private var lanes: [AutomationLane] { beat.activeDoc.automation ?? [] }
    private var lane: AutomationLane? { lanes.first { $0.id == selectedLane } ?? lanes.first }
    private var targets: [String] { beat.activeDoc.mixerRowIDs + ["master"] }
    private var newTarget: String { targets.contains(draftTarget) ? draftTarget : "master" }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Picker("대상", selection: Binding(get: { newTarget }, set: {
                    draftTarget = $0
                    beat.giveKeysBack()
                })) {
                    ForEach(targets, id: \.self) { row in
                        Text(beat.mixerName(row)).tag(row)
                    }
                }
                Picker("파라미터", selection: Binding(get: { draftParam }, set: {
                    draftParam = $0
                    beat.giveKeysBack()
                })) {
                    ForEach(AutomationParameter.allCases, id: \.self) { p in
                        Text(p.title).tag(p)
                    }
                }
                curvePicker(Binding(get: { draftCurve }, set: {
                    draftCurve = $0
                    beat.giveKeysBack()
                }))
                Button {
                    let existed = lanes.contains { $0.target == newTarget && $0.param == draftParam.rawValue }
                    let id = beat.addAutomationLane(target: newTarget, parameter: draftParam)
                    selectLane(id, newPointCurve: existed ? nil : draftCurve)
                } label: {
                    Label("레인 추가", systemImage: "plus")
                }
                .buttonStyle(OutlineButtonStyle())
                Spacer(minLength: 0)
            }
            if let lane {
                HStack(spacing: 12) {
                    Picker("레인", selection: Binding(get: { lane.id }, set: { selectLane($0) })) {
                        ForEach(lanes) { item in
                            Text(beat.mixerName(item.target) + " · " + parameter(item).title).tag(item.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 180)
                    curvePicker(Binding(get: { curve(lane) }, set: { setCurve($0, in: lane) }))
                    Toggle("레인 뮤트", isOn: Binding(get: { lane.muted == true }, set: { muted in
                        beat.editAutomationLane(lane.id) { $0.muted = muted ? true : nil }
                        beat.giveKeysBack()
                    }))
                    if let point = lane.points.first(where: { $0.id == selectedPoint }) {
                        Button("점 삭제") { delete(point.id, from: lane.id) }
                            .buttonStyle(TextButtonStyle(size: 11, accent: true))
                    }
                    Spacer(minLength: 0)
                    Button(role: .destructive) {
                        beat.removeAutomationLane(lane.id)
                        selectedLane = nil
                        selectedPoint = nil
                        pointCurve = .linear
                        beat.giveKeysBack()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(OutlineButtonStyle())
                    .accessibilityLabel(Text("레인 삭제"))
                    .help(Text("레인 삭제"))
                }
                AutomationGraph(beat: beat, lane: lane, parameter: parameter(lane),
                                curve: pointCurve, selectedPoint: $selectedPoint)
                    .id(lane.id)
            }
        }
        .font(.system(size: 11.5))
        .padding(12)
        .studioCard()
        .disabled(beat.unreadable || beat.isPreviewingProposal)
        // a new lane is for the strip the panel shows (마스터 with none picked), until another is picked here
        .onAppear { if let row = beat.mixerRow { draftTarget = row } }
        .onChange(of: beat.mixerRow) { _, row in if let row { draftTarget = row } }
    }

    private func parameter(_ lane: AutomationLane) -> AutomationParameter {
        AutomationParameter(rawValue: lane.param) ?? .gain_db
    }

    private func curvePicker(_ selection: Binding<AutomationCurve>) -> some View {
        Picker("곡선", selection: selection) {
            ForEach(AutomationCurve.allCases, id: \.self) { curve in
                Text(curve.title).tag(curve)
            }
        }
        .fixedSize()
    }

    private func curve(_ lane: AutomationLane) -> AutomationCurve {
        guard let point = lane.points.first(where: { $0.id == selectedPoint }) else { return pointCurve }
        return point.curve.flatMap(AutomationCurve.init(rawValue:)) ?? .linear
    }

    private func selectLane(_ id: String, newPointCurve: AutomationCurve? = nil) {
        if let newPointCurve {
            pointCurve = newPointCurve
        } else if lane?.id != id {
            pointCurve = lanes.first(where: { $0.id == id })?.points.last?.curve.flatMap(AutomationCurve.init(rawValue:)) ?? .linear
        }
        selectedLane = id
        selectedPoint = nil
        beat.giveKeysBack()
    }

    private func setCurve(_ curve: AutomationCurve, in lane: AutomationLane) {
        pointCurve = curve
        if let selectedPoint {
            beat.editAutomationLane(lane.id) {
                if let index = $0.points.firstIndex(where: { $0.id == selectedPoint }) {
                    $0.points[index].curve = curve == .linear ? nil : curve.rawValue
                }
            }
        }
        beat.giveKeysBack()
    }

    private func delete(_ point: String, from lane: String) {
        beat.editAutomationLane(lane) { $0.points.removeAll { $0.id == point } }
        if selectedPoint == point { selectedPoint = nil }
        beat.giveKeysBack()
    }
}

private struct AutomationGraph: View {
    let beat: BeatModel
    let lane: AutomationLane
    let parameter: AutomationParameter
    let curve: AutomationCurve
    @Binding var selectedPoint: String?
    @State private var gesture: Int?
    @Environment(\.isEnabled) private var enabled
    private let inset: CGFloat = 12

    private var steps: Double { Double(max(16, beat.activeDoc.totalBars * 16)) }
    private var range: ClosedRange<Double> { parameter.range(master: lane.target == "master") }

    var body: some View {
        HStack(spacing: 6) {
            VStack {
                Text(verbatim: String(format: "%g", range.upperBound))
                Spacer()
                Text(verbatim: String(format: "%g", range.lowerBound))
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(Color(Theme.sub))
            .padding(.vertical, inset - 3)
            GeometryReader { g in
                ZStack(alignment: .topLeading) {
                    Canvas { context, size in
                        drawGrid(context, size)
                        if let path = automationPath(size) {
                            context.stroke(path, with: .color(Color(lane.muted == true ? Theme.sub : Theme.loop)), lineWidth: 1.6)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        guard enabled else { return }
                        add(location, size: g.size)
                    }
                    ForEach(lane.points) { point in
                        pointHandle(point, size: g.size)
                    }
                }
                .coordinateSpace(name: lane.id)
                .studioWell(radius: 7)
            }
        }
        .frame(height: 154)
        .onDisappear { endDrag() }
    }

    private func drawGrid(_ context: GraphicsContext, _ size: CGSize) {
        let bars = Int(steps / 16)
        let strideBars = max(1, (bars + 31) / 32)
        var path = Path()
        for bar in stride(from: 0, through: bars, by: strideBars) {
            let x = position(step: Double(bar * 16), value: 0, size: size).x
            path.move(to: CGPoint(x: x, y: inset))
            path.addLine(to: CGPoint(x: x, y: size.height - inset))
        }
        for i in 0...4 {
            let y = inset + max(1, size.height - 2 * inset) * CGFloat(i) / 4
            path.move(to: CGPoint(x: inset, y: y))
            path.addLine(to: CGPoint(x: size.width - inset, y: y))
        }
        context.stroke(path, with: .color(Color(Theme.hairline)))
    }

    private func automationPath(_ size: CGSize) -> Path? {
        guard let first = lane.points.first, let last = lane.points.last else { return nil }
        var path = Path()
        path.move(to: position(step: 0, value: first.value, size: size))
        path.addLine(to: position(step: first.step, value: first.value, size: size))
        for (a, b) in zip(lane.points, lane.points.dropFirst()) {
            switch AutomationCurve(rawValue: a.curve ?? "") ?? .linear {
            case .linear:
                break
            case .step:
                path.addLine(to: position(step: b.step, value: a.value, size: size))
            case .exp:
                for i in 1..<24 {
                    let fraction = Double(i) / 24
                    let step = a.step + (b.step - a.step) * fraction
                    let value = BeatAutomationSample.interpolate(Float(a.value), Float(b.value), fraction: Float(fraction), curve: .exp)
                    path.addLine(to: position(step: step, value: Double(value), size: size))
                }
            }
            path.addLine(to: position(step: b.step, value: b.value, size: size))
        }
        path.addLine(to: position(step: max(steps, last.step), value: last.value, size: size))
        return path
    }

    private func pointHandle(_ point: AutomationPoint, size: CGSize) -> some View {
        let selected = point.id == selectedPoint
        // a node: a crisp ring on the surface colour; filled, with a halo, while it is the selected one
        return Circle()
            .fill(Color(selected ? Theme.loop : Theme.surface))
            .overlay(Circle().strokeBorder(Color(Theme.loop), lineWidth: 1.75))
            .overlay(Circle().strokeBorder(Color.white.opacity(selected ? 0.7 : 0), lineWidth: 1).padding(1.75))
            .shadow(color: Color(Theme.loop).opacity(selected ? 0.6 : 0), radius: selected ? 4 : 0)
            .frame(width: selected ? 11 : 9, height: selected ? 11 : 9)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
            .position(position(step: point.step, value: point.value, size: size))
            .onTapGesture(count: 2) { if enabled { delete(point.id) } }
            .onTapGesture { selectedPoint = point.id; beat.giveKeysBack() }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named(lane.id))
                .onChanged { drag in
                    guard enabled else { return }
                    if gesture == nil { gesture = beat.beginGesture() }
                    selectedPoint = point.id
                    let (step, value) = coordinates(drag.location, size: size)
                    beat.editAutomationLane(lane.id, gesture: gesture) {
                        if let index = $0.points.firstIndex(where: { $0.id == point.id }) {
                            $0.points[index].step = step
                            $0.points[index].value = value
                        }
                    }
                }
                .onEnded { _ in endDrag() })
            .contextMenu {
                Button("점 삭제", role: .destructive) { delete(point.id) }.disabled(!enabled)
            }
            .accessibilityLabel(Text("오토메이션 점"))
            .accessibilityValue(Text(verbatim: String(format: "%.2f · %.2f", point.step, point.value)))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityAction { selectedPoint = point.id; beat.giveKeysBack() }
    }

    private func endDrag() {
        guard gesture != nil else { return }
        gesture = nil
        beat.endGesture()
        beat.giveKeysBack()
    }

    private func position(step: Double, value: Double, size: CGSize) -> CGPoint {
        let x = min(1, max(0, step / steps))
        let y = min(1, max(0, (range.upperBound - value) / (range.upperBound - range.lowerBound)))
        return CGPoint(x: inset + x * max(1, size.width - 2 * inset), y: inset + y * max(1, size.height - 2 * inset))
    }

    private func coordinates(_ p: CGPoint, size: CGSize) -> (Double, Double) {
        let x = min(1, max(0, Double((p.x - inset) / max(1, size.width - 2 * inset))))
        let y = min(1, max(0, Double((p.y - inset) / max(1, size.height - 2 * inset))))
        let step = (x * steps * 16).rounded() / 16
        let rawValue = range.upperBound - y * (range.upperBound - range.lowerBound)
        return (step, (rawValue * 100).rounded() / 100)
    }

    private func add(_ p: CGPoint, size: CGSize) {
        let (step, value) = coordinates(p, size: size)
        let point = AutomationPoint(id: BeatDocument.newID(), step: step, value: value, curve: curve == .linear ? nil : curve.rawValue)
        beat.editAutomationLane(lane.id) { $0.points.append(point) }
        selectedPoint = point.id
        beat.giveKeysBack()
    }

    private func delete(_ id: String) {
        beat.editAutomationLane(lane.id) { $0.points.removeAll { $0.id == id } }
        if selectedPoint == id { selectedPoint = nil }
        beat.giveKeysBack()
    }
}

private extension AutomationParameter {
    var title: String {
        switch self {
        case .gain_db: return String(localized: "음량")
        case .pan: return String(localized: "팬")
        case .room_send: return String(localized: "룸 센드")
        case .delay_send: return String(localized: "딜레이 센드")
        case .eq_low_db: return String(localized: "저음 EQ")
        case .eq_mid_db: return String(localized: "중음 EQ")
        case .eq_high_db: return String(localized: "고음 EQ")
        case .hp_hz: return String(localized: "하이패스 주파수")
        }
    }
}

private extension AutomationCurve {
    var title: String {
        switch self {
        case .linear: return String(localized: "선형")
        case .step: return String(localized: "계단")
        case .exp: return String(localized: "지수")
        }
    }
}

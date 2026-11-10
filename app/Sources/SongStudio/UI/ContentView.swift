import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            TransportBar(model: model, clock: model.clock)
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                    TimelineRepresentable(model: model)
                        .frame(minWidth: 500, minHeight: 320)
                    HelpLine(status: model.status)
                }
                Sidebar(model: model)
                    .frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
            }
        }
        .frame(minWidth: 900, minHeight: 520)
        .background(Color(nsColor: Palette.bg))
        .overlay {
            if model.root == nil { EmptyState(model: model) }
        }
    }
}

private struct HelpLine: View {
    let status: String
    var body: some View {
        HStack {
            Text("Space 재생 · 드래그 선택 · M 짚기 · L 반복 · 0 원본 · 1–9 후보 · ` 원본↔후보 · ←/→ 10ms(⇧ 1ms) · ⌘스크롤/핀치 확대 · F 전체")
                .foregroundStyle(.secondary)
            Spacer()
            Text(status).foregroundStyle(.primary)
        }
        .font(.system(size: 11))
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(nsColor: Palette.lane))
    }
}

private struct TransportBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var clock: PlayClock

    var body: some View {
        HStack(spacing: 14) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .keyboardShortcut(.space, modifiers: [])
            .help("재생/정지 (Space)")
            Text(Fmt.time(clock.time, ms: true))
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .frame(width: 92, alignment: .leading)
            Text(model.title).font(.headline).lineLimit(1)
            Spacer()
            HStack(spacing: 6) {
                Text("지금 듣는 소리").font(.caption).foregroundStyle(.secondary)
                Text(model.activeLabel)
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(model.activeSlot == 0 ? Color.blue.opacity(0.25) : Color.orange.opacity(0.3)))
                if let g = model.gainNote { Text(g).font(.caption.monospaced()).foregroundStyle(.secondary) }
            }
            Toggle("반복", isOn: $model.looping).toggleStyle(.button).help("선택 구간이나 고른 표시를 반복 (L)")
            Toggle("음량 맞춤", isOn: $model.loudnessMatch).toggleStyle(.button)
                .help("후보의 음량을 반복 구간에서 원본에 맞춰 공정하게 비교")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct EmptyState: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 12) {
            Text("프로젝트가 없습니다").font(.title2)
            Text("songpipe 곡 폴더를 가져오면 사본으로 프로젝트를 만듭니다.").foregroundStyle(.secondary)
            HStack {
                Button("songpipe 곡 가져오기…") { Panels.importSong(model) }
                Button("프로젝트 열기…") { Panels.openProject(model) }
            }
        }
        .padding(40)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: Palette.lane)))
    }
}

// MARK: sidebar

private struct Sidebar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if let m = model.selectedMark {
                MarkInspector(model: model, mark: m)
                Divider()
            }
            List {
                Section("짚은 곳 (\(model.marks.count))") {
                    if model.marks.isEmpty {
                        Text("구간을 드래그하거나 위치를 클릭하고 M").foregroundStyle(.secondary).font(.caption)
                    }
                    ForEach(model.marks) { m in
                        MarkRow(model: model, mark: m)
                            .contentShape(Rectangle())
                            .onTapGesture { model.selectMark(m.id) }
                            .listRowBackground(m.id == model.selectedMarkID ? Color.accentColor.opacity(0.25) : Color.clear)
                    }
                }
                Section("후보 (\(model.candidates.count))") {
                    if model.candidates.isEmpty {
                        Text("Claude Code가 MCP로 후보를 넣으면 여기에 나타납니다").foregroundStyle(.secondary).font(.caption)
                    }
                    ForEach(model.candidates) { c in
                        CandidateRow(model: model, c: c)
                    }
                }
                Section("가사") {
                    ForEach(Array(model.lines.enumerated()), id: \.offset) { i, line in
                        HStack(alignment: .firstTextBaseline) {
                            Text("\(i + 1)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary).frame(width: 20, alignment: .trailing)
                            Text(line.text).font(.callout)
                            Spacer()
                            Text(Fmt.time(line.start + model.lyricsOffset)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            model.selectedMarkID = nil
                            model.selection = nil
                            model.seek(line.start + model.lyricsOffset)
                            model.reveal(line.start + model.lyricsOffset)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }
}

private struct MarkRow: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Color(nsColor: Palette.kind(mark.kind))).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(mark.kind.label) · \(mark.amount.label)").font(.callout.weight(.medium))
                Text(model.describe(mark)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if !mark.note.isEmpty { Text(mark.note).font(.caption).lineLimit(2) }
            }
            Spacer()
            if mark.status == "resolved" {
                let label = model.candidates.first { $0.id == mark.chosen_candidate_id }.map { c in c.slot.map { "\($0)번" } ?? c.label } ?? "해결"
                Text("✓ \(label)").font(.caption).foregroundStyle(.green)
            }
        }
    }
}

private struct CandidateRow: View {
    @ObservedObject var model: AppModel
    let c: Candidate
    var body: some View {
        let active = c.slot != nil && c.slot == model.activeSlot
        HStack(spacing: 8) {
            Text(c.slot.map(String.init) ?? "–")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 5).fill(active ? Color.orange.opacity(0.55) : Color.secondary.opacity(0.2)))
            VStack(alignment: .leading, spacing: 1) {
                Text(c.label).font(.callout.weight(.medium)).lineLimit(2)
                if let n = c.note, !n.isEmpty { Text(n).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
                if let mid = c.mark_id, let m = model.marks.first(where: { $0.id == mid }) {
                    Text("→ \(m.kind.label) \(model.describe(m))").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if model.loadedSlots.contains(c.slot ?? -1) {
                Button("이걸로") { model.choose(c, for: c.mark_id ?? model.selectedMarkID) }
                    .controlSize(.small)
                    .help("이 후보를 고른 것으로 표시에 기록합니다")
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if let s = c.slot { model.setActive(s) }
            if let mid = c.mark_id { model.selectMark(mid) }
        }
    }
}

private struct MarkInspector: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @State private var note = ""
    @State private var editingID = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(mark.isPoint ? "짚은 점" : "짚은 구간").font(.headline)
                Spacer()
                if mark.status == "resolved" {
                    Button("다시 열기") { model.reopen(mark.id) }.controlSize(.small)
                }
                Button(role: .destructive) { model.deleteMark(mark.id) } label: { Image(systemName: "trash") }
                    .controlSize(.small).help("삭제 (Delete)")
            }
            Text(model.describe(mark)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Picker("종류", selection: Binding(get: { mark.kind }, set: { model.setKind(mark.id, $0) })) {
                ForEach(MarkKind.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("강도", selection: Binding(get: { mark.amount }, set: { v in model.updateMark(mark.id) { $0.amount = v } })) {
                ForEach(MarkAmount.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            HStack {
                Text("지킬 것").font(.caption).foregroundStyle(.secondary)
                Toggle("멜로디", isOn: keepBinding("melody")).toggleStyle(.checkbox)
                Toggle("박자", isOn: keepBinding("timing")).toggleStyle(.checkbox)
            }
            TextField("메모 (예: 「어」 앞 칙, 드럼은 건드리지 말 것)", text: $note, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commitNote() }
                .onChange(of: note) { _, _ in commitNote() }
        }
        .padding(12)
        .onAppear { sync() }
        .onChange(of: mark.id) { _, _ in sync() }
    }

    private func sync() {
        editingID = mark.id
        note = mark.note
    }

    private func commitNote() {
        guard editingID == mark.id, note != mark.note else { return }
        let n = note
        model.updateMark(mark.id) { $0.note = n }
    }

    private func keepBinding(_ key: String) -> Binding<Bool> {
        Binding(get: { mark.keep.contains(key) }, set: { on in
            model.updateMark(mark.id) { m in
                m.keep.removeAll { $0 == key }
                if on { m.keep.append(key) }
            }
        })
    }
}

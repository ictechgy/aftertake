import AfterTakeCore
import SwiftUI

struct PlayerView: View {
    @ObservedObject var store: MobileAppStore
    let slug: String

    private enum LowerTab: String, CaseIterable, Identifiable {
        case lyrics = "가사"
        case marks = "마커"
        case fixes = "수정본"
        var id: String { rawValue }
    }

    @State private var lowerTab: LowerTab = .lyrics
    @State private var quickKind: MarkKind = .noise
    @State private var detailMarkID: String?

    var body: some View {
        VStack(spacing: 0) {
            if let state = store.projectState {
                WaveformSection(store: store, state: state)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                abComparisonBar(state: state)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                transportAndQuickMarkSection(state: state)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                Divider()

                Picker("보기", selection: $lowerTab) {
                    ForEach(LowerTab.allCases) { tab in
                        if tab == .marks {
                            Text("마커 (\(state.marks.count))").tag(tab)
                        } else {
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                tabContent(state: state)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
                ProgressView("곡 불러오는 중…")
                Spacer()
            }
        }
        .navigationTitle(store.projectState?.project.title ?? slug)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let pending = store.pendingOpsBySlug[slug]?.count, pending > 0 {
                    Label("\(pending)", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.orange)
                } else {
                    Circle()
                        .fill(store.isOnline ? Color.green : Color.orange)
                        .frame(width: 9, height: 9)
                }
            }
        }
        .task(id: slug) {
            await store.loadProject(slug: slug)
        }
        .sheet(item: Binding(
            get: { detailMarkID.map { IdentifiableMarkID(id: $0) } },
            set: { detailMarkID = $0?.id }
        )) { item in
            if let state = store.projectState,
               let mark = state.marks.first(where: { $0.id == item.id }) {
                MarkDetailSheet(store: store, mark: mark, state: state)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = store.toastMessage {
                ToastBanner(text: toast)
                    .padding(.bottom, 16)
            }
        }
    }

    // MARK: - Sample-Locked A/B Comparison

    @ViewBuilder
    private func abComparisonBar(state: LinkProjectState) -> some View {
        let cmpAsset = store.comparisonAssetID.flatMap { id in state.assets.first { $0.asset_id == id } }
        let isRefActive = (store.selectedAssetID == "original" || cmpAsset == nil)

        HStack(spacing: 8) {
            Button {
                store.selectSource(assetID: "original")
            } label: {
                HStack(spacing: 6) {
                    if store.loadingAssetIDs.contains("original") {
                        ProgressView().controlSize(.mini)
                    }
                    Text(store.referenceLabel)
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(isRefActive ? Color.blue.opacity(0.18) : Color(.secondarySystemBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .stroke(isRefActive ? Color.blue : Color.clear, lineWidth: 1.5)
                )
            }
            .buttonStyle(.plain)

            if let cmpAsset {
                Button {
                    store.selectSource(assetID: cmpAsset.asset_id)
                } label: {
                    HStack(spacing: 6) {
                        if store.loadingAssetIDs.contains(cmpAsset.asset_id) {
                            ProgressView().controlSize(.mini)
                        }
                        Text(cmpAsset.label)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 9)
                            .fill(!isRefActive ? Color.green.opacity(0.18) : Color(.secondarySystemBackground))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9)
                            .stroke(!isRefActive ? Color.green : Color.clear, lineWidth: 1.5)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    if store.selectedAssetID == "original" {
                        store.selectSource(assetID: cmpAsset.asset_id)
                    }
                    store.hearDifference.toggle()
                } label: {
                    Text("차이")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 9)
                                .fill(!isRefActive && store.hearDifference ? Color.orange.opacity(0.22) : Color(.secondarySystemBackground))
                        )
                }
                .buttonStyle(.plain)
            }

            let compareChoices = state.assets.filter { $0.asset_id != "original" }
            if !compareChoices.isEmpty {
                Menu {
                    ForEach(compareChoices) { asset in
                        Button {
                            store.selectSource(assetID: asset.asset_id)
                        } label: {
                            HStack {
                                Text(asset.label)
                                if store.comparisonAssetID == asset.asset_id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.left.arrow.right.circle")
                        .font(.title3)
                        .padding(6)
                }
            }
        }
    }

    // MARK: - Transport & Quick Mark

    @ViewBuilder
    private func transportAndQuickMarkSection(state: LinkProjectState) -> some View {
        let canLoop = state.marks.first(where: { $0.id == store.selectedMarkID }).map { !$0.isPoint } ?? false

        VStack(spacing: 10) {
            HStack(spacing: 14) {
                Button {
                    store.stepSpeed()
                } label: {
                    Text(Fmt.speed(store.speed))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    store.jump(by: -5)
                } label: {
                    Image(systemName: "gobackward.5")
                        .font(.title3)
                }

                Button {
                    store.togglePlay()
                } label: {
                    Image(systemName: store.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 46))
                }

                Button {
                    store.jump(by: 5)
                } label: {
                    Image(systemName: "goforward.5")
                        .font(.title3)
                }

                Button {
                    store.looping.toggle()
                } label: {
                    Image(systemName: "repeat")
                        .font(.body.weight(.semibold))
                        .padding(8)
                        .background(store.looping ? Color.blue.opacity(0.2) : Color(.secondarySystemBackground), in: Circle())
                        .foregroundStyle(store.looping ? .blue : (canLoop ? .primary : .secondary))
                }
                .disabled(!canLoop && !store.looping)

                Button {
                    store.loudnessMatch.toggle()
                } label: {
                    Image(systemName: store.loudnessMatch ? "equal.circle.fill" : "equal.circle")
                        .font(.body)
                        .foregroundStyle(store.loudnessMatch ? .green : .secondary)
                }
                .accessibilityLabel("음량 맞추기")
            }

            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(MarkKind.allCases) { k in
                            Button {
                                quickKind = k
                            } label: {
                                Text(k.label)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule().fill(quickKind == k ? Self.kindColor(k).opacity(0.22) : Color(.secondarySystemBackground))
                                    )
                                    .foregroundStyle(quickKind == k ? Self.kindColor(k) : .secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Button {
                    store.quickMarkHere(kind: quickKind)
                } label: {
                    Label("지금 위치 짚기", systemImage: "mappin.and.ellipse")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - Lower Segmented Panes

    @ViewBuilder
    private func tabContent(state: LinkProjectState) -> some View {
        switch lowerTab {
        case .lyrics:
            LyricsPane(store: store, clock: store.clock, state: state, quickKind: quickKind)
        case .marks:
            marksPane(state: state)
        case .fixes:
            fixesPane(state: state)
        }
    }

    @ViewBuilder
    private func marksPane(state: LinkProjectState) -> some View {
        if state.marks.isEmpty {
            ContentUnavailableView(
                "아직 마커가 없어요",
                systemImage: "mappin.slash",
                description: Text("들으면서 걸리는 순간에 ‘지금 위치 짚기’를 눌러 보세요.")
            )
        } else {
            List {
                ForEach(Array(state.marks.enumerated()), id: \.element.id) { idx, mark in
                    let isSel = (mark.id == store.selectedMarkID)
                    HStack(spacing: 10) {
                        Text("\(idx + 1)")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .frame(width: 24, height: 24)
                            .background(Self.kindColor(mark.kind).opacity(0.18), in: Circle())
                            .foregroundStyle(Self.kindColor(mark.kind))

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(mark.kind.label)
                                    .font(.subheadline.weight(.semibold))
                                Text(mark.isPoint ? Fmt.cs(mark.start) : "\(Fmt.cs(mark.start))–\(Fmt.cs(mark.end))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if mark.status == "resolved" {
                                    Text("해결")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.green.opacity(0.18), in: Capsule())
                                        .foregroundStyle(.green)
                                } else if mark.requested != nil {
                                    Text("AI 요청")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.purple.opacity(0.16), in: Capsule())
                                        .foregroundStyle(.purple)
                                }
                            }
                            if let word = mark.anchor?.text, !word.isEmpty {
                                Text("「\(word)」 \(mark.note)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else if !mark.note.isEmpty {
                                Text(mark.note)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        Button {
                            detailMarkID = mark.id
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                    .listRowBackground(isSel ? Color.accentColor.opacity(0.08) : Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        store.selectMark(mark)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            store.deleteMark(mark.id)
                        } label: {
                            Label("삭제", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder
    private func fixesPane(state: LinkProjectState) -> some View {
        let filteredCands: [Candidate] = {
            if let sel = store.selectedMarkID {
                let sub = state.candidates.filter { $0.mark_id == sel }
                if !sub.isEmpty { return sub }
            }
            return state.candidates
        }()

        List {
            Section("완성본") {
                if let master = state.master {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("완성본 있음")
                                .font(.subheadline.weight(.semibold))
                            if let after = master.loudness.after.i {
                                Text(String(format: "음량 %.1f LUFS", after))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button(store.selectedAssetID == "master" ? "재생 대상" : "들어보기") {
                            store.selectSource(assetID: "master")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else {
                    Text("아직 만들어진 완성본이 없어요")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Button {
                    store.triggerMaster()
                } label: {
                    Label("Mac에서 완성본 만들기", systemImage: "wand.and.stars")
                }
            }

            if !filteredCands.isEmpty {
                Section(store.selectedMarkID != nil ? "이 마커 수정본" : "수정본 목록") {
                    ForEach(filteredCands) { cand in
                        let aid = "cand:\(cand.id)"
                        let isChosen = state.marks.first { $0.id == cand.mark_id }?.chosen_candidate_id == cand.id
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cand.shownLabel)
                                    .font(.subheadline.weight(.medium))
                                if let note = cand.shownNote, !note.isEmpty {
                                    Text(note)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Button(store.selectedAssetID == aid ? "듣는 중" : "듣기") {
                                store.selectSource(assetID: aid)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if let mid = cand.mark_id {
                                Button(isChosen ? "선택됨" : "선택") {
                                    store.chooseCandidate(markID: mid, candidateID: cand.id)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(isChosen ? .green : .blue)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }

            if let codec = state.codec, !codec.versions.isEmpty {
                Section("코덱 미리듣기") {
                    ForEach(codec.versions) { v in
                        let aid = "codec:\(v.preset)"
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(v.service)
                                    .font(.subheadline.weight(.medium))
                                Text("\(v.codec.uppercased()) · \(v.kbps)kbps")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(store.selectedAssetID == aid ? "듣는 중" : "듣기") {
                                store.selectSource(assetID: aid)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    static func kindColor(_ kind: MarkKind) -> Color {
        switch kind {
        case .noise: return .orange
        case .beat: return .blue
        case .melody: return .purple
        case .ending: return .teal
        case .other: return .gray
        }
    }
}

// MARK: - Isolated 30 Hz Playhead Subviews

private struct WaveformSection: View {
    @ObservedObject var store: MobileAppStore
    let state: LinkProjectState

    var body: some View {
        let dur = max(0.01, state.project.duration)
        let peaks = store.localPeaks ?? state.peaks

        VStack(spacing: 6) {
            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let h = geo.size.height
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(.secondarySystemBackground))

                    if let m = state.marks.first(where: { $0.id == store.selectedMarkID }), !m.isPoint {
                        let x0 = CGFloat(max(0, min(1, m.start / dur))) * w
                        let x1 = CGFloat(max(0, min(1, m.end / dur))) * w
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.18))
                            .frame(width: max(4, x1 - x0), height: h)
                            .offset(x: x0)
                    }

                    Canvas { ctx, size in
                        if let peaks, !peaks.maxs.isEmpty, peaks.mins.count == peaks.maxs.count {
                            let count = peaks.maxs.count
                            let barCount = min(count, Int(size.width / 2.5))
                            let step = max(1, count / max(1, barCount))
                            let midY = size.height / 2
                            let norm = max(Float(0.001), peaks.top)
                            var path = Path()
                            var i = 0
                            while i < count {
                                let lo = peaks.mins[i]
                                let hi = peaks.maxs[i]
                                let x = (CGFloat(i) / CGFloat(max(1, count - 1))) * size.width
                                let topY = midY - CGFloat(hi / norm) * (midY * 0.85)
                                let botY = midY - CGFloat(lo / norm) * (midY * 0.85)
                                path.move(to: CGPoint(x: x, y: min(topY, midY - 1)))
                                path.addLine(to: CGPoint(x: x, y: max(botY, midY + 1)))
                                i += step
                            }
                            ctx.stroke(path, with: .color(.blue.opacity(0.62)), lineWidth: 1.5)
                        }

                        for mark in state.marks {
                            let mx = CGFloat(max(0, min(1, mark.start / dur))) * size.width
                            let isSelected = (mark.id == store.selectedMarkID)
                            let pinColor: Color = mark.status == "resolved" ? .green : PlayerView.kindColor(mark.kind)
                            let r: CGFloat = isSelected ? 4.5 : 3.0
                            let circle = Path(ellipseIn: CGRect(x: mx - r, y: 4, width: r * 2, height: r * 2))
                            ctx.fill(circle, with: .color(pinColor))
                        }
                    }

                    WaveformPlayheadOverlay(clock: store.clock, duration: dur, width: w, height: h)

                    if peaks == nil {
                        ProgressView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let ratio = max(0, min(1, Double(value.location.x / w)))
                            store.seek(to: ratio * dur)
                        }
                )
            }
            .frame(height: 76)

            HStack {
                TimeReadout(clock: store.clock)
                Spacer()
                if let m = state.marks.first(where: { $0.id == store.selectedMarkID }) {
                    Text(m.isPoint ? "선택 마커 \(Fmt.cs(m.start))" : "선택 구간 \(Fmt.cs(m.start))–\(Fmt.cs(m.end))")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(Fmt.clock(dur))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct WaveformPlayheadOverlay: View {
    @ObservedObject var clock: MobilePlayClock
    let duration: Double
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        let px = CGFloat(max(0, min(1, clock.time / duration))) * width
        Rectangle()
            .fill(Color.primary)
            .frame(width: 2, height: height)
            .offset(x: px - 1)
            .allowsHitTesting(false)
    }
}

private struct TimeReadout: View {
    @ObservedObject var clock: MobilePlayClock

    var body: some View {
        Text(Fmt.cs(clock.time))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.primary)
    }
}

private struct LyricsPane: View {
    @ObservedObject var store: MobileAppStore
    @ObservedObject var clock: MobilePlayClock
    let state: LinkProjectState
    let quickKind: MarkKind

    @State private var rangeStart: (index: Int, start: Double)?

    var body: some View {
        let lines = state.lyrics?.lines ?? []
        if lines.isEmpty {
            ContentUnavailableView(
                "가사가 없어요",
                systemImage: "text.quote",
                description: Text("상단 파형을 드래그하거나 ‘지금 위치 짚기’로 바로 마커를 남길 수 있어요.")
            )
        } else {
            let off = state.lyrics_offset
            let activeIdx = lines.firstIndex {
                clock.time >= ($0.start + off - 0.05) && clock.time <= ($0.end + off + 0.05)
            }

            ScrollViewReader { proxy in
                List {
                    if let anchor = rangeStart, anchor.index < lines.count {
                        Section {
                            HStack {
                                Text("구간 시작 선택됨: \(anchor.index + 1)번째 줄 — 끝 줄을 탭하세요")
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Button("취소") { rangeStart = nil }
                                    .font(.caption.weight(.semibold))
                            }
                        }
                    }

                    ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                        let isNow = (activeIdx == idx)
                        let isRangeStart = (rangeStart?.index == idx)
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                if let sec = line.section, !sec.isEmpty {
                                    Text(Names.section(sec))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Text(line.text)
                                    .font(.body.weight(isNow ? .semibold : .regular))
                                    .foregroundStyle(isNow ? .primary : .secondary)
                            }
                            Spacer()
                            Button {
                                markFromLine(idx, lines: lines, offset: off)
                            } label: {
                                Image(systemName: rangeStart != nil ? "checkmark.circle.fill" : "mappin.circle")
                                    .font(.title3)
                                    .foregroundStyle(rangeStart != nil ? .blue : PlayerView.kindColor(quickKind))
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, 3)
                        .listRowBackground(
                            isRangeStart
                                ? Color.blue.opacity(0.14)
                                : (isNow ? Color.blue.opacity(0.08) : Color.clear)
                        )
                        .id(idx)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if rangeStart != nil {
                                markFromLine(idx, lines: lines, offset: off)
                            } else {
                                store.seek(to: max(0, line.start + off))
                            }
                        }
                        .onLongPressGesture {
                            rangeStart = (idx, line.start + off)
                        }
                    }
                }
                .listStyle(.plain)
                .onChange(of: activeIdx) { _, nextIdx in
                    if store.isPlaying, let nextIdx {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(nextIdx, anchor: .center)
                        }
                    }
                }
                .onChange(of: state.lyrics) { _, _ in
                    rangeStart = nil
                }
            }
        }
    }

    private func markFromLine(_ idx: Int, lines: [LyricLine], offset: Double) {
        guard lines.indices.contains(idx) else {
            rangeStart = nil
            return
        }
        if let anchor = rangeStart, lines.indices.contains(anchor.index),
           abs((lines[anchor.index].start + offset) - anchor.start) < 0.05 {
            let lo = min(anchor.index, idx)
            let hi = max(anchor.index, idx)
            let s = max(0, lines[lo].start + offset)
            let e = max(s, lines[hi].end + offset)
            store.markLyricRange(start: s, end: e, kind: quickKind)
            rangeStart = nil
        } else {
            rangeStart = nil
            let s = max(0, lines[idx].start + offset)
            let e = max(s, lines[idx].end + offset)
            store.markLyricRange(start: s, end: e, kind: quickKind)
        }
    }
}

private struct IdentifiableMarkID: Identifiable {
    let id: String
}

private struct MarkDetailSheet: View {
    @ObservedObject var store: MobileAppStore
    let mark: Mark
    let state: LinkProjectState
    @Environment(\.dismiss) private var dismiss

    @State private var noteText: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("위치 & 길이") {
                    LabeledContent("시간", value: mark.isPoint ? Fmt.cs(mark.start) : "\(Fmt.cs(mark.start)) – \(Fmt.cs(mark.end))")
                    HStack {
                        Text("시작")
                        Spacer()
                        Button("-0.1초") {
                            store.updateMark(mark.id, start: max(0, mark.start - 0.1), end: mark.end)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("+0.1초") {
                            let s = mark.start + 0.1
                            store.updateMark(mark.id, start: s, end: max(s, mark.end))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    HStack {
                        Text("끝")
                        Spacer()
                        Button("-0.1초") {
                            store.updateMark(mark.id, start: mark.start, end: max(mark.start, mark.end - 0.1))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("+0.1초") {
                            store.updateMark(mark.id, start: mark.start, end: mark.end + 0.1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Section("유형 & 강도") {
                    Picker("유형", selection: Binding(
                        get: { mark.kind },
                        set: { store.updateMark(mark.id, kind: $0) }
                    )) {
                        ForEach(MarkKind.allCases) { k in
                            Text(k.label).tag(k)
                        }
                    }

                    Picker("강도", selection: Binding(
                        get: { mark.amount },
                        set: { store.updateMark(mark.id, amount: $0) }
                    )) {
                        ForEach(MarkAmount.allCases) { a in
                            Text(a.label).tag(a)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("메모") {
                    TextField("예: 치찰음 세게 들림", text: $noteText, axis: .vertical)
                        .lineLimit(2...4)
                    Button("메모 저장") {
                        store.updateMark(mark.id, note: noteText)
                    }
                    .disabled(noteText == mark.note)
                }

                let cands = state.candidates.filter { $0.mark_id == mark.id }
                Section("수정본 선택") {
                    Button {
                        store.chooseCandidate(markID: mark.id, candidateID: nil)
                    } label: {
                        HStack {
                            Text("원본 유지")
                            Spacer()
                            if mark.chosen_candidate_id == "original" {
                                Image(systemName: "checkmark").foregroundStyle(.green)
                            }
                        }
                    }
                    ForEach(cands) { c in
                        HStack {
                            Button(c.shownLabel) {
                                store.selectSource(assetID: "cand:\(c.id)")
                            }
                            Spacer()
                            if mark.chosen_candidate_id == c.id {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            } else {
                                Button("선택") {
                                    store.chooseCandidate(markID: mark.id, candidateID: c.id)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    if mark.status == "resolved" {
                        Button("선택 취소 (다시 열기)") {
                            store.reopenMark(mark.id)
                        }
                    }
                }

                Section("Mac 연동 작업") {
                    Toggle(
                        "AI에게 고쳐 달라고 하기",
                        isOn: Binding(
                            get: { mark.requested != nil },
                            set: { store.toggleRequestAI(mark.id, requested: $0) }
                        )
                    )
                    Button("Mac에서 이펙트 수정본 만들기") {
                        store.triggerRender(markID: mark.id)
                    }
                }

                Section {
                    Button("마커 삭제", role: .destructive) {
                        store.deleteMark(mark.id)
                        dismiss()
                    }
                }
            }
            .navigationTitle("마커 상세")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") { dismiss() }
                }
            }
            .onAppear {
                noteText = mark.note
            }
        }
    }
}

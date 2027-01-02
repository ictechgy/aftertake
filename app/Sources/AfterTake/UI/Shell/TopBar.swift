import SwiftUI

// MARK: - Native Speed Menu Anchor

private struct SpeedMenuAnchor: NSViewRepresentable {
    @Binding var isPresented: Bool
    @Binding var selection: Float

    final class Coordinator: NSObject {
        var selection: Binding<Float>
        var isPresented: Binding<Bool>
        var showing = false

        init(isPresented: Binding<Bool>, selection: Binding<Float>) {
            self.isPresented = isPresented
            self.selection = selection
        }

        @objc func pickSpeed(_ sender: NSMenuItem) {
            if let value = sender.representedObject as? Float {
                selection.wrappedValue = value
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(isPresented: $isPresented, selection: $selection)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.setAccessibilityHidden(true)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.selection = $selection
        context.coordinator.isPresented = $isPresented
        guard isPresented, !context.coordinator.showing else { return }
        context.coordinator.showing = true
        DispatchQueue.main.async {
            let menu = NSMenu()
            for r in AppModel.speeds {
                let title = r == 1.0 ? String(localized: "1× (원래 속도)") : Fmt.speed(r)
                let item = NSMenuItem(title: title, action: #selector(Coordinator.pickSpeed(_:)), keyEquivalent: "")
                item.target = context.coordinator
                item.representedObject = r
                item.state = abs(selection - r) < 0.01 ? .on : .off
                menu.addItem(item)
            }
            let point = NSPoint(x: 0, y: -4)
            menu.popUp(positioning: nil, at: point, in: nsView)
            context.coordinator.showing = false
            isPresented = false
        }
    }
}

// MARK: - Unified 56pt TopBar

private struct SongTimeLabel: View {
    @ObservedObject var clock: PlayClock
    var body: some View {
        Text(Fmt.time(clock.time))
            .font(Theme.digits(15.5, weight: .bold))
            .foregroundStyle(Color(Theme.ink))
            .lineLimit(1)
            .fixedSize()
    }
}

/// Unified control bar for the song workbench (56pt height, 960pt 4-language budget).
/// Transport and the two-line readout keep fixed widths so playing or toggling shortcuts never shifts controls.
struct TopBar: View {
    @ObservedObject var model: AppModel
    @AppStorage("abHintSeen") private var abHintSeen = false
    @State private var speedHover = false
    @State private var showSpeedMenu = false
    @State private var showMorePopover = false

    static let barHeight: CGFloat = 56
    static let outerPadding: CGFloat = 16
    static let itemSpacing: CGFloat = 6
    static let transportBackWidth: CGFloat = 34
    static let transportPlayWidth: CGFloat = 44
    static let timeReadoutWidth: CGFloat = 128
    static let rangeReadoutWidth: CGFloat = 132
    static let meterWidth: CGFloat = 68
    static let iconButtonWidth: CGFloat = 34
    static let speedMenuWidth: CGFloat = 64
    static let saveFontSize: CGFloat = 13
    static let saveHorizontalPadding: CGFloat = 12

    fileprivate enum PillMode { case full, compact, none }

    fileprivate struct Detail {
        var titleMax: CGFloat = 160
        var zoom = true
        var range = true
        var meter = true
        var loopWord = true
        var pill: PillMode = .full
        var shortSave = false

        static let levels: [Detail] = [
            Detail(),
            Detail(loopWord: false, pill: .compact),
            Detail(loopWord: false, pill: .none),
            Detail(meter: false, loopWord: false, pill: .none),
            Detail(zoom: false, meter: false, loopWord: false, pill: .none),
            Detail(titleMax: 110, zoom: false, meter: false, loopWord: false, pill: .none, shortSave: true),
            Detail(titleMax: 88, zoom: false, range: false, meter: false, loopWord: false, pill: .none, shortSave: true),
            Detail(titleMax: 0, zoom: false, range: false, meter: false, loopWord: false, pill: .none, shortSave: true),
        ]
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Detail.levels.indices, id: \.self) { bar(Detail.levels[$0]) }
        }
        .padding(.horizontal, Self.outerPadding)
        .frame(height: Self.barHeight)
        .studioBar()
        .sheet(isPresented: $model.showHelpSheet) {
            EasyHelpSheet(model: model) { model.showHelpSheet = false }
        }
    }

    private func bar(_ d: Detail) -> some View {
        let lanes = model.showDetailStage && model.selectedMark != nil && model.compareFix != nil
        let formatMeta = Self.formatMeta(model)
        return HStack(spacing: Self.itemSpacing) {
            SongListButton(model: model, size: 12.5)
                .frame(height: 34)

            if d.titleMax > 0 {
                Rectangle()
                    .fill(Color(Theme.edge))
                    .frame(width: 1, height: 22)
                    .padding(.horizontal, 4)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let formatMeta {
                        Text(verbatim: formatMeta)
                            .font(Theme.digits(11))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: d.titleMax, alignment: .leading)
                .help(model.title)
            }

            Spacer(minLength: 4)

            // Recessed LCD transport capsule (Hybrid v3, Option C)
            HStack(spacing: 6) {
                HStack(spacing: 2) {
                    Button { model.goToStart() } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                            .frame(width: Self.transportBackWidth - 4, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "처음으로 (Home)"))
                    .accessibilityLabel(String(localized: "처음으로"))

                    Button { model.togglePlay() } label: {
                        PlayGlyph(playing: model.isPlaying)
                            .fill(Color(Theme.primaryInk))
                            .frame(width: 11.5, height: 11.5)
                            .frame(width: Self.transportPlayWidth - 6, height: 30)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(Theme.ink)))
                    }
                    .buttonStyle(.plain)
                    .help(model.isPlaying ? String(localized: "일시정지 (Space)") : String(localized: "재생 (Space)"))
                    .accessibilityLabel(model.isPlaying ? String(localized: "일시정지") : String(localized: "재생"))
                }
                .fixedSize()

                Readout(model: model, showRange: d.range)

                if d.meter {
                    LevelMeter(model: model, clock: model.clock)
                        .frame(width: Self.meterWidth, alignment: .leading)
                }

                Rectangle()
                    .fill(Color(Theme.lcdEdge))
                    .frame(width: 1, height: 18)

                Button { model.toggleLoopingByUser() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "repeat").font(.system(size: 11.5, weight: .bold))
                        if d.loopWord { Text("구간 반복").lineLimit(1).fixedSize() }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(model.looping ? Theme.waveNow : Theme.sub))
                    .padding(.horizontal, d.loopWord ? 8 : 0)
                    .frame(width: d.loopWord ? nil : 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(model.looping ? Theme.waveFill : .clear)))
                    .overlay {
                        if model.looping {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color(Theme.waveEdge), lineWidth: 1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.looping ? String(localized: "구간 반복 끄기 (L)") : String(localized: "구간 반복 (L) · 구간이 없으면 현재 위치 앞뒤 2초를 반복해요"))
                .accessibilityLabel(model.looping ? String(localized: "구간 반복, 켜짐") : String(localized: "구간 반복, 꺼짐"))
                .fixedSize()

                speedControl
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.lcd)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(Theme.lcdEdge), lineWidth: 1))
            .fixedSize()

            activeShortcutPills(d.pill)

            if !lanes {
                abSwitch
            }

            Spacer(minLength: 4)

            if d.zoom {
                HStack(spacing: 2) {
                    if model.showDetailStage {
                        IconButton(symbol: "arrow.left.and.right", help: String(localized: "곡 전체 보기 (F)")) { model.zoom(.fit) }
                        IconButton(symbol: "minus.magnifyingglass", help: String(localized: "축소 (−)")) { model.zoom(.zoomOut) }
                    }
                    IconButton(symbol: "plus.magnifyingglass", help: model.showDetailStage ? String(localized: "확대 (+)") : String(localized: "정밀 보기로 확대 (+)")) { model.zoom(.zoomIn) }
                }
                .fixedSize()
            }

            rightCluster(shortSave: d.shortSave)
        }
    }

    private static func formatMeta(_ model: AppModel) -> String? {
        guard model.root != nil else { return nil }
        return formatMeta(sampleRate: model.meta?.sample_rate, duration: model.duration, bpm: model.tempo?.bpm)
    }

    static func formatMeta(sampleRate: Int?, duration: Double, bpm: Double?) -> String? {
        var parts: [String] = []
        if let sr = sampleRate, sr > 0 {
            let khz = sr % 1000 == 0 ? "\(sr / 1000) kHz" : String(format: "%.1f kHz", Double(sr) / 1000.0)
            parts.append(khz)
        }
        if duration.isFinite, duration > 0 { parts.append(Fmt.clock(duration)) }
        if let bpm, bpm.isFinite, bpm > 0, let rounded = Int(exactly: bpm.rounded()), rounded > 0 {
            parts.append("\(rounded) BPM")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var speedControl: some View {
        let modified = abs(model.speed - 1.0) > 0.01
        return Button {
            showSpeedMenu = true
        } label: {
            HStack(spacing: 4) {
                Text(Fmt.speed(model.speed))
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Color(modified ? Theme.waveNow : Theme.sub))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(Color(modified ? Theme.waveNow : Theme.ink))
            .frame(width: Self.speedMenuWidth, height: 28)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(modified ? Theme.waveFill : (speedHover ? Theme.well : .clear))))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color(modified ? Theme.waveEdge : (speedHover ? Theme.edge : .clear)), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(SpeedMenuAnchor(isPresented: $showSpeedMenu, selection: $model.speed))
        .onHover { speedHover = $0 }
        .fixedSize()
        .smokeHook("topbar.speedControl")
        .help(String(localized: "재생 속도 바꾸기 · 음높이는 그대로 ([ ] 키)"))
        .accessibilityLabel(String(localized: "재생 속도"))
        .accessibilityValue(Fmt.speed(model.speed))
    }

    @ViewBuilder
    private func activeShortcutPills(_ mode: PillMode) -> some View {
        if mode != .none {
            if model.hearingRemoved {
                shortcutPill(
                    mode == .compact ? nil : String(localized: "차이 듣기"),
                    symbol: "waveform.slash",
                    help: String(localized: "차이 듣기 끄기 (R)")
                ) {
                    model.toggleRemoved()
                }
            }
            if model.bandSolo {
                shortcutPill(
                    mode == .compact ? nil : String(localized: "대역만"),
                    symbol: "slider.horizontal.3",
                    help: String(localized: "대역만 듣기 끄기 (B)")
                ) {
                    model.bandSolo = false
                }
            }
            if model.stemListening != nil, !(model.stems?.present.isEmpty ?? true) {
                shortcutPill(
                    mode == .compact ? nil : String(localized: "솔로·뮤트"),
                    symbol: "speaker.wave.2",
                    help: model.stemListening ?? String(localized: "솔로·뮤트 해제")
                ) {
                    model.hearAllStems()
                }
            }
        }
    }

    private func shortcutPill(_ label: String?, symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let label {
                    Text(label)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(width: 28)
                }
            }
            .foregroundStyle(Color(Theme.waveNow))
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .fill(Color(Theme.waveFill)))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .strokeBorder(Color(Theme.waveNow), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(help)
        .accessibilityLabel(label ?? help)
    }

    @ViewBuilder
    private var abSwitch: some View {
        if let c = model.codecPair, let v = model.codecVersion(slot: c) {
            Segmented(items: [(0, String(localized: "완성본")),
                              (1, model.activeSlot == c ? model.activeLabel : AppModel.codecName(v))],
                      selection: Binding(get: { model.activeSlot == Player.masterSlot ? 0 : 1 },
                                         set: { s in if (s == 0) != (model.activeSlot == Player.masterSlot) { model.toggleAB() } }),
                      compact: true)
            .frame(maxWidth: 220, alignment: .leading)
            .help("완성본과 코덱 미리듣기 전환 (` 키). 0은 원본, 1–9는 열린 마커의 수정본으로 가요")
        } else if model.master != nil || model.activeSlot != 0 || !model.visibleComparisonFixes.isEmpty || model.compareFix != nil {
            Segmented(items: [(0, String(localized: "원본")), (1, model.fixedLabel)],
                      selection: Binding(get: { model.activeSlot == 0 ? 0 : 1 },
                                         set: { v in if (v == 0) != (model.activeSlot == 0) { model.toggleAB() } }),
                      compact: true, tints: [1: Theme.candidate])
            .frame(maxWidth: 220, alignment: .leading)
            .help("원본과 수정본 전환 (` 키). 마커를 열면 그 마커의 수정본이 타임라인에 줄로 놓이고, 숫자 키로 골라 들어요")
            .anchorPreference(key: ABSwitchAnchor.self, value: .bounds) { $0 }
            .onChange(of: model.activeSlot) { _, _ in if !AppModel.debugRun { abHintSeen = true } }
        }
    }

    private func rightCluster(shortSave: Bool) -> some View {
        let primarySave = !model.chosenFixes.isEmpty && model.markCounts.toChoose == 0
        let saveLabel = shortSave
            ? String(localized: "topbar.save.short", defaultValue: "저장…", comment: "Short save button label in narrow bar")
            : String(localized: "고친 곡 저장…")
        return HStack(spacing: Self.itemSpacing) {
            Button { model.performUndo() } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(Theme.ink))
                    .frame(width: Self.iconButtonWidth, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!model.canUndo)
            .opacity(model.canUndo ? 1 : 0.35)
            .help(String(localized: "방금 작업 되돌리기 (⌘Z)"))
            .accessibilityLabel(String(localized: "되돌리기"))

            overflowMenu

            Button { model.showSaveSheet = true } label: {
                Text(saveLabel)
                    .font(.system(size: Self.saveFontSize, weight: .semibold))
                    .foregroundStyle(Color(primarySave ? Theme.primaryInk : Theme.ink))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, Self.saveHorizontalPadding)
                    .frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .fill(Color(primarySave ? Theme.ink : Theme.lane)))
                    .overlay {
                        if !primarySave {
                            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                .strokeBorder(Color(Theme.edge), lineWidth: 1)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.masterWork != nil)
            .opacity(model.masterWork != nil ? 0.4 : 1)
            .help(String(localized: "지금까지 고른 수정본과 곡 다듬기를 합쳐 파일로 저장해요 (⌘S)"))
            .accessibilityLabel(String(localized: "고친 곡 저장…"))
            .anchorPreference(key: SaveButtonAnchor.self, value: .bounds) { $0 }
            .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.saveButton: $0] }
        }
        .fixedSize()
    }

    private var overflowMenu: some View {
        let badgeColor: NSColor? = !model.engineReady
            ? Theme.accentText
            : (model.linkRunning || model.mcpStatus.isConnected) ? Theme.fixed : nil
        return Button { showMorePopover.toggle() } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .frame(width: Self.iconButtonWidth, height: 34)
                    .contentShape(Rectangle())
                if let badgeColor {
                    Circle()
                        .fill(Color(badgeColor))
                        .frame(width: 6, height: 6)
                        .offset(x: -5, y: 6)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .frame(width: Self.iconButtonWidth, height: 34)
        .smokeHook("topbar.moreButton")
        .popover(isPresented: $showMorePopover, arrowEdge: .bottom) {
            TopBarMorePopover(model: model) { showMorePopover = false }
        }
        .accessibilityLabel(String(localized: "더 보기"))
        .help(String(localized: "더 보기"))
    }
}

private struct TopBarMorePopover: View {
    @ObservedObject var model: AppModel
    let close: () -> Void
    @State private var showOrphans = false

    private var connectionDot: NSColor {
        if !model.engineReady { return Theme.accentText }
        return model.mcpStatus.isConnected ? Theme.fixed : Theme.sub
    }

    private var connectionText: String {
        if !model.engineReady { return String(localized: "설정 필요") }
        switch model.mcpStatus {
        case .connected: return String(localized: "연결됨")
        case .seenBefore: return String(localized: "이전에 연결됨")
        case .notConnected: return String(localized: "미연결")
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            EasyGroup {
                Button {
                    close()
                    model.refreshEnvironmentStatus(force: true)
                    model.showSetupGuide = true
                } label: {
                    HStack(spacing: 10) {
                        LED(color: connectionDot, on: !model.engineReady || model.mcpStatus.isConnected)
                            .frame(width: 16)
                        Text("AI · 엔진 연결")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(connectionText)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color(!model.engineReady ? Theme.accentText : Theme.sub))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 38)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PopoverRowStyle())

                EasyRowLine()
                popoverRow(symbol: "checklist", title: String(localized: "발매 전 점검표")) {
                    close()
                    model.showReleaseChecklist = true
                }
                EasyRowLine()
                popoverRow(symbol: "text.alignleft", title: String(localized: "가사 불러오기…")) {
                    close()
                    Panels.importLyrics(model)
                }
                .disabled(model.meta == nil || model.beat != nil || model.isImportingOrCreating)
                EasyRowLine()
                popoverRow(symbol: "archivebox", title: String(localized: "프로젝트 파일로 내보내기 (.aftertake)…")) {
                    close()
                    Panels.exportProjectArchive(model)
                }
                .disabled(!model.canExportProjectArchive)
                EasyRowLine()
                popoverRow(symbol: "arrow.counterclockwise", title: String(localized: "레이아웃 크기 초기화")) {
                    close()
                    model.resetWorkbenchLayoutSizes()
                }
                .disabled(!model.hasCustomWorkbenchLayout)

                if model.linkedBeatURL != nil {
                    EasyRowLine()
                    popoverRow(symbol: "square.grid.2x2", title: String(localized: "비트 편곡 열기")) {
                        close()
                        model.openLinkedBeat()
                    }
                }

                if AppModel.phoneLinkAvailable {
                    EasyRowLine()
                    popoverRow(
                        symbol: "iphone",
                        title: model.linkRunning
                            ? String(localized: "iPhone 연결됨 (포트 \(model.linkPort))")
                            : String(localized: "휴대폰 앱 연결")
                    ) {
                        close()
                        model.openPhoneLink()
                    }
                }

                if !model.orphanedCandidates.isEmpty {
                    EasyRowLine()
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) { showOrphans.toggle() }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "link.badge.plus")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color(Theme.sub))
                                .frame(width: 16)
                            Text(String(localized: "연결 끊긴 수정본 (\(model.orphanedCandidates.count))"))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color(Theme.ink))
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            Chevron()
                                .stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                                .frame(width: 5, height: 8)
                                .rotationEffect(.degrees(showOrphans ? 90 : 0))
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 38)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PopoverRowStyle())

                    if showOrphans {
                        ScrollView {
                            VStack(spacing: 0) {
                                ForEach(model.orphanedCandidates) { c in
                                    let name = model.title(of: c)
                                    let isArchived = model.archived.contains(c.id)
                                    Button {
                                        close()
                                        if isArchived { model.unarchive([c]) }
                                        model.listen(to: c, at: nil, removed: false, focus: false)
                                    } label: {
                                        HStack(spacing: 6) {
                                            Text(name)
                                                .font(.system(size: 12))
                                                .foregroundStyle(Color(Theme.ink))
                                                .lineLimit(1)
                                            Spacer(minLength: 4)
                                            Text(isArchived ? String(localized: "꺼내기") : String(localized: "듣기"))
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(Color(Theme.sub))
                                        }
                                        .padding(.leading, 38)
                                        .padding(.trailing, 12)
                                        .frame(height: 30)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(PopoverRowStyle())
                                }
                            }
                        }
                        .frame(maxHeight: min(CGFloat(model.orphanedCandidates.count) * 30, 180))
                    }
                }
            }

            EasyGroup {
                popoverRow(symbol: "book", title: String(localized: "사용법 보기")) {
                    close()
                    model.showHelpSheet = true
                }
                EasyRowLine()
                popoverRow(symbol: "keyboard", title: String(localized: "단축키"), badge: "⌘/") {
                    close()
                    model.showShortcuts = true
                }
                EasyRowLine()
                popoverRow(symbol: "sparkles", title: String(localized: "릴리즈 노트")) {
                    close()
                    model.presentReleaseNotes()
                }
                EasyRowLine()
                popoverRow(symbol: "bubble.left.and.exclamationmark.bubble.right", title: String(localized: "문의 · 버그 제보…")) {
                    close()
                    model.showFeedbackSheet = true
                }
                EasyRowLine()
                popoverRow(symbol: "info.circle", title: String(localized: "이용 안내 · 모델 고지")) {
                    close()
                    model.showNoticesSheet = true
                }
            }
        }
        .padding(10)
        .frame(width: 244)
    }

    private func popoverRow(symbol: String, title: String, badge: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(Theme.sub))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let badge {
                    Text(verbatim: badge)
                        .font(.system(size: 11, weight: .medium).monospaced())
                        .foregroundStyle(Color(Theme.sub))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(Theme.lane)))
                        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(PopoverRowStyle())
    }
}

/// Fixed-width two-line readout inside the 56pt bar so playback never shifts surrounding controls.
private struct Readout: View {
    @ObservedObject var model: AppModel
    var showRange = true

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    SongTimeLabel(clock: model.clock)
                    Text(verbatim: "/ \(Fmt.clock(model.duration))")
                        .font(Theme.digits(11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                }
                Text(heard.0)
                    .font(.system(size: 11.5, weight: model.activeSlot == 0 ? .regular : .semibold))
                    .foregroundStyle(Color(heard.1))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(width: TopBar.timeReadoutWidth, alignment: .leading)

            if showRange {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(range.0)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                        if model.looping && model.loopRange != nil {
                            Image(systemName: "repeat")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(Color(Theme.cycle))
                        }
                    }
                    Text(range.1)
                        .font(Theme.digits(12, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(width: TopBar.rangeReadoutWidth, alignment: .leading)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private var heard: (String, NSColor) {
        guard model.activeSlot != 0 else { return (String(localized: "원본"), Theme.sub) }
        let removed = model.hearingRemoved
        if let c = model.candidate(slot: model.activeSlot), c.mark_id == model.selectedMarkID, let n = model.number(of: c) {
            return (removed ? String(localized: "차이: 수정본 \(n)") : String(localized: "수정본 \(n)"), Theme.heardText)
        }
        return (model.activeLabel, Theme.heardText)
    }

    private var range: (String, String) {
        guard let (n, r) = model.readoutRange else { return (String(localized: "구간"), "—") }
        let name = n.map { String(localized: "마커 \($0)") } ?? String(localized: "구간")
        let point = r.upperBound - r.lowerBound < 0.005
        return (name, point ? Fmt.cs(r.lowerBound) : "\(Fmt.cs(r.lowerBound))–\(Fmt.cs(r.upperBound))")
    }
}

/// Stereo level readout for what is playing right now.
private struct LevelMeter: View {
    @ObservedObject var model: AppModel
    @ObservedObject var clock: PlayClock
    private static let barWidth: CGFloat = 54

    var body: some View {
        let levels = model.isPlaying ? model.levels(at: clock.time) : [0, 0]
        VStack(alignment: .leading, spacing: 4) {
            ForEach(0..<2, id: \.self) { c in
                HStack(spacing: 4) {
                    Text(verbatim: c == 0 ? "L" : "R")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(Theme.sub))
                        .frame(width: 8)
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2).fill(Color(Theme.hairline)).frame(width: Self.barWidth, height: 5)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color(levels[c] > 0.97 ? Theme.accent : levels[c] > 0.85 ? Theme.caution : Theme.candidate))
                            .frame(width: Self.barWidth * levels[c], height: 5)
                    }
                }
            }
        }
        .fixedSize()
        .help("재생 중인 소리의 좌우 레벨")
        .accessibilityHidden(true)
    }
}

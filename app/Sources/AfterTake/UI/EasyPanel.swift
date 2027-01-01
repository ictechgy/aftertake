import AfterTakeCore
import AppKit
import SwiftUI

/// 쉽게 다듬기 (2026-12-13): the song screen for someone who has never used an audio tool (the people the app is
/// for: adults new to Suno). They are asked for two things only: to notice a sound that bothers them, and to say
/// whether the fixed version is better. Finding the place, naming the treatment and setting its strength are the
/// app's. The song, its markers and fixed versions are the detailed side's own, so the switch loses nothing.
/// Its look is the app's plain one, a size up: text from 14.5 pt, buttons 36 pt tall.
enum Easy {
    static let body: CGFloat = 14.5
    static let button: CGFloat = 36
    static let bigButton: CGFloat = 44
    static let paneWidth: CGFloat = 344
}

/// The easy side's buttons, three kinds only: `primary` (ink), `plain` (outlined) and `quiet` (a small text
/// button). `big`: the page's deciding buttons.
struct EasyButtonStyle: ButtonStyle {
    enum Kind { case primary, plain, quiet }
    var kind: Kind = .plain
    var wide = false
    var big = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: big ? 12 : 10, style: .continuous)
        let ink: Color = switch kind {
        case .primary: Color(Theme.primaryInk)
        case .quiet: Color(Theme.textButton)
        case .plain: Color(Theme.ink)
        }
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.72) {
            configuration.label
                .font(.system(size: big ? 15.5 : 14.5, weight: kind == .quiet ? .medium : .semibold))
                .foregroundStyle(ink)
                .lineLimit(1)
                .padding(.horizontal, kind == .quiet ? 8 : big ? 18 : 14)
                .frame(maxWidth: wide ? .infinity : nil)
                .frame(height: big ? Easy.bigButton : Easy.button)
                .background {
                    switch kind {
                    case .primary: shape.fill(Color(Theme.ink))
                    case .plain: shape.fill(Color(Theme.lane))
                    case .quiet: shape.fill(Color.clear)
                    }
                }
                .overlay { if kind == .plain { shape.strokeBorder(Color(Theme.edge), lineWidth: 1) } }
                .contentShape(Rectangle())
        }
        .opacity(enabled ? 1 : 0.4)
    }
}

/// A two- or three-way switch in the easy side's size: the grey groove with a white cell. `wide`: across the pane.
struct EasySwitch<T: Hashable>: View {
    let items: [(T, String)]
    @Binding var selection: T
    var wide = false
    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.0) { value, label in
                let on = value == selection
                Button { selection = value } label: {
                    Text(label)
                        .font(.system(size: 14.5, weight: on ? .semibold : .medium))
                        .foregroundStyle(Color(on ? Theme.ink : Theme.sub))
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: wide ? .infinity : nil)
                        .frame(height: 34)
                        .background(SegmentCell(on: on, radius: 9))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .studioWell(radius: 12)
        .fixedSize(horizontal: !wide, vertical: true)
    }
}

/// An elevated card group of rows, parted by a subtle divider line.
struct EasyGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(shape)
            .background(
                shape.fill(Color(Theme.cardBg))
                    .shadow(color: Color(Theme.shadow), radius: 3, x: 0, y: 1)
            )
            .overlay(shape.strokeBorder(Color(Theme.cardEdge), lineWidth: 1))
    }
}

struct EasyRowLine: View {
    var body: some View { Rectangle().fill(Color(Theme.groupLine)).frame(height: 1) }
}

/// 설정… (⌘,): stage and listening preferences for the unified song screen.
struct SettingsButton: View {
    /// The word or a gear (the top bar, the start screen).
    var words = false
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if words {
            Button("설정") { openSettings() }
                .buttonStyle(EasyButtonStyle(kind: .quiet))
                .help("설정을 열어요 (⌘,)")
        } else {
            IconButton(symbol: "gearshape", help: String(localized: "설정 (⌘,)")) { openSettings() }
        }
    }
}

struct AppearanceMenuButton: View {
    @ObservedObject var model: AppModel
    @State private var hover = false

    var body: some View {
        Menu {
            Picker("화면 테마", selection: $model.appearance) {
                ForEach(AppModel.AppAppearance.allCases, id: \.self) { mode in
                    Label(mode.menuLabel, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: model.appearance.symbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Color(hover ? Theme.ink : Theme.sub))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(hover ? Theme.line2 : .clear)))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .onHover { hover = $0 }
        .fixedSize()
        .help(String(localized: "화면 테마 전환 (시스템 · 라이트 · 다크)"))
        .accessibilityLabel(String(localized: "화면 테마"))
        .accessibilityValue(model.appearance.label)
    }
}

/// 언어 on the start screen's bar, beside 화면 테마: each language in its own script. A choice that needs the app opened
/// again asks 언어를 변경할까요? (ContentView's alert).
struct LanguageMenuButton: View {
    @ObservedObject var model: AppModel
    @State private var hover = false

    var body: some View {
        Menu {
            Picker("언어", selection: Binding(get: { model.appLanguage }, set: { model.chooseLanguage($0) })) {
                ForEach(AppLanguage.allCases) { language in
                    Text(verbatim: language.nativeName).tag(language)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: "globe")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Color(hover ? Theme.ink : Theme.sub))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(hover ? Theme.line2 : .clear)))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .onHover { hover = $0 }
        .fixedSize()
        .help(String(localized: "언어 바꾸기"))
        .accessibilityLabel(String(localized: "언어"))
        .accessibilityValue(model.appLanguage.nativeName)
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: AppUpdater
    @State private var showReleaseNotes = false
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text("화면").font(.system(size: 14, weight: .bold)).foregroundStyle(Color(Theme.ink))
                EasyGroup {
                    HStack(alignment: .center, spacing: 14) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("화면 테마")
                                .font(.system(size: Easy.body, weight: .semibold))
                                .foregroundStyle(Color(Theme.ink))
                            Text("라이트, 다크, 또는 macOS 시스템 설정을 따라가요.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Segmented(
                            items: AppModel.AppAppearance.allCases.map { ($0, $0.label) },
                            selection: $model.appearance,
                            compact: true
                        )
                        .fixedSize()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    EasyRowLine().padding(.leading, 14)
                    languageRow
                    if model.languageRelaunchNeeded {
                        EasyRowLine().padding(.leading, 14)
                        languageRelaunchRow
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("무대").font(.system(size: 14, weight: .bold)).foregroundStyle(Color(Theme.ink))
                EasyGroup {
                    settingRow(
                        title: String(localized: "정밀 보기 열기"),
                        detail: String(localized: "확대 파형, 수정본 비교 줄, 스펙트로그램과 스템을 곡 전체 파형 아래에 열어요."),
                        isOn: Binding(get: { model.showDetailStage }, set: { model.setDetailStage($0) })
                    )
                    EasyRowLine().padding(.leading, 14)
                    settingRow(
                        title: String(localized: "스펙트로그램 보기"),
                        detail: String(localized: "정밀 보기에서 주파수 그림을 함께 보여줘요. (⌘2)"),
                        isOn: Binding(get: { model.showSpectrum }, set: { model.showSpectrum = $0 })
                    )
                    EasyRowLine().padding(.leading, 14)
                    settingRow(
                        title: String(localized: "스템 줄 펼치기"),
                        detail: String(localized: "스템이 있는 곡에서 악기별 줄을 펼친 상태로 시작해요. (⌘4)"),
                        isOn: $model.showStems
                    )
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("듣기").font(.system(size: 14, weight: .bold)).foregroundStyle(Color(Theme.ink))
                EasyGroup {
                    settingRow(
                        title: String(localized: "음량 맞춰 비교하기"),
                        detail: String(localized: "원본과 수정본의 크기를 맞춰 비교해요."),
                        isOn: $model.loudnessMatch
                    )
                    EasyRowLine().padding(.leading, 14)
                    settingRow(
                        title: String(localized: "짧은 구간 앞뒤 포함 반복"),
                        detail: String(localized: "3초보다 짧은 마커는 앞뒤를 붙여 3초로 되풀이해요."),
                        isOn: $model.padShortLoop
                    )
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("업데이트").font(.system(size: 14, weight: .bold)).foregroundStyle(Color(Theme.ink))
                EasyGroup {
                    if updater.isConfigured {
                        settingRow(
                            title: String(localized: "자동으로 업데이트 확인"),
                            detail: String(localized: "하루에 한 번 GitHub 릴리스에서 새 버전이 있는지 확인해요. 기기 정보는 보내지 않아요."),
                            isOn: $updater.automaticallyChecksForUpdates
                        )
                        EasyRowLine().padding(.leading, 14)
                        updateButtonRow(
                            detail: String(localized: "새 버전이 있으면 내려받기 전에 먼저 물어봐요."),
                            title: String(localized: "지금 업데이트 확인…")
                        )
                    } else {
                        updateButtonRow(
                            detail: String(localized: "이 빌드는 업데이트를 스스로 확인하지 않아요. 새 버전은 릴리스 페이지에서 받아요."),
                            title: String(localized: "릴리스 페이지 열기…")
                        )
                    }
                    EasyRowLine().padding(.leading, 14)
                    HStack(alignment: .center, spacing: 14) {
                        Text("최근 버전의 바뀐 내용과 새 기능을 다시 볼 수 있어요.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("릴리즈 노트 보기…") { showReleaseNotes = true }
                            .buttonStyle(OutlineButtonStyle())
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(Color(Theme.canvas))
        .sheet(isPresented: $showReleaseNotes) {
            ReleaseNotesSheet(model: model, openedFromUpdate: false)
        }
    }

    private var languageRow: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("언어")
                    .font(.system(size: Easy.body, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text("앱에서 쓰는 언어예요. 바꾸면 앱을 다시 열 때 적용돼요.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Picker("언어", selection: $model.appLanguage) {
                ForEach(AppLanguage.allCases) { language in
                    Text(verbatim: language.nativeName).tag(language)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    /// The chosen language is not on screen yet: open the app again now (or, from `swift run`, by hand).
    private var languageRelaunchRow: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "arrow.clockwise.circle")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color(Theme.sub))
            if AppModel.canRelaunchFromBundle {
                Text("선택한 언어를 적용하려면 앱을 다시 열어야 해요.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("지금 다시 열기") { model.relaunchForLanguageChange() }
            } else {
                Text("앱을 다시 열면 적용돼요.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func updateButtonRow(detail: String, title: String) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Text(detail)
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(title) { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func settingRow(title: String, detail: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: Easy.body, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

/// The way out of a song, at the left end of both sides' bars: the start screen, with the recent songs on it.
struct SongListButton: View {
    @ObservedObject var model: AppModel
    var size: CGFloat = 14
    @State private var hover = false
    @State private var confirmingLeave = false

    var body: some View {
        Button {
            if model.hasActiveProjectJob {
                confirmingLeave = true
            } else {
                model.closeProject()
            }
        } label: {
            HStack(spacing: 5) {
                Chevron().stroke(Color(hover ? Theme.ink : Theme.textButton), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    .frame(width: 5, height: 9).rotationEffect(.degrees(180))
                Text("곡 목록").font(.system(size: size, weight: .medium))
                    .foregroundStyle(Color(hover ? Theme.ink : Theme.textButton))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(hover ? Theme.line2 : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .fixedSize()
        .help("이 곡을 닫고 곡 목록으로 가요. 작업은 그대로 남아요")
        .accessibilityLabel(String(localized: "곡 목록"))
        .alert(String(localized: "진행 중인 작업이 있어요"), isPresented: $confirmingLeave) {
            Button("계속 작업", role: .cancel) {}
            Button("중단하고 돌아가기", role: .destructive) { model.closeProject() }
        } message: {
            Text("진행 중인 작업을 중단하고 곡 목록으로 돌아갈까요?")
        }
    }
}

/// 사용법: interactive four-step Lottie onboarding guide with replay button for contextual coach bubbles.
struct EasyHelpSheet: View {
    @ObservedObject var model: AppModel
    let close: () -> Void
    @State private var activeStep = 0

    private struct OnboardingStep {
        let lottie: String
        let symbol: String
        let tab: String
        let title: String
        let text: String
    }

    private var steps: [OnboardingStep] {
        [
            OnboardingStep(
                lottie: "onboarding-mark",
                symbol: "flag",
                tab: String(localized: "1. 구간 표시"),
                title: String(localized: "거슬리는 구간 표시"),
                text: String(localized: "파형에서 거슬리는 부분을 마우스로 끌어 마커를 표시하거나, 오른쪽 ‘곡 점검’에서 앱이 찾은 곳을 눌러 보세요.")
            ),
            OnboardingStep(
                lottie: "onboarding-compare",
                symbol: "arrow.left.arrow.right",
                tab: String(localized: "2. 비교 · 선택"),
                title: String(localized: "원본과 수정본 비교"),
                text: String(localized: "마커를 열어 원본과 수정본을 번갈아 들어 보고, 마음에 드면 ‘이걸로 선택’, 아니면 ‘원본 유지’를 누르세요.")
            ),
            OnboardingStep(
                lottie: "onboarding-save",
                symbol: "square.and.arrow.down",
                tab: String(localized: "3. 곡 저장"),
                title: String(localized: "고친 곡 저장"),
                text: String(localized: "다 골랐으면 오른쪽 위 ‘고친 곡 저장…’을 누르세요. 원본 파일은 그대로 두고 새 파일로 저장해요.")
            ),
            OnboardingStep(
                lottie: "onboarding-stems",
                symbol: "sidebar.left",
                tab: String(localized: "4. 레일 · 크기"),
                title: String(localized: "왼쪽 레일과 크기 조절"),
                text: String(localized: "왼쪽 레일에서 정밀(⌘0)·스펙트럼(⌘2)·스템·가사를 켜고 끄고, 각 레인 경계선을 끌어 너비와 높이를 조절해요. 더블클릭하면 원래 크기로 돌아와요.")
            ),
        ]
    }

    var body: some View {
        let list = steps
        let index = min(max(0, activeStep), list.count - 1)
        let current = list[index]
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("사용법").font(.system(size: 20, weight: .bold)).tracking(-0.2)
                    .accessibilityAddTraits(.isHeader)
                SpotlightBadge(symbol: current.symbol, text: "\(index + 1) / \(list.count)", accent: Theme.waveNow)
                Spacer()
                RoundCloseButton(size: 28, action: close)
            }

            ShowcaseStage(lottie: current.lottie, size: CGSize(width: 512, height: 180), radius: 12)
                .fixedSize()
                .padding(.top, 14)

            stepSelector(list, index: index)
                .padding(.top, 10)

            VStack(alignment: .leading, spacing: 6) {
                Text(current.title)
                    .font(.system(size: 17, weight: .bold))
                    .tracking(-0.2)
                    .foregroundStyle(Color(Theme.ink))
                Text(current.text)
                    .font(.system(size: Easy.body))
                    .foregroundStyle(Color(Theme.soft))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minHeight: 72, alignment: .topLeading)
            .padding(.top, 16)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "lightbulb")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(Theme.waveNow))
                    .accessibilityHidden(true)
                Text("가사나 발음, 멜로디를 바꾸려면 그 부분을 직접 부르거나 Suno에서 다시 만들어 보세요.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.soft))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.panel)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
            .padding(.top, 12)

            HStack(spacing: 8) {
                Button {
                    model.replayOnboarding()
                    close()
                } label: {
                    Label("안내 말풍선 다시 보기", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(EasyButtonStyle(kind: .quiet))
                .padding(.leading, -8)
                Spacer()
                if index > 0 {
                    Button("이전") { activeStep = index - 1 }
                        .buttonStyle(EasyButtonStyle(kind: .plain))
                }
                Button(index < list.count - 1 ? String(localized: "다음") : String(localized: "시작하기")) {
                    if index < list.count - 1 {
                        activeStep = index + 1
                    } else {
                        close()
                    }
                }
                .buttonStyle(EasyButtonStyle(kind: .primary))
            }
            .padding(.top, 16)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(width: 560)
        .background(Color(Theme.cardBg))
    }

    /// The four steps as one segmented control: a sign and a name each, the current one raised from the groove.
    private func stepSelector(_ list: [OnboardingStep], index: Int) -> some View {
        HStack(spacing: 2) {
            ForEach(list.indices, id: \.self) { i in
                let selected = i == index
                let cell = RoundedRectangle(cornerRadius: 8, style: .continuous)
                Button { activeStep = i } label: {
                    HStack(spacing: 6) {
                        Image(systemName: list[i].symbol)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color(selected ? Theme.waveNow : Theme.sub))
                            .accessibilityHidden(true)
                        Text(list[i].tab)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(Color(selected ? Theme.ink : Theme.sub))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .background {
                        if selected {
                            cell.fill(Color(Theme.segOn)).shadow(color: .black.opacity(0.14), radius: 2, y: 1)
                        }
                    }
                    .overlay(cell.strokeBorder(Color(selected ? Theme.edge : Theme.clear), lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color(Theme.well)))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color(Theme.cardEdge), lineWidth: 1))
    }
}

// MARK: marker status helpers

/// Shared helpers kept from the former `EasyMarkPage` view (used by `MarkDetail` and tests).
@MainActor
enum EasyMarkPage {
    /// What a marker's row says, and whether it is finished.
    static func stateText(_ model: AppModel, _ m: Mark) -> (text: String, done: Bool, kept: Bool) {
        switch model.state(of: m) {
        case .chosen: return (String(localized: "선택됨"), true, false)
        case .keptOriginal: return (String(localized: "원본 유지"), true, true)
        case .fixes, .chosenMissing: return (String(localized: "고를 것"), false, false)
        case .requested: return (String(localized: "요청 대기"), false, false)
        case .fresh:
            if model.easyOutside(m) != nil { return (String(localized: "Suno에서 고칠 것"), true, true) }
            if making(model, m) { return (String(localized: "만드는 중…"), false, false) }
            return (String(localized: "소리 고르기"), false, false)
        }
    }

    /// Its own fixed version is on the way: being rendered, or its cards are on and nothing has come of them yet.
    static func making(_ model: AppModel, _ m: Mark) -> Bool {
        if model.renderingMarkID == m.id { return true }
        return model.cardCandidate(for: m.id) == nil && (m.chain?.contains(where: \.isActive) ?? false)
    }

    static func heardRange(mark: Mark, loopRange: ClosedRange<Double>?, looping: Bool) -> ClosedRange<Double> {
        looping ? (loopRange ?? mark.start...mark.end) : (mark.start...mark.end)
    }

    static func seconds(_ range: ClosedRange<Double>) -> String {
        let d = max(0, range.upperBound - range.lowerBound)
        return d >= 1 ? String(Int(d.rounded())) : String(format: "%.1f", d)
    }
}

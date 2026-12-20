import SwiftUI

/// The very first launch (no tour seen, no project yet): pick the app's language before anything else. Every text on
/// it is written in the language being picked and changes as each one is clicked, so it reads right whatever language
/// macOS started the app in. 시작하기 keeps the app as it is when the language is already on screen; otherwise the
/// app opens again in the chosen one (`AppModel.finishFirstLaunchLanguage`).
struct FirstLaunchLanguageSheet: View {
    @ObservedObject var model: AppModel
    let onFinish: (AppLanguage) -> Void
    @State private var selection: AppLanguage

    init(model: AppModel, onFinish: @escaping (AppLanguage) -> Void) {
        self.model = model
        self.onFinish = onFinish
        _selection = State(initialValue: AppLanguage(code: AppLanguage.active) ?? .ko)
    }

    /// The sheet's own words, one set per language (shown verbatim: the bundle's language is not the one picked).
    static let continueTitle: [AppLanguage: String] = [
        .ko: "시작하기", .en: "Continue", .ja: "はじめる", .zhHans: "开始",
    ]
    static let caption: [AppLanguage: String] = [
        .ko: "언제든 시작 화면이나 설정(⌘,)에서 바꿀 수 있어요.",
        .en: "You can change it anytime from the start screen or Settings (⌘,).",
        .ja: "スタート画面または設定（⌘,）からいつでも変更できます。",
        .zhHans: "可随时在开始界面或设置（⌘,）中更改。",
    ]
    static let reopenNote: [AppLanguage: String] = [
        .ko: "시작하기를 누르면 AfterTake를 한국어로 다시 열어요.",
        .en: "AfterTake reopens in English when you continue.",
        .ja: "「はじめる」を押すと、AfterTake を日本語で開き直します。",
        .zhHans: "点击“开始”后，AfterTake 将以简体中文重新打开。",
    ]
    static let title = "언어 선택 · Language · 言語 · 语言"

    private var reopens: Bool {
        AppModel.canRelaunchFromBundle && AppLanguage.active != selection.rawValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                AppIconMark(size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "AfterTake")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Text(verbatim: Self.title)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                }
            }
            VStack(spacing: 8) {
                ForEach(AppLanguage.explicitCases) { language in
                    languageCard(language)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: Self.caption[selection] ?? "")
                if reopens {
                    Text(verbatim: Self.reopenNote[selection] ?? "")
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(Color(Theme.sub))
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(Self.continueTitle[selection] ?? "Continue") { onFinish(selection) }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 400)
        .background(Color(Theme.canvas))
        .interactiveDismissDisabled()
    }

    private func languageCard(_ language: AppLanguage) -> some View {
        let chosen = selection == language
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        return Button { selection = language } label: {
            HStack {
                Text(verbatim: language.nativeName)
                    .font(.system(size: 14, weight: chosen ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                if chosen {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(shape.fill(Color(chosen ? Theme.selected : Theme.panel)))
            .overlay(shape.strokeBorder(Color(chosen ? Theme.ink : Theme.edge), lineWidth: chosen ? 1.5 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: language.nativeName))
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

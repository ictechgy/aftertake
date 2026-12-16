import SwiftUI

struct EmptyProject: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                AppGlyph(size: 22)
                Text("AfterTake")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                SettingsButton()
                ConnectionStatusPill(model: model)
            }
            .padding(.horizontal, 20).padding(.vertical, 11)
            .studioBar()

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(alignment: .center, spacing: 16) {
                        AppGlyph(size: 58)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("무엇을 시작할까요?")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundStyle(Color(Theme.ink))
                            Text("노래 파일을 불러와 거슬리는 부분을 다듬거나, 새 반주를 만들어 Suno로 곡을 뽑을 수 있어요.")
                                .font(.system(size: 13.5))
                                .foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 6)

                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 14) {
                            songCard
                            beatCard
                        }
                        VStack(spacing: 12) {
                            songCard
                            beatCard
                        }
                    }

                    if !model.projectList.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Text("최근 작업")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Color(Theme.sub))
                                Spacer()
                                Button("다른 프로젝트 열기…") { Panels.openProject(model) }
                                    .buttonStyle(TextButtonStyle(size: 12))
                            }
                            VStack(spacing: 0) {
                                ForEach(Array(model.projectList.prefix(4).enumerated()), id: \.element.path) { i, url in
                                    if i > 0 { RowDivider() }
                                    RecentRow(name: url.lastPathComponent) { model.open(url) }
                                }
                            }
                            .studioCard()
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                        }
                    } else {
                        Button("기존 프로젝트 열기…") { Panels.openProject(model) }
                            .buttonStyle(TextButtonStyle(size: 12.5))
                    }

                    if let err = model.activeError {
                        ErrorCardView(model: model, error: err)
                    }
                }
                .padding(28)
                .frame(maxWidth: 740, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(Theme.canvas))
    }

    private var songCard: some View {
        StartCard(symbol: "waveform", tint: Theme.wave,
                  title: String(localized: "노래 다듬기"),
                  text: String(localized: "Suno에서 받은 .mp3·.wav·ZIP이나 곡 폴더를 창에 끌어다 놓거나 고르세요. 원본은 그대로 두고 사본으로 작업해요.")) {
            Button("노래 파일 가져오기…") { Panels.importSong(model) }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(model.isImportingOrCreating)
        }
    }

    private var beatCard: some View {
        StartCard(symbol: "square.grid.3x3.fill", tint: Theme.candidate,
                  title: String(localized: "새 반주(비트) 만들기"),
                  text: String(localized: "스타일을 들어 보고 골라 반주를 만든 뒤 AI(Suno)로 노래를 뽑을 수 있어요.")) {
            Button("새 비트 만들기…") { Panels.newBeat(model) }
                .buttonStyle(OutlineButtonStyle())
                .disabled(model.isImportingOrCreating)
        }
    }
}

/// The app's mark, drawn: a layered rounded tile in the song's blue with a waveform on it.
private struct AppGlyph: View {
    let size: CGFloat
    var body: some View {
        let r = size * 0.27
        ZStack {
            RoundedRectangle(cornerRadius: r, style: .continuous)
                .fill(Color(Theme.wave).opacity(0.16))
                .frame(width: size, height: size)
                .rotationEffect(.degrees(-8))
            RoundedRectangle(cornerRadius: r, style: .continuous)
                .fill(LinearGradient(colors: [Color(Theme.wave), Color(Theme.loop)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: r, style: .continuous)
                    .fill(LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0)], startPoint: .top, endPoint: .center)))
                .frame(width: size * 0.9, height: size * 0.9)
                .shadow(color: Color(Theme.wave).opacity(size > 30 ? 0.35 : 0), radius: size * 0.14, y: size * 0.05)
            Image(systemName: "waveform")
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// One of the two ways in on the empty window: a tinted icon badge, what it is for, and its one button.
private struct StartCard<Action: View>: View {
    let symbol: String
    let tint: NSColor
    let title: String
    let text: String
    @ViewBuilder var action: Action

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(tint))
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(tint).opacity(0.13)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color(tint).opacity(0.3), lineWidth: 1))
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            action
        }
        .padding(18)
        .frame(maxWidth: .infinity, minHeight: 186, alignment: .leading)
        .studioCard(radius: 14)
    }
}

/// A recent project: its name in a row that lights under the pointer.
private struct RecentRow: View {
    let name: String
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                Image(systemName: "music.note")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(Theme.sub))
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(Theme.well)))
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .font(.system(size: 13))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Chevron().stroke(Color(Theme.sub).opacity(0.8), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 6, height: 9)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .rowState(heard: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

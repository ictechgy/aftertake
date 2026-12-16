import SwiftUI

/// The one first-run hint the design guide allows (3.7): shown once, gone on any click.
struct Intro: View {
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("듣다가 거슬리는 구간을 드래그하거나 멈춘 뒤 마커 추가(M)를 누르세요.")
            Text("드래그한 범위로 구간 마커가 바로 만들어져요.")
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 12).padding(.vertical, 9)
        .studioHUD()
        .padding(12)
        .onTapGesture(perform: dismiss)
    }
}

struct ABSwitchAnchor: PreferenceKey {
    static var defaultValue: SwiftUI.Anchor<CGRect>? = nil
    static func reduce(value: inout SwiftUI.Anchor<CGRect>?, nextValue: () -> SwiftUI.Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// A black speech bubble shown once; any click on it closes it for good.
struct Bubble: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        Text(text)
            .font(.system(size: 12.5))
            .padding(.horizontal, 12).padding(.vertical, 9)
            .studioHUD()
            .onTapGesture(perform: dismiss)
            .zIndex(10)
    }
}

/// A status line that shows for a few seconds at the bottom left of the window.
struct Toast: View {
    let text: String
    var serial: Int = 0
    @State private var shown = ""

    private struct Trigger: Equatable {
        let text: String
        let serial: Int
    }

    var body: some View {
        Group {
            if !shown.isEmpty {
                Text(shown)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .studioHUD(radius: 9)
                    .padding(12)
                    .transition(.opacity)
            }
        }
        .task(id: Trigger(text: text, serial: serial)) {
            withAnimation(.easeOut(duration: 0.15)) { shown = text }
            guard !text.isEmpty else { return }
            try? await Task.sleep(for: .seconds(3))
            withAnimation(.easeIn(duration: 0.3)) { shown = "" }
        }
        .allowsHitTesting(false)
    }
}

struct DropTargetOverlay: View {
    let beat: Bool

    var body: some View {
        ZStack {
            Color(Theme.canvas).opacity(0.86)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(Theme.loop).opacity(0.06))
                .padding(18)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                .foregroundStyle(Color(Theme.loop).opacity(0.8))
                .padding(18)
            VStack(spacing: 8) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(Color(Theme.loop))
                Text("여기에 놓으면 사본으로 가져와요")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text(beat ? String(localized: "MIDI 파일이나 폴더를 놓으면 클립과 드럼을 추가해요.")
                     : String(localized: "오디오, 스템, MIDI 파일이나 Suno ZIP, 곡 폴더를 놓아 주세요."))
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
            }
        }
        .allowsHitTesting(false)
    }
}

import AfterTakeCore
import SwiftUI

/// 곡 목록: every song the Mac has, each with its whole length as a strip and its markers as dots.
struct LibraryView: View {
    @ObservedObject var store: MobileAppStore
    @State private var searchText = ""
    @State private var path: [StudioRoute] = []
    @FocusState private var searchFocused: Bool

    private var filteredProjects: [LinkProjectSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return store.projects }
        return store.projects.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.slug.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                StudioNavRow(back: nil) { connection }
                StudioHeader(title: "곡 목록", lead: {}, tail: {})
                Text(subtitle)
                    .font(StudioTheme.digits(13.5))
                    .foregroundStyle(StudioTheme.sub)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.top, 4)
                    .padding(.bottom, 12)

                if !store.isPaired && store.projects.isEmpty {
                    ScrollView { disconnectedEmptyView }
                } else {
                    searchField
                        .padding(.horizontal, 16)
                        .padding(.top, 2)
                        .padding(.bottom, 8)
                    ScrollView {
                        VStack(spacing: 0) {
                            if store.isPaired && !store.isOnline {
                                offlineBanner
                            }
                            if filteredProjects.isEmpty {
                                emptyListView
                            } else {
                                LazyVStack(spacing: 0) {
                                    ForEach(filteredProjects) { project in
                                        Button {
                                            path.append(.song(project.slug))
                                        } label: {
                                            SongRow(project: project, strip: store.strips[project.slug],
                                                    pendingCount: store.pendingOpsBySlug[project.slug]?.count ?? 0)
                                        }
                                        .buttonStyle(SongRowButtonStyle())
                                    }
                                    Rectangle().fill(StudioTheme.line2).frame(height: 1)
                                }
                            }
                        }
                        .padding(.bottom, 32)
                    }
                    .scrollDismissesKeyboard(.immediately)
                    .refreshable {
                        await store.refreshProjects()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(StudioTheme.canvas.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: StudioRoute.self) { route in
                switch route {
                case .song(let slug):
                    PlayerView(store: store, slug: slug, path: $path)
                case .markers(let slug):
                    MarkListView(store: store, slug: slug, path: $path)
                case .marker(let slug, let markID, let back):
                    MarkView(store: store, slug: slug, markID: markID, back: back)
                }
            }
            .sheet(isPresented: $store.showPairingSheet) {
                PairingSheet(store: store)
            }
            .studioToast(store)
            .task {
                store.loadStrips()
                #if DEBUG
                openDemoScreen()
                // the connection sheet as a phone with no Mac sees it (no sample data needed)
                if !store.isDemo, ProcessInfo.processInfo.environment["AFTERTAKE_DEMO_SCREEN"] == "pairing" {
                    store.showPairingSheet = true
                }
                #endif
            }
        }
        .tint(StudioTheme.ink)
    }

    #if DEBUG
    /// `AFTERTAKE_DEMO_SCREEN` opens a screen of the first sample song at launch, for screenshots.
    private func openDemoScreen() {
        guard store.isDemo, path.isEmpty, let screen = store.demoScreen,
              let song = store.projects.first(where: { $0.kind != "beat" }) else { return }
        switch screen {
        case "player":
            path = [.song(song.slug)]
        case "list":
            path = [.song(song.slug), .markers(song.slug)]
        case "pairing":
            store.showPairingSheet = true
        case "marker", "info":
            if let markID = store.demoMarkID {
                path = [.song(song.slug), .markers(song.slug), .marker(slug: song.slug, markID: markID, back: "마커 목록")]
            }
        default:
            break
        }
    }
    #endif

    // MARK: - Connection

    /// The Mac this phone is tied to, and whether it answers. Opens the connection sheet.
    private var connection: some View {
        Button {
            store.showPairingSheet = true
        } label: {
            HStack(spacing: 6) {
                StudioLED(color: store.isOnline ? StudioTheme.fixed : StudioTheme.caution, on: store.isPaired, size: 8)
                if store.isPaired {
                    Text(store.pairedServerName.isEmpty ? store.pairedHost : store.pairedServerName)
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(StudioTheme.ink)
                        .lineLimit(1)
                        .frame(maxWidth: 180, alignment: .trailing)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(store.isOnline ? "연결됨" : "오프라인")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(store.isOnline ? StudioTheme.sub : StudioTheme.caution)
                        .fixedSize()
                } else {
                    Text("Tailscale 연결")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(StudioTheme.ink)
                        .fixedSize()
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(SongRowButtonStyle())
        .accessibilityLabel(store.isPaired
            ? "Mac 연결: \(store.pairedServerName), \(store.isOnline ? "연결됨" : "오프라인")"
            : "Mac 연결: Tailscale 연결")
        .accessibilityHint("연결 설정을 열어요")
    }

    private var subtitle: String {
        if !store.isPaired && store.projects.isEmpty { return "Mac에서 다듬는 곡을 주머니에서" }
        if store.isLoadingProjects && store.projects.isEmpty { return "곡 목록 불러오는 중…" }
        return "곡 \(store.projects.count)개"
    }

    // MARK: - Search

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(StudioTheme.sub)
            // the system's placeholder grey is too faint on the light field
            TextField("", text: $searchText, prompt: Text("곡 검색").foregroundStyle(StudioTheme.sub))
                .font(.system(size: 15.5))
                .foregroundStyle(StudioTheme.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(StudioTheme.sub)
                        .frame(width: 34, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("검색어 지우기")
            }
        }
        .padding(.leading, 12).padding(.trailing, 6)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(StudioTheme.button))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .strokeBorder(searchFocused ? StudioTheme.loop : Color.clear, lineWidth: 1.5))
    }

    private var offlineBanner: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Mac과 연결이 끊겼어요")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(StudioTheme.ink)
            Text("받아 둔 곡은 그대로 듣고 마커를 남길 수 있어요. 마커는 연결되면 보내져요.")
                .font(.system(size: 13))
                .foregroundStyle(StudioTheme.sub)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 15).padding(.trailing, 18).padding(.vertical, 10)
        .overlay(alignment: .leading) { Rectangle().fill(StudioTheme.caution).frame(width: 3) }
        .background(StudioTheme.surface)
        .overlay(alignment: .top) { Rectangle().fill(StudioTheme.line2).frame(height: 1) }
    }

    // MARK: - Empty states

    private var disconnectedEmptyView: some View {
        VStack(spacing: 14) {
            StudioWaveEmblem(size: 124)
                .padding(.top, 40)
            Text("Mac AfterTake와 연결해 보세요")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(StudioTheme.ink)
                .multilineTextAlignment(.center)
            Text("Mac에서 만든 수정본과 완성본을 iPhone에서 바로 들어보고, 걸리는 곳에 마커를 남겨 Mac으로 보낼 수 있어요.")
                .font(.system(size: 15))
                .foregroundStyle(StudioTheme.sub)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
            Button {
                store.showPairingSheet = true
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "qrcode.viewfinder").font(.system(size: 18, weight: .semibold))
                    Text("Mac Tailscale 연결하기")
                }
            }
            .buttonStyle(StudioPrimaryButtonStyle(fullWidth: true))
            .padding(.top, 8)
            Text("Mac과 iPhone 모두 Tailscale이 켜져 있으면 어디서나 연결돼요.")
                .font(.system(size: 13))
                .foregroundStyle(StudioTheme.sub)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity)
    }

    private var emptyListView: some View {
        let searching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 10) {
            if store.isLoadingProjects && !searching {
                ProgressView().tint(StudioTheme.sub)
                Text("곡 목록 불러오는 중…")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(StudioTheme.ink)
            } else {
                Text(searching ? "‘\(searchText)’에 맞는 곡이 없어요" : "곡이 아직 없어요")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(StudioTheme.ink)
                    .multilineTextAlignment(.center)
                Text(searching ? "제목의 다른 부분으로 찾아보세요." : "Mac AfterTake에서 곡을 열거나 추가하면 여기에 바로 나타나요.")
                    .font(.system(size: 14.5))
                    .foregroundStyle(StudioTheme.sub)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if searching {
                    Button("검색어 지우기") { searchText = "" }
                        .buttonStyle(StudioRaisedButtonStyle(compact: true))
                        .padding(.top, 4)
                }
            }
        }
        .padding(.horizontal, 28).padding(.vertical, 44)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) { Rectangle().fill(StudioTheme.line2).frame(height: 1) }
    }
}

/// A row that is a link: it dims while pressed.
private struct SongRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// One song: its title and length, its whole length as a strip with a dot per marker, and one line of state.
///
/// The strip and the dots come from the song's state as this phone last had it, so a song never opened here has a
/// plain line instead, and its state line is the Mac's count alone. A beat has no drawn strip: the phone is not
/// sent a beat's sections.
private struct SongRow: View {
    let project: LinkProjectSummary
    let strip: LibraryStrip?
    let pendingCount: Int

    private var isBeat: Bool { project.kind == "beat" }
    private var total: Int { strip?.total ?? max(0, project.marks_count) }
    private var done: Int { strip?.done ?? max(0, min(project.marks_count, project.resolved_count)) }
    private var toChoose: Int { strip?.toChoose ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(project.title)
                    .font(.system(size: 16.5, weight: .bold))
                    .tracking(-0.2)
                    .foregroundStyle(StudioTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if project.duration > 0 {
                    Text(Fmt.clock(project.duration))
                        .font(StudioTheme.digits(13.5))
                        .foregroundStyle(StudioTheme.sub)
                }
                Text(verbatim: "›")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(StudioTheme.faint)
            }
            if !isBeat {
                SongStrip(strip: strip, tint: toChoose > 0 ? StudioTheme.wave : StudioTheme.dim)
                    .frame(height: 28)
            }
            HStack(spacing: 6) {
                if isBeat {
                    Text("비트").foregroundStyle(StudioTheme.sub)
                } else if toChoose > 0 {
                    RoundedRectangle(cornerRadius: 2).fill(StudioTheme.markTone).frame(width: 8, height: 8)
                    Text("고를 것 \(toChoose)").fontWeight(.bold).foregroundStyle(StudioTheme.ink)
                } else if total == 0 {
                    Text("마커 없음").foregroundStyle(StudioTheme.sub)
                } else if done == total {
                    Text("마커 \(total)곳 모두 끝남").fontWeight(.bold).foregroundStyle(StudioTheme.heardText)
                } else {
                    Text("마커 \(total)곳").foregroundStyle(StudioTheme.sub)
                }
                Spacer(minLength: 6)
                if pendingCount > 0 {
                    Text("동기화 대기 \(pendingCount)").foregroundStyle(StudioTheme.caution)
                } else if project.open_on_mac {
                    Text("Mac에서 열림").foregroundStyle(StudioTheme.sub)
                } else if project.has_master {
                    Text("완성본 있음").foregroundStyle(StudioTheme.sub)
                }
            }
            .font(StudioTheme.digits(13))
            .lineLimit(1)
        }
        .padding(.horizontal, 18)
        .padding(.top, 9)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(StudioTheme.line2).frame(height: 1) }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// A song's whole length as a filled outline, with its markers under it: filled coral has fixed versions to choose,
/// outlined coral has nothing to choose yet, grey is finished.
private struct SongStrip: View {
    let strip: LibraryStrip?
    let tint: Color

    var body: some View {
        Canvas { ctx, size in
            let mid: CGFloat = 9, half: CGFloat = 8
            if let env = strip?.envelope, env.count > 1 {
                var p = Path()
                let n = env.count
                for i in 0..<n {
                    let pt = CGPoint(x: CGFloat(i) * size.width / CGFloat(n - 1), y: mid - max(0.6, CGFloat(env[i]) * half))
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                for i in (0..<n).reversed() {
                    p.addLine(to: CGPoint(x: CGFloat(i) * size.width / CGFloat(n - 1), y: mid + max(0.6, CGFloat(env[i]) * half)))
                }
                p.closeSubpath()
                ctx.fill(p, with: .color(tint))
            } else {
                ctx.fill(Path(CGRect(x: 0, y: mid - 0.5, width: size.width, height: 1)), with: .color(StudioTheme.faint))
            }
            var lastX: CGFloat = -100
            var raised = false
            for dot in strip?.dots ?? [] {
                let x = CGFloat(dot.position) * size.width
                // two markers too close to tell apart: the second sits a little higher
                raised = (x - lastX < 8) ? !raised : false
                lastX = x
                let r = CGRect(x: min(max(0, x - 3.5), size.width - 7), y: size.height - 7 - (raised ? 5 : 0), width: 7, height: 7)
                ctx.fill(Path(ellipseIn: r.insetBy(dx: -1.5, dy: -1.5)), with: .color(StudioTheme.canvas))
                switch dot.look {
                case .choose: ctx.fill(Path(ellipseIn: r), with: .color(StudioTheme.markTone))
                case .done: ctx.fill(Path(ellipseIn: r), with: .color(StudioTheme.dim))
                case .hollow:
                    ctx.stroke(Path(ellipseIn: r.insetBy(dx: 0.75, dy: 0.75)), with: .color(StudioTheme.markTone), lineWidth: 1.5)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

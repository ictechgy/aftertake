import AfterTakeCore
import SwiftUI

struct LibraryView: View {
    @ObservedObject var store: MobileAppStore
    @State private var searchText = ""

    private var filteredProjects: [LinkProjectSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return store.projects }
        return store.projects.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.slug.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !store.isPaired && store.projects.isEmpty {
                    disconnectedEmptyView
                } else if filteredProjects.isEmpty {
                    ContentUnavailableView(
                        store.isLoadingProjects ? "곡 목록 불러오는 중…" : "곡이 아직 없어요",
                        systemImage: "music.note.list",
                        description: Text("Mac AfterTake에서 곡을 열거나 추가하면 여기 바로 나타나요.")
                    )
                } else {
                    List {
                        ForEach(filteredProjects) { project in
                            NavigationLink(value: project.slug) {
                                ProjectRow(
                                    project: project,
                                    pendingCount: store.pendingOpsBySlug[project.slug]?.count ?? 0
                                )
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("AfterTake")
            .searchable(text: $searchText, prompt: "곡 검색")
            .refreshable {
                await store.refreshProjects()
            }
            .navigationDestination(for: String.self) { slug in
                PlayerView(store: store, slug: slug)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        store.showPairingSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 8, height: 8)
                            Text(statusTitle)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(.secondarySystemFill), in: Capsule())
                    }
                }
            }
            .sheet(isPresented: $store.showPairingSheet) {
                PairingSheet(store: store)
            }
            .overlay(alignment: .bottom) {
                if let toast = store.toastMessage {
                    ToastBanner(text: toast)
                        .padding(.bottom, 14)
                }
            }
        }
    }

    private var statusColor: Color {
        if !store.isPaired { return .secondary }
        return store.isOnline ? .green : .orange
    }

    private var statusTitle: String {
        if !store.isPaired { return "Mac 연결" }
        let name = store.pairedServerName.isEmpty ? store.pairedHost : store.pairedServerName
        return store.isOnline ? name : "오프라인"
    }

    private var disconnectedEmptyView: some View {
        VStack(spacing: 18) {
            Image(systemName: "waveform.and.magnifyingglass")
                .font(.system(size: 52))
                .foregroundStyle(.tint)
            Text("Mac AfterTake와 연결해 보세요")
                .font(.title3.weight(.semibold))
            Text("Mac에서 수정한 음원과 완성본을 iPhone에서 바로 들어보고, 걸리는 부분을 원탭으로 짚어 Mac으로 보낼 수 있어요.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button {
                store.showPairingSheet = true
            } label: {
                Label("Mac 연결하기", systemImage: "qrcode.viewfinder")
                    .font(.headline)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
    }
}

private struct ProjectRow: View {
    let project: LinkProjectSummary
    let pendingCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(project.title)
                    .font(.headline)
                    .lineLimit(1)
                if project.open_on_mac {
                    Text("Mac에서 열림")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.14), in: Capsule())
                        .foregroundStyle(.blue)
                }
                if pendingCount > 0 {
                    Text("동기화 대기 \(pendingCount)")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .foregroundStyle(.orange)
                }
                Spacer()
                Text(Fmt.clock(project.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Label("마커 \(project.resolved_count)/\(project.marks_count)", systemImage: "mappin.and.ellipse")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if project.has_master {
                    Label("완성본 있음", systemImage: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct ToastBanner: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.84), in: Capsule())
            .shadow(radius: 8, y: 3)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

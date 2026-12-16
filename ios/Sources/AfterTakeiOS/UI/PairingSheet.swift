import AfterTakeCore
import SwiftUI
import UIKit

/// Pairing with the Mac over Tailscale. A scanned or pasted link connects at once when it points at a Tailscale
/// address; anything else is refused with the reason. An address typed by hand may be a private-network one
/// (same Wi-Fi) only after 같은 Wi-Fi 주소 허용 is turned on here: that connection is not encrypted, and the Mac
/// has to allow it too.
struct PairingSheet: View {
    @ObservedObject var store: MobileAppStore
    @Environment(\.dismiss) private var dismiss

    private enum Field: Hashable { case host, port, pin }

    @State private var host: String = ""
    @State private var portText: String = "48120"
    @State private var pin: String = ""
    @State private var showQRScanner = false
    @State private var prefillBanner: String?
    @State private var confirmUnpair = false
    @FocusState private var focus: Field?

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 14) {
                    if store.isPaired { connectionCard }
                    if let err = store.pairingError { errorCard(err) }
                    quickPairCard
                    if let prefillBanner { noticeCard(prefillBanner) }
                    manualCard
                    checklistCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(StudioTheme.canvas.ignoresSafeArea())
        .fullScreenCover(isPresented: $showQRScanner) {
            QRScannerView { code in
                handleLink(code, fromQR: true)
            }
        }
        .confirmationDialog("이 Mac과의 연결을 해제할까요?", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("연결 해제", role: .destructive) { store.unpair() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("아직 Mac에 보내지 못한 마커는 이 iPhone에 남아 있어요.")
        }
        .onAppear {
            if !store.pairedHost.isEmpty && host.isEmpty {
                host = store.pairedHost
                portText = String(store.pairedPort)
            }
            takePendingPayload()
        }
        .onChange(of: store.pendingPairingPayload) { _, _ in
            takePendingPayload()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Mac 연결")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(StudioTheme.ink)
                Text("Tailscale로 어디서나 연결해요")
                    .font(.system(size: 13))
                    .foregroundStyle(StudioTheme.sub)
            }
            Spacer()
            Button("닫기") { dismiss() }
                .buttonStyle(StudioRaisedButtonStyle())
        }
        .padding(.horizontal, 16)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    // MARK: - Connected Mac

    private var connectionCard: some View {
        let name = store.pairedServerName.isEmpty ? store.pairedHost : store.pairedServerName
        let viaTailscale = LinkValidation.isTailscaleHost(store.pairedHost)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("연결된 Mac").studioSectionTitle()
                Spacer()
                StudioBadge(store.isOnline ? "실시간 동기화 중" : "재연결 대기 중",
                            color: store.isOnline ? StudioTheme.fixed : StudioTheme.caution, size: 12, dot: true)
            }
            Text(name)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(StudioTheme.ink)
                .lineLimit(1)
            HStack(spacing: 8) {
                Text(verbatim: "\(store.pairedHost):\(store.pairedPort)")
                    .font(StudioTheme.readout(14.5))
                    .foregroundStyle(StudioTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                StudioBadge(viaTailscale ? "Tailscale" : "같은 Wi-Fi 주소",
                            color: viaTailscale ? StudioTheme.fixed : StudioTheme.caution)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .studioWell(radius: 9)
            if store.connectionBlockedByLANPolicy {
                Text("이 주소는 Tailscale 주소가 아니라서 지금은 연결하지 않아요. 아래 ‘같은 Wi-Fi 주소 허용’을 켜면 다시 연결해요.")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(StudioTheme.caution)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !store.isOnline {
                Text("Mac과 iPhone 모두 Tailscale이 켜져 있는지, Mac에서 AfterTake가 열려 있는지 확인해 주세요. 연결되면 바로 이어져요.")
                    .font(.system(size: 13))
                    .foregroundStyle(StudioTheme.sub)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("연결 해제", role: .destructive) { confirmUnpair = true }
                .buttonStyle(StudioTextButtonStyle())
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioCard()
    }

    // MARK: - Quick pair

    private var quickPairCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("빠른 연결").studioSectionTitle()
            Text("Mac AfterTake의 ‘iPhone 연결’ 창에 있는 QR을 비추면 PIN까지 한 번에 들어가요.")
                .font(.system(size: 14))
                .foregroundStyle(StudioTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                focus = nil
                showQRScanner = true
            } label: {
                HStack(spacing: 9) {
                    if store.isPairing {
                        ProgressView().tint(StudioTheme.canvas)
                    } else {
                        Image(systemName: "qrcode.viewfinder").font(.system(size: 19, weight: .semibold))
                    }
                    Text("QR 코드 스캔해서 바로 연결")
                }
            }
            .buttonStyle(StudioPrimaryButtonStyle(fullWidth: true))
            .disabled(store.isPairing)

            Button {
                focus = nil
                guard let raw = UIPasteboard.general.string, !raw.isEmpty else {
                    store.pairingError = "클립보드가 비어 있어요. Mac의 ‘연결 링크 복사’를 누른 뒤 다시 시도해 주세요."
                    return
                }
                handleLink(raw, fromQR: false)
            } label: {
                Label("클립보드의 연결 링크 붙여넣기", systemImage: "doc.on.clipboard")
            }
            .buttonStyle(StudioRaisedButtonStyle(fullWidth: true))
            .disabled(store.isPairing)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioCard()
    }

    // MARK: - Manual entry

    private var manualCard: some View {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPIN = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Tailscale 직접 입력").studioSectionTitle()

            VStack(alignment: .leading, spacing: 6) {
                fieldLabel("Mac Tailscale IP")
                TextField("예: 100.x.y.z", text: $host)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(StudioTheme.readout(16))
                    .foregroundStyle(StudioTheme.ink)
                    .focused($focus, equals: .host)
                    .submitLabel(.next)
                    .onSubmit { focus = .pin }
                    .padding(.horizontal, 12).padding(.vertical, 11)
                    .studioField(focused: focus == .host, radius: 9)
                hostHint(cleanHost)
                if showsLANToggle(cleanHost) { lanToggle }
            }

            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    fieldLabel("포트")
                    TextField("48120", text: $portText)
                        .keyboardType(.numberPad)
                        .font(StudioTheme.readout(16))
                        .foregroundStyle(StudioTheme.ink)
                        .focused($focus, equals: .port)
                        .padding(.horizontal, 12).padding(.vertical, 11)
                        .studioField(focused: focus == .port, radius: 9)
                }
                .frame(width: 104)

                VStack(alignment: .leading, spacing: 6) {
                    fieldLabel("6자리 PIN")
                    TextField("000000", text: $pin)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .font(StudioTheme.readout(20, weight: .bold))
                        .kerning(3)
                        .foregroundStyle(StudioTheme.ink)
                        .focused($focus, equals: .pin)
                        .padding(.horizontal, 12).padding(.vertical, 8.5)
                        .studioField(focused: focus == .pin, radius: 9)
                        .onChange(of: pin) { _, next in
                            let digits = String(next.filter(\.isNumber).prefix(6))
                            if digits != next { pin = digits }
                        }
                }
            }

            Button {
                focus = nil
                Task { await connectNow() }
            } label: {
                HStack(spacing: 8) {
                    if store.isPairing { ProgressView().tint(StudioTheme.canvas) }
                    Text(store.isPairing ? "연결하는 중…" : "연결하기")
                }
            }
            .buttonStyle(StudioPrimaryButtonStyle(fullWidth: true))
            .disabled(store.isPairing || cleanHost.isEmpty || cleanPIN.isEmpty)

            if store.isPaired && !cleanHost.isEmpty {
                Button("기존 토큰 유지하고 주소만 바꾸기") {
                    focus = nil
                    let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 48120
                    let typed = host
                    // the Mac at the new address is checked first; a refusal stays on the sheet with its reason
                    Task {
                        if await store.updateConnectionEndpoint(host: typed, port: port) {
                            dismiss()
                        }
                    }
                }
                .buttonStyle(StudioTextButtonStyle())
                .disabled(store.isPairing)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioCard()
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5, weight: .medium)).foregroundStyle(StudioTheme.sub)
    }

    @ViewBuilder
    private func hostHint(_ cleanHost: String) -> some View {
        if cleanHost.isEmpty {
            Text("Mac의 ‘iPhone 연결’ 창이나 Tailscale 앱에 보이는 100으로 시작하는 주소예요.")
                .font(.system(size: 12.5))
                .foregroundStyle(StudioTheme.sub)
                .fixedSize(horizontal: false, vertical: true)
        } else if LinkValidation.isTailscaleHost(cleanHost) {
            HStack(spacing: 6) {
                StudioLED(color: StudioTheme.fixed, on: true, size: 7)
                Text("Tailscale 주소예요")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(StudioTheme.fixed)
            }
        } else if MobileAppStore.isLoopbackHost(cleanHost) {
            Text("이 기기 자신의 주소예요.")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(StudioTheme.sub)
        } else if LinkValidation.isAllowedLocalHost(cleanHost) {
            Text(store.allowLAN
                 ? "Tailscale 주소가 아니에요. Mac과 같은 Wi-Fi에 있을 때만 연결되고, 주고받는 내용이 암호화되지 않아요."
                 : "Tailscale 주소가 아니에요. 같은 Wi-Fi 주소는 아래 설정을 켜야 연결해요.")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(StudioTheme.caution)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Shown for a same-Wi-Fi address typed here, for a saved one, and whenever it is on (so it can be turned off).
    private func showsLANToggle(_ cleanHost: String) -> Bool {
        if store.allowLAN || store.connectionBlockedByLANPolicy { return true }
        return !cleanHost.isEmpty && LinkValidation.isAllowedLocalHost(cleanHost)
            && !MobileAppStore.hostPermitted(cleanHost, allowLAN: false)
    }

    private var lanToggle: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("같은 Wi-Fi 주소 허용", isOn: $store.allowLAN)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(StudioTheme.ink)
                .tint(StudioTheme.caution)
            Text("암호화되지 않은 연결이에요. 믿을 수 있는 내 Wi-Fi에서만 켜 주세요. Mac에서도 같은 Wi-Fi 연결을 허용해야 해요.")
                .font(.system(size: 12))
                .foregroundStyle(StudioTheme.sub)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .studioWell(radius: 9)
    }

    // MARK: - Checklist, notices

    private var checklistCard: some View {
        let done = store.isPaired && store.isOnline
        return VStack(alignment: .leading, spacing: 12) {
            Text("연결이 안 될 때").studioSectionTitle()
            checklistRow(1, "Mac과 iPhone 모두 Tailscale이 켜져 있는지 확인해요.", done: done)
            checklistRow(2, "Mac의 ‘iPhone 연결’ 창에서 QR을 스캔하거나, Tailscale IP와 PIN을 입력해요.", done: done)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioCard(shadow: false)
    }

    private func checklistRow(_ number: Int, _ text: String, done: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle().fill(done ? StudioTheme.fixed.opacity(0.13) : StudioTheme.well)
                Circle().strokeBorder(done ? StudioTheme.fixed.opacity(0.38) : StudioTheme.hairline, lineWidth: 1)
                if done {
                    StudioCheckGlyph()
                        .stroke(StudioTheme.fixed, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                        .frame(width: 10, height: 10)
                } else {
                    Text(verbatim: "\(number)")
                        .font(StudioTheme.digits(12, weight: .semibold))
                        .foregroundStyle(StudioTheme.sub)
                }
            }
            .frame(width: 22, height: 22)
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(StudioTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func errorCard(_ text: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: StudioTheme.Radius.tile, style: .continuous)
        return HStack(alignment: .top, spacing: 10) {
            StudioLED(color: StudioTheme.accent, on: true, size: 8).padding(.top, 5)
            Text(text)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(StudioTheme.accentText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(shape.fill(StudioTheme.accent.opacity(0.07)))
        .overlay(shape.strokeBorder(StudioTheme.accent.opacity(0.5), lineWidth: 1))
    }

    private func noticeCard(_ text: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: StudioTheme.Radius.tile, style: .continuous)
        return HStack(alignment: .top, spacing: 0) {
            Capsule().fill(StudioTheme.loop).frame(width: 3)
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(StudioTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12).padding(.vertical, 12)
            Spacer(minLength: 0)
        }
        .background(shape.fill(StudioTheme.surface))
        .clipShape(shape)
        .overlay(shape.strokeBorder(StudioTheme.hairline, lineWidth: 1))
    }

    // MARK: - Actions

    /// A link from the QR or the clipboard: connects at once only when it points at a Tailscale address.
    private func handleLink(_ raw: String, fromQR: Bool) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), let payload = LinkPairingPayload(url: url) else {
            store.pairingError = fromQR
                ? "AfterTake 연결 QR이 아니에요. Mac의 ‘iPhone 연결’ 창에 있는 QR을 비춰 주세요."
                : "클립보드에 AfterTake 연결 링크가 없어요. Mac의 ‘연결 링크 복사’를 누른 뒤 다시 시도해 주세요."
            return
        }
        guard LinkValidation.isTailscaleHost(payload.host) else {
            prefillBanner = nil
            store.pairingError = fromQR
                ? "이 QR의 주소(\(payload.host))는 Tailscale 주소가 아니에요. Mac에서 Tailscale을 켠 뒤 ‘iPhone 연결’ 창을 다시 열어 스캔해 주세요."
                : "이 링크의 주소(\(payload.host))는 Tailscale 주소가 아니에요. Mac에서 Tailscale을 켠 뒤 연결 링크를 다시 복사해 주세요."
            return
        }
        store.pairingError = nil
        applyPayload(payload, autoConnect: true)
    }

    /// A link opened from outside the app never connects on its own: it fills the fields and waits for a tap.
    private func takePendingPayload() {
        guard let pending = store.pendingPairingPayload else { return }
        applyPayload(pending, autoConnect: false)
        prefillBanner = "외부 링크(\(pending.host):\(pending.port))에서 정보를 채웠어요. 확인한 뒤 ‘연결하기’를 눌러 주세요."
        store.pendingPairingPayload = nil
    }

    private func applyPayload(_ payload: LinkPairingPayload, autoConnect: Bool) {
        host = payload.host
        portText = String(payload.port)
        pin = payload.pin
        prefillBanner = nil
        if autoConnect {
            Task { await connectNow() }
        }
    }

    private func connectNow() async {
        let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 48120
        let ok = await store.pair(host: host, port: port, pin: pin)
        if ok {
            dismiss()
        }
    }
}

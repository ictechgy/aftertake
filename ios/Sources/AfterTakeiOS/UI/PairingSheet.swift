import AfterTakeCore
import SwiftUI
import UIKit

struct PairingSheet: View {
    @ObservedObject var store: MobileAppStore
    @ObservedObject var browser: BonjourBrowser
    @Environment(\.dismiss) private var dismiss

    @State private var host: String = ""
    @State private var portText: String = "48120"
    @State private var pin: String = ""
    @State private var showQRScanner = false
    @State private var prefillBanner: String?

    init(store: MobileAppStore) {
        self.store = store
        self.browser = store.browser
    }

    var body: some View {
        NavigationStack {
            Form {
                if store.isPaired {
                    Section("현재 연결된 Mac") {
                        LabeledContent("Mac 이름", value: store.pairedServerName.isEmpty ? store.pairedHost : store.pairedServerName)
                        LabeledContent("주소", value: "\(store.pairedHost):\(store.pairedPort)")
                        LabeledContent("상태") {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(store.isOnline ? Color.green : Color.orange)
                                    .frame(width: 8, height: 8)
                                Text(store.isOnline ? "실시간 동기화 중" : "재연결 대기 중")
                            }
                        }
                        Button("연결 해제", role: .destructive) {
                            store.unpair()
                        }
                    }
                }

                Section {
                    if let msg = browser.statusMessage {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(msg)
                                .font(.subheadline)
                                .foregroundStyle(.orange)
                            Button("다시 검색") {
                                browser.start()
                            }
                            .font(.subheadline.weight(.medium))
                        }
                    } else if browser.discovered.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("같은 Wi-Fi에서 Mac AfterTake 찾는 중…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(browser.discovered) { mac in
                            Button {
                                host = mac.host
                                portText = String(mac.port)
                            } label: {
                                HStack {
                                    Image(systemName: "laptopcomputer")
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(mac.name)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text("\(mac.host):\(mac.port)")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if host == mac.host && portText == String(mac.port) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.blue)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("주변 Mac 자동 검색")
                }

                Section {
                    Button {
                        showQRScanner = true
                    } label: {
                        Label("QR 코드 스캔해서 바로 연결", systemImage: "qrcode.viewfinder")
                    }

                    Button {
                        if let raw = UIPasteboard.general.string,
                           let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                           let payload = LinkPairingPayload(url: url),
                           LinkValidation.isAllowedLocalHost(payload.host) {
                            applyPayload(payload, autoConnect: true)
                        } else {
                            store.pairingError = "클립보드에 올바른 로컬 AfterTake 연결 링크가 없어요."
                        }
                    } label: {
                        Label("클립보드 연결 링크 붙여넣기", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("빠른 연결")
                }

                if let prefillBanner {
                    Section {
                        Text(prefillBanner)
                            .font(.subheadline)
                            .foregroundStyle(.blue)
                    }
                }

                Section("직접 입력") {
                    TextField("Mac IP 또는 호스트 (예: 192.168.0.10)", text: $host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("포트", text: $portText)
                        .keyboardType(.numberPad)
                    TextField("6자리 PIN", text: $pin)
                        .keyboardType(.numberPad)
                        .font(.body.monospaced())

                    Button {
                        Task { await connectNow() }
                    } label: {
                        HStack {
                            Spacer()
                            if store.isPairing {
                                ProgressView()
                            } else {
                                Text("연결하기").fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(store.isPairing || host.trimmingCharacters(in: .whitespaces).isEmpty || pin.trimmingCharacters(in: .whitespaces).isEmpty)

                    if store.isPaired && !host.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button("기존 토큰 유지하고 주소만 바꾸기") {
                            let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 48120
                            store.updateConnectionEndpoint(host: host, port: port)
                            dismiss()
                        }
                    }
                }

                if let err = store.pairingError {
                    Section {
                        Text(err)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Mac 연결")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
            }
            .sheet(isPresented: $showQRScanner) {
                QRScannerView { code in
                    if let url = URL(string: code),
                       let payload = LinkPairingPayload(url: url),
                       LinkValidation.isAllowedLocalHost(payload.host) {
                        applyPayload(payload, autoConnect: true)
                    } else {
                        store.pairingError = "올바른 로컬 AfterTake QR 코드가 아니에요."
                    }
                }
            }
            .onAppear {
                if !store.pairedHost.isEmpty && host.isEmpty {
                    host = store.pairedHost
                    portText = String(store.pairedPort)
                }
                if let pending = store.pendingPairingPayload {
                    // Never auto-connect silently from an external URL scheme: prefill and require user tap
                    applyPayload(pending, autoConnect: false)
                    prefillBanner = "외부 링크(\(pending.host):\(pending.port))에서 정보를 채웠어요. 확인 후 ‘연결하기’를 눌러 주세요."
                    store.pendingPairingPayload = nil
                }
                browser.start()
            }
            .onDisappear {
                browser.stop()
            }
            .onChange(of: store.pendingPairingPayload) { _, payload in
                if let payload {
                    applyPayload(payload, autoConnect: false)
                    prefillBanner = "외부 링크(\(payload.host):\(payload.port))에서 정보를 채웠어요. 확인 후 ‘연결하기’를 눌러 주세요."
                    store.pendingPairingPayload = nil
                }
            }
        }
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

import AppKit
import SwiftUI

struct LinkSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var selectedHost: String?
    @State private var copiedLabel: String?

    private var activeHost: String? {
        if let selectedHost, model.linkAddresses.contains(where: { $0.ip == selectedHost }) {
            return selectedHost
        }
        return model.linkAddresses.first?.ip
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            headerRow
            serverControlCard
            if model.linkRunning {
                pairingCard
            }
            pairedDevicesCard
            Text("보안 안내: 페어링 창이 열려 있는 동안에만 새 기기를 등록할 수 있어요. 신뢰할 수 있는 같은 Wi-Fi에서 사용해 주세요.")
                .font(.system(size: 11))
                .foregroundStyle(Color(Theme.sub))
        }
        .padding(22)
        .frame(width: 560)
        .background(Color(Theme.bg))
        .onAppear {
            model.refreshLinkNetworkInfo()
            if model.linkRunning {
                model.openLinkPairingWindow()
            }
            if selectedHost == nil {
                selectedHost = model.linkAddresses.first?.ip
            }
        }
        .onDisappear {
            model.closeLinkPairingWindow()
        }
    }

    private var headerRow: some View {
        HStack {
            HStack(spacing: 10) {
                Image(systemName: "iphone.and.arrow.forward")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                VStack(alignment: .leading, spacing: 2) {
                    Text("iPhone 연결 (AfterTake Link)")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Text("같은 Wi-Fi에서 Mac에서 만든 수정본·완성본을 iPhone으로 바로 듣고 마커를 짚어요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                }
            }
            Spacer()
            Button("닫기") { dismiss() }
                .buttonStyle(OutlineButtonStyle())
                .keyboardShortcut(.cancelAction)
        }
    }

    private var serverControlCard: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(model.linkRunning ? Color(Theme.candidate) : Color(Theme.sub).opacity(0.45))
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                if model.linkRunning {
                    Text("연결 서버 켜짐 · 포트 \(model.linkPort)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Text("실시간 연결 \(model.linkConnectedCount)대 · Bonjour 자동 검색 활성")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                } else {
                    Text("연결 서버 꺼짐")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Text("켜면 같은 로컬 네트워크의 iPhone AfterTake 앱에서 연결할 수 있어요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                }
            }
            Spacer()
            Toggle(
                "",
                isOn: Binding(
                    get: { model.linkRunning },
                    set: { on in
                        if on {
                            model.startLinkServer()
                        } else {
                            model.stopLinkServer()
                        }
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.panel)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(Theme.line), lineWidth: 1))
    }

    private var pairingCard: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(spacing: 8) {
                if let img = model.linkQRImage(host: activeHost) {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 156, height: 156)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(Theme.line), lineWidth: 1))
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(Theme.panel))
                        .frame(width: 176, height: 176)
                        .overlay(
                            Text("IP 주소 없음")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(Theme.sub))
                        )
                }
                Text(model.linkPairingOpen ? "페어링 열림 (5분) · QR 스캔" : "페어링 창 닫힘")
                    .font(.system(size: 11.5))
                    .foregroundStyle(model.linkPairingOpen ? Color(Theme.candidate) : Color(Theme.sub))
            }

            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("일회성 페어링 PIN (등록 후 자동 변경)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                    HStack(spacing: 10) {
                        Text(model.linkPIN.isEmpty ? "------" : model.linkPIN)
                            .font(.system(size: 26, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(Theme.ink))
                            .textSelection(.enabled)
                        Button("새 PIN") {
                            model.regenerateLinkPIN()
                        }
                        .buttonStyle(OutlineButtonStyle())
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("로컬 주소")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                    if model.linkAddresses.isEmpty {
                        Text("Wi-Fi 또는 유선 네트워크 주소를 찾지 못했어요.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.accentText))
                    } else {
                        Picker("주소", selection: Binding(
                            get: { activeHost ?? "" },
                            set: { selectedHost = $0 }
                        )) {
                            ForEach(model.linkAddresses, id: \.ip) { entry in
                                Text("\(entry.ip) (\(entry.name))").tag(entry.ip)
                            }
                        }
                        .labelsHidden()

                        HStack(spacing: 8) {
                            if let host = activeHost {
                                Button("주소 복사 (\(host):\(model.linkPort))") {
                                    copyToPasteboard("\(host):\(model.linkPort)", label: "주소")
                                }
                                .buttonStyle(OutlineButtonStyle())
                            }
                            if let link = model.linkPairingURL(host: activeHost) {
                                Button("연결 링크 복사") {
                                    copyToPasteboard(link, label: "연결 링크")
                                }
                                .buttonStyle(OutlineButtonStyle())
                            }
                        }
                    }
                    if let copiedLabel {
                        Text("\(copiedLabel)를 클립보드에 복사했어요")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.candidate))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.panel)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(Theme.line), lineWidth: 1))
    }

    private var pairedDevicesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("허용된 기기 (\(model.linkPairedDevices.count))")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("모든 기기 연결 해제") {
                    model.revokePairedDevices()
                }
                .buttonStyle(OutlineButtonStyle())
                .disabled(model.linkPairedDevices.isEmpty)
            }

            if model.linkPairedDevices.isEmpty {
                Text("페어링된 iPhone이 없어요. 서버를 켠 뒤 iPhone에서 QR 스캔 또는 PIN을 입력하세요.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.linkPairedDevices) { dev in
                        HStack(spacing: 8) {
                            Image(systemName: "iphone")
                                .foregroundStyle(Color(Theme.ink))
                            Text(dev.name)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color(Theme.ink))
                            Spacer()
                            Text(dev.paired_at)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Color(Theme.sub))
                            Button("해제") {
                                model.revokePairedDevice(id: dev.id)
                            }
                            .buttonStyle(OutlineButtonStyle())
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.panel)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(Theme.line), lineWidth: 1))
    }

    private func copyToPasteboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedLabel = label
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if copiedLabel == label {
                copiedLabel = nil
            }
        }
    }
}

import AppKit
import SwiftUI

/// iPhone 연결 (AfterTake Link), over Tailscale only (2026-12-11): the Mac's tailnet address goes into the QR and
/// the link, so the phone reaches it from anywhere, not only on the same Wi-Fi. No Bonjour, no local address.
struct LinkSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var selectedHost: String?
    @State private var copiedLabel: String?

    private var usableAddresses: [(name: String, ip: String)] {
        model.linkUsableAddresses
    }

    private var activeHost: String? {
        if let selectedHost, usableAddresses.contains(where: { $0.ip == selectedHost }) {
            return selectedHost
        }
        return usableAddresses.first?.ip
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow
            if !model.linkTailscaleConnected && !model.linkAllowLAN {
                tailscaleOffCard
            }
            serverControlCard
            if model.linkRunning, !usableAddresses.isEmpty {
                pairingCard
            }
            pairedDevicesCard
            checklist
        }
        .padding(22)
        .frame(width: 580)
        .background(Color(Theme.canvas))
        .onAppear {
            model.refreshLinkNetworkInfo()
            if model.linkRunning {
                model.openLinkPairingWindow()
            }
            if selectedHost == nil {
                selectedHost = usableAddresses.first?.ip
            }
        }
        .onDisappear {
            model.closeLinkPairingWindow()
        }
        // Tailscale switched on or off while the sheet is open: the pill and the QR follow
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshLinkNetworkInfo()
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "iphone.and.arrow.forward")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color(Theme.loop))
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.loop).opacity(0.13)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(Theme.loop).opacity(0.3), lineWidth: 1))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("iPhone 연결 (AfterTake Link)")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text("Tailscale로 어디서든 Mac의 수정본·완성본을 iPhone에서 바로 듣고 마커를 짚어요.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            tailscalePill
            Button("닫기") { dismiss() }
                .buttonStyle(OutlineButtonStyle())
                .keyboardShortcut(.cancelAction)
        }
    }

    /// "Tailscale 연결됨 · 100.x.y.z", "같은 Wi-Fi · x.x.x.x", or that it is off.
    private var tailscalePill: some View {
        let on = model.linkTailscaleConnected
        let lanHost = (!on && model.linkAllowLAN) ? activeHost : nil
        let color = on ? Theme.candidate : Theme.accent
        return HStack(spacing: 6) {
            LED(color: color, on: true)
            if let host = activeHost, on {
                Text("Tailscale 연결됨 · \(host)")
            } else if let lanHost {
                Text("같은 Wi-Fi · \(lanHost)")
            } else {
                Text("Tailscale 꺼짐")
            }
        }
        .font(Theme.digits(11.5, weight: .semibold))
        .foregroundStyle(Color(on ? Theme.candidate : Theme.accentText))
        .lineLimit(1)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Capsule().fill(Color(color).opacity(0.13)))
        .overlay(Capsule().strokeBorder(Color(color).opacity(0.4), lineWidth: 1))
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private var tailscaleOffCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundStyle(Color(Theme.accent))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text("Mac에서 Tailscale이 꺼져 있어요")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text("Mac에서 Tailscale을 켜면 iPhone과 어디서든 바로 연결할 수 있어요. 켠 뒤 '다시 확인'을 눌러 주세요.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("다시 확인") {
                model.refreshLinkNetworkInfo()
                selectedHost = usableAddresses.first?.ip
            }
            .buttonStyle(OutlineButtonStyle())
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(Color(Theme.accent).opacity(0.07)))
        .studioCard()
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .strokeBorder(Color(Theme.accent).opacity(0.5), lineWidth: 1))
    }

    private var serverControlCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                LED(color: Theme.candidate, on: model.linkRunning, size: 9)
                VStack(alignment: .leading, spacing: 2) {
                    if model.linkRunning {
                        Text("연결 서버 켜짐 · 포트 \(model.linkPort)")
                            .font(Theme.digits(13.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("실시간 연결 \(model.linkConnectedCount)대")
                            .font(Theme.digits(12))
                            .foregroundStyle(Color(Theme.sub))
                    } else {
                        Text("연결 서버 꺼짐")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("켜면 같은 Tailscale 네트워크의 iPhone AfterTake 앱에서 연결할 수 있어요.")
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
                .tint(Color(Theme.candidate))
                .accessibilityLabel(Text("연결 서버"))
            }
            Rectangle().fill(Color(Theme.hairline)).frame(height: 1)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("같은 Wi-Fi 연결 허용 (비암호화)")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Text("Tailscale 없이 같은 Wi-Fi에서 HTTP로 연결해요. 신뢰할 수 있는 네트워크에서만 켜세요.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle(
                    "",
                    isOn: Binding(
                        get: { model.linkAllowLAN },
                        set: { on in
                            model.setLinkAllowLAN(on)
                            selectedHost = model.linkUsableAddresses.first?.ip
                        }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(Color(Theme.accent))
                .accessibilityLabel(Text("같은 Wi-Fi 연결 허용"))
            }
        }
        .padding(14)
        .studioCard()
    }

    private var pairingCard: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(spacing: 8) {
                if let img = model.linkQRImage(host: activeHost) {
                    // pure white with a quiet zone in both themes: a dark card would stop a phone reading it
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 156, height: 156)
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(Color.white)
                            .shadow(color: Color(Theme.shadow), radius: 4, y: 1.5))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 1))
                        .accessibilityLabel(Text("페어링 QR 코드"))
                } else {
                    Text("QR을 만들지 못했어요")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .frame(width: 184, height: 184)
                        .studioWell(radius: Theme.Radius.card)
                }
                HStack(spacing: 5) {
                    LED(color: Theme.candidate, on: model.linkPairingOpen, size: 6)
                    Text(model.linkPairingOpen ? "페어링 열림 (5분) · QR 스캔" : "페어링 창 닫힘")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(model.linkPairingOpen ? Color(Theme.candidate) : Color(Theme.sub))
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("일회성 페어링 PIN (등록 후 자동 변경)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                    HStack(spacing: 10) {
                        Text(model.linkPIN.isEmpty ? "------" : model.linkPIN)
                            .font(Theme.readout(28, weight: .bold))
                            .kerning(3)
                            .foregroundStyle(Color(Theme.ink))
                            .textSelection(.enabled)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .studioWell(radius: 9)
                        Button("새 PIN") {
                            model.regenerateLinkPIN()
                        }
                        .buttonStyle(OutlineButtonStyle())
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(model.linkTailscaleConnected ? String(localized: "Tailscale 주소") : String(localized: "연결 주소 (같은 Wi-Fi)"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                    if usableAddresses.count > 1 {
                        Picker("주소", selection: Binding(
                            get: { activeHost ?? "" },
                            set: { selectedHost = $0 }
                        )) {
                            ForEach(usableAddresses, id: \.ip) { entry in
                                Text("\(entry.ip) (\(entry.name))").tag(entry.ip)
                            }
                        }
                        .labelsHidden()
                    }
                    if let host = activeHost {
                        Text(verbatim: "\(host):\(model.linkPort)")
                            .font(Theme.readout(13.5))
                            .foregroundStyle(Color(Theme.ink))
                            .textSelection(.enabled)
                    }
                    HStack(spacing: 8) {
                        if let host = activeHost {
                            Button("주소 복사") {
                                copyToPasteboard("\(host):\(model.linkPort)", label: String(localized: "주소"))
                            }
                            .buttonStyle(OutlineButtonStyle())
                        }
                        if let link = model.linkPairingURL(host: activeHost) {
                            Button("연결 링크 복사") {
                                copyToPasteboard(link, label: String(localized: "연결 링크"))
                            }
                            .buttonStyle(OutlineButtonStyle())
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
        .studioCard()
    }

    private var pairedDevicesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("허용된 기기 (\(model.linkPairedDevices.count))")
                    .font(Theme.digits(13, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("모든 기기 연결 해제", role: .destructive) {
                    model.revokePairedDevices()
                }
                .buttonStyle(TextButtonStyle(size: 11.5))
                .disabled(model.linkPairedDevices.isEmpty)
            }

            if model.linkPairedDevices.isEmpty {
                Text("페어링된 iPhone이 없어요. 서버를 켠 뒤 iPhone에서 QR 스캔 또는 PIN을 입력하세요.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(model.linkPairedDevices.enumerated()), id: \.element.id) { i, dev in
                        if i > 0 { Rectangle().fill(Color(Theme.hairline)).frame(height: 1) }
                        HStack(spacing: 9) {
                            Image(systemName: "iphone")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color(Theme.sub))
                                .frame(width: 24, height: 24)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(Theme.well)))
                            Text(dev.name)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color(Theme.ink))
                                .lineLimit(1)
                            Spacer()
                            Text(dev.paired_at)
                                .font(Theme.readout(10.5, weight: .regular))
                                .foregroundStyle(Color(Theme.sub))
                                .lineLimit(1)
                            Button("해제") {
                                model.revokePairedDevice(id: dev.id)
                            }
                            .buttonStyle(OutlineButtonStyle())
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
        }
        .padding(14)
        .studioCard()
    }

    /// What to do on both ends, in order; then the one line on safety.
    private var checklist: some View {
        VStack(alignment: .leading, spacing: 5) {
            checkRow(1, String(localized: "Mac과 iPhone에서 같은 계정으로 Tailscale을 켜요."), done: model.linkTailscaleConnected)
            checkRow(2, String(localized: "위에서 연결 서버를 켜요."), done: model.linkRunning)
            checkRow(3, String(localized: "iPhone AfterTake 앱에서 QR을 스캔하거나 주소와 PIN을 입력해요."), done: !model.linkPairedDevices.isEmpty)
            Text(model.linkAllowLAN
                 ? String(localized: "같은 Wi-Fi 연결이 켜져 있어 같은 네트워크의 기기도 비암호화 HTTP로 접속할 수 있어요.")
                 : String(localized: "페어링 창이 열려 있는 동안에만 새 기기를 등록할 수 있고, Tailscale 네트워크 밖에서는 접속할 수 없어요."))
                .font(.system(size: 11))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 3)
        }
    }

    private func checkRow(_ number: Int, _ text: String, done: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            ZStack {
                Circle().fill(Color(done ? Theme.candidate : Theme.well)).frame(width: 16, height: 16)
                if done {
                    CheckGlyph().stroke(Color.white, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        .frame(width: 7, height: 7)
                } else {
                    Text(verbatim: "\(number)").font(.system(size: 9.5, weight: .bold)).foregroundStyle(Color(Theme.sub))
                }
            }
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(Color(done ? Theme.sub : Theme.ink))
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? String(localized: "완료") : "")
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

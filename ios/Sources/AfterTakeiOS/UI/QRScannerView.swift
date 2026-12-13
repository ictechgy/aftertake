import AVFoundation
import SwiftUI

/// The camera, masked down to a viewfinder. Dark in both themes: it is a camera.
struct QRScannerView: View {
    let onScanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var permissionStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var cameraError: String?

    private static let finderSize: CGFloat = 248
    private static let matte = Color(red: 0.05, green: 0.055, blue: 0.07)

    var body: some View {
        ZStack {
            Self.matte.ignoresSafeArea()
            content
        }
        .overlay(alignment: .topLeading) {
            Button {
                dismiss()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .bold))
                    Text("닫기").font(.system(size: 15, weight: .semibold))
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .studioHUD(radius: 18)
            }
            .buttonStyle(.plain)
            .padding(.leading, 16)
            .padding(.top, 10)
        }
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var content: some View {
        #if targetEnvironment(simulator)
        messagePlate(symbol: "qrcode.viewfinder",
                     title: "시뮬레이터에서는 카메라를 쓸 수 없어요",
                     detail: "Mac의 ‘연결 링크 복사’를 붙여넣거나 Tailscale IP와 PIN을 입력해 주세요.")
        #else
        if let err = cameraError {
            messagePlate(symbol: "exclamationmark.triangle", title: "카메라를 열지 못했어요", detail: err)
        } else {
            switch permissionStatus {
            case .authorized:
                QRScannerRepresentable(
                    onScanned: { code in
                        onScanned(code)
                        dismiss()
                    },
                    onError: { msg in
                        cameraError = msg
                    }
                )
                .ignoresSafeArea()
                viewfinder
            case .denied, .restricted:
                messagePlate(symbol: "camera",
                             title: "카메라 접근 권한이 필요해요",
                             detail: "설정 > AfterTake에서 카메라를 허용하거나, Tailscale IP와 PIN을 직접 입력해 주세요.",
                             settings: true)
            case .notDetermined:
                ProgressView()
                    .tint(.white)
                    .task {
                        let granted = await AVCaptureDevice.requestAccess(for: .video)
                        permissionStatus = granted ? .authorized : .denied
                    }
            @unknown default:
                EmptyView()
            }
        }
        #endif
    }

    /// The matte with a window cut into it, the lit corner brackets, and the hint under them.
    private var viewfinder: some View {
        let side = Self.finderSize
        let window = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return ZStack {
            Self.matte.opacity(0.78)
                .overlay(window.frame(width: side, height: side).blendMode(.destinationOut))
                .compositingGroup()
                .ignoresSafeArea()
                .allowsHitTesting(false)

            window
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                .frame(width: side, height: side)

            ViewfinderBrackets(radius: 22, arm: 34)
                // plain white corners: no gradient and no glow (the workbench look has neither)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                .frame(width: side, height: side)

            HStack(spacing: 8) {
                StudioLED(color: StudioTheme.loop, on: true, size: 7)
                Text("Mac ‘iPhone 연결’ 창의 Tailscale QR 코드를 비추세요")
                    .font(.system(size: 14, weight: .medium))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            .studioHUD(radius: 20)
            .padding(.horizontal, 24)
            .offset(y: side / 2 + 52)
            .allowsHitTesting(false)
        }
    }

    private func messagePlate(symbol: String, title: String, detail: String, settings: Bool = false) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(StudioTheme.sub)
            Text(title)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(StudioTheme.ink)
                .multilineTextAlignment(.center)
            Text(detail)
                .font(.system(size: 14.5))
                .foregroundStyle(StudioTheme.sub)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if settings, let url = URL(string: UIApplication.openSettingsURLString) {
                Button("설정 열기") {
                    UIApplication.shared.open(url)
                }
                .buttonStyle(StudioRaisedButtonStyle(fullWidth: true))
            }
            Button("직접 입력하기") {
                dismiss()
            }
            .buttonStyle(StudioPrimaryButtonStyle(fullWidth: true))
        }
        .padding(22)
        .studioCard()
        .padding(.horizontal, 28)
    }
}

/// The four corners of the viewfinder: each an arc with two short arms.
private struct ViewfinderBrackets: Shape {
    var radius: CGFloat
    var arm: CGFloat

    func path(in r: CGRect) -> Path {
        var p = Path()
        let k = radius
        // top left
        p.move(to: CGPoint(x: r.minX, y: r.minY + arm))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + k))
        p.addQuadCurve(to: CGPoint(x: r.minX + k, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + arm, y: r.minY))
        // top right
        p.move(to: CGPoint(x: r.maxX - arm, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - k, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + k), control: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + arm))
        // bottom right
        p.move(to: CGPoint(x: r.maxX, y: r.maxY - arm))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - k))
        p.addQuadCurve(to: CGPoint(x: r.maxX - k, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - arm, y: r.maxY))
        // bottom left
        p.move(to: CGPoint(x: r.minX + arm, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + k, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - k), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY - arm))
        return p
    }
}

#if !targetEnvironment(simulator)
private struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onScanned: (String) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onScanned: onScanned, onError: onError)
    }

    func makeUIViewController(context: Context) -> ScannerViewController {
        let vc = ScannerViewController()
        vc.delegate = context.coordinator
        vc.onError = onError
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {}

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        private let onScanned: (String) -> Void
        private let onError: (String) -> Void
        private var didEmit = false

        init(onScanned: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onScanned = onScanned
            self.onError = onError
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput,
                            didOutput metadataObjects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !didEmit,
                  let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  obj.type == .qr,
                  let val = obj.stringValue,
                  !val.isEmpty else {
                return
            }
            didEmit = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onScanned(val)
        }
    }

    final class ScannerViewController: UIViewController {
        weak var delegate: Coordinator?
        var onError: ((String) -> Void)?
        private let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "aftertake.ios.qr")
        private var configured = false
        private var previewLayer: AVCaptureVideoPreviewLayer?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            let preview = AVCaptureVideoPreviewLayer(session: session)
            preview.videoGravity = .resizeAspectFill
            preview.frame = view.bounds
            view.layer.addSublayer(preview)
            previewLayer = preview
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            let coord = delegate
            let errHandler = onError
            sessionQueue.async { [weak self, session] in
                guard let self else { return }
                if !self.configured {
                    guard let device = AVCaptureDevice.default(for: .video),
                          let input = try? AVCaptureDeviceInput(device: device),
                          session.canAddInput(input) else {
                        DispatchQueue.main.async {
                            errHandler?("카메라를 초기화하지 못했어요.")
                        }
                        return
                    }
                    session.addInput(input)
                    let output = AVCaptureMetadataOutput()
                    guard session.canAddOutput(output) else {
                        DispatchQueue.main.async {
                            errHandler?("QR 인식 장치를 준비하지 못했어요.")
                        }
                        return
                    }
                    session.addOutput(output)
                    output.setMetadataObjectsDelegate(coord, queue: .main)
                    if output.availableMetadataObjectTypes.contains(.qr) {
                        output.metadataObjectTypes = [.qr]
                    }
                    self.configured = true
                }
                if !session.isRunning {
                    session.startRunning()
                }
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let session = self.session
            sessionQueue.async {
                if session.isRunning {
                    session.stopRunning()
                }
            }
        }
    }
}
#endif

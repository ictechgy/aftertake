import AVFoundation
import SwiftUI

struct QRScannerView: View {
    let onScanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var permissionStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var cameraError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                #if targetEnvironment(simulator)
                VStack(spacing: 14) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 54))
                        .foregroundStyle(.white.opacity(0.75))
                    Text("시뮬레이터에서는 카메라 스캔을 쓸 수 없어요")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("Mac의 ‘연결 링크 복사’ 또는 PIN 입력으로 연결해 주세요.")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
                .padding(28)
                #else
                if let err = cameraError {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 42))
                            .foregroundStyle(.yellow)
                        Text(err)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                        Button("PIN으로 직접 입력하기") {
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(28)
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
                        VStack {
                            Spacer()
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(Color.white.opacity(0.85), lineWidth: 3)
                                .frame(width: 240, height: 240)
                            Spacer()
                            Text("Mac AfterTake 화면의 QR 코드를 비춰 주세요")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(.bottom, 32)
                        }
                    case .denied, .restricted:
                        VStack(spacing: 14) {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 44))
                                .foregroundStyle(.white.opacity(0.8))
                            Text("카메라 접근 권한이 필요해요")
                                .font(.headline)
                                .foregroundStyle(.white)
                            Text("설정 > AfterTake에서 카메라 접근을 허용하거나 PIN을 직접 입력해 주세요.")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.75))
                                .multilineTextAlignment(.center)
                            Button("PIN으로 직접 입력하기") {
                                dismiss()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(28)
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
            .navigationTitle("QR 스캔")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                        .foregroundStyle(.white)
                }
            }
        }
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

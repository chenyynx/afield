import AVFoundation
import SwiftUI
import UIKit
import AfieldData

struct QRCodeScannerView: UIViewControllerRepresentable {
    /// Bumped by the login screen when the user asks to scan again. The
    /// controller keeps its capture session and only re-arms its one-shot
    /// read, so a retry is faster than rebuilding the whole camera stack.
    var generation: Int = 0
    let onReady: () -> Void
    let onCode: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        let controller = ScannerViewController()
        controller.generation = generation
        controller.onReady = onReady
        controller.onCode = onCode
        controller.onError = onError
        return controller
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {
        uiViewController.onReady = onReady
        uiViewController.onCode = onCode
        uiViewController.onError = onError
        uiViewController.applyGeneration(generation)
    }
}

final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onReady: (() -> Void)?
    var onCode: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var generation = 0

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didReadCode = false
    private var isCaptureConfigured = false
    private var isStartingCapture = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureScanner()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        startCaptureSession()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopCaptureSession()
    }

    /// Re-arms the one-shot latch and restarts capture after a parse or camera
    /// failure. The restart is deferred to the next runloop because SwiftUI
    /// calls this from `updateUIViewController`, and `configureScanner` may
    /// synchronously report a still-denied camera back to the view.
    func applyGeneration(_ newGeneration: Int) {
        guard newGeneration != generation else { return }
        generation = newGeneration
        DispatchQueue.main.async { [weak self] in
            self?.rescan()
        }
    }

    private func rescan() {
        didReadCode = false
        if isCaptureConfigured {
            startCaptureSession()
        } else {
            // Permission may have been granted in Settings since the failure.
            configureScanner()
        }
    }

    private func startCaptureSession() {
        guard isCaptureConfigured, !didReadCode else { return }
        if session.isRunning {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session.isRunning, !self.didReadCode else { return }
                self.onReady?()
            }
            return
        }
        guard !isStartingCapture else { return }
        isStartingCapture = true
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            session.startRunning()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isStartingCapture = false
                guard !self.didReadCode else { return }
                guard self.session.isRunning else {
                    // The device has no usable camera (simulator, camera in
                    // use, hardware failure): surface the error so the retry
                    // entry is available instead of a silent black preview.
                    self.onError?(String(localized: "Camera is not available."))
                    return
                }
                self.onReady?()
            }
        }
    }

    private func stopCaptureSession() {
        guard session.isRunning else { return }
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async {
            session.stopRunning()
        }
    }

    private func configureScanner() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setupCaptureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.setupCaptureSession()
                    } else {
                        self?.onError?(String(localized: "Camera access is required to scan the login QR code."))
                    }
                }
            }
        case .denied, .restricted:
            onError?(String(localized: "Camera access is required to scan the login QR code."))
        @unknown default:
            onError?(String(localized: "Camera is not available."))
        }
    }

    private func setupCaptureSession() {
        guard !isCaptureConfigured else {
            startCaptureSession()
            return
        }
        // A previous attempt may have added an input before failing; start
        // from a clean session so retry cannot trip over leftovers.
        resetCaptureConfiguration()
        guard let device = AVCaptureDevice.default(for: .video) else {
            onError?(String(localized: "Camera is not available."))
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                onError?(String(localized: "Camera input is not available."))
                return
            }
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else {
                session.removeInput(input)
                onError?(String(localized: "QR scanner output is not available."))
                return
            }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            output.metadataObjectTypes = [.qr]

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.insertSublayer(layer, at: 0)
            previewLayer = layer

            addOverlay()
            isCaptureConfigured = true
            startCaptureSession()
        } catch {
            onError?(error.localizedDescription)
        }
    }

    private func resetCaptureConfiguration() {
        for input in session.inputs {
            session.removeInput(input)
        }
        for output in session.outputs {
            session.removeOutput(output)
        }
        previewLayer?.removeFromSuperlayer()
        previewLayer = nil
        isCaptureConfigured = false
    }

    private func addOverlay() {
        let label = UILabel()
        label.text = String(localized: "Scan Afield QR")
        label.textColor = .white
        label.font = .systemFont(ofSize: 17, weight: .semibold)
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)

        let box = UIView()
        box.layer.borderColor = UIColor.white.withAlphaComponent(0.9).cgColor
        box.layer.borderWidth = 2
        box.layer.cornerRadius = 24
        box.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(box)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            box.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            box.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            box.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.68),
            box.heightAnchor.constraint(equalTo: box.widthAnchor),
        ])
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection,
    ) {
        guard !didReadCode else { return }
        guard
            let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
            object.type == .qr,
            let value = object.stringValue
        else {
            return
        }
        didReadCode = true
        session.stopRunning()
        onCode?(value)
    }
}

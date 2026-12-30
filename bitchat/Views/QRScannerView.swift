//
// QRScannerView.swift
// bitchat
//

import SwiftUI
@preconcurrency import AVFoundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Peer verification QR scanner. Uses the camera on iOS and macOS; macOS also
/// keeps a paste/validate fallback for machines without a usable camera.
struct QRScanView: View {
    @Environment(VerificationModel.self) private var verificationModel
    @ThemedPalette private var palette
    var isActive: Bool = true
    var onSuccess: (() -> Void)? = nil  // Called when verification succeeds
    @State private var input = ""
    @State private var result: String = ""
    @State private var lastValid: String = ""

    @State private var cameraUnavailable = false

    private enum Strings {
        static let pastePrompt = String(localized: "verification.scan.paste_prompt")
        static let validate = String(localized: "verification.scan.validate")
        static let cameraUnavailable = String(
            localized: "verification.scan.camera_unavailable",
            defaultValue: "Camera unavailable — paste a QR below.",
            comment: "Shown over the scanner preview when no camera is available or permission was denied"
        )
        static func requested(_ nickname: String) -> String {
            String(
                format: String(localized: "verification.scan.status.requested", comment: "Status text when verification is requested for a nickname"),
                locale: .current,
                nickname
            )
        }
        static let notFound = String(localized: "verification.scan.status.no_peer", comment: "Status when no matching peer is found for a verification request")
        static let invalid = String(localized: "verification.scan.status.invalid", comment: "Status when a scanned QR payload is invalid")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                CameraScannerView(isActive: isActive, onUnavailable: { cameraUnavailable = true }) { code in
                    handleScannedCode(code, announceResult: false)
                }
                if cameraUnavailable {
                    Text(Strings.cameraUnavailable)
                        .bitchatFont(size: 13, weight: .medium)
                        .foregroundColor(palette.secondary)
                        .multilineTextAlignment(.center)
                        .padding(16)
                }
            }
            // Centered square rather than a full-width strip on wide sheets
            // (iPhone Duo inner display); idealWidth prevents macOS sheet collapse.
            .aspectRatio(1, contentMode: .fit)
            .frame(idealWidth: 280, maxWidth: 320, maxHeight: 320)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            #if os(macOS)
            Text(Strings.pastePrompt)
                .bitchatFont(size: 14, weight: .medium)
            TextEditor(text: $input)
                .frame(height: 100)
                .border(palette.secondary.opacity(0.4))
            Button(Strings.validate) {
                handleScannedCode(input, announceResult: true)
            }
            .buttonStyle(.bordered)
            if !result.isEmpty {
                Text(result)
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
            }
            #endif
            Spacer()
        }
        .padding()
    }

    private func handleScannedCode(_ code: String, announceResult: Bool) {
        guard code != lastValid else {
            if announceResult {
                result = Strings.requested("")
            }
            return
        }

        switch verificationModel.verifyScannedPayload(code) {
        case .requested(let nickname):
            lastValid = code
            if announceResult {
                result = Strings.requested(nickname)
            }
            onSuccess?()
        case .notFound:
            if announceResult {
                result = Strings.notFound
            }
        case .invalid:
            if announceResult {
                result = Strings.invalid
            }
        }
    }
}

#if os(iOS)
struct CameraScannerView: UIViewRepresentable {
    typealias UIViewType = PreviewView
    var isActive: Bool
    var onUnavailable: (() -> Void)? = nil
    var onCode: (String) -> Void

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        let coordinator = context.coordinator
        view.onMoveToWindow = { [weak coordinator] in
            coordinator?.refreshPreviewRotation()
        }
        coordinator.setup(
            previewLayer: view.videoPreviewLayer,
            onCode: onCode,
            onUnavailable: onUnavailable
        )
        coordinator.setActive(isActive)
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        context.coordinator.setActive(isActive)
        context.coordinator.refreshPreviewRotation()
    }

    static func dismantleUIView(_ uiView: PreviewView, coordinator: CameraScannerCoordinator) {
        uiView.onMoveToWindow = nil
        coordinator.teardown()
    }

    func makeCoordinator() -> CameraScannerCoordinator { CameraScannerCoordinator() }

    final class PreviewView: UIView {
        override static var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer {
            guard let previewLayer = layer as? AVCaptureVideoPreviewLayer else {
                preconditionFailure("PreviewView.layerClass must be AVCaptureVideoPreviewLayer")
            }
            return previewLayer
        }
        var onMoveToWindow: (() -> Void)?
        override init(frame: CGRect) {
            super.init(frame: frame)
            videoPreviewLayer.videoGravity = .resizeAspectFill
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                onMoveToWindow?()
            }
        }
    }
}
#elseif os(macOS)
struct CameraScannerView: NSViewRepresentable {
    typealias NSViewType = PreviewView
    var isActive: Bool
    var onUnavailable: (() -> Void)? = nil
    var onCode: (String) -> Void

    func makeNSView(context: Context) -> PreviewView {
        let view = PreviewView()
        context.coordinator.setup(
            previewLayer: view.videoPreviewLayer,
            onCode: onCode,
            onUnavailable: onUnavailable
        )
        context.coordinator.setActive(isActive)
        return view
    }

    func updateNSView(_ nsView: PreviewView, context: Context) {
        context.coordinator.setActive(isActive)
    }

    static func dismantleNSView(_ nsView: PreviewView, coordinator: CameraScannerCoordinator) {
        coordinator.teardown()
    }

    func makeCoordinator() -> CameraScannerCoordinator { CameraScannerCoordinator() }

    final class PreviewView: NSView {
        let videoPreviewLayer = AVCaptureVideoPreviewLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            videoPreviewLayer.videoGravity = .resizeAspectFill
            layer = CALayer()
            layer?.addSublayer(videoPreviewLayer)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layout() {
            super.layout()
            videoPreviewLayer.frame = bounds
        }
    }
}
#endif

@MainActor
final class CameraScannerCoordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    #if os(iOS)
    private struct UncheckedCaptureDevice: @unchecked Sendable {
        let device: AVCaptureDevice
    }
    #endif

    private enum SessionConfigurationResult {
        case failed
        case alreadyConfigured
        #if os(iOS)
        case configured(AVCaptureDevice)
        #else
        case configured
        #endif
    }

    /// Owns `AVCaptureSession` and all capture-session lifecycle flags
    /// exclusively on `sessionQueue`, keeping capture state cleanly separated
    /// from `@MainActor` UI state.
    private final class SessionController: @unchecked Sendable {
        let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "chat.bitchat.camera.session", qos: .userInitiated)
        private var isRunning = false
        private var permissionGranted = false
        private var desiredActive = false
        private var isDismissed = false
        private var didConfigureSession = false

        func handleAuthorization(granted: Bool, coordinator: CameraScannerCoordinator) {
            sessionQueue.async { [weak coordinator] in
                guard !self.isDismissed, let coordinator else { return }
                self.permissionGranted = granted
                guard granted else {
                    Task { @MainActor [weak coordinator] in
                        coordinator?.reportUnavailable()
                    }
                    return
                }
                switch self.configureSessionOnQueue(delegate: coordinator) {
                case .failed:
                    Task { @MainActor [weak coordinator] in
                        coordinator?.reportUnavailable()
                    }
                    return
                case .alreadyConfigured:
                    self.syncRunningStateOnQueue()
                #if os(iOS)
                case .configured(let device):
                    self.syncRunningStateOnQueue()
                    let boxedDevice = UncheckedCaptureDevice(device: device)
                    DispatchQueue.main.async { [weak coordinator] in
                        MainActor.assumeIsolated {
                            coordinator?.setupRotationCoordinator(for: boxedDevice.device)
                        }
                    }
                #else
                case .configured:
                    self.syncRunningStateOnQueue()
                #endif
                }
            }
        }

        func recordAuthorizationDenied() {
            sessionQueue.async {
                self.permissionGranted = false
            }
        }

        func setActive(_ active: Bool) {
            sessionQueue.async {
                guard !self.isDismissed else { return }
                self.desiredActive = active
                self.syncRunningStateOnQueue()
            }
        }

        func teardown() {
            sessionQueue.async {
                self.isDismissed = true
                self.desiredActive = false
                self.syncRunningStateOnQueue()
                if self.session.isRunning {
                    self.session.stopRunning()
                }
            }
        }

        private func configureSessionOnQueue(
            delegate: AVCaptureMetadataOutputObjectsDelegate
        ) -> SessionConfigurationResult {
            dispatchPrecondition(condition: .onQueue(sessionQueue))
            guard !didConfigureSession else { return .alreadyConfigured }
            session.beginConfiguration()
            session.sessionPreset = .high
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                session.commitConfiguration()
                return .failed
            }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                return .failed
            }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(delegate, queue: DispatchQueue.main)
            if output.availableMetadataObjectTypes.contains(.qr) {
                output.metadataObjectTypes = [.qr]
            }
            session.commitConfiguration()
            didConfigureSession = true
            #if os(iOS)
            return .configured(device)
            #else
            return .configured
            #endif
        }

        private func syncRunningStateOnQueue() {
            dispatchPrecondition(condition: .onQueue(sessionQueue))
            let shouldRun = !isDismissed && desiredActive && permissionGranted && didConfigureSession
            if shouldRun && !isRunning {
                isRunning = true
                if !session.isRunning {
                    session.startRunning()
                }
            } else if !shouldRun && isRunning {
                isRunning = false
                if session.isRunning {
                    session.stopRunning()
                }
            }
        }
    }

    private var onCode: ((String) -> Void)?
    private var onUnavailable: (() -> Void)?
    private let sessionController = SessionController()
    #if os(iOS)
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private nonisolated(unsafe) var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private nonisolated(unsafe) var rotationObservation: NSKeyValueObservation?
    #endif

    deinit {
        #if os(iOS)
        let observation = rotationObservation
        let coordinator = rotationCoordinator
        rotationObservation = nil
        rotationCoordinator = nil
        if observation != nil || coordinator != nil {
            MainThreadDeinit.perform(with: (observation, coordinator)) { pair in
                pair.0?.invalidate()
                _ = pair.1
            }
        }
        #endif
        sessionController.teardown()
    }

    func setup(
        previewLayer: AVCaptureVideoPreviewLayer,
        onCode: @escaping (String) -> Void,
        onUnavailable: (() -> Void)? = nil
    ) {
        self.onCode = onCode
        self.onUnavailable = onUnavailable
        #if os(iOS)
        self.previewLayer = previewLayer
        #endif
        previewLayer.session = sessionController.session

        // Check authorization before creating AVCaptureDeviceInput so tests and
        // cold launches do not trigger a TCC prompt just by constructing input.
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            sessionController.handleAuthorization(granted: true, coordinator: self)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.sessionController.handleAuthorization(granted: granted, coordinator: self)
                }
            }
        default:
            sessionController.recordAuthorizationDenied()
            reportUnavailable()
        }
    }

    #if os(iOS)
    private func setupRotationCoordinator(for device: AVCaptureDevice) {
        guard let previewLayer else { return }
        stopRotationUpdates()
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator
        applyPreviewRotation(coordinator.videoRotationAngleForHorizonLevelPreview)
        rotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.new]
        ) { [weak self] _, change in
            guard let angle = change.newValue else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.applyPreviewRotation(angle)
                }
            }
        }
    }

    func refreshPreviewRotation() {
        guard let coordinator = rotationCoordinator else { return }
        applyPreviewRotation(coordinator.videoRotationAngleForHorizonLevelPreview)
    }

    func stopRotationUpdates() {
        rotationObservation?.invalidate()
        rotationObservation = nil
        rotationCoordinator = nil
    }

    private func applyPreviewRotation(_ angle: CGFloat) {
        guard let connection = previewLayer?.connection,
              connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }
    #endif

    private func reportUnavailable() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.onUnavailable?()
            }
        }
    }

    func setActive(_ active: Bool) {
        sessionController.setActive(active)
    }

    func teardown() {
        onCode = nil
        onUnavailable = nil
        #if os(iOS)
        stopRotationUpdates()
        previewLayer = nil
        #endif
        sessionController.teardown()
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        let codes = metadataObjects.compactMap { obj -> String? in
            guard let m = obj as? AVMetadataMachineReadableCodeObject,
                  m.type == .qr else { return nil }
            return m.stringValue
        }
        guard !codes.isEmpty else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                for code in codes {
                    self.onCode?(code)
                }
            }
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                for code in codes {
                    self.onCode?(code)
                }
            }
        }
    }
}

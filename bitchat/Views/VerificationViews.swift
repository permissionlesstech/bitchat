import BitFoundation
import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
@preconcurrency import AVFoundation
import os
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Placeholder view to display the user's verification QR payload as text.
struct MyQRView: View {
    let qrString: String
    @Environment(\.colorScheme) var colorScheme
    @ThemedPalette private var palette
    // Palette-tinted so the box follows the theme (green under matrix)
    // instead of a fixed gray band over the glass gradient.
    private var boxColor: Color { palette.secondary.opacity(0.1) }

    private enum Strings {
        static let title = String(localized: "verification.my_qr.title")
        static let accessibilityLabel = String(localized: "verification.my_qr.accessibility_label", comment: "Accessibility label describing the verification QR code")
    }

    var body: some View {
        VStack(spacing: 12) {
            Text(Strings.title)
                .bitchatFont(size: 16, weight: .bold)

            VStack(spacing: 10) {
                QRCodeImage(data: qrString, size: 240)
                    .accessibilityLabel(Strings.accessibilityLabel)

                // Non-scrolling, fully visible URL (wraps across lines)
                Text(qrString)
                    .bitchatFont(size: 11)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .background(boxColor)
                    .cornerRadius(8)
            }
            .padding()
            .frame(maxWidth: .infinity)
            .background(boxColor)
            .cornerRadius(8)
        }
        .padding()
    }
}

/// Shares a single CoreImage `CIContext` and caches rendered QR `CGImage`s by
/// payload + scale so SwiftUI re-renders (e.g. copy-banner toggles) never rebuild
/// CoreImage pipelines on the main thread.
enum QRCodeImageCache {
    private struct CacheKey: Hashable, Sendable {
        let data: String
        let scale: Int

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.data == rhs.data && lhs.scale == rhs.scale
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(data)
            hasher.combine(scale)
        }
    }

    private struct CachedEntry: @unchecked Sendable {
        let image: CGImage
    }

    private struct CacheState: Sendable {
        var entries: [CacheKey: CachedEntry] = [:]
        var order: [CacheKey] = []
    }

    /// `CIContext` is thread-safe and intended to be reused across renders.
    private final class SharedCIContext: @unchecked Sendable {
        let value = CIContext(options: nil)
    }

    private static let maxEntries = 16
    private static let sharedContext = SharedCIContext()
    private static let cache = OSAllocatedUnfairLock(initialState: CacheState())

    static func image(for data: String, size: CGFloat) -> CGImage? {
        let scale = max(1, Int(size / 32))
        let key = CacheKey(data: data, scale: scale)

        if let cached = cache.withLock({ $0.entries[key]?.image }) {
            return cached
        }

        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(data.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let transformed = outputImage.transformed(
            by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))
        )
        guard let cgImage = sharedContext.value.createCGImage(transformed, from: transformed.extent)
            ?? outputImage.cgImage else {
            return nil
        }

        cache.withLock { state in
            if state.entries[key] == nil {
                if state.order.count >= maxEntries, let evicted = state.order.first {
                    state.order.removeFirst()
                    state.entries.removeValue(forKey: evicted)
                }
                state.order.append(key)
            }
            state.entries[key] = CachedEntry(image: cgImage)
        }
        return cgImage
    }

    static func clearCache() {
        cache.withLock { state in
            state.entries.removeAll()
            state.order.removeAll()
        }
    }
}

// Render a QR code image for a given string using CoreImage
struct QRCodeImage: View {
    let data: String
    let size: CGFloat
    @ThemedPalette private var palette

    private enum Strings {
        static let unavailable = String(localized: "verification.my_qr.unavailable")
    }

    var body: some View {
        Group {
            if let image = QRCodeImageCache.image(for: data, size: size) {
                Image(decorative: image, scale: 1.0)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: size, height: size)
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(palette.secondary.opacity(0.5), lineWidth: 1)
                    .frame(width: size, height: size)
                    .overlay(
                        Text(Strings.unavailable)
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                    )
            }
        }
    }
}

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

// Combined sheet: shows my QR by default with a button to scan instead
struct VerificationSheetView: View {
    @Environment(VerificationModel.self) private var verificationModel
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.contentFlexLayout) private var flexLayout
    @Binding var isPresented: Bool
    @State private var showingScanner = false
    @ThemedPalette private var palette

    private var uwbService: UWBRangingService { viewServices.triBandRadioCoordinator.uwbService }

    private var accentColor: Color { palette.accent }
    private var boxColor: Color { palette.secondary.opacity(0.1) }

    var body: some View {
        Group {
            if let flex = flexLayout {
                // Flex / Tabletop posture: QR or camera faces outward on the
                // upper half above the crease; verification controls sit flat
                // on the lower half.
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        sheetHeader
                        ScrollView {
                            qrOrScannerContent
                                .padding(16)
                                .frame(maxWidth: .infinity)
                        }
                        .scrollDismissesKeyboard(.interactively)
                    }
                    .frame(height: flex.topHeight)

                    ContentRowGap(height: flex.gapHeight)

                    VStack {
                        Spacer(minLength: 8)
                        verificationControls
                        Spacer(minLength: 8)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: flex.bottomHeight)
                }
            } else {
                VStack(spacing: 0) {
                    sheetHeader

                    ScrollView {
                        VStack(spacing: 16) {
                            qrOrScannerContent
                            verificationControls
                        }
                        .padding(16)
                        .frame(maxWidth: 460)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 500)
        #endif
        .themedSheetBackground()
        .onDisappear {
            showingScanner = false
            uwbService.cancelProximityVerification()
        }
    }

    private var sheetHeader: some View {
        ThemedSheetHeader(
            title: String(localized: "verification.sheet.title", defaultValue: "Verify Identity", comment: "Title for the verification QR sheet"),
            onClose: {
                showingScanner = false
                isPresented = false
            }
        )
    }

    @ViewBuilder
    private var qrOrScannerContent: some View {
        if showingScanner {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "verification.scan.prompt_friend"))
                    .bitchatFont(size: 16, weight: .bold)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .foregroundColor(accentColor)
                QRScanView(isActive: showingScanner, onSuccess: {
                    showingScanner = false
                })
                    .environment(verificationModel)
                    .frame(minHeight: 280)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding()
            .frame(maxWidth: .infinity)
            .background(boxColor)
            .cornerRadius(8)
        } else {
            MyQRView(qrString: verificationModel.myQRString())
        }
    }

    private var verificationControls: some View {
        VStack(spacing: 10) {
            if showingScanner {
                Button(action: { showingScanner = false }) {
                    Label(
                        String(
                            localized: "verification.action.show_my_qr",
                            defaultValue: "Show my QR",
                            comment: "Button label to display the user's own verification QR code"
                        ),
                        systemImage: "qrcode"
                    )
                        .bitchatFont(size: 13)
                }
                .buttonStyle(.bordered)
            } else {
                Button(action: { showingScanner = true }) {
                    Label(
                        String(
                            localized: "verification.action.scan_qr",
                            defaultValue: "Scan someone else's QR",
                            comment: "Button label to open the QR scanner to verify another person"
                        ),
                        systemImage: "camera.viewfinder"
                    )
                        .bitchatFont(size: 13, weight: .medium)
                }
                .buttonStyle(.bordered)
                .tint(.gray)
            }

            // Band 1: Speed-of-light UWB "Point to Verify" when a peer is
            // selected, unverified, and UWB hardware is active — or when an
            // inbound UWB proximity session is already active while the sheet
            // was opened from #mesh or Chats (`selectedPeerID == nil`).
            if let uwbPeerID = Self.resolvedUWBVerificationPeerID(
                selectedPeerID: verificationModel.selectedPeerID,
                verificationState: uwbService.verificationState,
                isHardwareActive: uwbService.shouldAdvertiseCapability,
                isPeerVerified: { verificationModel.isVerified(peerID: $0) }
            ) {
                uwbProximityVerificationCard(for: uwbPeerID)
            }

            // Optional: Remove verification for selected peer (if verified)
            if let peerID = verificationModel.selectedPeerID,
               verificationModel.isVerified(peerID: peerID) {
                Button(action: { verificationModel.unverifyFingerprint(for: peerID) }) {
                    Label(
                        String(
                            localized: "fingerprint.action.remove_verification",
                            defaultValue: "Remove verification",
                            comment: "Button to remove verification"
                        ),
                        systemImage: "minus.circle"
                    )
                        .bitchatFont(size: 12)
                }
                .buttonStyle(.bordered)
                .tint(.gray)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func uwbProximityVerificationCard(for peerID: PeerID) -> some View {
        let targetPeer = peerID.toShort()
        let activeState: UWBProximityVerificationState = {
            switch uwbService.verificationState {
            case .awaitingToken(let activePeer),
                 .ranging(let activePeer, _, _, _),
                 .readyToConfirm(let activePeer, _, _, _):
                return activePeer == targetPeer ? uwbService.verificationState : .idle
            case .idle, .failed:
                return uwbService.verificationState
            }
        }()

        VStack(spacing: 8) {
            switch activeState {
            case .idle, .failed:
                Button {
                    _ = uwbService.startProximityVerification(with: peerID)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "dot.radiowaves.right")
                        Text(String(
                            localized: "verification.uwb.action.point_to_verify",
                            defaultValue: "Point to Verify (UWB)",
                            comment: "Button to start Ultra Wideband physical proximity verification"
                        ))
                    }
                    .bitchatFont(size: 13, weight: .semibold)
                }
                .buttonStyle(.bordered)
                .tint(.cyan)

                if case .failed(let reason) = activeState {
                    Text(verbatim: reason)
                        .bitchatFont(size: 11)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                }

            case .awaitingToken:
                HStack(spacing: 8) {
                    ProgressView()
                    Text(String(
                        localized: "verification.uwb.status.exchanging_token",
                        defaultValue: "Exchanging encrypted UWB token…",
                        comment: "Status shown while exchanging Noise-encrypted UWB discovery tokens"
                    ))
                        .bitchatFont(size: 12)
                        .foregroundColor(palette.secondary)
                }
                Button {
                    uwbService.cancelProximityVerification()
                } label: {
                    Text(String(
                        localized: "verification.uwb.action.cancel",
                        defaultValue: "Cancel UWB",
                        comment: "Button to cancel an in-progress UWB proximity verification"
                    ))
                        .bitchatFont(size: 11)
                }
                .buttonStyle(.plain)
                .foregroundColor(palette.secondary)

            case let .ranging(_, distanceMeters, closeCount, required):
                VStack(spacing: 4) {
                    let distLabel: String = distanceMeters.map { d in
                        d < 1.0 ? "\(max(1, Int((d * 100.0).rounded()))) cm" : String(format: "%.2f m", locale: .current, d)
                    } ?? String(
                        localized: "verification.uwb.status.locating",
                        defaultValue: "Locating…",
                        comment: "Placeholder distance label while UWB ranging is acquiring a fix"
                    )
                    Text(verbatim: String(
                        format: String(
                            localized: "verification.uwb.status.hold_within",
                            defaultValue: "Hold phones within 35 cm · %@",
                            comment: "Instruction during UWB proximity verification with live distance placeholder"
                        ),
                        locale: .current,
                        distLabel
                    ))
                        .bitchatFont(size: 12, weight: .semibold)
                        .foregroundColor(.cyan)
                    Text(verbatim: String(
                        format: String(
                            localized: "verification.uwb.status.tof_lock",
                            defaultValue: "Time-of-flight lock: %1$lld/%2$lld",
                            comment: "Progress indicator for consecutive close UWB readings: 1=current count, 2=required count"
                        ),
                        locale: .current,
                        closeCount,
                        required
                    ))
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                }
                Button {
                    uwbService.cancelProximityVerification()
                } label: {
                    Text(String(
                        localized: "verification.uwb.action.cancel",
                        defaultValue: "Cancel UWB",
                        comment: "Button to cancel an in-progress UWB proximity verification"
                    ))
                        .bitchatFont(size: 11)
                }
                .buttonStyle(.plain)
                .foregroundColor(palette.secondary)

            case let .readyToConfirm(_, fingerprint, distanceMeters, sasCode):
                let cm = max(1, Int((distanceMeters * 100.0).rounded()))
                VStack(spacing: 6) {
                    Text(verbatim: String(
                        format: String(
                            localized: "verification.uwb.status.proximity_proven",
                            defaultValue: "Physical Proximity Proven (%lld cm)",
                            comment: "Header shown after UWB verifies physical proximity at the given distance in centimeters"
                        ),
                        locale: .current,
                        cm
                    ))
                        .bitchatFont(size: 12, weight: .bold)
                        .foregroundColor(.green)
                    Text(String(
                        localized: "verification.uwb.status.confirm_both_screens",
                        defaultValue: "Confirm both screens show:",
                        comment: "Prompt asking users to compare the 6-digit SAS code on both phones"
                    ))
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                    Text(verbatim: sasCode)
                        .font(.bitchatSystem(size: 26, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.14))
                        .cornerRadius(8)
                    Text(verbatim: String(
                        format: String(
                            localized: "verification.uwb.status.key_prefix",
                            defaultValue: "Key: %@…",
                            comment: "Label showing the peer's truncated cryptographic fingerprint prefix"
                        ),
                        locale: .current,
                        String(fingerprint.prefix(16))
                    ))
                        .bitchatFont(size: 10)
                        .foregroundColor(palette.secondary)
                    HStack(spacing: 10) {
                        Button {
                            uwbService.cancelProximityVerification()
                        } label: {
                            Text(String(
                                localized: "verification.uwb.action.mismatch",
                                defaultValue: "Mismatch",
                                comment: "Button to reject UWB proximity verification when SAS codes do not match"
                            ))
                                .bitchatFont(size: 12)
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        Button {
                            if viewServices.triBandRadioCoordinator.confirmUWBProximityVerification(confirmedSASCode: sasCode) {
                                isPresented = false
                            }
                        } label: {
                            Text(String(
                                localized: "verification.uwb.action.codes_match",
                                defaultValue: "Codes Match · Verify",
                                comment: "Button to confirm matching SAS codes and mark the peer verified"
                            ))
                                .bitchatFont(size: 13, weight: .semibold)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(boxColor)
        .cornerRadius(8)
        .onAppear {
            uwbService.setProximityVerifySheetPeer(peerID)
        }
        .onDisappear {
            uwbService.clearProximityVerifySheetPeer(peerID)
        }
    }

    static func resolvedUWBVerificationPeerID(
        selectedPeerID: PeerID?,
        verificationState: UWBProximityVerificationState,
        isHardwareActive: Bool,
        isPeerVerified: (PeerID) -> Bool
    ) -> PeerID? {
        guard isHardwareActive else { return nil }
        if let selectedPeerID {
            return isPeerVerified(selectedPeerID) ? nil : selectedPeerID
        }
        switch verificationState {
        case .awaitingToken(let activePeer),
             .ranging(let activePeer, _, _, _),
             .readyToConfirm(let activePeer, _, _, _):
            return isPeerVerified(activePeer) ? nil : activePeer
        case .idle, .failed:
            return nil
        }
    }
}

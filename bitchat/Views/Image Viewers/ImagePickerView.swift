//
// ImagePickerView.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if os(iOS)

import BitLogger
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Camera or Photo Library
struct ImagePickerView: UIViewControllerRepresentable {
    let sourceType: UIImagePickerController.SourceType
    let completion: (UIImage?) -> Void

    @MainActor
    static func resolvedSourceType(
        for requested: UIImagePickerController.SourceType,
        isAvailable: @MainActor (UIImagePickerController.SourceType) -> Bool = UIImagePickerController.isSourceTypeAvailable
    ) -> UIImagePickerController.SourceType {
        if isAvailable(requested) {
            return requested
        }
        return .photoLibrary
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = Self.resolvedSourceType(for: sourceType)
        picker.delegate = context.coordinator
        picker.allowsEditing = false

        // Use standard full screen - iOS handles safe areas automatically
        picker.modalPresentationStyle = .fullScreen

        // Force dark mode to make safe area bars black instead of white
        picker.overrideUserInterfaceStyle = .dark

        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(completion: completion)
    }

    class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let completion: (UIImage?) -> Void

        init(completion: @escaping (UIImage?) -> Void) {
            self.completion = completion
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let image = info[.originalImage] as? UIImage
            completion(image)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            completion(nil)
        }
    }
}

/// Photo library picker that stays open until the picked photo is loaded.
///
/// The system picker reports a pick at once, but the photo itself can still
/// have to come from iCloud. Until then this view shows that it loads, and it
/// says so when the photo cannot be loaded.
struct PhotoLibraryPickerView: View {
    /// Gets the photo, or nil when the user cancelled.
    let completion: @MainActor (UIImage?) -> Void

    @Environment(AppChromeModel.self) private var appChromeModel: AppChromeModel?
    @ThemedPalette private var palette
    @State private var loader = PickedPhotoLoader()

    var body: some View {
        ZStack {
            if loader.phase == .picking {
                SystemPhotoPicker(onPick: load)
                    .ignoresSafeArea()
                    .transition(Self.fade)
            } else {
                status
                    .transition(Self.fade)
            }
        }
        .interactiveDismissDisabled(loader.phase == .loading)
        .onDisappear { loader.cancel() }
    }

    /// Starts late, so that a photo that is on the device loads without a
    /// flash of the status.
    private static let fade = AnyTransition.opacity.animation(.easeIn(duration: 0.2).delay(0.3))

    private var status: some View {
        VStack(spacing: 20) {
            if loader.phase == .loading {
                ProgressView()
                    .controlSize(.large)
            } else {
                Label(
                    String(localized: "media.image.accessibility.unavailable"),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .bitchatFont(size: 15, weight: .semibold)
                .foregroundColor(palette.alertRed)

                Button(String(localized: "content.accessibility.choose_photo")) {
                    loader.pickAgain()
                }
                .bitchatFont(size: 15, weight: .semibold)
                .foregroundColor(palette.accent)
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                loader.cancel()
                completion(nil)
            }
            .bitchatFont(size: 15)
            .foregroundColor(palette.secondary)
        }
        .buttonStyle(.plain)
        .padding(28)
        .frame(minWidth: 240)
        .background(palette.background, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        // The system gives the photo picker the whole window, and the picker
        // draws its own card in it. So the status needs a card too.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func load(_ provider: NSItemProvider?) {
        guard let provider else {
            completion(nil)
            return
        }
        let chrome = appChromeModel
        loader.load(from: provider, panicToken: { chrome?.panicResetToken }, onLoaded: completion)
    }
}

/// Loads the picked photo. After `cancel()` or a newer `load`, the result of
/// an older load is dropped.
@Observable
@MainActor
final class PickedPhotoLoader {
    enum Phase {
        case picking
        case loading
        case failed
    }

    private(set) var phase = Phase.picking
    @ObservationIgnored private var generation: UInt = 0
    @ObservationIgnored private var progress: Progress?

    /// `panicToken` changes on a panic wipe. The sheet stays on screen for a
    /// moment after a wipe, and a photo that loads in that time must not go out.
    func load(
        from provider: NSItemProvider,
        panicToken: @escaping @MainActor () -> UInt?,
        onLoaded: @escaping @MainActor (UIImage) -> Void
    ) {
        cancel()
        phase = .loading
        let current = generation
        let tokenAtPick = panicToken()
        progress = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, error in
            let image = data.flatMap(UIImage.init(data:))
            let reason = error?.localizedDescription ?? "not an image"
            Task { @MainActor [weak self] in
                guard let self, self.generation == current, panicToken() == tokenAtPick else { return }
                self.progress = nil
                if let image {
                    onLoaded(image)
                } else {
                    SecureLogger.warning("Picked photo did not load: \(reason)", category: .media)
                    self.phase = .failed
                }
            }
        }
    }

    /// Stops the load. The phase stays, so that the picker does not come back
    /// while the sheet closes.
    func cancel() {
        generation &+= 1
        progress?.cancel()
        progress = nil
    }

    func pickAgain() {
        cancel()
        phase = .picking
    }
}

/// Out-of-process system picker (`PHPickerViewController`). Reports the picked
/// item, or nil when the user cancelled.
private struct SystemPhotoPicker: UIViewControllerRepresentable {
    let onPick: @MainActor (NSItemProvider?) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .compatible

        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    @MainActor
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onPick: @MainActor (NSItemProvider?) -> Void

        init(onPick: @escaping @MainActor (NSItemProvider?) -> Void) {
            self.onPick = onPick
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            onPick(results.first?.itemProvider)
        }
    }
}

#Preview {
    @Previewable @State var isPresented = true
    @Previewable @State var selectedImage: UIImage?
    VStack {
        if let selectedImage {
            Image(uiImage: selectedImage)
                .resizable()
                .scaledToFit()
        } else {
            Text(verbatim: "no image selected")
        }
        Button("Show") { isPresented = true }
    }
    .sheet(isPresented: $isPresented) {
        ImagePickerView(sourceType: .photoLibrary) { image in
            selectedImage = image
            isPresented = false
        }
    }
}

#endif

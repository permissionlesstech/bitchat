//
// ImagePickerView.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if os(iOS)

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

/// Modern out-of-process photo library picker (`PHPickerViewController`),
/// adapting cleanly to native sheet presentation on both iPhone and iPad.
struct PhotoLibraryPickerView: UIViewControllerRepresentable {
    let completion: @MainActor (UIImage?) -> Void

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
        Coordinator(completion: completion)
    }

    @MainActor
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let completion: @MainActor (UIImage?) -> Void
        private var didFinish = false

        init(completion: @escaping @MainActor (UIImage?) -> Void) {
            self.completion = completion
        }

        private func finish(with image: UIImage?) {
            guard !didFinish else { return }
            didFinish = true
            completion(image)
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider,
                  provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else {
                finish(with: nil)
                return
            }

            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, _ in
                Task { @MainActor [weak self] in
                    let image = data.flatMap(UIImage.init(data:))
                    self?.finish(with: image)
                }
            }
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

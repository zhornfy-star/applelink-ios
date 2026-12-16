import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct NativePhotoPicker: UIViewControllerRepresentable {
    var onFinished: ([StagedTransferFile]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.selectionLimit = 0
        config.filter = nil
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let parent: NativePhotoPicker

        init(parent: NativePhotoPicker) {
            self.parent = parent
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.dismiss()
            guard !results.isEmpty else { return }

            let group = DispatchGroup()
            let lock = NSLock()
            var staged: [StagedTransferFile] = []

            for (index, item) in results.enumerated() {
                let provider = item.itemProvider
                let preferredType: String? = {
                    if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                        return UTType.movie.identifier
                    }
                    if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                        return UTType.image.identifier
                    }
                    return provider.registeredTypeIdentifiers.first
                }()

                guard let typeId = preferredType else { continue }
                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                    defer { group.leave() }
                    guard let url = url else { return }
                    let suggestedName = provider.suggestedName.flatMap { name -> String? in
                        let ext = url.pathExtension
                        if ext.isEmpty || name.lowercased().hasSuffix(".\(ext.lowercased())") {
                            return name
                        }
                        return "\(name).\(ext)"
                    } ?? (url.lastPathComponent.isEmpty ? "media_\(index + 1).\(url.pathExtension)" : url.lastPathComponent)
                    let mime = UTType(typeId)?.preferredMIMEType
                        ?? UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                    if let file = LocalSendClientV2.shared.stageCopiedFile(
                        sourceURL: url,
                        preferredName: suggestedName,
                        preferredMime: mime
                    ) {
                        lock.lock()
                        staged.append(file)
                        lock.unlock()
                    }
                }
            }

            group.notify(queue: .main) {
                self.parent.onFinished(staged)
            }
        }
    }
}

struct NativeDocumentPicker: UIViewControllerRepresentable {
    var allowedContentTypes: [UTType] = [.item, .data, .content]
    var onFinished: ([StagedTransferFile]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: allowedContentTypes, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: NativeDocumentPicker

        init(parent: NativeDocumentPicker) {
            self.parent = parent
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.dismiss()
            guard !urls.isEmpty else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                var staged: [StagedTransferFile] = []
                for url in urls {
                    if let item = LocalSendClientV2.shared.stageCopiedFile(sourceURL: url) {
                        staged.append(item)
                    }
                }
                DispatchQueue.main.async {
                    self.parent.onFinished(staged)
                }
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.dismiss()
        }
    }
}

struct NativeShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

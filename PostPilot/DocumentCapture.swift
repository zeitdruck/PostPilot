import SwiftUI
import UIKit
import VisionKit

enum CaptureKind: String, Identifiable {
    case scan
    case photo
    var id: String { rawValue }
}

struct DocumentCapture: UIViewControllerRepresentable {
    let kind: CaptureKind
    let onImages: ([UIImage]) -> Void
    let onCancel: () -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onImages: onImages, onCancel: onCancel, onError: onError)
    }

    func makeUIViewController(context: Context) -> UIViewController {
        if kind == .scan && VNDocumentCameraViewController.isSupported {
            let scanner = VNDocumentCameraViewController()
            scanner.delegate = context.coordinator
            return scanner
        }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            DispatchQueue.main.async { onError("Die Kamera ist auf diesem Gerät nicht verfügbar.") }
            return UIViewController()
        }
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onImages: ([UIImage]) -> Void
        let onCancel: () -> Void
        let onError: (String) -> Void

        init(onImages: @escaping ([UIImage]) -> Void, onCancel: @escaping () -> Void, onError: @escaping (String) -> Void) {
            self.onImages = onImages
            self.onCancel = onCancel
            self.onError = onError
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            let images = (0..<scan.pageCount).map { scan.imageOfPage(at: $0) }
            controller.dismiss(animated: true) { self.onImages(images) }
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            controller.dismiss(animated: true, completion: onCancel)
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            controller.dismiss(animated: true) { self.onError("Der Scan ist fehlgeschlagen: \(error.localizedDescription)") }
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard let image = info[.originalImage] as? UIImage else {
                picker.dismiss(animated: true) { self.onError("Das Foto konnte nicht übernommen werden.") }
                return
            }
            picker.dismiss(animated: true) { self.onImages([image]) }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true, completion: onCancel)
        }
    }
}

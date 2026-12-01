#if os(iOS)
import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The system camera, for one still photo, shown full screen from the composer's attach menu. It calls
/// `onFinish` with the photo, or with nil when cancelled; the caller closes it either way.
struct CameraPicker: UIViewControllerRepresentable {
    /// Whether UIKit offers a camera picker and there is a video capture device behind it; the menu leaves Take Photo
    /// out when not.
    static let isAvailable = UIImagePickerController.isSourceTypeAvailable(.camera)
        && AVCaptureDevice.default(for: .video) != nil

    let onFinish: (UIImage?) -> Void

    /// Whether the camera may be used, asking the first time. False once camera access has been turned
    /// off for Pingu (or a device profile forbids it).
    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }

    /// The photo as an attachment, sized and encoded as a picked one is. A camera picture is stored sideways with an
    /// orientation flag, so it is redrawn upright (and down to the loader's size) first, then JPEG-encoded once.
    static func attachment(from image: UIImage) async -> PendingAttachment? {
        await Task.detached(priority: .userInitiated) {
            guard let upright = image.upright(maxPixel: AttachmentLoader.maxPixel) else { return nil }
            return AttachmentLoader.photo(upright, name: "Photo")
        }.value
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {
        context.coordinator.onFinish = onFinish
    }

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var onFinish: (UIImage?) -> Void

        init(onFinish: @escaping (UIImage?) -> Void) {
            self.onFinish = onFinish
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onFinish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onFinish(nil)
        }
    }
}

extension UIImage {
    /// The picture drawn the right way up, at most `maxPixel` on its long side.
    func upright(maxPixel: Int) -> CGImage? {
        // `size` already has the orientation applied, so a portrait photo is taller than it is wide here.
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        guard pixels.width > 0, pixels.height > 0 else { return nil }
        let ratio = min(1, CGFloat(maxPixel) / max(pixels.width, pixels.height))
        let target = CGSize(width: (pixels.width * ratio).rounded(), height: (pixels.height * ratio).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }.cgImage
    }
}
#endif

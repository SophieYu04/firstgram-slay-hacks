import CoreGraphics
import CoreImage
import UIKit

enum PhotoTransformer {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    /// Center-crops an upright photo to the selected output ratio. No rotation is applied.
    static func crop(orientedImage image: CIImage, outputAspectRatio: CGFloat) -> CGImage? {
        let sourceCrop = PhotoFramingGeometry.centeredCropRect(
            imageSize: image.extent.size,
            outputAspectRatio: outputAspectRatio
        )
        let extent = image.extent
        let pixelCrop = CGRect(
            x: extent.minX + sourceCrop.minX * extent.width,
            y: extent.minY + (1 - sourceCrop.maxY) * extent.height,
            width: sourceCrop.width * extent.width,
            height: sourceCrop.height * extent.height
        ).integral.intersection(extent)
        guard !pixelCrop.isEmpty else { return nil }
        return context.createCGImage(image.cropped(to: pixelCrop), from: pixelCrop)
    }
}

/// The library resource is independent of the smaller social upload derivatives.
struct CapturedPhotoResource {
    let image: UIImage
    let data: Data

    static func make(from data: Data, outputAspectRatio: CGFloat) -> CapturedPhotoResource? {
        guard let source = CIImage(data: data) else { return nil }
        let orientation = (source.properties[kCGImagePropertyOrientation as String] as? NSNumber)?.int32Value ?? 1
        let oriented = source.oriented(forExifOrientation: orientation)
        // The preview fits the selected frame; crop only to the chosen ratio.
        let crop = PhotoFramingGeometry.centeredCropRect(
            imageSize: oriented.extent.size,
            outputAspectRatio: outputAspectRatio
        )
        let ratio = oriented.extent.width / oriented.extent.height
        if crop.equalTo(PhotoFramingGeometry.fullCropRect),
           abs(ratio - outputAspectRatio) < 0.000001,
           let image = UIImage(data: data) {
            // Preserve the camera's encoded pixels and metadata byte for byte.
            return CapturedPhotoResource(image: image, data: data)
        }
        guard let pixels = PhotoTransformer.crop(
            orientedImage: oriented,
            outputAspectRatio: outputAspectRatio
        ) else { return nil }
        let image = UIImage(cgImage: pixels)
        // PNG preserves every rendered pixel without another lossy encoding pass.
        guard let encoded = image.pngData() else { return nil }
        return CapturedPhotoResource(image: image, data: encoded)
    }
}

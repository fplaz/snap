import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ScreenshotExporter {
    static func compose(image: CGImage, selection: CGRect, logicalSize: CGSize,
                        annotations: [Annotation]) throws -> CGImage {
        let cropped = try crop(image: image, selection: selection, logicalSize: logicalSize)
        guard annotations.contains(where: { !$0.isEmpty }) else { return cropped }
        guard let pixels = SelectionGeometry.pixelRectangle(for: selection, logicalSize: logicalSize,
                                                            pixelSize: CGSize(width: image.width, height: image.height)),
              let context = CGContext(data: nil, width: cropped.width, height: cropped.height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CaptureError.encodingFailed
        }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
        let scaleX = CGFloat(image.width) / logicalSize.width
        let scaleY = CGFloat(image.height) / logicalSize.height
        context.translateBy(x: selection.minX * scaleX - pixels.minX,
                            y: selection.minY * scaleY - (CGFloat(image.height) - pixels.maxY))
        context.scaleBy(x: scaleX, y: scaleY)

        // Compute the tight union of blur rects per radius so CoreImage blurs only redacted areas.
        var blurUnionByRadius: [Double: CGRect] = [:]
        let selectionDisplayBounds = selection.intersection(CGRect(origin: .zero, size: logicalSize))
        for annotation in annotations where annotation.tool == .blur && !annotation.isEmpty {
            let displayRect = annotation.bounds.offsetBy(dx: selection.minX, dy: selection.minY)
                .intersection(selectionDisplayBounds)
            guard !displayRect.isNull, displayRect.width > 0, displayRect.height > 0 else { continue }
            let key = Double(annotation.style.blurRadius)
            blurUnionByRadius[key] = blurUnionByRadius[key]?.union(displayRect) ?? displayRect
        }
        var blurredByRadius: [Double: AnnotationRenderer.BlurredRegion] = [:]
        try AnnotationRenderer.draw(
            annotations,
            in: CGRect(origin: .zero, size: selection.size),
            context: context,
            blurredRegion: { radius, displayRect in
                let key = Double(radius)
                if let cached = blurredByRadius[key] { return cached }
                let target = blurUnionByRadius[key] ?? displayRect
                let result = try AnnotationRenderer.blurredRegion(image, logicalSize: logicalSize,
                                                                  region: target, radius: radius)
                blurredByRadius[key] = result
                return result
            },
            screenshotOrigin: CGPoint(x: -selection.minX, y: -selection.minY)
        )
        guard let result = context.makeImage() else { throw CaptureError.encodingFailed }
        return result
    }

    static func crop(image: CGImage, selection: CGRect, logicalSize: CGSize) throws -> CGImage {
        guard let pixels = SelectionGeometry.pixelRectangle(
            for: selection, logicalSize: logicalSize,
            pixelSize: CGSize(width: image.width, height: image.height)),
              let cropped = image.cropping(to: pixels) else { throw CaptureError.invalidSelection }
        return cropped
    }

    static func png(image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CaptureError.encodingFailed
        }
        // Single-filter Sub encoding is lossless and ~2-4x faster than ImageIO's adaptive multi-filter search.
        let options: [CFString: Any] = [
            kCGImagePropertyPNGDictionary: [
                kCGImagePropertyPNGCompressionFilter: IMAGEIO_PNG_FILTER_SUB
            ]
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CaptureError.encodingFailed }
        return data as Data
    }
}

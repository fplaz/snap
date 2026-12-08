import AppKit
import CoreImage
import CoreText

enum AnnotationRenderer {
    struct BlurredRegion {
        let image: CGImage
        let logicalRect: CGRect
    }

    private static let blurContext = CIContext(options: [.cacheIntermediates: false])

    // Use the full frozen display as source context so crop boundaries do not create blur seams,
    // while only rasterizing the requested display region.
    static func blurredRegion(_ image: CGImage, logicalSize: CGSize, region: CGRect, radius: CGFloat) throws -> BlurredRegion {
        guard logicalSize.width > 0, logicalSize.height > 0, image.width > 0, image.height > 0 else {
            throw CaptureError.encodingFailed
        }
        let source = CIImage(cgImage: image)
        let scaleX = CGFloat(image.width) / logicalSize.width
        let scaleY = CGFloat(image.height) / logicalSize.height
        let displayBounds = CGRect(origin: .zero, size: logicalSize)
        let clipped = region.standardized.intersection(displayBounds)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else {
            throw CaptureError.encodingFailed
        }
        let minX = floor(clipped.minX * scaleX)
        let minY = floor(clipped.minY * scaleY)
        let maxX = ceil(clipped.maxX * scaleX)
        let maxY = ceil(clipped.maxY * scaleY)
        let outputPixelRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            .intersection(source.extent)
        guard !outputPixelRect.isNull, outputPixelRect.width > 0, outputPixelRect.height > 0 else {
            throw CaptureError.encodingFailed
        }
        let pixelRadius = radius * scaleX
        let filtered = source.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: pixelRadius])
        guard let result = blurContext.createCGImage(filtered, from: outputPixelRect) else {
            throw CaptureError.encodingFailed
        }
        let outputLogicalRect = CGRect(
            x: outputPixelRect.minX / scaleX,
            y: outputPixelRect.minY / scaleY,
            width: outputPixelRect.width / scaleX,
            height: outputPixelRect.height / scaleY
        )
        return BlurredRegion(image: result, logicalRect: outputLogicalRect)
    }

    static func blurredScreenshot(_ image: CGImage, logicalSize: CGSize, radius: CGFloat) throws -> NSImage {
        let region = try blurredRegion(image, logicalSize: logicalSize,
                                       region: CGRect(origin: .zero, size: logicalSize), radius: radius)
        return NSImage(cgImage: region.image, size: logicalSize)
    }

    static func arrowhead(for annotation: Annotation) -> [CGPoint] {
        guard let start = annotation.points.first, let end = annotation.points.last else { return [] }
        let angle = atan2(end.y - start.y, end.x - start.x)
        let length = min(max(12, annotation.style.width * 3), hypot(end.x - start.x, end.y - start.y) * 0.6)
        return [CGPoint(x: end.x - length * cos(angle - .pi / 6), y: end.y - length * sin(angle - .pi / 6)),
                end, CGPoint(x: end.x - length * cos(angle + .pi / 6), y: end.y - length * sin(angle + .pi / 6))]
    }

    static func draw(_ annotations: [Annotation], in bounds: CGRect, context: CGContext,
                     blurredRegion: (CGFloat, CGRect) throws -> BlurredRegion? = { _, _ in nil },
                     screenshotOrigin: CGPoint = .zero) rethrows {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds)
        // Blur the screenshot first; marks stay legible and overlapping areas do not compound.
        for annotation in annotations where annotation.tool == .blur && !annotation.isEmpty {
            let rect = annotation.bounds
            let displayRect = rect.offsetBy(dx: -screenshotOrigin.x, dy: -screenshotOrigin.y)
            let blurred = try blurredRegion(annotation.style.blurRadius, displayRect)
            context.saveGState()
            context.clip(to: rect)
            if let blurred {
                let target = blurred.logicalRect.offsetBy(dx: screenshotOrigin.x, dy: screenshotOrigin.y)
                context.draw(blurred.image, in: target)
            } else {
                // Never expose the original area if preview filtering is unavailable.
                context.setFillColor(CGColor(gray: 0, alpha: 1))
                context.fill(rect)
            }
            context.restoreGState()
        }
        for annotation in annotations where annotation.tool != .blur {
            if annotation.tool == .text { drawText(annotation, in: context); continue }
            if annotation.tool == .numberStamp { drawNumberStamp(annotation, in: context); continue }
            context.saveGState()
            context.setLineWidth(annotation.style.width)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            let color = annotation.style.color.cgColor
            context.setStrokeColor(color)
            switch annotation.tool {
            case .rectangle:
                let rect = annotation.bounds
                if annotation.style.isFilled {
                    context.setFillColor(color)
                    context.fill(rect)
                } else {
                    context.stroke(rect)
                }
            case .ellipse:
                let rect = annotation.bounds
                if annotation.style.isFilled {
                    context.setFillColor(color)
                    context.fillEllipse(in: rect)
                } else {
                    context.strokeEllipse(in: rect)
                }
            default:
                if let first = annotation.points.first {
                    context.beginPath()
                    context.move(to: first)
                    for point in annotation.points.dropFirst() {
                        context.addLine(to: point)
                    }
                    if annotation.tool == .arrow {
                        let head = arrowhead(for: annotation)
                        if let headFirst = head.first {
                            context.move(to: headFirst)
                            for point in head.dropFirst() {
                                context.addLine(to: point)
                            }
                        }
                    }
                    context.strokePath()
                }
            }
            context.restoreGState()
        }
    }

    static func attributes(for style: AnnotationStyle) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        return [.font: NSFont.systemFont(ofSize: style.fontSize),
                .foregroundColor: style.color.nsColor, .paragraphStyle: paragraph]
    }

    private static func drawNumberStamp(_ annotation: Annotation, in context: CGContext) {
        guard !annotation.isEmpty else { return }
        let bounds = annotation.bounds
        context.saveGState()
        context.setFillColor(annotation.style.color.cgColor)
        context.fillEllipse(in: bounds)
        let text = String(annotation.number)
        var fontSize = annotation.style.stampDiameter * 0.625
        func makeLine(size: CGFloat) -> (CTLine, CGFloat, CGFloat, CGFloat) {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .bold),
                .foregroundColor: NSColor.white
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes) as CFAttributedString)
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            return (line, width, ascent, descent)
        }
        var (line, width, ascent, descent) = makeLine(size: fontSize)
        let availableWidth = annotation.style.stampDiameter * 0.75
        if width > availableWidth, width > 0 {
            fontSize *= availableWidth / width
            (line, width, ascent, descent) = makeLine(size: fontSize)
        }
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: bounds.midX - width / 2,
                                       y: bounds.midY - (ascent + descent) / 2 + descent)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    static func textHeight(_ text: String, width: CGFloat, style: AnnotationStyle) -> CGFloat {
        let storage = NSTextStorage(string: text, attributes: attributes(for: style))
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: 10000))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout); layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        return max(style.fontSize * 1.4, layout.usedRect(for: container).height)
    }

    private static func drawText(_ annotation: Annotation, in context: CGContext) {
        guard !annotation.text.isEmpty, annotation.textRect.width > 0, annotation.textRect.height > 0 else { return }
        context.saveGState()
        context.clip(to: annotation.textRect)
        context.textMatrix = .identity
        let attributed = NSAttributedString(string: annotation.text, attributes: attributes(for: annotation.style))
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let path = CGPath(rect: annotation.textRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, context)
        context.restoreGState()
    }
}

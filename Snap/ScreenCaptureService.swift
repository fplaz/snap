import AppKit
import ScreenCaptureKit

enum ScreenCaptureService {
    private actor DisplayCache {
        private var displays: [CGDirectDisplayID: SCDisplay] = [:]

        func resolve(_ requested: [Display]) -> [CGDirectDisplayID: SCDisplay]? {
            var matched: [CGDirectDisplayID: SCDisplay] = [:]
            for screen in requested {
                guard let display = displays[screen.id] else { return nil }
                matched[screen.id] = display
            }
            return matched
        }

        func store(_ available: [SCDisplay]) {
            var updated: [CGDirectDisplayID: SCDisplay] = [:]
            for display in available { updated[display.displayID] = display }
            displays = updated
        }

        func invalidate() {
            displays.removeAll()
        }
    }

    private static let displayCache = DisplayCache()

    static func invalidateDisplayCache() {
        Task { await displayCache.invalidate() }
    }

    static func isPermissionDenied(_ error: Error) -> Bool {
        let failure = error as NSError
        return failure.domain == SCStreamError.errorDomain &&
            failure.code == SCStreamError.Code.userDeclined.rawValue
    }

    struct Display {
        let id: CGDirectDisplayID
        let frame: CGRect
    }

    static func configuration(logicalSize: CGSize, pixelScale: CGFloat) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        // CoreGraphics display dimensions can be logical points on Retina displays.
        // Use ScreenCaptureKit's source scale so the frozen image matches the backing pixels.
        configuration.width = Int((logicalSize.width * pixelScale).rounded(.up))
        configuration.height = Int((logicalSize.height * pixelScale).rounded(.up))
        configuration.captureResolution = .best
        configuration.ignoreShadowsDisplay = false
        configuration.ignoreShadowsSingleWindow = false
        configuration.showsCursor = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        return configuration
    }

    static func capture(displays: [Display]) async throws -> [DisplaySnapshot] {
        if let cached = await displayCache.resolve(displays) {
            do {
                return try await captureSnapshots(displays: displays, resolved: cached)
            } catch {
                if error is CancellationError || isPermissionDenied(error) { throw error }
                await displayCache.invalidate()
            }
        }
        // Excluding desktop windows trims WindowServer IPC; SCContentFilter(display:excludingWindows:[]) still captures the full display.
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        await displayCache.store(content.displays)
        guard let resolved = await displayCache.resolve(displays) else {
            throw CaptureError.displayUnavailable
        }
        return try await captureSnapshots(displays: displays, resolved: resolved)
    }

    private static func captureSnapshots(displays: [Display], resolved: [CGDirectDisplayID: SCDisplay]) async throws -> [DisplaySnapshot] {
        try await withThrowingTaskGroup(of: DisplaySnapshot.self) { group in
            for screen in displays {
                guard let display = resolved[screen.id] else {
                    throw CaptureError.displayUnavailable
                }
                group.addTask {
                    let filter = SCContentFilter(display: display, excludingWindows: [])
                    let configuration = configuration(logicalSize: filter.contentRect.size,
                                                      pixelScale: CGFloat(filter.pointPixelScale))
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                    try Task.checkCancellation()
                    return DisplaySnapshot(displayID: screen.id, frame: screen.frame, image: image)
                }
            }
            var snapshots: [DisplaySnapshot] = []
            for try await snapshot in group { snapshots.append(snapshot) }
            return snapshots
        }
    }
}
